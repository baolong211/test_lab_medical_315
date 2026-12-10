#!/usr/bin/env bash
set -euo pipefail

# Kiểm tra cấu hình cứng (CIS) trên Bastion/App/DB và đo chỉ số hardening bằng Lynis
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

REPORT_FILE="runtime/hardening-report.json"

echo "[hardening] 1. Chạy Lynis audit trên his-bastion-a..."
docker exec his-bastion-a lynis audit system --quick --no-colors --logfile /tmp/lynis.log --report-file /tmp/lynis-report.dat >/dev/null || true
LYNIS_INDEX="$(docker exec his-bastion-a grep -E '^hardening_index=' /tmp/lynis-report.dat | tail -n 1 | cut -d= -f2 | tr -d '[:space:]' || echo 0)"
[[ "${LYNIS_INDEX:-0}" -gt 0 ]] || { echo "[hardening] LỖI: Không đo được chỉ số Lynis hardening_index!" >&2; exit 1; }

echo "[hardening] 2. Kiểm tra các chốt CIS trên Bastion, App và PostgreSQL..."
SSHD_T="$(docker exec his-bastion-a /usr/sbin/sshd -T)"
SSH_NO_ROOT=false
SSH_NO_PASS=false
SSH_NO_STATIC_KEYS=false
SSH_TRUSTED_CA=false
SSH_NO_FWD=false

echo "${SSHD_T}" | grep -qx "permitrootlogin no" && SSH_NO_ROOT=true
echo "${SSHD_T}" | grep -qx "passwordauthentication no" && SSH_NO_PASS=true
echo "${SSHD_T}" | grep -qx "authorizedkeysfile none" && SSH_NO_STATIC_KEYS=true
echo "${SSHD_T}" | grep -qx "trustedusercakeys /etc/ssh/ca/openbao_ssh_ca.pub" && SSH_TRUSTED_CA=true
echo "${SSHD_T}" | grep -qx "x11forwarding no" && echo "${SSHD_T}" | grep -qx "allowtcpforwarding no" && SSH_NO_FWD=true

APP_UID="$(docker exec his-app-a1 id -u | tr -d '[:space:]')"
APP_NON_ROOT=false
[[ "${APP_UID}" != "0" ]] && APP_NON_ROOT=true

PG_SSL="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SHOW ssl;" "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
PG_ENC="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SHOW password_encryption;" "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
PG_AUDIT="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SHOW shared_preload_libraries;" "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"

DB_SSL_ON=false
DB_SCRAM=false
DB_PGAUDIT=false
[[ "${PG_SSL}" == "on" ]] && DB_SSL_ON=true
[[ "${PG_ENC}" == "scram-sha-256" ]] && DB_SCRAM=true
[[ "${PG_AUDIT}" == *"pgaudit"* ]] && DB_PGAUDIT=true

STATUS="FAIL"
if [[ "${SSH_NO_ROOT}" == "true" && "${SSH_NO_PASS}" == "true" && "${SSH_NO_STATIC_KEYS}" == "true" \
  && "${SSH_TRUSTED_CA}" == "true" && "${SSH_NO_FWD}" == "true" && "${APP_NON_ROOT}" == "true" \
  && "${DB_SSL_ON}" == "true" && "${DB_SCRAM}" == "true" && "${DB_PGAUDIT}" == "true" ]]; then
  STATUS="PASS"
fi

TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
docker run --rm -i his-tools:local jq -n \
  --arg timestamp "${TS}" \
  --arg status "${STATUS}" \
  --argjson lynis_hardening_index "${LYNIS_INDEX}" \
  --argjson ssh_permit_root_login_no "${SSH_NO_ROOT}" \
  --argjson ssh_password_auth_no "${SSH_NO_PASS}" \
  --argjson ssh_authorized_keys_none "${SSH_NO_STATIC_KEYS}" \
  --argjson ssh_trusted_user_ca "${SSH_TRUSTED_CA}" \
  --argjson ssh_no_forwarding "${SSH_NO_FWD}" \
  --argjson app_non_root "${APP_NON_ROOT}" \
  --argjson pg_ssl_on "${DB_SSL_ON}" \
  --argjson pg_scram_sha256 "${DB_SCRAM}" \
  --argjson pg_pgaudit_loaded "${DB_PGAUDIT}" \
  '{
    timestamp: $timestamp,
    status: $status,
    lynis_hardening_index: $lynis_hardening_index,
    controls: {
      ssh_permit_root_login_no: $ssh_permit_root_login_no,
      ssh_password_auth_no: $ssh_password_auth_no,
      ssh_authorized_keys_none: $ssh_authorized_keys_none,
      ssh_trusted_user_ca: $ssh_trusted_user_ca,
      ssh_no_forwarding: $ssh_no_forwarding,
      app_non_root: $app_non_root,
      pg_ssl_on: $pg_ssl_on,
      pg_scram_sha256: $pg_scram_sha256,
      pg_pgaudit_loaded: $pg_pgaudit_loaded
    }
  }' > "${REPORT_FILE}"

cat "${REPORT_FILE}"
[[ "${STATUS}" == "PASS" ]] || { echo "[hardening] KHÔNG ĐẠT chuẩn CIS!" >&2; exit 1; }
echo "[hardening] ĐẠT! Lynis hardening_index=${LYNIS_INDEX}, tất cả chốt CIS đều PASS."
