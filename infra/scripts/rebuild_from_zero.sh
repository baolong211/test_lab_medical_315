#!/usr/bin/env bash
set -euo pipefail

# Dựng lại toàn bộ Site A từ con số 0 (Phép thử #5) chỉ từ bản sao lưu ngoài Site B (RustFS) + khóa Break-Glass
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

[[ -f runtime/backup.secrets.env && -f runtime/breakglass.age.key ]] || {
  echo "Cần có runtime/backup.secrets.env và runtime/breakglass.age.key (gói Break-Glass lưu ngoài site)." >&2
  exit 1
}

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
set +a

RESTORE_STAGE="${PROJECT_DIR}/runtime/rebuild-stage"
rm -rf "${RESTORE_STAGE}"
mkdir -p "${RESTORE_STAGE}"

echo "[rebuild] 1. Tải gói Break-Glass & cấu hình ngoài site từ Site B (restic)..."
docker run --rm --network net-b-data \
  -v "${RESTORE_STAGE}:/restore" \
  -e "AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY}" \
  -e "AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY}" \
  -e "RESTIC_PASSWORD=${RESTIC_PASSWORD}" \
  -e "RESTIC_REPOSITORY=s3:http://172.16.130.50:9000/his-offsite-restic" \
  his-tools:local restic restore latest --target /restore

echo "[rebuild] 2. Giải mã bộ bí mật Break-Glass bằng khóa age..."
docker run --rm -i -v "${PROJECT_DIR}:/workspace" -w /workspace his-tools:local \
  age -d -i /workspace/runtime/breakglass.age.key \
  < "${RESTORE_STAGE}/offsite/breakglass-secrets.tar.gz.age" \
  | tar -xzf - -C "${PROJECT_DIR}"

cp -r "${RESTORE_STAGE}/offsite/configs/"* "${PROJECT_DIR}/runtime/"

echo "[rebuild] 3. Khôi phục volume step-ca và dựng lại hạ tầng Site A..."
docker volume create his_step_ca_data >/dev/null
docker run --rm -v his_step_ca_data:/step -v "${RESTORE_STAGE}/offsite:/in:ro" his-tools:local \
  tar -xzf /in/step-ca-data.tar.gz -C /step

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
# shellcheck disable=SC1091
source runtime/sec.secrets.env
set +a

STATE_PASS="$(tr -d '\r\n' < runtime/state.passphrase)"
STEP_PASS="$(tr -d '\r\n' < runtime/step-ca.password)"

docker run --rm -v "${PROJECT_DIR}:/workspace" -v /var/run/docker.sock:/var/run/docker.sock -w /workspace \
  -e "TF_VAR_host_project_dir=${PROJECT_DIR}" \
  -e "TF_VAR_state_passphrase=${STATE_PASS}" \
  -e "TF_VAR_step_ca_password=${STEP_PASS}" \
  his-tools:local bash -c 'set -e; tofu -chdir=/workspace/infra/core init -input=false; tofu -chdir=/workspace/infra/core apply -auto-approve -input=false'

echo "[rebuild] 4. Dựng lại OpenBao, HAProxy, App, Gateway và khôi phục dữ liệu PostgreSQL từ Site B..."
docker run --rm -v "${PROJECT_DIR}:/workspace" -v /var/run/docker.sock:/var/run/docker.sock -w /workspace \
  -e "TF_VAR_host_project_dir=${PROJECT_DIR}" \
  -e "TF_VAR_state_passphrase=${STATE_PASS}" \
  -e "TF_VAR_pg_superuser_pass=${PG_SUPERUSER_PASS}" \
  -e "TF_VAR_pg_repl_pass=${PG_REPL_PASS}" \
  -e "TF_VAR_session_secret=${SESSION_SECRET}" \
  -e "TF_VAR_rustfs_access_key=${S3_ACCESS_KEY}" \
  -e "TF_VAR_rustfs_secret_key=${S3_SECRET_KEY}" \
  -e "TF_VAR_pgbackrest_cipher_pass=${PGBACKREST_CIPHER_PASS}" \
  -e "TF_VAR_vpn_ops_pass=${VPN_OPS_PASS}" \
  -e "TF_VAR_vpn_ops_totp_secret=${VPN_OPS_TOTP_SECRET}" \
  his-tools:local bash -c 'set -e; tofu -chdir=/workspace/infra/prod-a init -input=false; tofu -chdir=/workspace/infra/prod-a apply -auto-approve -input=false'

echo "[rebuild] 5. Khôi phục dữ liệu CSDL Site A từ kho pgBackRest ngoài Site (Site B)..."
docker stop his-pg-a1 his-pg-a2 his-pg-a3 >/dev/null 2>&1 || true
docker exec -e ETCDCTL_API=3 his-etcd-a1 etcdctl --endpoints=http://127.0.0.1:2379 del --prefix /service/his-prod-pg >/dev/null 2>&1 || true

# Khôi phục sạch pgBackRest về his_pg_a1 từ repo2 ngoài Site B (để Patroni a2/a3 tự basebackup từ a1)
docker run --rm --network net-b-data \
  -v "his_pg_a1:/pgdata" \
  -e "S3_ACCESS_KEY=${S3_ACCESS_KEY}" \
  -e "S3_SECRET_KEY=${S3_SECRET_KEY}" \
  -e "BACKUP_CIPHER_PASS=${PGBACKREST_CIPHER_PASS}" \
  --entrypoint bash his-patroni-pg16:local -c 'set -euo pipefail
    rm -rf /pgdata/* /pgdata/.[!.]* /pgdata/..?* /etc/pgbackrest 2>/dev/null || true
    mkdir -p /etc/pgbackrest /var/log/pgbackrest
    cat > /etc/pgbackrest/pgbackrest.conf <<CFG
[global]
process-max=2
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
pg1-path=/pgdata
pg1-port=5432
pg1-user=postgres
CFG
    chown -R postgres:postgres /pgdata /etc/pgbackrest /var/log/pgbackrest
    chmod 0700 /pgdata
    gosu postgres pgbackrest --stanza=his-prod --type=immediate --target-action=promote restore
    # Hoàn tất archive recovery & promote thành Primary sạch trước khi giao /pgdata cho Patroni
    gosu postgres /usr/lib/postgresql/16/bin/pg_ctl -D /pgdata \
      -o "-c ssl=off -c shared_preload_libraries='\'''\'' -c archive_mode=off -c listen_addresses=127.0.0.1 -c hba_file=/pgdata/pg_hba.conf -c ident_file=/pgdata/pg_ident.conf" \
      -l /tmp/pg.log start || { cat /tmp/pg.log >&2; exit 1; }
    READY=false
    for _ in $(seq 1 30); do
      if gosu postgres psql -d postgres -tAc "SELECT NOT pg_is_in_recovery();" 2>/dev/null | grep -qx t; then
        READY=true
        break
      fi
      sleep 1
    done
    [[ "${READY}" == "true" ]] || { cat /tmp/pg.log >&2; exit 1; }
    gosu postgres /usr/lib/postgresql/16/bin/pg_ctl -D /pgdata -m fast -w stop
    rm -f /pgdata/recovery.signal /pgdata/standby.signal /pgdata/postgresql.auto.conf
    for f in /pgdata/pg_wal/archive_status/*.partial.ready; do [ -e "$f" ] && mv "$f" "${f%.ready}.done"; done
  '

for i in 2 3; do
  docker run --rm --entrypoint bash -v "his_pg_a${i}:/pgdata" his-patroni-pg16:local \
    -c 'rm -rf /pgdata/* /pgdata/.[!.]* /pgdata/..?* 2>/dev/null || true; chown -R postgres:postgres /pgdata && chmod 0700 /pgdata'
done

docker start his-pg-a1 >/dev/null
PG_PRIMARY_UP=false
for _ in $(seq 1 30); do
  if docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/primary >/dev/null 2>&1; then
    PG_PRIMARY_UP=true
    break
  fi
  sleep 2
done
[[ "${PG_PRIMARY_UP}" == "true" ]] || { echo "[rebuild] LỖI: his-pg-a1 không lên được Primary sau restore!" >&2; exit 1; }

docker start his-pg-a2 his-pg-a3 >/dev/null

# Tạo lại bucket his-backups-a và đồng bộ stanza trên RustFS Site A vừa dựng mới
docker run --rm -i --network net-a-data -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" his-tools:local python3 - <<'PYEOF'
import os, boto3
from botocore.exceptions import ClientError
s3 = boto3.client("s3", endpoint_url="http://172.16.30.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
try:
    s3.head_bucket(Bucket="his-backups-a")
except ClientError:
    s3.create_bucket(Bucket="his-backups-a")
PYEOF
docker exec -u postgres his-pg-a1 pgbackrest --stanza=his-prod stanza-create >/dev/null 2>&1 || true

echo "[rebuild] 6. Khôi phục OpenBao snapshot và unseal cụm 3 nút..."
for _ in $(seq 1 20); do
  BAO_ST="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
  if [[ "${BAO_ST}" == *'"initialized"'* ]]; then
    break
  fi
  sleep 1
done

KEY1="$(docker run --rm -i his-tools:local jq -r '.unseal_keys_b64[0]' < runtime/openbao-init.json)"
KEY2="$(docker run --rm -i his-tools:local jq -r '.unseal_keys_b64[1]' < runtime/openbao-init.json)"

BAO_ST="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
INIT_NOW="$(printf '%s' "${BAO_ST}" | docker run --rm -i his-tools:local jq -r '.initialized // false')"
if [[ "${INIT_NOW}" != "true" ]]; then
  TMP_INIT="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao operator init -key-shares=1 -key-threshold=1 -format=json)"
  TMP_KEY="$(printf '%s' "${TMP_INIT}" | docker run --rm -i his-tools:local jq -r '.unseal_keys_b64[0]')"
  TMP_TOK="$(printf '%s' "${TMP_INIT}" | docker run --rm -i his-tools:local jq -r '.root_token')"
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao operator unseal "${TMP_KEY}" >/dev/null
  for _ in $(seq 1 15); do
    ST_TMP="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
    if [[ "$(printf '%s' "${ST_TMP}" | docker run --rm -i his-tools:local jq -r 'if .standby == null then true else .standby end')" == "false" ]]; then
      break
    fi
    sleep 1
  done
  docker cp "${RESTORE_STAGE}/offsite/openbao.snap" his-bao-a1:/tmp/openbao.snap
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${TMP_TOK}" his-bao-a1 \
    bao operator raft snapshot restore -force /tmp/openbao.snap >/dev/null
  docker restart his-bao-a1 >/dev/null
  for _ in $(seq 1 20); do
    BAO_RST="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
    if [[ "${BAO_RST}" == *'"initialized"'* ]]; then
      break
    fi
    sleep 1
  done
fi

docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao operator unseal "${KEY1}" >/dev/null 2>&1 || true
docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao operator unseal "${KEY2}" >/dev/null 2>&1 || true
for _ in $(seq 1 15); do
  ST1="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status -format=json 2>/dev/null || true)"
  if [[ "$(printf '%s' "${ST1}" | docker run --rm -i his-tools:local jq -r 'if .sealed == null then true else .sealed end')" == "false" ]] \
     && [[ "$(printf '%s' "${ST1}" | docker run --rm -i his-tools:local jq -r 'if .standby == null then true else .standby end')" == "false" ]]; then
    break
  fi
  sleep 1
done

for c in his-bao-a2 his-bao-a3; do
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${c}" bao operator raft join http://172.16.40.21:8200 >/dev/null 2>&1 || true
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${c}" bao operator unseal "${KEY1}" >/dev/null 2>&1 || true
  docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${c}" bao operator unseal "${KEY2}" >/dev/null 2>&1 || true
done

bash infra/scripts/bootstrap_prod_a.sh
rm -rf "${RESTORE_STAGE}"

echo "[rebuild] HOÀN TẤT! Đã dựng lại toàn bộ Site A từ con số 0 bằng bản sao lưu ngoài Site B."
