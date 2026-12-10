#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng HA không SPOF Site A:
# - OpenBao 3 nút Raft HA
# - Patroni 3 nút đồng bộ + TLS verify-full bắt buộc
# - Phép thử #1: Tắt nút CSDL chính khi đang ghi liên tục (0 mất ID, gián đoạn <= 30s, nút cũ tự làm replica)
# - Phép thử #8e: Xoay mật khẩu CSDL qua OpenBao không sửa mã, không restart container

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

jq() { docker run --rm -i his-tools:local jq "$@"; }

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

KILLED_LEADER=""
cleanup() {
  if [[ -n "${KILLED_LEADER}" ]]; then
    docker start "${KILLED_LEADER}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

ROOT_TOKEN="$(jq -r '.root_token' < runtime/openbao-init.json)"

echo "=== 1. Kiểm tra cụm OpenBao 3 nút Raft HA ==="
PEERS_COUNT="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e "BAO_TOKEN=${ROOT_TOKEN}" his-bao-a1 \
  bao operator raft list-peers -format=json | jq '.data.config.servers | length')"
[[ "${PEERS_COUNT}" -eq 3 ]] || fail "OpenBao Raft chỉ có ${PEERS_COUNT}/3 nút!"
for c in his-bao-a1 his-bao-a2 his-bao-a3; do
  STATUS_JSON="$(docker exec -e BAO_ADDR=http://127.0.0.1:8200 "${c}" bao status -format=json 2>/dev/null || true)"
  SEALED="$(printf '%s' "${STATUS_JSON}" | jq -r 'if .sealed == null then true else .sealed end')"
  [[ "${SEALED}" == "false" ]] || fail "${c} đang bị sealed!"
done
pass "OpenBao 3 nút Raft HA hoạt động đủ 3/3 và đều đã unseal."

echo "=== 2. Kiểm tra cụm Patroni 3 nút & bắt buộc mã hóa TLS verify-full ==="
CLUSTER_JSON="$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster)"
LEADER_NAME="$(echo "${CLUSTER_JSON}" | jq -r '.members[] | select(.role=="leader") | .name')"
SYNC_STANDBY="$(echo "${CLUSTER_JSON}" | jq -r '.members[] | select(.role=="sync_standby") | .name')"
[[ -n "${LEADER_NAME}" && -n "${SYNC_STANDBY}" ]] || fail "Thiếu Leader (${LEADER_NAME}) hoặc Sync Standby (${SYNC_STANDBY})!"

APP_PASS_NOW="$(docker run --rm -v his_prod_app_secrets:/s:ro his-tools:local jq -r '.password' /s/db-creds.json)"
if docker run --rm --network net-a-app -e "PGPASSWORD=${APP_PASS_NOW}" his-tools:local \
  psql "host=172.16.20.100 port=5432 dbname=his_db user=his_app sslmode=disable" -c "SELECT 1;" >/dev/null 2>&1; then
  fail "Kết nối non-SSL (sslmode=disable) của his_app không bị từ chối!"
fi

docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${APP_PASS_NOW}" his-tools:local \
  psql "host=172.16.20.100 port=5432 dbname=his_db user=his_app sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -c "SELECT inet_server_addr();" >/dev/null \
  || fail "Kết nối sslmode=verify-full thất bại!"
pass "Patroni có Leader=${LEADER_NAME}, SyncStandby=${SYNC_STANDBY}; chặn non-SSL và ép verify-full thành công."

echo "=== 3. Phép thử #1: Tắt nút CSDL chính (${LEADER_NAME}) khi đang ghi liên tục ==="
RESULT_JSON="$(docker run --rm -i --network net-a-app \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -e "SMOKE_PASS=${SEED_STAFF_PASS}" \
  -e "LEADER_NAME=${LEADER_NAME}" \
  his-tools:local python3 - <<'PYEOF'
import json, os, subprocess, threading, time
import httpx

leader = os.environ["LEADER_NAME"]
staff_pass = os.environ["SMOKE_PASS"]
base_url = "http://172.16.20.31:3000"

with httpx.Client(base_url=base_url, timeout=3.0) as client:
    r = client.post("/login", json={"username": "doctor1", "password": staff_pass}, headers={"Accept": "application/json"})
    assert r.status_code == 200, f"Login failed: {r.text}"
    token = r.json()["token"]

headers = {"Accept": "application/json", "Authorization": f"Bearer {token}"}
committed_ids = []
post_kill_commits = []
fail_times = []
recover_time = None
stop_flag = False
lock = threading.Lock()
kill_time = None

def writer():
    global recover_time
    i = 0
    with httpx.Client(base_url=base_url, timeout=2.5) as c:
        while not stop_flag:
            i += 1
            t_req = time.monotonic()
            try:
                resp = c.post("/orders", json={
                    "patient_code": f"HA-{i:04d}",
                    "patient_name": f"Bệnh nhân HA #{i}",
                    "service_name": "Kiểm thử Failover DB",
                    "amount": 100000
                }, headers=headers)
                if resp.status_code == 201:
                    oid = int(resp.json()["order"]["id"])
                    with lock:
                        committed_ids.append(oid)
                        if kill_time is not None:
                            post_kill_commits.append(oid)
                            if fail_times and recover_time is None:
                                recover_time = t_req
                else:
                    with lock:
                        if kill_time is not None and recover_time is None:
                            fail_times.append(t_req)
            except Exception:
                with lock:
                    if kill_time is not None and recover_time is None:
                        fail_times.append(t_req)
            time.sleep(0.4)

t = threading.Thread(target=writer, daemon=True)
t.start()
time.sleep(3.0)

kill_time = time.monotonic()
subprocess.run(["curl", "-sf", "--unix-socket", "/var/run/docker.sock", "-X", "POST", f"http://localhost/containers/{leader}/kill"], check=True)

deadline = time.monotonic() + 35.0
while time.monotonic() < deadline:
    with lock:
        if len(post_kill_commits) >= 3 and (recover_time is not None or not fail_times):
            break
    time.sleep(0.5)

time.sleep(2.5)
stop_flag = True
t.join(timeout=5.0)

if not post_kill_commits:
    outage = -1.0
elif recover_time is not None:
    outage = recover_time - kill_time
else:
    outage = 0.0
print(json.dumps({
    "killed": leader,
    "committed_count": len(committed_ids),
    "committed_ids": committed_ids,
    "outage_seconds": round(outage, 2)
}))
PYEOF
)"

KILLED_LEADER="${LEADER_NAME}"
echo "${RESULT_JSON}" | jq -C .
COMMITTED_COUNT="$(echo "${RESULT_JSON}" | jq -r '.committed_count')"
OUTAGE_SEC="$(echo "${RESULT_JSON}" | jq -r '.outage_seconds')"
IDS_CSV="$(echo "${RESULT_JSON}" | jq -r '.committed_ids | join(",")')"

awk -v o="${OUTAGE_SEC}" 'BEGIN { exit !(o >= 0 && o <= 30.0) }' \
  || fail "Thời gian gián đoạn failover (${OUTAGE_SEC}s) vượt ngưỡng 30s hoặc không phục hồi!"

DB_COUNT="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${APP_PASS_NOW}" his-tools:local \
  psql -tAc "SELECT COUNT(*) FROM orders WHERE id IN (${IDS_CSV});" \
  "host=172.16.20.100 port=5432 dbname=his_db user=his_app sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"

[[ "${DB_COUNT}" == "${COMMITTED_COUNT}" ]] \
  || fail "Mất giao dịch đã commit! App nhận ${COMMITTED_COUNT}, DB chỉ còn ${DB_COUNT}."

# Dọn bản ghi test HA
docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${APP_PASS_NOW}" his-tools:local \
  psql -c "DELETE FROM orders WHERE id IN (${IDS_CSV});" \
  "host=172.16.20.100 port=5432 dbname=his_db user=his_app sslmode=verify-full sslrootcert=/certs/root_ca.crt" >/dev/null

# Bật lại nút cũ và xác nhận tự quay về làm bản sao (Replica)
docker start "${LEADER_NAME}" >/dev/null
KILLED_LEADER=""
REJOINED=false
for _ in $(seq 1 25); do
  ROLE_NOW="$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster 2>/dev/null \
    | jq -r --arg n "${LEADER_NAME}" '.members[] | select(.name==$n) | .role // empty' || true)"
  STATE_NOW="$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster 2>/dev/null \
    | jq -r --arg n "${LEADER_NAME}" '.members[] | select(.name==$n) | .state // empty' || true)"
  if [[ ( "${ROLE_NOW}" == "replica" || "${ROLE_NOW}" == "sync_standby" ) && ( "${STATE_NOW}" == "running" || "${STATE_NOW}" == "streaming" ) ]]; then
    REJOINED=true
    break
  fi
  sleep 2
done
[[ "${REJOINED}" == "true" ]] || fail "Nút cũ ${LEADER_NAME} không tự quay lại làm bản sao!"
pass "Phép thử #1 PASS: 0/${COMMITTED_COUNT} giao dịch mất, gián đoạn ${OUTAGE_SEC}s (<= 30s), nút cũ ${LEADER_NAME} đã tự làm ${ROLE_NOW}."

echo "=== 4. Phép thử #8e: Xoay mật khẩu DB qua OpenBao không sửa mã, không restart ==="
HASH_BEFORE="$(docker run --rm -v his_prod_app_secrets:/s:ro his-tools:local sha256sum /s/db-creds.json | awk '{print $1}')"
RESTART_BEFORE="$(docker inspect -f '{{.RestartCount}}' his-app-a1):$(docker inspect -f '{{.RestartCount}}' his-app-a2)"

bash infra/scripts/rotate_db_pass.sh
sleep 2

HASH_AFTER="$(docker run --rm -v his_prod_app_secrets:/s:ro his-tools:local sha256sum /s/db-creds.json | awk '{print $1}')"
RESTART_AFTER="$(docker inspect -f '{{.RestartCount}}' his-app-a1):$(docker inspect -f '{{.RestartCount}}' his-app-a2)"

[[ "${HASH_BEFORE}" != "${HASH_AFTER}" ]] || fail "File db-creds.json không thay đổi sau khi xoay mật khẩu!"
[[ "${RESTART_BEFORE}" == "${RESTART_AFTER}" ]] || fail "Container App đã bị restart khi xoay mật khẩu!"

for ip in 172.16.20.31 172.16.20.32; do
  docker run --rm --network net-a-app his-tools:local curl -sf "http://${ip}:3000/health" | grep -q '"ok"' \
    || fail "App ${ip} lỗi /health sau khi xoay mật khẩu DB!"
done
pass "Phép thử #8e PASS: Xoay mật khẩu thành công, không sửa mã, RestartCount giữ nguyên (${RESTART_AFTER}), cả 2 máy App đều 200 OK."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG HA & BÍ MẬT SITE A: ${PASS_COUNT}/4 PASS"
echo "========================================================="
