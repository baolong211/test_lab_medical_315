#!/usr/bin/env bash
set -euo pipefail

# Gom audit log (OpenBao + VPN 2FA + Bastion session transcripts), mã hóa age và đẩy lên WORM Site B
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

[[ -f runtime/backup.secrets.env && -f runtime/breakglass.age.key ]] || {
  echo "[audit_ship] LỖI: Thiếu runtime/backup.secrets.env hoặc runtime/breakglass.age.key!" >&2
  exit 1
}

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
set +a

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

docker run --rm -v his_bao_audit:/in-bao:ro -v his_sec_audit:/in-sec:ro -v "${TMP_DIR}:/work" his-tools:local bash -c '
  set -euo pipefail
  mkdir -p /tmp/stage/openbao /tmp/stage/sec
  cp -a /in-bao/. /tmp/stage/openbao/ 2>/dev/null || true
  cp -a /in-sec/. /tmp/stage/sec/ 2>/dev/null || true
  cd /tmp/stage
  date -u +%Y-%m-%dT%H:%M:%SZ > manifest.txt
  find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS
  tar -czf /work/audit-bundle.tar.gz .
  chmod 0644 /work/audit-bundle.tar.gz
'

AGE_PUB="$(docker run --rm -i his-tools:local age-keygen -y < runtime/breakglass.age.key)"
docker run --rm -i his-tools:local age -r "${AGE_PUB}" < "${TMP_DIR}/audit-bundle.tar.gz" > "${TMP_DIR}/audit-bundle.tar.gz.age"
[[ -s "${TMP_DIR}/audit-bundle.tar.gz.age" ]] || { echo "[audit_ship] LỖI: Gói audit mã hóa rỗng!" >&2; exit 1; }

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OBJ_KEY="his-audit-${STAMP}.tar.gz.age"

docker run --rm -i --network net-b-data \
  -v "${TMP_DIR}:/in:ro" \
  -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" \
  -e "OBJ_KEY=${OBJ_KEY}" \
  his-tools:local python3 - <<'PYEOF'
import base64, hashlib, os, boto3

with open("/in/audit-bundle.tar.gz.age", "rb") as f:
    data = f.read()
assert len(data) > 0, "Audit bundle rỗng!"
md5_b64 = base64.b64encode(hashlib.md5(data).digest()).decode("ascii")
s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
s3.put_object(Bucket="his-audit-worm", Key=os.environ["OBJ_KEY"], Body=data, ContentMD5=md5_b64)
print(f"[audit_ship] Đã lưu log kiểm toán bất biến: s3://his-audit-worm/{os.environ['OBJ_KEY']} ({len(data)} bytes)")
PYEOF
