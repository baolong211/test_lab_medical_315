#!/usr/bin/env bash
set -euo pipefail

# Chạy sao lưu 3-2-1 (full | diff | monthly) đẩy đồng thời Site A, Site B và khóa WORM Compliance
MODE="${1:-full}"
case "${MODE}" in
  full|diff|monthly) ;;
  *) echo "Cách dùng: $0 {full|diff|monthly}" >&2; exit 1 ;;
esac

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

LEADER=""
for i in 1 2 3; do
  if docker run --rm --network net-a-data his-tools:local curl -sf "http://172.16.30.2${i}:8008/primary" >/dev/null 2>&1; then
    LEADER="his-pg-a${i}"
    break
  fi
done
[[ -n "${LEADER}" ]] || { echo "[backup_now] LỖI: Không tìm thấy Patroni Primary!" >&2; exit 1; }

PGBR_TYPE="${MODE}"
[[ "${MODE}" == "monthly" ]] && PGBR_TYPE="full"

echo "[backup_now] Chạy pgBackRest (${PGBR_TYPE}) lên Repo 1 (Site A) và Repo 2 (Site B)..."
docker exec -u postgres "${LEADER}" pgbackrest --stanza=his-prod --repo=1 --type="${PGBR_TYPE}" backup
docker exec -u postgres "${LEADER}" pgbackrest --stanza=his-prod --repo=2 --type="${PGBR_TYPE}" backup

# Đẩy bản chụp mã hóa AES-256 sang bucket WORM Object Lock COMPLIANCE ở Site B
WORM_BUCKET="his-pg-worm"
[[ "${MODE}" == "monthly" ]] && WORM_BUCKET="his-pg-monthly"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OBJ_KEY="his-prod-${MODE}-${STAMP}.sql.age"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
docker exec -u postgres "${LEADER}" pg_dump -d his_db > "${TMP_DIR}/dump.sql"
[[ -s "${TMP_DIR}/dump.sql" ]] || { echo "[backup_now] LỖI: pg_dump trả về dữ liệu rỗng!" >&2; exit 1; }

AGE_PUB="$(docker run --rm -i his-tools:local age-keygen -y < runtime/breakglass.age.key)"
docker run --rm -i his-tools:local age -r "${AGE_PUB}" < "${TMP_DIR}/dump.sql" > "${TMP_DIR}/dump.sql.age"
[[ -s "${TMP_DIR}/dump.sql.age" ]] || { echo "[backup_now] LỖI: File mã hóa age rỗng!" >&2; exit 1; }

docker run --rm -i --network net-b-data \
  -v "${TMP_DIR}:/in:ro" \
  -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" \
  -e "WORM_BUCKET=${WORM_BUCKET}" -e "OBJ_KEY=${OBJ_KEY}" \
  his-tools:local python3 - <<'PYEOF'
import base64, hashlib, os, boto3

with open("/in/dump.sql.age", "rb") as f:
    data = f.read()
assert len(data) > 0, "Dữ liệu mã hóa WORM rỗng (0 bytes)!"
md5_b64 = base64.b64encode(hashlib.md5(data).digest()).decode("ascii")
s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
s3.put_object(Bucket=os.environ["WORM_BUCKET"], Key=os.environ["OBJ_KEY"], Body=data, ContentMD5=md5_b64)
print(f"[backup_now] Đã lưu bản WORM bất biến: s3://{os.environ['WORM_BUCKET']}/{os.environ['OBJ_KEY']} ({len(data)} bytes)")
PYEOF
