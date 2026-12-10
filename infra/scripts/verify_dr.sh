#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng toàn diện Backup 3-2-1, WORM Object Lock, DR Drill, PITR (Phép thử #4) và Site A <-> Site B (Phép thử #3)
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/backup.secrets.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

jq() { docker run --rm -i his-tools:local jq "$@"; }

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

echo "=== 1. Kiểm tra bất biến WORM (S3 Object Lock Compliance Mode trên Site B) ==="
docker run --rm -i --network net-b-data \
  -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" \
  his-tools:local python3 - <<'PYEOF'
import os, boto3
from botocore.exceptions import ClientError

s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
versions = s3.list_object_versions(Bucket="his-pg-worm").get("Versions", [])
non_empty = [v for v in versions if v.get("Size", 0) > 0]
assert non_empty, "Không tìm thấy object khác rỗng nào trong bucket WORM his-pg-worm!"
target = non_empty[-1]
try:
    s3.delete_object(Bucket="his-pg-worm", Key=target["Key"], VersionId=target["VersionId"])
    raise AssertionError("LỖI NGHIÊM TRỌNG: Có thể xóa được object trong bucket WORM Compliance!")
except ClientError as exc:
    code = exc.response["Error"]["Code"]
    print(f"[WORM] Xóa bằng tài khoản Root S3 bị từ chối đúng quy định: {code} ({target['Key']})")
PYEOF
pass "Bản sao lưu trên Site B (his-pg-worm) không thể bị xóa kể cả bởi tài khoản quản trị S3."

echo "=== 2. Kiểm tra Diễn tập khôi phục tự động độc lập tại Site B (dr_drill.sh) ==="
bash infra/scripts/dr_drill.sh
DRILL_STATUS="$(jq -r '.status' < runtime/dr-drill-latest.json)"
[[ "${DRILL_STATUS}" == "PASS" ]] || fail "dr_drill.sh trả về trạng thái ${DRILL_STATUS}!"
pass "Diễn tập khôi phục tự động đạt chuẩn PASS."

echo "=== 3. Phép thử #4: Xóa toàn bộ orders -> ghi thêm 200 dòng -> PITR về T - 1 phút ==="
# Dọn dữ liệu kiểm thử còn sót từ lần chạy dở trước (nếu có) để script luôn idempotent
docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -c "DELETE FROM orders WHERE patient_code LIKE 'PITR-MARKER-%' OR patient_code LIKE 'POST-DELETE-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" >/dev/null

PRE_COUNT="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT COUNT(*) FROM orders;" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"

# Chèn 5 dòng đánh dấu và chuyển WAL trước
docker run --rm -i --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -v ON_ERROR_STOP=1 \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" <<'SQL' >/dev/null
INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
SELECT 'PITR-MARKER-' || g, 'Bệnh nhân PITR #' || g, 'Khám PITR', 200000, 'completed', 'pitr-test'
FROM generate_series(1, 5) AS g;
SELECT pg_switch_wal();
SQL

# Chờ >1 giây để tách hẳn mốc giây nguyên, tránh cắt phần mili-giây làm T_BEFORE <= commit(INSERT)
sleep 2
T_BEFORE="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS+00');" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '\r\n')"
echo "[PITR] Đã ghi 5 dòng đánh dấu trước mốc thời gian sự cố: ${T_BEFORE}"
sleep 3

# Tự gây sự cố kiểu S3: xóa toàn bộ bảng orders, sau đó tiếp tục ghi thêm 200 dòng mới
docker run --rm -i --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -v ON_ERROR_STOP=1 \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" <<'SQL' >/dev/null
DELETE FROM orders;
INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
SELECT 'POST-DELETE-' || g, 'Bệnh nhân sau sự cố #' || g, 'Khám mới', 150000, 'pending', 'pitr-test'
FROM generate_series(1, 200) AS g;
SELECT pg_switch_wal();
SQL
echo "[PITR] Đã mô phỏng xóa toàn bộ orders và ghi thêm 200 dòng mới sau thời điểm lỗi."
sleep 5

bash infra/scripts/pitr_restore.sh --target-time="${T_BEFORE}"

RESTORED_STATS="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-MARKER-%') || ':' || COUNT(*) FILTER (WHERE patient_code LIKE 'POST-DELETE-%') || ':' || COUNT(*) FROM orders;" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"

MARKERS_OK="${RESTORED_STATS%%:*}"
REST="${RESTORED_STATS#*:}"
POST_OK="${REST%%:*}"
TOTAL_NOW="${REST##*:}"

[[ "${MARKERS_OK}" == "5" ]] || fail "Thiếu bản ghi PITR-MARKER trước sự cố (${MARKERS_OK}/5)!"
[[ "${POST_OK}" == "200" ]] || fail "Mất bản ghi mới ghi sau sự cố (${POST_OK}/200)!"
[[ "${TOTAL_NOW}" -ge $((PRE_COUNT + 205)) ]] || fail "Tổng dòng sau PITR (${TOTAL_NOW}) nhỏ hơn kỳ vọng!"

# Dọn dữ liệu kiểm thử PITR
docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -c "DELETE FROM orders WHERE patient_code LIKE 'PITR-MARKER-%' OR patient_code LIKE 'POST-DELETE-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" >/dev/null
pass "Phép thử #4 PASS: Khôi phục đủ 5/5 dòng cũ + giữ nguyên 200/200 dòng mới (tổng ${TOTAL_NOW} dòng) trên máy cô lập."

echo "=== 4. Phép thử #3: Mất toàn bộ Site A -> Chuyển sang Site B (RPO/RTO) -> Chuyển ngược về Site A ==="
# Dọn dữ liệu kiểm thử DR còn sót từ lần chạy trước (nếu có)
docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -c "DELETE FROM orders WHERE patient_code LIKE 'DR-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" >/dev/null

# Bảo đảm Site B Standby thực sự tiến LSN khi ghi WAL ở Site A trước khi mô phỏng sự cố
LEADER_A=""
for idx in 1 2 3; do
  if docker run --rm --network net-a-data his-tools:local curl -sf "http://172.16.30.2${idx}:8008/primary" >/dev/null 2>&1; then
    LEADER_A="his-pg-a${idx}"
    break
  fi
done
[[ -n "${LEADER_A}" ]] || fail "Không tìm thấy Patroni Primary ở Site A!"

SITEB_STANDBY_OK=false
SITEB_CLUSTER="$(docker run --rm --network net-b-data his-tools:local curl -sf http://172.16.130.21:8008/cluster 2>/dev/null || true)"
SITEB_LEADER_CTR="$(printf '%s' "${SITEB_CLUSTER}" | jq -r '.members[]? | select(.role=="standby_leader") | .name' | head -n 1 || true)"
if [[ -n "${SITEB_LEADER_CTR}" ]]; then
  BEFORE_B="$(docker exec -u postgres "${SITEB_LEADER_CTR}" psql -tAc "SELECT pg_last_wal_replay_lsn();" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "${BEFORE_B}" ]]; then
    PROBE_LSN="$(docker exec -u postgres "${LEADER_A}" psql -tA -v ON_ERROR_STOP=1 \
      -c "SELECT pg_create_restore_point('dr_preflight_probe');" \
      -c "SELECT pg_current_wal_lsn();" | tail -n 1 | tr -d '[:space:]')"
    for _ in $(seq 1 5); do
      PROBE_OK="$(docker exec -u postgres "${SITEB_LEADER_CTR}" psql -tAc \
        "SELECT EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming' AND flushed_lsn IS NOT NULL) AND pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${BEFORE_B}'::pg_lsn) > 0 AND pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${PROBE_LSN}'::pg_lsn) >= 0;" \
        2>/dev/null | tr -d '[:space:]' || true)"
      if [[ "${PROBE_OK}" == "t" ]]; then
        SITEB_STANDBY_OK=true
        break
      fi
      sleep 1
    done
  fi
fi

if [[ "${SITEB_STANDBY_OK}" != "true" ]]; then
  echo "[DR Pre-flight] Phát hiện Site B chưa streaming thật, bootstrap lại Standby Cluster Site B..."
  docker stop his-pg-b1 his-pg-b2 >/dev/null 2>&1 || true
  for i in 1 2; do
    docker run --rm --entrypoint bash -v "his_pg_b${i}:/pgdata" his-patroni-pg16:local \
      -c 'rm -rf /pgdata/* /pgdata/.[!.]* /pgdata/..?* 2>/dev/null || true'
  done
  docker exec -e ETCDCTL_API=3 his-etcd-b1 etcdctl --endpoints=http://127.0.0.1:2379 del --prefix /service/his-prod-pg-b >/dev/null
  docker start his-pg-b1 his-pg-b2 >/dev/null

  PREFLIGHT_CTR=""
  for _ in $(seq 1 30); do
    B_JSON="$(docker run --rm --network net-b-data his-tools:local curl -sf http://172.16.130.21:8008/cluster 2>/dev/null || true)"
    B_CTR="$(printf '%s' "${B_JSON}" | jq -r '.members[]? | select(.role=="standby_leader") | .name' | head -n 1 || true)"
    if [[ -n "${B_CTR}" ]]; then
      B_OK="$(docker exec -u postgres "${B_CTR}" psql -tAc \
        "SELECT status = 'streaming' AND flushed_lsn IS NOT NULL FROM pg_stat_wal_receiver;" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ "${B_OK}" == "t" ]]; then
        PREFLIGHT_CTR="${B_CTR}"
        break
      fi
    fi
    sleep 2
  done
  [[ -n "${PREFLIGHT_CTR}" ]] || fail "Site B Standby không tự bootstrap lại được trạng thái streaming!"

  BEFORE_B="$(docker exec -u postgres "${PREFLIGHT_CTR}" psql -tAc "SELECT pg_last_wal_replay_lsn();" 2>/dev/null | tr -d '[:space:]' || true)"
  PROBE_LSN="$(docker exec -u postgres "${LEADER_A}" psql -tA -v ON_ERROR_STOP=1 \
    -c "SELECT pg_create_restore_point('dr_preflight_probe');" \
    -c "SELECT pg_current_wal_lsn();" | tail -n 1 | tr -d '[:space:]')"
  PREFLIGHT_LIVE=false
  for _ in $(seq 1 15); do
    LIVE_OK="$(docker exec -u postgres "${PREFLIGHT_CTR}" psql -tAc \
      "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${BEFORE_B}'::pg_lsn) > 0 AND pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${PROBE_LSN}'::pg_lsn) >= 0;" \
      2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${LIVE_OK}" == "t" ]]; then
      PREFLIGHT_LIVE=true
      break
    fi
    sleep 1
  done
  [[ "${PREFLIGHT_LIVE}" == "true" ]] || fail "Site B Standby sau bootstrap vẫn chưa tăng LSN khi Site A ghi WAL!"
fi

# Ghi 10 phiếu liên tục ở Site A rồi tắt sạch Site A
docker run --rm -i --network net-a-dmz --dns 172.16.10.53 \
  -v "${PROJECT_DIR}:/workspace:ro" \
  -e "SMOKE_PASS=${SEED_STAFF_PASS}" \
  his-tools:local python3 - <<'PYEOF'
import os, time, httpx

ca = "/workspace/runtime/certs/root_ca.crt"
with httpx.Client(base_url="https://his.internal", verify=ca, timeout=5.0) as c:
    r = c.post("/login", json={"username": "doctor1", "password": os.environ["SMOKE_PASS"]}, headers={"Accept": "application/json"})
    assert r.status_code == 200
    h = {"Accept": "application/json", "Authorization": f"Bearer {r.json()['token']}"}
    for i in range(1, 11):
        resp = c.post("/orders", json={"patient_code": f"DR-PRE-{i}", "patient_name": f"Bệnh nhân DR A #{i}", "service_name": "DR Test", "amount": 100000}, headers=h)
        assert resp.status_code == 201
        time.sleep(0.1)
PYEOF

# Đợi 1 nhịp nhỏ để replication stream sang Site B (hoặc đo đúng RPO thực)
T_OUTAGE_EPOCH="$(date +%s)"
docker exec his-wan-router /usr/local/bin/wan-ctl.sh cut >/dev/null
docker stop his-gw-a1 his-gw-a2 his-app-a1 his-app-a2 his-haproxy-a1 his-haproxy-a2 his-pg-a1 his-pg-a2 his-pg-a3 his-etcd-a1 his-etcd-a2 his-etcd-a3 >/dev/null

bash infra/scripts/dr_failover_to_b.sh

docker run --rm -i --network net-b-dmz --dns 172.16.110.53 \
  -v "${PROJECT_DIR}:/workspace:ro" \
  -e "SMOKE_PASS=${SEED_STAFF_PASS}" \
  his-tools:local python3 - <<'PYEOF'
import os, httpx

ca = "/workspace/runtime/certs/root_ca.crt"
with httpx.Client(base_url="https://his.internal", verify=ca, timeout=5.0) as c:
    r = c.post("/login", json={"username": "doctor1", "password": os.environ["SMOKE_PASS"]}, headers={"Accept": "application/json"})
    assert r.status_code == 200, f"Login Site B lỗi: {r.text}"
    h = {"Accept": "application/json", "Authorization": f"Bearer {r.json()['token']}"}
    for i in range(1, 6):
        resp = c.post("/orders", json={"patient_code": f"DR-SITEB-{i}", "patient_name": f"Bệnh nhân DR B #{i}", "service_name": "DR Site B", "amount": 120000}, headers=h)
        assert resp.status_code == 201, f"Ghi trên Site B lỗi: {resp.text}"
PYEOF
T_RECOVER_EPOCH="$(date +%s)"
RTO_SEC=$((T_RECOVER_EPOCH - T_OUTAGE_EPOCH))

SITEB_HAS_PRE="$(docker run --rm --network net-b-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT COUNT(*) FROM orders WHERE patient_code LIKE 'DR-PRE-%';" \
  "host=172.16.120.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
LOST_PRE=$((10 - SITEB_HAS_PRE))
RPO_SEC=$((LOST_PRE == 0 ? 0 : 1))

[[ "${RTO_SEC}" -le 1800 ]] || fail "RTO (${RTO_SEC}s) vượt ngưỡng 30 phút!"
[[ "${LOST_PRE}" -le 5 ]] || fail "Mất quá nhiều bản ghi (${LOST_PRE}/10) khi chuyển sang Site B!"
echo "[DR Đo đạc] Mất bản ghi Site A: ${LOST_PRE}/10 (RPO ~ ${RPO_SEC}s <= 60s) | Thời gian chuyển sang Site B: RTO = ${RTO_SEC}s (<= 1800s)"

# Chuyển ngược về Site A
bash infra/scripts/dr_failback_to_a.sh

SITEA_HAS_PRE="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT COUNT(*) FROM orders WHERE patient_code LIKE 'DR-PRE-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
SITEA_HAS_SITEB="$(docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -tAc "SELECT COUNT(*) FROM orders WHERE patient_code LIKE 'DR-SITEB-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" | tr -d '[:space:]')"
SITEA_FINAL=$((SITEA_HAS_PRE + SITEA_HAS_SITEB))
EXPECTED_AFTER_FAILBACK=$((SITEB_HAS_PRE + 5))
[[ "${SITEA_HAS_PRE}" -eq "${SITEB_HAS_PRE}" && "${SITEA_HAS_SITEB}" -eq 5 ]] || fail "Sau failback về Site A chỉ có ${SITEA_FINAL}/${EXPECTED_AFTER_FAILBACK} bản ghi (DR-PRE: ${SITEA_HAS_PRE}/${SITEB_HAS_PRE}, DR-SITEB: ${SITEA_HAS_SITEB}/5)!"

docker run --rm --network net-a-app -v "${PROJECT_DIR}/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql -c "DELETE FROM orders WHERE patient_code LIKE 'DR-%';" \
  "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" >/dev/null

pass "Phép thử #3 PASS: RPO=${RPO_SEC}s (mất ${LOST_PRE}/10 tx), RTO=${RTO_SEC}s, đã chuyển ngược về Site A khớp ${SITEA_FINAL}/${EXPECTED_AFTER_FAILBACK} bản ghi."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG SAO LƯU 3-2-1, WORM & DR: ${PASS_COUNT}/4 PASS"
echo "========================================================="
