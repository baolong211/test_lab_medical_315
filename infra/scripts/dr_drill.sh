#!/usr/bin/env bash
set -euo pipefail

# Diễn tập khôi phục tự động (độc lập tại Site B): khôi phục bản backup mới nhất, so số dòng, xuất báo cáo PASS/FAIL
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

DRILL_CTR="his-dr-drill-pg"
REPORT_FILE="runtime/dr-drill-latest.json"
cleanup() {
  docker rm -f "${DRILL_CTR}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "${DRILL_CTR}" >/dev/null 2>&1 || true
echo "[dr_drill] 1. Khôi phục thử bản sao lưu mới nhất từ Site B (his-rustfs-b)..."

DRILL_STATS="$(docker run --rm --network net-b-data --name "${DRILL_CTR}" --entrypoint bash \
  -e "S3_ACCESS_KEY=${S3_ACCESS_KEY}" \
  -e "S3_SECRET_KEY=${S3_SECRET_KEY}" \
  -e "BACKUP_CIPHER_PASS=${PGBACKREST_CIPHER_PASS}" \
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
    gosu postgres pgbackrest --stanza=his-prod restore >&2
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
    gosu postgres psql -d his_db -tAc "SELECT COUNT(*) || chr(58) || COALESCE(MAX(id), 0) FROM orders;"
    gosu postgres /usr/lib/postgresql/16/bin/pg_ctl -D /tmp/pgdata stop >&2
  ' | tr -d '[:space:]')"

DRILL_COUNT="${DRILL_STATS%%:*}"
DRILL_MAX="${DRILL_STATS##*:}"

LIVE_STATS="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" his-tools:local \
  psql -tAc "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM orders;" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
LIVE_COUNT="${LIVE_STATS%%:*}"
LIVE_MAX="${LIVE_STATS##*:}"

STATUS="FAIL"
if [[ "${DRILL_COUNT}" -gt 0 && "${DRILL_COUNT}" -le "${LIVE_COUNT}" && "${DRILL_MAX}" -le "${LIVE_MAX}" ]]; then
  STATUS="PASS"
fi

TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "${REPORT_FILE}" <<EOF
{"timestamp":"${TS}","status":"${STATUS}","drilled_orders":${DRILL_COUNT},"drilled_max_id":${DRILL_MAX},"live_orders":${LIVE_COUNT},"live_max_id":${LIVE_MAX}}
EOF

cat "${REPORT_FILE}"
[[ "${STATUS}" == "PASS" ]] || { echo "[dr_drill] KHÔNG ĐẠT!" >&2; exit 1; }
echo "[dr_drill] ĐẠT! Đã kiểm chứng khôi phục bản sao lưu Site B (${DRILL_COUNT} bản ghi orders)."
