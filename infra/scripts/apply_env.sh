#!/usr/bin/env bash
set -euo pipefail

# Áp dụng cấu hình OpenTofu + bootstrap DB/App cho một môi trường cô lập (dev | qc | stag)
ENV_NAME="${1:?Cách dùng: $0 <dev|qc|stag>}"
case "${ENV_NAME}" in
  dev|qc|stag) ;;
  *) echo "Môi trường không hợp lệ: ${ENV_NAME}. Chỉ hỗ trợ: dev, qc, stag." >&2; exit 1 ;;
esac

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/envs.secrets.env
set +a

PREFIX="${ENV_NAME^^}"
PG_PASS_VAR="${PREFIX}_PG_SUPERUSER_PASS"
REPL_PASS_VAR="${PREFIX}_PG_REPL_PASS"
APP_PASS_VAR="${PREFIX}_APP_DB_PASS"
SESS_VAR="${PREFIX}_SESSION_SECRET"
STATE_PASS="$(tr -d '\r\n' < runtime/state.passphrase)"

docker run --rm \
  -v "${PROJECT_DIR}:/workspace" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -w /workspace \
  -e "TF_VAR_host_project_dir=${PROJECT_DIR}" \
  -e "TF_VAR_state_passphrase=${STATE_PASS}" \
  -e "TF_VAR_pg_superuser_pass=${!PG_PASS_VAR}" \
  -e "TF_VAR_pg_repl_pass=${!REPL_PASS_VAR}" \
  -e "TF_VAR_app_db_pass=${!APP_PASS_VAR}" \
  -e "TF_VAR_session_secret=${!SESS_VAR}" \
  his-tools:local bash -c "set -e; tofu -chdir=/workspace/environments/${ENV_NAME} init -input=false; tofu -chdir=/workspace/environments/${ENV_NAME} apply -auto-approve -input=false"

bash infra/scripts/bootstrap_env.sh "${ENV_NAME}"
