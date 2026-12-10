#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo thư mục runtime/ (nằm trong .gitignore) một cách idempotent
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNTIME_DIR="${PROJECT_DIR}/runtime"
ZONE_DIR="${RUNTIME_DIR}/coredns"
ZONE_FILE="${ZONE_DIR}/db.his.internal"
ZONE_TPL="${PROJECT_DIR}/infra/core/coredns/db.his.internal.tpl"

mkdir -p "${ZONE_DIR}"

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
