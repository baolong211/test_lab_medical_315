#!/usr/bin/env bash
set -euo pipefail

# Quy trình chuyển Site DR: Site A -> Site B (chống Split-Brain tuyệt đối)
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

echo "[DR A->B] Bước 1: Cô lập cưỡng bức (Fencing) Site A — cắt WAN & tắt Gateway Site A..."
docker exec his-wan-router /usr/local/bin/wan-ctl.sh cut >/dev/null 2>&1 || true
docker stop his-gw-a1 his-gw-a2 >/dev/null 2>&1 || true

echo "[DR A->B] Bước 2: Thăng cấp (Promote) cụm Patroni Standby ở Site B thành Primary..."
docker run --rm --network net-b-data his-tools:local \
  curl -sf -X PATCH -H "Content-Type: application/json" \
  -d '{"standby_cluster":null}' \
  http://172.16.130.21:8008/config >/dev/null

PROMOTED=false
for _ in $(seq 1 30); do
  for ip in 172.16.130.21 172.16.130.22; do
    if docker run --rm --network net-b-data his-tools:local curl -sf "http://${ip}:8008/primary" >/dev/null 2>&1; then
      PROMOTED=true
      break 2
    fi
  done
  sleep 1
done
[[ "${PROMOTED}" == "true" ]] || { echo "[DR A->B] LỖI: Site B không promote được thành Primary!" >&2; exit 1; }

echo "[DR A->B] Bước 3: Chuyển DNS his.internal sang VIP Site B (172.16.110.100)..."
bash infra/scripts/switch_dns.sh b
sleep 3

echo "[DR A->B] Bước 4: Xác nhận App & Gateway Site B phục vụ 200 OK qua HTTPS..."
for _ in $(seq 1 20); do
  if docker run --rm --network net-b-dmz --dns 172.16.110.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
    curl -sf --cacert /workspace/runtime/certs/root_ca.crt https://his.internal/health | grep -q '"ok"'; then
    echo "[DR A->B] CHUYỂN SITE THÀNH CÔNG! Hệ thống đang chạy chính thức trên Site B."
    exit 0
  fi
  sleep 1
done

echo "[DR A->B] LỖI: Gateway Site B chưa trả về /health ok!" >&2
exit 1
