#!/usr/bin/env bash
set -euo pipefail

# Khôi phục PITR về bất kỳ thời điểm nào sang máy riêng cô lập (KHÔNG ghi đè cụm PROD đang chạy)
TARGET_TIME=""
for arg in "$@"; do
  case "${arg}" in
    --target-time=*) TARGET_TIME="${arg#*=}" ;;
    *) echo "Cách dùng: $0 --target-time=\"YYYY-MM-DD HH:MM:SS+07\"" >&2; exit 1 ;;
  esac
done
[[ -n "${TARGET_TIME}" ]] || { echo "Thiếu --target-time=\"YYYY-MM-DD HH:MM:SS+07\"" >&2; exit 1; }

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

PITR_CTR="his-pg-pitr-temp"
cleanup() {
  docker rm -f "${PITR_CTR}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "${PITR_CTR}" >/dev/null 2>&1 || true
echo "[PITR] 1. Khởi tạo máy khôi phục cô lập (${PITR_CTR}) và phục hồi từ Site B về '${TARGET_TIME}'..."

DUMP_SQL="$(docker run --rm --network net-b-data --name "${PITR_CTR}" --entrypoint bash \
  -e "S3_ACCESS_KEY=${S3_ACCESS_KEY}" \
  -e "S3_SECRET_KEY=${S3_SECRET_KEY}" \
  -e "BACKUP_CIPHER_PASS=${PGBACKREST_CIPHER_PASS}" \
  -e "TARGET_TIME=${TARGET_TIME}" \
  his-patroni-pg16:local -c 'set -euo pipefail
    mkdir -p /tmp/pgdata /etc/pgbackrest /var/log/pgbackrest
    chown -R postgres:postgres /tmp/pgdata /etc/pgbackrest /var/log/pgbackrest
    chmod 0700 /tmp/pgdata
    cat > /etc/pgbackrest/pgbackrest.conf <<CFG
[global]
process-max=2
log-level-console=warn
repo1-type=s3
repo1-path=/pgbackrest
repo1-s3-bucket=his-backups-b
repo1-s3-endpoint=http://172.16.130.50:9000
repo1-s3-region=us-east-1
repo1-s3-key=${S3_ACCESS_KEY}
repo1-s3-key-secret=${S3_SECRET_KEY}
repo1-s3-uri-style=path
repo1-s3-verify-tls=n
repo1-cipher-type=aes-256-cbc
repo1-cipher-pass=${BACKUP_CIPHER_PASS}

[his-prod]
pg1-path=/tmp/pgdata
pg1-port=5432
pg1-user=postgres
CFG
    chown postgres:postgres /etc/pgbackrest/pgbackrest.conf
    gosu postgres pgbackrest --stanza=his-prod --type=time --target="${TARGET_TIME}" --target-action=promote restore >&2
    gosu postgres /usr/lib/postgresql/16/bin/pg_ctl -D /tmp/pgdata -o "-c ssl=off -c shared_preload_libraries='\'''\'' -c archive_mode=off -c hba_file=/tmp/pgdata/pg_hba.conf -c ident_file=/tmp/pgdata/pg_ident.conf" -l /tmp/pg.log start >&2 \
      || { echo "--- /tmp/pg.log ---" >&2; cat /tmp/pg.log >&2; exit 1; }
    READY=false
    for _ in $(seq 1 30); do
      if gosu postgres psql -d his_db -tAc "SELECT NOT pg_is_in_recovery();" 2>/dev/null | grep -qx t; then
        READY=true
        break
      fi
      sleep 1
    done
    [[ "${READY}" == "true" ]] || { echo "--- /tmp/pg.log (timeout) ---" >&2; cat /tmp/pg.log >&2; exit 1; }
    gosu postgres pg_dump -d his_db --data-only --table=orders --inserts --on-conflict-do-nothing
    gosu postgres /usr/lib/postgresql/16/bin/pg_ctl -D /tmp/pgdata stop >&2
  ')"

echo "[PITR] 2. Ghép các bản ghi orders bị mất vào cụm PROD đang chạy (giữ nguyên toàn bộ bản ghi mới)..."
printf '%s\n' "${DUMP_SQL}" | docker run --rm -i --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 >/dev/null

# Đồng bộ sequence id của orders sau khi chèn lại ID cũ
docker run --rm -i --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -c "SELECT setval(pg_get_serial_sequence('orders', 'id'), COALESCE((SELECT MAX(id) FROM orders), 1));" >/dev/null

echo "[PITR] Hoàn tất! Dữ liệu tại thời điểm '${TARGET_TIME}' đã được phục hồi an toàn mà không ghi đè cụm PROD."
