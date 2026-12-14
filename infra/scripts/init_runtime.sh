#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo thư mục runtime/ (nằm trong .gitignore) một cách idempotent
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNTIME_DIR="${PROJECT_DIR}/runtime"
ZONE_DIR="${RUNTIME_DIR}/coredns"
ZONE_FILE="${ZONE_DIR}/db.his.internal"
ZONE_TPL="${PROJECT_DIR}/infra/core/coredns/db.his.internal.tpl"
NGINX_CONF_DST="${RUNTIME_DIR}/nginx/conf.d"
NGINX_CONF_SRC="${PROJECT_DIR}/infra/prod-a/nginx/conf.d"
PROD_SECRETS="${RUNTIME_DIR}/prod-a.secrets.env"
ENV_SECRETS="${RUNTIME_DIR}/envs.secrets.env"
BACKUP_SECRETS="${RUNTIME_DIR}/backup.secrets.env"
SEC_SECRETS="${RUNTIME_DIR}/sec.secrets.env"
OBS_SECRETS="${RUNTIME_DIR}/obs.secrets.env"
CICD_SECRETS="${RUNTIME_DIR}/cicd.secrets.env"
AGE_KEY_FILE="${RUNTIME_DIR}/breakglass.age.key"

mkdir -p "${ZONE_DIR}" "${RUNTIME_DIR}/certs" "${NGINX_CONF_DST}" "${RUNTIME_DIR}/vpn" "${RUNTIME_DIR}/obs/rules" "${RUNTIME_DIR}/cicd"

if [[ ! -f "${ZONE_FILE}" ]]; then
  cp "${ZONE_TPL}" "${ZONE_FILE}"
  echo "[init_runtime] Đã tạo zone file mặc định cho CoreDNS."
fi

for f in "${NGINX_CONF_SRC}"/*.conf; do
  base="$(basename "${f}")"
  if [[ ! -f "${NGINX_CONF_DST}/${base}" ]]; then
    cp "${f}" "${NGINX_CONF_DST}/${base}"
  fi
done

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

if [[ ! -f "${ENV_SECRETS}" ]]; then
  {
    for env in DEV QC STAG; do
      echo "${env}_PG_SUPERUSER_PASS=$(openssl rand -hex 16)"
      echo "${env}_PG_REPL_PASS=$(openssl rand -hex 16)"
      echo "${env}_APP_DB_PASS=$(openssl rand -hex 16)"
      echo "${env}_SESSION_SECRET=$(openssl rand -hex 32)"
      echo "${env}_SEED_ADMIN_PASS=$(openssl rand -hex 12)"
      echo "${env}_SEED_STAFF_PASS=$(openssl rand -hex 12)"
      echo "${env}_SEED_QC_PASS=$(openssl rand -hex 12)"
    done
  } > "${ENV_SECRETS}"
  chmod 600 "${ENV_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh bộ mật khẩu cô lập cho 3 môi trường DEV / QC / STAG."
fi

if [[ ! -f "${BACKUP_SECRETS}" ]]; then
  cat > "${BACKUP_SECRETS}" <<EOF
S3_ACCESS_KEY=hisbackup$(openssl rand -hex 6)
S3_SECRET_KEY=$(openssl rand -hex 24)
PGBACKREST_CIPHER_PASS=$(openssl rand -hex 32)
RESTIC_PASSWORD=$(openssl rand -hex 24)
EOF
  chmod 600 "${BACKUP_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh khóa mã hóa sao lưu tự quản (CMK) vào runtime/backup.secrets.env."
fi

if [[ ! -f "${AGE_KEY_FILE}" ]]; then
  docker run --rm his-tools:local age-keygen > "${AGE_KEY_FILE}" 2>/dev/null
  chmod 600 "${AGE_KEY_FILE}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh cặp khóa age mã hóa gói Break-Glass ngoài site."
fi

if [[ ! -f "${SEC_SECRETS}" ]]; then
  TOTP_SEC="$(docker run --rm his-tools:local python3 -c "import base64, os; print(base64.b32encode(os.urandom(10)).decode())")"
  cat > "${SEC_SECRETS}" <<EOF
VPN_OPS_USER=ops1
VPN_OPS_PASS=$(openssl rand -hex 12)
VPN_OPS_TOTP_SECRET=${TOTP_SEC}
EOF
  chmod 600 "${SEC_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh bí mật VPN + TOTP 2FA vào runtime/sec.secrets.env."
fi

if [[ ! -f "${OBS_SECRETS}" ]]; then
  cat > "${OBS_SECRETS}" <<EOF
GOALERT_DB_PASS=$(openssl rand -hex 16)
GOALERT_ENC_KEY=$(openssl rand -hex 32)
GOALERT_ADMIN_PASS=$(openssl rand -hex 12)
GRAFANA_ADMIN_PASS=$(openssl rand -hex 12)
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
EOF
  chmod 600 "${OBS_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh bí mật GoAlert & Grafana vào runtime/obs.secrets.env."
fi

if [[ ! -f "${CICD_SECRETS}" ]] || grep -q '^GITLAB_ROOT_PASS=HisRoot!' "${CICD_SECRETS}"; then
  cat > "${CICD_SECRETS}" <<EOF
GITLAB_ROOT_PASS=K9m!$(openssl rand -hex 12)
GITLAB_ROOT_TOKEN=glpat-x9k$(openssl rand -hex 12)
GITLAB_CIO_PASS=Z4p!$(openssl rand -hex 12)
GITLAB_LEAD_PASS=Q8v!$(openssl rand -hex 12)
GITLAB_DEV_PASS=W3n!$(openssl rand -hex 12)
GITLAB_QC_PASS=V6k!$(openssl rand -hex 12)
EOF
  chmod 600 "${CICD_SECRETS}" 2>/dev/null || true
  echo "[init_runtime] Đã sinh bí mật GitLab CE (root, cio, lead1, dev1, qc1) vào runtime/cicd.secrets.env."
fi
