#!/usr/bin/env bash
set -euo pipefail

# Quy trình chuyển ngược về Site A khi Site A ổn định (chống Split-Brain & 0 mất dữ liệu)
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

probe_live_streaming() {
  local leader_a="$1" standby_b="$2"
  local before_b probe_lsn ok="false"

  before_b="$(docker exec -u postgres "${standby_b}" psql -tAc "SELECT pg_last_wal_replay_lsn();" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -n "${before_b}" ]] || return 1

  probe_lsn="$(docker exec -u postgres "${leader_a}" psql -tA -v ON_ERROR_STOP=1 \
    -c "SELECT pg_create_restore_point('dr_live_probe');" \
    -c "SELECT pg_current_wal_lsn();" | tail -n 1 | tr -d '[:space:]')"
  [[ -n "${probe_lsn}" ]] || return 1

  for _ in $(seq 1 15); do
    local res
    res="$(docker exec -u postgres "${standby_b}" psql -tAc \
      "SELECT EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming' AND flushed_lsn IS NOT NULL) AND pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${before_b}'::pg_lsn) > 0 AND pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '${probe_lsn}'::pg_lsn) >= 0;" \
      2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${res}" == "t" ]]; then
      ok="true"
      break
    fi
    sleep 1
  done
  [[ "${ok}" == "true" ]]
}

echo "[DR B->A] Bước 1: Cô lập Gateway Site A, mở lại WAN và khởi động etcd Site A..."
docker stop his-gw-a1 his-gw-a2 >/dev/null 2>&1 || true
docker exec his-wan-router /usr/local/bin/wan-ctl.sh restore >/dev/null
docker start his-etcd-a1 his-etcd-a2 his-etcd-a3 >/dev/null
sleep 4

echo "[DR B->A] Bước 2: Đóng băng ghi ở Gateway B, đồng bộ toàn bộ CSDL Site B về Site A..."
docker stop his-gw-b1 his-gw-b2 >/dev/null 2>&1 || true
sleep 1

LEADER_B=""
for idx in 1 2; do
  if docker run --rm --network net-b-data his-tools:local curl -sf "http://172.16.130.2${idx}:8008/primary" >/dev/null 2>&1; then
    LEADER_B="his-pg-b${idx}"
    break
  fi
done
[[ -n "${LEADER_B}" ]] || { echo "[DR B->A] LỖI: Không tìm thấy Primary trên Site B!" >&2; exit 1; }

docker exec -u postgres "${LEADER_B}" psql -c "CHECKPOINT;" >/dev/null

docker stop his-pg-a1 his-pg-a2 his-pg-a3 >/dev/null 2>&1 || true
for i in 1 2 3; do
  docker run --rm --entrypoint bash -v "his_pg_a${i}:/pgdata" his-patroni-pg16:local \
    -c 'rm -rf /pgdata/* /pgdata/.[!.]* /pgdata/..?* 2>/dev/null || true'
done

# Sao chép nguyên trạng 100% Site B về his_pg_a1 (không dùng -R để his-pg-a1 làm Primary mới)
docker run --rm --network net-a-data --entrypoint bash \
  -v "his_pg_a1:/pgdata" \
  -e "PGPASSWORD=${PG_REPL_PASS}" \
  -e "PGSSLMODE=require" \
  his-patroni-pg16:local -c \
  "chown -R postgres:postgres /pgdata && chmod 0700 /pgdata && gosu postgres pg_basebackup -h 172.16.30.254 -p 5432 -U replicator -D /pgdata -Fp -Xs -c fast" >/dev/null

docker stop his-pg-b1 his-pg-b2 >/dev/null 2>&1 || true

echo "[DR B->A] Bước 3: Thăng cấp Site A làm Primary (có sync_standby) và bootstrap lại Standby Site B..."
docker exec -e ETCDCTL_API=3 his-etcd-a1 etcdctl --endpoints=http://127.0.0.1:2379 del /service/his-prod-pg/leader >/dev/null 2>&1 || true
docker exec -e ETCDCTL_API=3 his-etcd-a1 etcdctl --endpoints=http://127.0.0.1:2379 del --prefix /service/his-prod-pg/members >/dev/null 2>&1 || true

docker start his-pg-a1 >/dev/null

SITEA_PRIMARY=false
for _ in $(seq 1 30); do
  CFG_A="$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/config 2>/dev/null || true)"
  if [[ -n "${CFG_A}" && "${CFG_A}" == *"standby_cluster"* ]]; then
    docker run --rm --network net-a-data his-tools:local \
      curl -sf -X PATCH -H "Content-Type: application/json" \
      -d '{"standby_cluster":null}' \
      http://172.16.30.21:8008/config >/dev/null 2>&1 || true
  fi
  if docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/primary >/dev/null 2>&1; then
    SITEA_PRIMARY=true
    break
  fi
  sleep 1
done
[[ "${SITEA_PRIMARY}" == "true" ]] || { echo "[DR B->A] LỖI: his-pg-a1 không lên được Primary!" >&2; exit 1; }

docker start his-pg-a2 his-pg-a3 >/dev/null
SYNC_READY=false
for _ in $(seq 1 30); do
  SYNC_CNT="$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster 2>/dev/null \
    | docker run --rm -i his-tools:local jq -r '[.members[]? | select(.role=="sync_standby")] | length' || echo 0)"
  if [[ "${SYNC_CNT}" -ge 1 ]]; then
    SYNC_READY=true
    break
  fi
  sleep 1
done
[[ "${SYNC_READY}" == "true" ]] || { echo "[DR B->A] LỖI: Site A chưa có sync_standby!" >&2; exit 1; }

docker start his-haproxy-a1 his-haproxy-a2 his-app-a1 his-app-a2 >/dev/null
VIP_READY=false
for _ in $(seq 1 20); do
  if docker run --rm --network net-a-data his-tools:local nc -z -w 2 172.16.30.100 5432 >/dev/null 2>&1; then
    VIP_READY=true
    break
  fi
  sleep 1
done
[[ "${VIP_READY}" == "true" ]] || { echo "[DR B->A] LỖI: HAProxy VIP 172.16.30.100:5432 chưa sẵn sàng!" >&2; exit 1; }

# Bootstrap lại nguyên bản Standby Cluster cho Site B (xóa DCS /service/his-prod-pg-b) để Patroni tự basebackup sạch
for i in 1 2; do
  docker run --rm --entrypoint bash -v "his_pg_b${i}:/pgdata" his-patroni-pg16:local \
    -c 'rm -rf /pgdata/* /pgdata/.[!.]* /pgdata/..?* 2>/dev/null || true'
done
docker exec -e ETCDCTL_API=3 his-etcd-b1 etcdctl --endpoints=http://127.0.0.1:2379 del --prefix /service/his-prod-pg-b >/dev/null
docker start his-pg-b1 his-pg-b2 >/dev/null

STANDBY_B=""
for _ in $(seq 1 30); do
  B_JSON="$(docker run --rm --network net-b-data his-tools:local curl -sf http://172.16.130.21:8008/cluster 2>/dev/null || true)"
  B_CTR="$(printf '%s' "${B_JSON}" | docker run --rm -i his-tools:local jq -r '.members[]? | select(.role=="standby_leader") | .name' | head -n 1 || true)"
  if [[ -n "${B_CTR}" ]]; then
    B_OK="$(docker exec -u postgres "${B_CTR}" psql -tAc \
      "SELECT status = 'streaming' AND flushed_lsn IS NOT NULL FROM pg_stat_wal_receiver;" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${B_OK}" == "t" ]]; then
      STANDBY_B="${B_CTR}"
      break
    fi
  fi
  sleep 2
done
[[ -n "${STANDBY_B}" ]] || { echo "[DR B->A] LỖI: Site B không bootstrap được Standby Leader!" >&2; exit 1; }

probe_live_streaming his-pg-a1 "${STANDBY_B}" \
  || { echo "[DR B->A] LỖI: Probe WAL live streaming sang Site B (${STANDBY_B}) không tăng LSN!" >&2; exit 1; }

echo "[DR B->A] Bước 4: Mở lại Gateway A/B và trỏ DNS his.internal về Site A..."
docker start his-gw-a1 his-gw-a2 his-gw-b1 his-gw-b2 >/dev/null
bash infra/scripts/switch_dns.sh a
sleep 4

for _ in $(seq 1 20); do
  if docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
    curl -sf --cacert /workspace/runtime/certs/root_ca.crt https://his.internal/health | grep -q '"ok"'; then
    echo "[DR B->A] CHUYỂN NGƯỢC VỀ SITE A THÀNH CÔNG!"
    exit 0
  fi
  sleep 1
done

echo "[DR B->A] LỖI: Site A chưa phục hồi /health ok sau failback!" >&2
exit 1
