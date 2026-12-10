#!/usr/bin/env bash
set -euo pipefail

# Cấp chứng chỉ SSH ngắn hạn (JIT theo phiên & ticket) bằng OpenBao SSH CA
USER_NAME="ops1"
TICKET="CHG-MANUAL"
TTL="30m"
OUT_DIR="runtime/ssh-jit"

for arg in "$@"; do
  case "${arg}" in
    --user=*) USER_NAME="${arg#*=}" ;;
    --ticket=*) TICKET="${arg#*=}" ;;
    --ttl=*) TTL="${arg#*=}" ;;
    --out-dir=*) OUT_DIR="${arg#*=}" ;;
    *) echo "Cách dùng: $0 [--user=ops1] [--ticket=CHG-001] [--ttl=30m] [--out-dir=runtime/ssh-jit]" >&2; exit 1 ;;
  esac
done

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

if [[ "${OUT_DIR}" = /* ]]; then
  ABS_OUT_DIR="${OUT_DIR}"
else
  ABS_OUT_DIR="${PROJECT_DIR}/${OUT_DIR}"
fi

BAO_INIT_FILE="${PROJECT_DIR}/runtime/openbao-init.json"
[[ -f "${BAO_INIT_FILE}" ]] || { echo "[ssh_jit] LỖI: Thiếu runtime/openbao-init.json!" >&2; exit 1; }
ROOT_TOKEN="$(docker run --rm -i his-tools:local jq -r '.root_token' < "${BAO_INIT_FILE}")"

mkdir -p "${ABS_OUT_DIR}"
rm -f "${ABS_OUT_DIR}/id_ed25519" "${ABS_OUT_DIR}/id_ed25519.pub" "${ABS_OUT_DIR}/id_ed25519-cert.pub"

docker run --rm -v "${ABS_OUT_DIR}:/out" his-tools:local \
  ssh-keygen -q -t ed25519 -N "" -C "${USER_NAME}@${TICKET}" -f /out/id_ed25519

PUB_KEY="$(tr -d '\r\n' < "${ABS_OUT_DIR}/id_ed25519.pub")"
SIGNED_KEY="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao write -field=signed_key ssh-prod-ca/sign/prod-ops-jit \
    public_key="${PUB_KEY}" \
    valid_principals="ops" \
    ttl="${TTL}" \
    key_id="${USER_NAME}@${TICKET}")"

printf '%s\n' "${SIGNED_KEY}" > "${ABS_OUT_DIR}/id_ed25519-cert.pub"
chmod 0600 "${ABS_OUT_DIR}/id_ed25519" 2>/dev/null || true
chmod 0644 "${ABS_OUT_DIR}/id_ed25519-cert.pub" 2>/dev/null || true

echo "[ssh_jit] Đã cấp chứng chỉ SSH ngắn hạn (TTL=${TTL}, KeyID=${USER_NAME}@${TICKET}) tại ${OUT_DIR}:"
docker run --rm -v "${ABS_OUT_DIR}:/out:ro" his-tools:local \
  ssh-keygen -L -f /out/id_ed25519-cert.pub | grep -E "Type:|Key ID:|Valid:|Principals:" || true
