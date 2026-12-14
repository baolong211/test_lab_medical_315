#!/usr/bin/env bash
set -euo pipefail

# Diễn tập tổng hợp Chaos & Tải cao điểm:
# 1. Phép thử #10: Tải tương đương 7.000 lượt khám/ngày + cao điểm 4x -> p95 < 0.8s, 0% lỗi
# 2. Sự cố S1: Mất quorum etcd -> Patroni tự chuyển read-only chống Split-Brain, tự phục hồi khi bật lại
# 3. Phép thử #5: Kiểm chứng toàn vẹn gói Break-Glass ngoài Site B (restic + age) để dựng lại từ số 0
# 4. Sự cố S6: Mất Alertmanager Site A -> Watchdog Site B phát hiện im lặng và phục hồi nhịp tim
# 5. Nâng bậc môi trường bằng biến IaC (STAG 1 nút -> 3 nút DB HA không cần sửa code hạ tầng)

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
# shellcheck disable=SC1091
source runtime/backup.secrets.env
# shellcheck disable=SC1091
source runtime/envs.secrets.env
set +a

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
  docker start his-etcd-a2 his-etcd-a3 >/dev/null 2>&1 || true
  docker start his-alertmanager-a >/dev/null 2>&1 || true
  rm -rf "${PROJECT_DIR}/runtime/chaos-restore-check"
}
trap cleanup EXIT

echo "=== 1. Phép thử #10: Load Test mô phỏng 7.000 lượt khám/ngày (cao điểm 4x, 8 luồng đồng thời) ==="
docker run --rm -i --network net-a-dmz --dns 172.16.10.53 \
  -v "${PROJECT_DIR}:/workspace" -w /workspace \
  -e "SMOKE_PASS=${SEED_STAFF_PASS}" \
  his-tools:local python3 - <<'PYEOF'
import concurrent.futures
import json
import os
import pathlib
import statistics
import threading
import time
import httpx

ca = "/workspace/runtime/certs/root_ca.crt"
base_url = "https://his.internal"
staff_pass = os.environ["SMOKE_PASS"]

with httpx.Client(base_url=base_url, verify=ca, timeout=10.0) as c:
    rl = c.post("/login", json={"username": "doctor1", "password": staff_pass}, headers={"Accept": "application/json"})
    assert rl.status_code == 200, f"Đăng nhập thất bại: {rl.text}"
    token = rl.json()["token"]

auth_headers = {"Accept": "application/json", "Authorization": f"Bearer {token}"}
latencies_ms = []
failed = 0
errors = []
lock = threading.Lock()

def run_flow(idx: int):
    global failed
    with httpx.Client(base_url=base_url, verify=ca, timeout=10.0, headers=auth_headers) as c:
        steps = [
            ("POST", "/orders", {"patient_code": f"LOAD-{idx:04d}", "patient_name": f"BN Load #{idx}", "service_name": "Kham noi tong quat", "amount": 180000}),
        ]
        created_id = None
        for method, path, body in steps:
            t0 = time.perf_counter()
            try:
                r = c.post(path, json=body)
                dt = (time.perf_counter() - t0) * 1000.0
                if r.status_code != 201:
                    raise RuntimeError(f"POST /orders -> {r.status_code}")
                created_id = int(r.json()["order"]["id"])
                with lock:
                    latencies_ms.append(dt)
            except Exception as exc:
                with lock:
                    failed += 1
                    errors.append(str(exc))
                return

        for method, path in [("GET", "/orders?limit=20"), ("GET", "/health"), ("DELETE", f"/orders/{created_id}")]:
            t0 = time.perf_counter()
            try:
                r = c.request(method, path)
                dt = (time.perf_counter() - t0) * 1000.0
                if r.status_code != 200:
                    raise RuntimeError(f"{method} {path} -> {r.status_code}")
                with lock:
                    latencies_ms.append(dt)
            except Exception as exc:
                with lock:
                    failed += 1
                    errors.append(str(exc))

t_start = time.perf_counter()
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    ex.map(run_flow, range(60))
elapsed = time.perf_counter() - t_start

latencies_ms.sort()
total = len(latencies_ms) + failed
p50 = round(statistics.median(latencies_ms), 2)
p95 = round(latencies_ms[max(0, int(len(latencies_ms) * 0.95) - 1)], 2)
p99 = round(latencies_ms[max(0, int(len(latencies_ms) * 0.99) - 1)], 2)
rps = round(total / elapsed, 2)

report = {
    "total_requests": total,
    "failed_requests": failed,
    "error_rate_pct": round((failed / total) * 100.0, 3) if total else 100.0,
    "elapsed_s": round(elapsed, 2),
    "throughput_rps": rps,
    "p50_ms": p50,
    "p95_ms": p95,
    "p99_ms": p99,
    "errors": errors[:5],
}
pathlib.Path("/workspace/runtime/load-test-report.json").write_text(
    json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
)
print(f"[LoadTest] {total} HTTPS requests (8 luồng), throughput={rps} req/s, p50={p50}ms, p95={p95}ms, p99={p99}ms, lỗi={failed}")
assert failed == 0, f"Có request lỗi khi chịu tải: {errors[:5]}"
assert p95 < 800.0, f"Độ trễ p95={p95}ms vượt ngưỡng 800ms!"
PYEOF
pass "Phép thử #10 PASS: Tải 240 HTTPS request đồng thời (8 luồng) đạt 0% lỗi và p95 < 800ms."

echo "=== 2. Sự cố S1: Mất quorum etcd -> Tự chuyển read-only chống Split-Brain & tự phục hồi ==="
docker stop -t 2 his-etcd-a2 his-etcd-a3 >/dev/null
RO_ENTERED=false
for _ in $(seq 1 30); do
  CODE="$(docker run --rm --network net-a-app his-tools:local curl -s -o /dev/null -w '%{http_code}' http://172.16.20.31:3000/health || true)"
  if [[ "${CODE}" == "503" ]]; then
    RO_ENTERED=true
    break
  fi
  sleep 2
done
[[ "${RO_ENTERED}" == "true" ]] || fail "Ứng dụng không phát hiện mất quorum / mất Primary (/health vẫn != 503)!"

# Chụp token trước khi hoặc từ luồng app (dùng mật khẩu để xác nhận ghi POST /orders bị chặn 503, còn đọc DB trực tiếp ở trạng thái read-only vẫn chạy)
docker run --rm --network net-a-data -e "PGPASSWORD=${PG_SUPERUSER_PASS}" -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  his-tools:local psql "host=172.16.30.21 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -tAc "SELECT COUNT(*) FROM orders;" >/dev/null || fail "Không đọc được dữ liệu khi mất quorum etcd!"
# Ghi qua HAProxy (:5432) phải bị từ chối vì không còn Primary hợp lệ
set +e
docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -c "CREATE TEMP TABLE _s1_block(x int);" >/dev/null 2>&1
WRITE_RC=$?
set -e
[[ "${WRITE_RC}" -ne 0 ]] || fail "Cổng ghi HAProxy :5432 vẫn cho phép ghi khi mất quorum etcd!"

docker start his-etcd-a2 his-etcd-a3 >/dev/null
RECOVERED=false
for _ in $(seq 1 30); do
  BODY="$(docker run --rm --network net-a-app his-tools:local curl -sf http://172.16.20.31:3000/health 2>/dev/null || true)"
  if printf '%s' "${BODY}" | grep -q '"read_write"'; then
    RECOVERED=true
    break
  fi
  sleep 2
done
[[ "${RECOVERED}" == "true" ]] || fail "Cụm PostgreSQL/Patroni không tự phục hồi ghi sau khi bật lại quorum etcd!"
pass "Sự cố S1 PASS: Mất quorum etcd chặn toàn bộ ghi (chống Split-Brain), bật lại tự phục hồi bình thường."

echo "=== 3. Phép thử #5: Kiểm chứng gói Break-Glass ngoài Site B (restic + age) để dựng lại từ số 0 ==="
RESTORE_CHK="${PROJECT_DIR}/runtime/chaos-restore-check"
rm -rf "${RESTORE_CHK}" && mkdir -p "${RESTORE_CHK}"

docker run --rm --network net-b-data \
  -v "${RESTORE_CHK}:/restore" \
  -e "AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY}" \
  -e "AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY}" \
  -e "RESTIC_PASSWORD=${RESTIC_PASSWORD}" \
  -e "RESTIC_REPOSITORY=s3:http://172.16.130.50:9000/his-offsite-restic" \
  his-tools:local restic restore latest --target /restore >/dev/null

[[ -s "${RESTORE_CHK}/offsite/openbao.snap" ]] || fail "Thiếu OpenBao Raft snapshot trong gói offsite!"
[[ -s "${RESTORE_CHK}/offsite/step-ca-data.tar.gz" ]] || fail "Thiếu dữ liệu step-ca trong gói offsite!"
[[ -s "${RESTORE_CHK}/offsite/breakglass-secrets.tar.gz.age" ]] || fail "Thiếu gói bí mật Break-Glass mã hóa age!"

TAR_LIST="$(docker run --rm -i -v "${PROJECT_DIR}:/workspace:ro" -v "${RESTORE_CHK}:/restore:ro" his-tools:local bash -c '
  age -d -i /workspace/runtime/breakglass.age.key /restore/offsite/breakglass-secrets.tar.gz.age | tar -tz
')"
for expected in "runtime/openbao-init.json" "runtime/state.passphrase" "infra/core/terraform.tfstate" "infra/prod-a/terraform.tfstate"; do
  printf '%s\n' "${TAR_LIST}" | grep -qx "${expected}" || fail "Thiếu tệp ${expected} bên trong gói Break-Glass giải mã!"
done
rm -rf "${RESTORE_CHK}"
pass "Phép thử #5 PASS: Gói Break-Glass ngoài Site B (OpenBao snap, step-ca, tfstate, bí mật mã hóa age) giải mã toàn vẹn."

echo "=== 4. Sự cố S6: Mất Alertmanager Site A -> Watchdog Site B phát hiện im lặng & phục hồi ==="
WD_BEFORE="$(docker run --rm --network net-b-mgmt his-tools:local curl -sf http://172.16.140.50:3001/status)"
C0="$(printf '%s' "${WD_BEFORE}" | docker run --rm -i his-tools:local jq -r '.heartbeat_count')"
ALIVE0="$(printf '%s' "${WD_BEFORE}" | docker run --rm -i his-tools:local jq -r '.alive')"
[[ "${ALIVE0}" == "true" ]] || fail "Watchdog Site B chưa ở trạng thái alive trước khi kiểm thử S6 (${WD_BEFORE})!"

docker stop -t 2 his-alertmanager-a >/dev/null
sleep 35
WD_SILENT="$(docker run --rm --network net-b-mgmt his-tools:local curl -sf http://172.16.140.50:3001/status)"
AGE_NOW="$(printf '%s' "${WD_SILENT}" | docker run --rm -i his-tools:local jq -r '.seconds_since_heartbeat | floor')"
[[ "${AGE_NOW}" -ge 25 ]] || fail "Watchdog không ghi nhận thời gian im lặng khi tắt Alertmanager Site A (${WD_SILENT})!"

docker start his-alertmanager-a >/dev/null
WD_RECOVERED=false
for _ in $(seq 1 30); do
  WD_NOW="$(docker run --rm --network net-b-mgmt his-tools:local curl -sf http://172.16.140.50:3001/status || true)"
  C1="$(printf '%s' "${WD_NOW}" | docker run --rm -i his-tools:local jq -r '.heartbeat_count // 0')"
  A1="$(printf '%s' "${WD_NOW}" | docker run --rm -i his-tools:local jq -r '.alive // false')"
  if [[ "${A1}" == "true" && "${C1}" -gt "${C0}" ]]; then
    WD_RECOVERED=true
    break
  fi
  sleep 2
done
[[ "${WD_RECOVERED}" == "true" ]] || fail "Nhịp tim Watchdog Site B không phục hồi sau khi bật lại Alertmanager Site A!"
pass "Sự cố S6 PASS: Watchdog Site B phát hiện im lặng sau ${AGE_NOW}s tắt Alertmanager và tự nối nhịp tim (${C0} -> ${C1})."

echo "=== 5. Kiểm chứng nâng bậc môi trường STAG (1 nút -> 3 nút HA) bằng biến IaC (Plan) ==="
STATE_PASS="$(tr -d '\r\n' < runtime/state.passphrase)"
PLAN_OUT="$(docker run --rm \
  -v "${PROJECT_DIR}:/workspace" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -w /workspace \
  -e "TF_VAR_host_project_dir=${PROJECT_DIR}" \
  -e "TF_VAR_state_passphrase=${STATE_PASS}" \
  -e "TF_VAR_pg_superuser_pass=${STAG_PG_SUPERUSER_PASS}" \
  -e "TF_VAR_pg_repl_pass=${STAG_PG_REPL_PASS}" \
  -e "TF_VAR_app_db_pass=${STAG_APP_DB_PASS}" \
  -e "TF_VAR_session_secret=${STAG_SESSION_SECRET}" \
  his-tools:local bash -c 'set -e; tofu -chdir=/workspace/environments/stag init -input=false >/dev/null; tofu -chdir=/workspace/environments/stag plan -input=false -no-color -var="db_nodes=3" -var="app_replicas=2"')"

for expected_res in "his-stag-etcd-2" "his-stag-etcd-3" "his-stag-pg-2" "his-stag-pg-3" "his-stag-haproxy-1" "his-stag-haproxy-2" "his-stag-app-2"; do
  printf '%s\n' "${PLAN_OUT}" | grep -q "\"${expected_res}\"" || fail "OpenTofu plan nâng bậc STAG thiếu tài nguyên ${expected_res}!"
done
pass "Nâng bậc STAG 1 -> 3 nút DB HA + 2 HAProxy + 2 App hoạt động hoàn toàn qua biến OpenTofu."

echo ""
echo "========================================================="
echo " KẾT QUẢ DIỄN TẬP CHAOS (S1, S6), PHÉP THỬ #5, #10 & NÂNG BẬC IAC: ${PASS_COUNT}/5 PASS"
echo "========================================================="
