#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo bucket RustFS (Site A + Site B Object Lock Compliance), stanza pgBackRest và bản full đầu tiên
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
set +a

wait_s3() {
  local net="$1" url="$2"
  for _ in $(seq 1 30); do
    if docker run --rm --network "${net}" his-tools:local curl -sf -o /dev/null "${url}/minio/health/live" 2>/dev/null \
      || docker run --rm --network "${net}" his-tools:local nc -z -w 2 "${url#http://}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "[backup] LỖI: S3 endpoint ${url} không sẵn sàng!" >&2
  exit 1
}

echo "[backup] 1. Chờ RustFS Site A và Site B sẵn sàng..."
wait_s3 "net-a-data" "http://172.16.30.50:9000"
wait_s3 "net-b-data" "http://172.16.130.50:9000"
sleep 2

echo "[backup] 2. Tạo bucket 3-2-1 và bật Object Lock (COMPLIANCE mode) ở Site B..."
docker run --rm -i --network net-a-data -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" his-tools:local python3 - <<'PYEOF'
import os, boto3
from botocore.exceptions import ClientError

s3 = boto3.client("s3", endpoint_url="http://172.16.30.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
try:
    s3.head_bucket(Bucket="his-backups-a")
except ClientError:
    s3.create_bucket(Bucket="his-backups-a")
print("[RustFS-A] Bucket his-backups-a sẵn sàng.")
PYEOF

docker run --rm -i --network net-b-data -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" his-tools:local python3 - <<'PYEOF'
import os, boto3
from botocore.exceptions import ClientError

s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")

def ensure_bucket(name, lock_days=None):
    try:
        s3.head_bucket(Bucket=name)
    except ClientError:
        kwargs = {"Bucket": name}
        if lock_days:
            kwargs["ObjectLockEnabledForBucket"] = True
        s3.create_bucket(**kwargs)
    if lock_days:
        s3.put_object_lock_configuration(
            Bucket=name,
            ObjectLockConfiguration={
                "ObjectLockEnabled": "Enabled",
                "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": lock_days}},
            },
        )
        print(f"[RustFS-B] Bucket WORM {name} (Object Lock COMPLIANCE {lock_days} ngày) sẵn sàng.")
    else:
        print(f"[RustFS-B] Bucket {name} sẵn sàng.")

ensure_bucket("his-backups-b", lock_days=None)
ensure_bucket("his-pg-worm", lock_days=35)
ensure_bucket("his-pg-monthly", lock_days=365)
ensure_bucket("his-audit-worm", lock_days=365)
ensure_bucket("his-offsite-restic", lock_days=None)
PYEOF

echo "[backup] 3. Tạo stanza pgBackRest và chạy bản sao lưu đầy đủ đầu tiên (Repo 1 + Repo 2)..."
LEADER=""
LEADER_IP=""
find_leader() {
  LEADER=""
  LEADER_IP=""
  for ip_idx in 1 2 3; do
    if docker run --rm --network net-a-data his-tools:local curl -sf "http://172.16.30.2${ip_idx}:8008/primary" >/dev/null 2>&1; then
      LEADER="his-pg-a${ip_idx}"
      LEADER_IP="172.16.30.2${ip_idx}"
      return 0
    fi
  done
  return 1
}

find_leader || { echo "[backup] LỖI: Không tìm thấy Patroni Primary ở Site A!" >&2; exit 1; }

# Patroni chỉ nạp parameters lúc init cluster; nếu cụm đã có DCS config thì phải PATCH qua REST API
CUR_ARCHIVE_MODE="$(docker exec -u postgres "${LEADER}" psql -tAc "SHOW archive_mode;" | tr -d '[:space:]')"
CUR_ARCHIVE_CMD="$(docker exec -u postgres "${LEADER}" psql -tAc "SHOW archive_command;" | tr -d '\r\n')"
if [[ "${CUR_ARCHIVE_MODE}" != "on" || "${CUR_ARCHIVE_CMD}" != *"pgbackrest"* ]]; then
  echo "[backup] Đang bật archive_mode=on và archive_command (pgBackRest) trên Patroni DCS..."
  docker run --rm --network net-a-data his-tools:local \
    curl -sf -X PATCH -H "Content-Type: application/json" \
    -d '{"postgresql":{"parameters":{"archive_mode":"on","archive_timeout":30,"archive_command":"pgbackrest --stanza=his-prod archive-push %p"}}}' \
    "http://${LEADER_IP}:8008/config" >/dev/null

  sleep 6
  for ip_idx in 1 2 3; do
    node_ip="172.16.30.2${ip_idx}"
    if [[ "${node_ip}" != "${LEADER_IP}" ]]; then
      docker run --rm --network net-a-data his-tools:local curl -sf -X POST "http://${node_ip}:8008/restart" >/dev/null 2>&1 || true
    fi
  done
  sleep 5
  docker run --rm --network net-a-data his-tools:local curl -sf -X POST "http://${LEADER_IP}:8008/restart" >/dev/null 2>&1 || true

  ARCHIVE_READY=false
  for _ in $(seq 1 30); do
    if find_leader; then
      CUR_MODE="$(docker exec -u postgres "${LEADER}" psql -tAc "SHOW archive_mode;" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ "${CUR_MODE}" == "on" ]]; then
        ARCHIVE_READY=true
        break
      fi
    fi
    sleep 2
  done
  [[ "${ARCHIVE_READY}" == "true" ]] || { echo "[backup] LỖI: Patroni không bật được archive_mode=on sau rolling restart!" >&2; exit 1; }
fi

docker exec -u postgres "${LEADER}" pgbackrest --stanza=his-prod stanza-create
docker exec -u postgres "${LEADER}" pgbackrest --stanza=his-prod check

HAS_FULL="$(docker exec -u postgres "${LEADER}" pgbackrest --stanza=his-prod --repo=2 info --output=json \
  | docker run --rm -i his-tools:local jq '.[0].backup | length')"

HAS_WORM="$(docker run --rm -i --network net-b-data \
  -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" \
  his-tools:local python3 - <<'PYEOF'
import os, boto3

s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
objs = s3.list_object_versions(Bucket="his-pg-worm").get("Versions", [])
print(sum(1 for o in objs if o.get("Size", 0) > 0))
PYEOF
)"

if [[ "${HAS_FULL}" -eq 0 || "${HAS_WORM}" -eq 0 ]]; then
  bash infra/scripts/backup_now.sh full
else
  echo "[backup] Đã có ${HAS_FULL} bản sao lưu trong stanza his-prod và ${HAS_WORM} bản WORM hợp lệ, bỏ qua full backup khởi tạo."
fi
