#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo thư mục runtime/ (nằm trong .gitignore) một cách idempotent
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNTIME_DIR="${PROJECT_DIR}/runtime"
ZONE_DIR="${RUNTIME_DIR}/coredns"
ZONE_FILE="${ZONE_DIR}/db.his.internal"
ZONE_TPL="${PROJECT_DIR}/infra/core/coredns/db.his.internal.tpl"
PROD_SECRETS="${RUNTIME_DIR}/prod-a.secrets.env"

mkdir -p "${ZONE_DIR}" "${RUNTIME_DIR}/certs"

if [[ ! -f "${ZONE_FILE}" ]]; then
  cp "${ZONE_TPL}" "${ZONE_FILE}"
  echo "[init_runtime] Đã tạo zone file mặc định cho CoreDNS."
fi

if [[ ! -f "${RUNTIME_DIR}/state.passphrase" ]]; then
  openssl rand -hex 32 > "${RUNTIME_DIR}/state.passphrase"
  chmod 600 "${RUNTIME_DIR}/state.passphrase" 2>/dev/null || true
  echo "[init_runtime] Đã sinh khóa mã hóa OpenTofu state."
fi

if [[ ! -f "${RUNTIME_DIR}/step-ca.password" ]]; then
  openssl rand -hex 24 > "${RUNTIME_DIR}/step-ca.password"
  chmod 600 "${RUNTIME_DIR}/step-ca.password" 2>/dev/null || true
  echo "[init_runtime] Đã sinh mật khẩu khởi tạo step-ca."
fi

if [[ ! -f "${PROD_SECRETS}" ]]; then
  cat > "${PROD_SECRETS}" <<EOF
PG_SUPERUSER_PASS=$(openssl rand -hex 20)
PG_REPL_PASS=$(openssl rand -hex 20)
APP_INITIAL_DB_PASS=$(openssl rand -hex 20)
SESSION_SECRET=$(openssl rand -hex 32)
SEED_ADMIN_PASS=$(openssl rand -hex 12)
SEED_STAFF_PASS=$(openssl rand -hex 12)
SEED_QC_PASS=$(openssl rand -hex 12)
EOF
  chmod 600 "${PROD_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh bộ mật khẩu ngẫu nhiên cho môi trường PROD Site A."
fi
