#!/usr/bin/env bash
set -euo pipefail

# Triển khai chuẩn hóa ứng dụng HIS tới 4 môi trường (dev | qc | stag | prod):
# 1) Chạy migration SQL có tự động rollback schema nếu lỗi (Phép thử #7)
# 2) Cập nhật cuốn chiếu từng replica không rớt kết nối + rollback container nếu /health lỗi (Phép thử #6)
# 3) Chạy E2E smoke test qua HTTPS sau triển khai (trừ khi truyền --skip-smoke)

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

if [[ $# -lt 2 ]]; then
  echo "Cách dùng: $0 <dev|qc|stag|prod> <image_tag> [--app-version <ver>] [--migrations-dir <host_dir>] [--skip-smoke]" >&2
  exit 1
fi

ENV_NAME="$1"
IMAGE_TAG="$2"
shift 2

APP_VERSION=""
MIGRATIONS_DIR=""
SKIP_SMOKE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-version)
      APP_VERSION="${2:?Thiếu giá trị cho --app-version}"
      shift 2
      ;;
    --migrations-dir)
      MIGRATIONS_DIR="${2:?Thiếu giá trị cho --migrations-dir}"
      shift 2
      ;;
    --skip-smoke)
      SKIP_SMOKE=true
      shift
      ;;
    *)
      echo "Tham số không hợp lệ: $1" >&2
      exit 1
      ;;
  esac
done

case "${ENV_NAME}" in
  dev|qc|stag|prod) ;;
  *) echo "Môi trường không hợp lệ: ${ENV_NAME}" >&2; exit 1 ;;
esac

docker image inspect "${IMAGE_TAG}" >/dev/null 2>&1 || {
  echo "[deploy] LỖI: Không tìm thấy Docker image '${IMAGE_TAG}'!" >&2
  exit 1
}

if [[ -z "${APP_VERSION}" ]]; then
  APP_VERSION="${IMAGE_TAG##*:}"
  [[ -n "${APP_VERSION}" ]] || APP_VERSION="1.0.0"
fi

declare -a CONTAINERS=()
declare -a DR_CONTAINERS=()
CHECK_NET=""
DB_NET=""
DB_HOST=""
MIG_DB_USER="postgres"
MIG_DB_PASSWORD=""
SMOKE_HOST=""
SMOKE_USER=""
SMOKE_PASS=""

if [[ "${ENV_NAME}" == "prod" ]]; then
  set -a
  # shellcheck disable=SC1091
  source runtime/prod-a.secrets.env
  set +a
  CHECK_NET="net-a-app"
  DB_NET="net-a-app"
  DB_HOST="172.16.20.100"
  MIG_DB_PASSWORD="${PG_SUPERUSER_PASS}"
  SMOKE_HOST="his.internal"
  SMOKE_USER="doctor1"
  SMOKE_PASS="${SEED_STAFF_PASS}"
  mapfile -t CONTAINERS < <(docker ps -a --format '{{.Names}}' | grep -E '^his-app-a[0-9]+$' | sort)
  mapfile -t DR_CONTAINERS < <(docker ps -a --format '{{.Names}}' | grep -E '^his-app-b[0-9]+$' | sort || true)
else
  set -a
  # shellcheck disable=SC1091
  source runtime/envs.secrets.env
  set +a
  PREFIX="${ENV_NAME^^}"
  PASS_VAR="${PREFIX}_PG_SUPERUSER_PASS"
  STAFF_VAR="${PREFIX}_SEED_STAFF_PASS"
  QC_VAR="${PREFIX}_SEED_QC_PASS"
  CHECK_NET="net-env-${ENV_NAME}"
  DB_NET="net-env-${ENV_NAME}"
  MIG_DB_PASSWORD="${!PASS_VAR}"
  SMOKE_HOST="${ENV_NAME}.his.internal"
  if [[ "${ENV_NAME}" == "qc" ]]; then
    SMOKE_USER="qc"
    SMOKE_PASS="${!QC_VAR}"
  else
    SMOKE_USER="doctor1"
    SMOKE_PASS="${!STAFF_VAR}"
  fi
  mapfile -t CONTAINERS < <(docker ps -a --format '{{.Names}}' | grep -E "^his-${ENV_NAME}-app-[0-9]+$" | sort)
  [[ ${#CONTAINERS[@]} -ge 1 ]] || { echo "[deploy] LỖI: Không thấy container ứng dụng cho ${ENV_NAME}!" >&2; exit 1; }
  DB_HOST="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${CONTAINERS[0]}" | awk -F= '$1=="DB_HOST"{print $2; exit}')"
fi

[[ ${#CONTAINERS[@]} -ge 1 ]] || { echo "[deploy] LỖI: Không tìm thấy container ứng dụng cho ${ENV_NAME}!" >&2; exit 1; }

run_migrate() {
  local action="$1"
  local target_ver="${2:-}"
  local -a args=(
    docker run --rm --network "${DB_NET}"
    -v "${PROJECT_DIR}/runtime/certs:/run/certs:ro"
    -e "DB_HOST=${DB_HOST}"
    -e "DB_PORT=5432"
    -e "DB_NAME=his_db"
    -e "DB_USER=${MIG_DB_USER}"
    -e "DB_PASSWORD=${MIG_DB_PASSWORD}"
    -e "DB_SSL_MODE=verify-full"
    -e "DB_SSL_SERVERNAME=db-prod.internal"
    -e "DB_SSL_CA_PATH=/run/certs/root_ca.crt"
  )
  if [[ -n "${MIGRATIONS_DIR}" ]]; then
    args+=(-v "${MIGRATIONS_DIR}:/tmp/custom-migrations:ro" -e "MIGRATIONS_DIR=/tmp/custom-migrations")
  fi
  args+=("${IMAGE_TAG}" node src/migrate.js "${action}")
  if [[ -n "${target_ver}" ]]; then
    args+=("${target_ver}")
  fi
  "${args[@]}"
}

echo "[deploy:${ENV_NAME}] 1. Ghi nhận mốc schema hiện tại và chạy migration SQL..."
BEFORE_STATUS_JSON="$(run_migrate status)"
BEFORE_VER="$(printf '%s' "${BEFORE_STATUS_JSON}" | docker run --rm -i his-tools:local jq -r 'if length > 0 then .[-1].version else "" end')"

set +e
run_migrate up
MIG_RC=$?
set -e

if [[ "${MIG_RC}" -ne 0 ]]; then
  echo "[deploy:${ENV_NAME}] Migration lỗi — tự động rollback schema về mốc '${BEFORE_VER:-empty}' và hủy triển khai!" >&2
  if [[ -n "${BEFORE_VER}" ]]; then
    run_migrate down "${BEFORE_VER}"
  else
    run_migrate down || true
  fi
  exit 1
fi

recreate_container() {
  local cname="$1" new_image="$2" new_ver="$3"
  docker run --rm -i -v /var/run/docker.sock:/var/run/docker.sock his-tools:local \
    python3 - "${cname}" "${new_image}" "${new_ver}" <<'PYEOF'
import json
import subprocess
import sys

cname, new_image, new_ver = sys.argv[1], sys.argv[2], sys.argv[3]
raw = subprocess.check_output(["docker", "inspect", cname], text=True)
info = json.loads(raw)[0]

env_list = []
replaced_ver = False
for item in info["Config"].get("Env") or []:
    if item.startswith("APP_VERSION="):
        env_list.append(f"APP_VERSION={new_ver}")
        replaced_ver = True
    else:
        env_list.append(item)
if not replaced_ver:
    env_list.append(f"APP_VERSION={new_ver}")

mounts = info.get("Mounts") or []
mount_args = []
for m in mounts:
    mtype = m.get("Type")
    src = m.get("Source") if mtype == "bind" else m.get("Name")
    dst = m.get("Destination")
    ro = ",readonly" if not m.get("RW", True) else ""
    mount_args.extend(["--mount", f"type={mtype},source={src},target={dst}{ro}"])

restart_name = (info.get("HostConfig", {}).get("RestartPolicy") or {}).get("Name") or "unless-stopped"
networks = list((info.get("NetworkSettings", {}).get("Networks") or {}).items())
networks.sort(key=lambda kv: kv[0])

subprocess.run(["docker", "stop", "-t", "10", cname], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
subprocess.run(["docker", "rm", "-f", cname], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

cmd = ["docker", "create", "--name", cname, "--restart", restart_name]
for e in env_list:
    cmd.extend(["-e", e])
cmd.extend(mount_args)
if networks:
    first_net, first_cfg = networks[0]
    cmd.extend(["--network", first_net])
    ip4 = (first_cfg.get("IPAMConfig") or {}).get("IPv4Address") or first_cfg.get("IPAddress")
    if ip4:
        cmd.extend(["--ip", ip4])
cmd.append(new_image)

subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)
for net_name, net_cfg in networks[1:]:
    conn = ["docker", "network", "connect"]
    ip4 = (net_cfg.get("IPAMConfig") or {}).get("IPv4Address") or net_cfg.get("IPAddress")
    if ip4:
        conn.extend(["--ip", ip4])
    conn.extend([net_name, cname])
    subprocess.run(conn, check=True, stdout=subprocess.DEVNULL)

subprocess.run(["docker", "start", cname], check=True, stdout=subprocess.DEVNULL)
PYEOF
}

check_container_endpoint() {
  local net_name="$1" cname="$2" path="$3" expect_ver="${4:-}"
  local cip
  cip="$(docker inspect --format "{{(index .NetworkSettings.Networks \"${net_name}\").IPAddress}}" "${cname}")"
  [[ -n "${cip}" ]] || return 1
  for _ in $(seq 1 20); do
    local resp
    resp="$(docker run --rm --network "${net_name}" his-tools:local curl -sf "http://${cip}:3000${path}" 2>/dev/null || true)"
    if [[ -n "${resp}" ]]; then
      if [[ -z "${expect_ver}" ]] || printf '%s' "${resp}" | grep -q "\"version\":\"${expect_ver}\""; then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

declare -A PREV_IMAGES=()
declare -A PREV_VERSIONS=()
for c in "${CONTAINERS[@]}"; do
  PREV_IMAGES["${c}"]="$(docker inspect --format '{{.Config.Image}}' "${c}")"
  PREV_VERSIONS["${c}"]="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${c}" | awk -F= '$1=="APP_VERSION"{print $2; exit}')"
done

declare -a UPDATED=()
rollback_containers() {
  echo "[deploy:${ENV_NAME}] LỖI kiểm tra sức khỏe container — hoàn tác về ảnh cũ..." >&2
  for rc in "${UPDATED[@]}"; do
    recreate_container "${rc}" "${PREV_IMAGES[${rc}]}" "${PREV_VERSIONS[${rc}]:-1.0.0}" || true
  done
  if [[ -n "${BEFORE_VER}" ]]; then
    run_migrate down "${BEFORE_VER}" || true
  fi
  exit 1
}

echo "[deploy:${ENV_NAME}] 2. Cập nhật cuốn chiếu ${#CONTAINERS[@]} replica (${IMAGE_TAG}, v=${APP_VERSION})..."
IDX=0
TOTAL="${#CONTAINERS[@]}"
for c in "${CONTAINERS[@]}"; do
  IDX=$((IDX + 1))
  echo "[deploy:${ENV_NAME}]    (${IDX}/${TOTAL}) Thay thế ${c}..."
  recreate_container "${c}" "${IMAGE_TAG}" "${APP_VERSION}"
  UPDATED+=("${c}")
  if ! check_container_endpoint "${CHECK_NET}" "${c}" "/health" "${APP_VERSION}"; then
    rollback_containers
  fi
  echo "[deploy:${ENV_NAME}]    ${c} đạt /health 200 OK (version=${APP_VERSION})."
  if [[ "${IDX}" -lt "${TOTAL}" && "${TOTAL}" -ge 2 ]]; then
    # Chờ lớn hơn fail_timeout=5s của Nginx upstream để replica vừa lên nhận tải trước khi rút nút kế tiếp
    sleep 6
  fi
done

if [[ "${ENV_NAME}" == "prod" && ${#DR_CONTAINERS[@]} -ge 1 ]]; then
  echo "[deploy:prod] Đồng bộ phiên bản ứng dụng sang Site B (${#DR_CONTAINERS[@]} nút standby)..."
  for c in "${DR_CONTAINERS[@]}"; do
    recreate_container "${c}" "${IMAGE_TAG}" "${APP_VERSION}"
    check_container_endpoint "net-b-app" "${c}" "/metrics" || {
      echo "[deploy:prod] LỖI: ${c} trên Site B không đạt /metrics 200 OK!" >&2
      exit 1
    }
  done
fi

if [[ "${SKIP_SMOKE}" != "true" ]]; then
  echo "[deploy:${ENV_NAME}] 3. Chạy E2E Smoke test qua HTTPS (https://${SMOKE_HOST})..."
  docker run --rm --network net-a-dmz --dns 172.16.10.53 \
    -v "${PROJECT_DIR}:/workspace:ro" -w /workspace \
    -e "BASE_URL=https://${SMOKE_HOST}" \
    -e "SMOKE_USER=${SMOKE_USER}" \
    -e "SMOKE_PASS=${SMOKE_PASS}" \
    -e "CA_CERT_PATH=/workspace/runtime/certs/root_ca.crt" \
    his-tools:local pytest -q -p no:cacheprovider app/tests/e2e_smoke.py
fi

cat > "runtime/deploy-${ENV_NAME}.last-good" <<EOF
IMAGE_TAG=${IMAGE_TAG}
APP_VERSION=${APP_VERSION}
DEPLOYED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
echo "[deploy:${ENV_NAME}] Hoàn tất triển khai ${IMAGE_TAG} (version=${APP_VERSION})."
