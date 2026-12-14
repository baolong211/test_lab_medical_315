#!/usr/bin/env bash
set -euo pipefail

# Đóng gói & đẩy toàn bộ tài sản cần để dựng lại từ con số 0 sang kho ngoài Site (Site B RustFS qua restic)
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
set +a

STAGE_DIR="${PROJECT_DIR}/runtime/offsite-stage"
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/configs"

echo "[offsite] 1. Thu thập Git bundle, OpenBao Raft snapshot, step-ca, cấu hình và bộ Break-Glass mã hóa age..."
if [[ -d .git ]]; then
  docker run --rm -v "${PROJECT_DIR}:/workspace" -w /workspace his-tools:local \
    bash -c "git config --global --add safe.directory /workspace && git bundle create /workspace/runtime/offsite-stage/repo.bundle --all"
fi

# OpenBao Raft Snapshot
ROOT_TOKEN="$(docker run --rm -i his-tools:local jq -r '.root_token' < runtime/openbao-init.json)"
docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao operator raft snapshot save /tmp/openbao.snap
docker cp his-bao-a1:/tmp/openbao.snap "${STAGE_DIR}/openbao.snap"

# Đóng gói dữ liệu step-ca (Root CA + Intermediate CA + config)
docker run --rm -v his_step_ca_data:/step:ro -v "${STAGE_DIR}:/out" his-tools:local \
  tar -czf /out/step-ca-data.tar.gz -C /step .

# Mã hóa bộ bí mật & khóa Break-Glass bằng age
AGE_PUB="$(docker run --rm -i his-tools:local age-keygen -y < runtime/breakglass.age.key)"
SECRET_ITEMS=(
  runtime/openbao-init.json
  runtime/prod-a.secrets.env
  runtime/envs.secrets.env
  runtime/backup.secrets.env
  runtime/sec.secrets.env
  runtime/obs.secrets.env
  runtime/state.passphrase
  runtime/step-ca.password
  infra/core/terraform.tfstate
  infra/prod-a/terraform.tfstate
)
[[ -f runtime/cicd.secrets.env ]] && SECRET_ITEMS+=(runtime/cicd.secrets.env)
tar -czf - "${SECRET_ITEMS[@]}" \
  | docker run --rm -i his-tools:local age -r "${AGE_PUB}" > "${STAGE_DIR}/breakglass-secrets.tar.gz.age"

cp -r runtime/coredns runtime/nginx runtime/certs "${STAGE_DIR}/configs/"

echo "[offsite] 2. Đẩy toàn bộ gói phục hồi bằng restic lên RustFS Site B (his-offsite-restic)..."
docker run --rm --network net-b-data \
  -v "${STAGE_DIR}:/offsite:ro" \
  -e "AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY}" \
  -e "AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY}" \
  -e "RESTIC_PASSWORD=${RESTIC_PASSWORD}" \
  -e "RESTIC_REPOSITORY=s3:http://172.16.130.50:9000/his-offsite-restic" \
  his-tools:local bash -c 'set -e; restic snapshots >/dev/null 2>&1 || restic init; restic backup /offsite --tag his-site-a-offsite'

rm -rf "${STAGE_DIR}"
echo "[offsite] Hoàn tất! Đã lưu toàn bộ gói dựng lại từ số 0 sang Site B (his-offsite-restic)."
