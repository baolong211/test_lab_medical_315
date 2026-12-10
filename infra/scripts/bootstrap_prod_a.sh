#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo idempotent cho Site A PROD: Patroni DB + Migration/Seed + OpenBao Raft HA + App Secrets
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

# Dùng jq bên trong his-tools:local để máy host trắng không cần cài jq
jq() { docker run --rm -i his-tools:local jq "$@"; }

# Nạp biến mật khẩu cục bộ (nằm trong runtime/, không commit Git)
set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

echo "[bootstrap] 1. Chờ cụm Patroni bầu nút chính và HAProxy VIP sẵn sàng..."
PRIMARY_IP=""
for _ in $(seq 1 45); do
  for ip in 172.16.30.21 172.16.30.22 172.16.30.23; do
    if docker run --rm --network net-a-data his-tools:local curl -sf "http://${ip}:8008/primary" >/dev/null 2>&1; then
      PRIMARY_IP="${ip}"
      break 2
    fi
  done
  sleep 2
done
[[ -n "${PRIMARY_IP}" ]] || { echo "[bootstrap] LỖI: Cụm Patroni không có Leader!" >&2; exit 1; }

for _ in $(seq 1 20); do
  if docker run --rm --network net-a-app his-tools:local nc -z -w 2 172.16.20.100 5432 >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
docker run --rm --network net-a-app his-tools:local nc -z -w 2 172.16.20.100 5432 \
  || { echo "[bootstrap] LỖI: HAProxy VIP 172.16.20.100:5432 chưa sẵn sàng!" >&2; exit 1; }
echo "[bootstrap] Patroni Primary (${PRIMARY_IP}) và HAProxy VIP đã sẵn sàng."

echo "[bootstrap] 2. Khởi tạo CSDL his_db và tài khoản quyền tối thiểu his_app..."
docker run --rm -i --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=172.16.20.100 port=5432 dbname=postgres user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'his_app') THEN
    CREATE ROLE his_app WITH LOGIN PASSWORD '${APP_INITIAL_DB_PASS}' NOSUPERUSER NOCREATEDB NOCREATEROLE;
  END IF;
END
\$\$;
SELECT 'CREATE DATABASE his_db' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'his_db')\gexec
SQL

docker run --rm -i --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<'SQL'
GRANT CONNECT ON DATABASE his_db TO his_app;
GRANT USAGE ON SCHEMA public TO his_app;
SQL

echo "[bootstrap] 3. Chạy migration SQL và nạp dữ liệu mẫu ban đầu..."
docker run --rm --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/run/certs:ro" \
  -e DB_HOST=172.16.20.100 \
  -e DB_PORT=5432 \
  -e DB_NAME=his_db \
  -e DB_USER=postgres \
  -e "DB_PASSWORD=${PG_SUPERUSER_PASS}" \
  -e DB_SSL_MODE=verify-full \
  -e DB_SSL_SERVERNAME=db-prod.internal \
  -e DB_SSL_CA_PATH=/run/certs/root_ca.crt \
  his-app:local node src/migrate.js up

docker run --rm -i --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local \
  psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -v ON_ERROR_STOP=1 <<'SQL'
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO his_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO his_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO his_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO his_app;
SQL

docker run --rm --network net-a-app \
  -v "${PROJECT_DIR}/runtime/certs:/run/certs:ro" \
  -e DB_HOST=172.16.20.100 \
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

echo "[bootstrap] 4. Khởi tạo & Unseal cụm OpenBao 3 nút Raft HA..."
sleep 3
BAO_INIT_FILE="${PROJECT_DIR}/runtime/openbao-init.json"

INIT_STATUS="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
IS_INIT="$(echo "${INIT_STATUS}" | jq -r '.initialized // false' 2>/dev/null || echo "false")"

if [[ "${IS_INIT}" != "true" ]]; then
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 \
    bao operator init -key-shares=3 -key-threshold=2 -format=json > "${BAO_INIT_FILE}"
  chmod 600 "${BAO_INIT_FILE}" 2>/dev/null || true
  echo "[bootstrap] Đã khởi tạo OpenBao và lưu Unseal Keys vào runtime/openbao-init.json."
fi

[[ -f "${BAO_INIT_FILE}" ]] || { echo "[bootstrap] LỖI: Thiếu runtime/openbao-init.json để unseal!" >&2; exit 1; }
KEY1="$(jq -r '.unseal_keys_b64[0]' < "${BAO_INIT_FILE}")"
KEY2="$(jq -r '.unseal_keys_b64[1]' < "${BAO_INIT_FILE}")"
ROOT_TOKEN="$(jq -r '.root_token' < "${BAO_INIT_FILE}")"

unseal_node() {
  local ctr="$1"
  local status_json sealed
  status_json="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${ctr}" bao status -format=json 2>/dev/null || true)"
  sealed="$(printf '%s' "${status_json}" | jq -r 'if .sealed == null then true else .sealed end')"
  if [[ "${sealed}" == "true" ]]; then
    docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${ctr}" bao operator unseal "${KEY1}" >/dev/null
    docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${ctr}" bao operator unseal "${KEY2}" >/dev/null
    echo "[bootstrap] Đã unseal ${ctr}."
  fi
}

unseal_node his-bao-a1
for _ in $(seq 1 15); do
  st="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
  if [[ "$(printf '%s' "${st}" | jq -r 'if .sealed == null then true else .sealed end')" == "false" ]] && [[ "$(printf '%s' "${st}" | jq -r 'if .standby == null then true else .standby end')" == "false" ]]; then
    break
  fi
  sleep 1
done

docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a2 bao operator raft join http://172.16.40.21:8200 >/dev/null 2>&1 || true
docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a3 bao operator raft join http://172.16.40.21:8200 >/dev/null 2>&1 || true
unseal_node his-bao-a2
unseal_node his-bao-a3
sleep 3

echo "[bootstrap] 5. Cấu hình OpenBao Audit Log, Database Engine (xoay pass) và SSH CA (JIT)..."
bao_exec() {
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 bao "$@"
}

docker exec -u root his-bao-a1 sh -c 'chown -R openbao:openbao /openbao/audit && chmod 0755 /openbao/audit'

if ! bao_exec audit list -format=json | jq -e '.["file/"]' >/dev/null 2>&1; then
  bao_exec audit enable file file_path=/openbao/audit/openbao-audit.log >/dev/null
fi

if ! bao_exec secrets list -format=json | jq -e '.["secret/"]' >/dev/null 2>&1; then
  bao_exec secrets enable -path=secret kv-v2 >/dev/null
fi

if ! bao_exec secrets list -format=json | jq -e '.["ssh-prod-ca/"]' >/dev/null 2>&1; then
  bao_exec secrets enable -path=ssh-prod-ca ssh >/dev/null
  bao_exec write ssh-prod-ca/config/ca generate_signing_key=true >/dev/null
fi

docker exec -i -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao write ssh-prod-ca/roles/prod-ops-jit - >/dev/null <<'JSON'
{
  "key_type": "ca",
  "allow_user_certificates": true,
  "allowed_users": "ops",
  "default_user": "ops",
  "default_extensions": {
    "permit-pty": ""
  },
  "allow_user_key_ids": true,
  "ttl": "30m",
  "max_ttl": "1h"
}
JSON

SSH_CA_PUB="$(bao_exec read -field=public_key ssh-prod-ca/config/ca)"
printf '%s\n' "${SSH_CA_PUB}" | docker run --rm -i -v his_bastion_ca:/ca his-tools:local \
  bash -c 'cat > /ca/openbao_ssh_ca.pub.tmp && chmod 0644 /ca/openbao_ssh_ca.pub.tmp && mv /ca/openbao_ssh_ca.pub.tmp /ca/openbao_ssh_ca.pub'

if ! bao_exec secrets list -format=json | jq -e '.["database/"]' >/dev/null 2>&1; then
  bao_exec secrets enable database >/dev/null
fi

bao_exec write database/config/his-prod-pg \
  plugin_name=postgresql-database-plugin \
  allowed_roles="his-app" \
  connection_url="postgresql://{{username}}:{{password}}@172.16.20.100:5432/his_db?sslmode=verify-full&sslrootcert=/certs-ro/root_ca.crt" \
  username="postgres" \
  password="${PG_SUPERUSER_PASS}" >/dev/null

if ! bao_exec read -format=json database/static-roles/his-app >/dev/null 2>&1; then
  bao_exec write database/static-roles/his-app \
    db_name="his-prod-pg" \
    username="his_app" \
    rotation_period="86400" \
    rotation_statements="ALTER USER \"{{name}}\" WITH PASSWORD '{{password}}';" >/dev/null
fi

# Render mật khẩu hiện tại từ OpenBao vào volume bí mật của App PROD
CREDS_JSON="$(bao_exec read -format=json database/static-creds/his-app | jq -c '{username: .data.username, password: .data.password}')"
printf '%s\n' "${CREDS_JSON}" | docker run --rm -i -v his_prod_app_secrets:/secrets his-tools:local \
  bash -c 'cat > /secrets/db-creds.json.tmp && chmod 0644 /secrets/db-creds.json.tmp && mv /secrets/db-creds.json.tmp /secrets/db-creds.json'

docker kill -s HUP his-app-a1 his-app-a2 his-app-b1 his-app-b2 >/dev/null 2>&1 || true

echo "[bootstrap] 6. Kiểm tra /health của 2 máy HIS App PROD..."
for ip in 172.16.20.31 172.16.20.32; do
  ok=false
  for _ in $(seq 1 20); do
    if docker run --rm --network net-a-app his-tools:local curl -sf "http://${ip}:3000/health" | grep -q '"ok"'; then
      ok=true
      break
    fi
    sleep 1
  done
  [[ "${ok}" == "true" ]] || { echo "[bootstrap] LỖI: App ${ip} chưa trả về /health ok!" >&2; exit 1; }
done

echo "[bootstrap] Hoàn tất! OpenBao HA, PostgreSQL HA (verify-full) và 2 máy App PROD đã sẵn sàng."
