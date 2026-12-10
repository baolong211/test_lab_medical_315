#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo idempotent DB his_db, tài khoản his_app, migration và dữ liệu mẫu đã che cho dev/qc/stag
ENV_NAME="${1:?Cách dùng: $0 <dev|qc|stag>}"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/envs.secrets.env
set +a

PREFIX="${ENV_NAME^^}"
PG_PASS_VAR="${PREFIX}_PG_SUPERUSER_PASS"
APP_PASS_VAR="${PREFIX}_APP_DB_PASS"
ADMIN_PASS_VAR="${PREFIX}_SEED_ADMIN_PASS"
STAFF_PASS_VAR="${PREFIX}_SEED_STAFF_PASS"
QC_PASS_VAR="${PREFIX}_SEED_QC_PASS"

PG_SUPERUSER_PASS="${!PG_PASS_VAR}"
APP_DB_PASS="${!APP_PASS_VAR}"
SEED_ADMIN_PASS="${!ADMIN_PASS_VAR}"
SEED_STAFF_PASS="${!STAFF_PASS_VAR}"
SEED_QC_PASS="${!QC_PASS_VAR}"

NET_NAME="net-env-${ENV_NAME}"
DB_HOST="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "his-${ENV_NAME}-app-1" | awk -F= '/^DB_HOST=/{print $2}')"
SUBNET_PREFIX="${DB_HOST%.*}"

echo "[bootstrap:${ENV_NAME}] 1. Chờ Patroni (${DB_HOST}:5432) sẵn sàng..."
PRIMARY_READY=false
for _ in $(seq 1 40); do
  for last in 21 22 23; do
    if docker run --rm --network "${NET_NAME}" his-tools:local curl -sf "http://${SUBNET_PREFIX}.${last}:8008/primary" >/dev/null 2>&1; then
      PRIMARY_READY=true
      break 2
    fi
  done
  sleep 2
done
[[ "${PRIMARY_READY}" == "true" ]] || { echo "[bootstrap:${ENV_NAME}] LỖI: Patroni chưa có Leader!" >&2; exit 1; }

for _ in $(seq 1 20); do
  if docker run --rm --network "${NET_NAME}" his-tools:local nc -z -w 2 "${DB_HOST}" 5432 >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

echo "[bootstrap:${ENV_NAME}] 2. Khởi tạo CSDL his_db, role his_app và nạp dữ liệu giả lập (đã che danh tính)..."
docker run --rm -i --network "${NET_NAME}" \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=db-prod.internal hostaddr=${DB_HOST} port=5432 dbname=postgres user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'his_app') THEN
    CREATE ROLE his_app WITH LOGIN PASSWORD '${APP_DB_PASS}' NOSUPERUSER NOCREATEDB NOCREATEROLE;
  ELSE
    ALTER ROLE his_app WITH PASSWORD '${APP_DB_PASS}';
  END IF;
END
\$\$;
SELECT 'CREATE DATABASE his_db' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'his_db')\gexec
SQL

docker run --rm -i --network "${NET_NAME}" \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=db-prod.internal hostaddr=${DB_HOST} port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<'SQL'
GRANT CONNECT ON DATABASE his_db TO his_app;
GRANT USAGE ON SCHEMA public TO his_app;
SQL

docker run --rm --network "${NET_NAME}" \
  -v "${PROJECT_DIR}/runtime/certs:/run/certs:ro" \
  -e "DB_HOST=${DB_HOST}" \
  -e DB_PORT=5432 \
  -e DB_NAME=his_db \
  -e DB_USER=postgres \
  -e "DB_PASSWORD=${PG_SUPERUSER_PASS}" \
  -e DB_SSL_MODE=verify-full \
  -e DB_SSL_SERVERNAME=db-prod.internal \
  -e DB_SSL_CA_PATH=/run/certs/root_ca.crt \
  his-app:local node src/migrate.js up

docker run --rm -i --network "${NET_NAME}" \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=db-prod.internal hostaddr=${DB_HOST} port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<'SQL'
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO his_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO his_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO his_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO his_app;
SQL

docker run --rm --network "${NET_NAME}" \
  -v "${PROJECT_DIR}/runtime/certs:/run/certs:ro" \
  -e "DB_HOST=${DB_HOST}" \
  -e DB_PORT=5432 \
  -e DB_NAME=his_db \
  -e DB_USER=postgres \
  -e "DB_PASSWORD=${PG_SUPERUSER_PASS}" \
  -e DB_SSL_MODE=verify-full \
  -e DB_SSL_SERVERNAME=db-prod.internal \
  -e DB_SSL_CA_PATH=/run/certs/root_ca.crt \
  -e "SEED_ADMIN_PASS=${SEED_ADMIN_PASS}" \
  -e "SEED_STAFF_PASS=${SEED_STAFF_PASS}" \
  -e "SEED_QC_PASS=${SEED_QC_PASS}" \
  his-app:local node src/seed.js

for _ in $(seq 1 20); do
  if docker run --rm --network net-a-app his-tools:local curl -sf "http://his-${ENV_NAME}-app-1:3000/health" | grep -q '"ok"'; then
    echo "[bootstrap:${ENV_NAME}] Hoàn tất! Môi trường ${ENV_NAME^^} đã sẵn sàng."
    exit 0
  fi
  sleep 1
done

echo "[bootstrap:${ENV_NAME}] LỖI: App chưa trả về /health ok!" >&2
exit 1
