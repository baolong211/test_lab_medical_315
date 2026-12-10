#!/usr/bin/env bash
set -euo pipefail

# Xoay mật khẩu PostgreSQL cho ứng dụng HIS qua OpenBao mà KHÔNG sửa 1 dòng mã nguồn
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BAO_INIT_FILE="${PROJECT_DIR}/runtime/openbao-init.json"

jq() { docker run --rm -i his-tools:local jq "$@"; }

[[ -f "${BAO_INIT_FILE}" ]] || { echo "Thiếu runtime/openbao-init.json. Hãy chạy 'make up' trước." >&2; exit 1; }
ROOT_TOKEN="$(jq -r '.root_token' < "${BAO_INIT_FILE}")"

echo "[rotate] 1. Yêu cầu OpenBao xoay mật khẩu tài khoản his_app trên PostgreSQL..."
docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao write -f database/rotate-role/his-app >/dev/null

echo "[rotate] 2. Đọc credential mới từ OpenBao và cập nhật nguyên tử vào volume bí mật..."
CREDS_JSON="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao read -format=json database/static-creds/his-app | jq -c '{username: .data.username, password: .data.password}')"

printf '%s\n' "${CREDS_JSON}" | docker run --rm -i -v his_prod_app_secrets:/secrets his-tools:local \
  bash -c 'cat > /secrets/db-creds.json.tmp && chmod 0644 /secrets/db-creds.json.tmp && mv /secrets/db-creds.json.tmp /secrets/db-creds.json'

echo "[rotate] 3. Gửi tín hiệu SIGHUP để 2 máy HIS App nạp lại pool kết nối không downtime..."
docker kill -s HUP his-app-a1 his-app-a2 >/dev/null

FINGERPRINT="$(printf '%s' "${CREDS_JSON}" | sha256sum | awk '{print substr($1,1,12)}')"
echo "[rotate] Thành công! Credential mới (sha256:${FINGERPRINT}...) đã được kích hoạt không sửa mã."
