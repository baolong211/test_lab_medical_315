#!/usr/bin/env bash
set -euo pipefail

# HAProxy TCP passthrough (giữ nguyên TLS verify-full đầu-cuối) + Keepalived VIP Unicast
APP_SUBNET_PREFIX="${APP_SUBNET_PREFIX:-172.16.20.}"
DATA_SUBNET_PREFIX="${DATA_SUBNET_PREFIX:-172.16.30.}"
VIP_APP="${VIP_APP:?Thiếu VIP_APP (vd 172.16.20.100/24)}"
VIP_DATA="${VIP_DATA:?Thiếu VIP_DATA (vd 172.16.30.100/24)}"
SELF_APP_IP="${SELF_APP_IP:?Thiếu SELF_APP_IP}"
PEER_APP_IP="${PEER_APP_IP:?Thiếu PEER_APP_IP}"
SELF_DATA_IP="${SELF_DATA_IP:?Thiếu SELF_DATA_IP}"
PEER_DATA_IP="${PEER_DATA_IP:?Thiếu PEER_DATA_IP}"
VRRP_STATE="${VRRP_STATE:-BACKUP}"
VRRP_PRIORITY="${VRRP_PRIORITY:-100}"
VRRP_ID_BASE="${VRRP_ID_BASE:-51}"
PG_BACKENDS="${PG_BACKENDS:?Thiếu PG_BACKENDS (vd his-pg-a1:172.16.30.21,...)}"

detect_iface() {
  local prefix="$1"
  ip -4 -o addr show | awk -v p="${prefix}" '$4 ~ ("^" p) {print $2; exit}'
}

APP_IFACE="$(detect_iface "${APP_SUBNET_PREFIX}")"
DATA_IFACE="$(detect_iface "${DATA_SUBNET_PREFIX}")"
[[ -n "${APP_IFACE}" && -n "${DATA_IFACE}" ]] || {
  echo "Không nhận diện được giao diện mạng cho ${APP_SUBNET_PREFIX} / ${DATA_SUBNET_PREFIX}" >&2
  ip -4 -o addr show >&2
  exit 1
}

mkdir -p /etc/haproxy /etc/keepalived

cat > /etc/haproxy/haproxy.cfg <<'EOF'
global
    maxconn 500
    log stdout format raw local0

defaults
    mode tcp
    log global
    retries 3
    timeout connect 3s
    timeout client 30m
    timeout server 30m
    timeout check 2s

frontend stats_prom
    mode http
    bind *:8404
    http-request use-service prometheus-exporter if { path /metrics }
    stats enable
    stats uri /stats

listen pg_primary
    bind *:5432
    mode tcp
    option httpchk GET /primary
    http-check expect status 200
    default-server inter 2s fastinter 1s downinter 2s fall 2 rise 1 on-marked-down shutdown-sessions
EOF

IFS=',' read -ra BACKENDS <<< "${PG_BACKENDS}"
for entry in "${BACKENDS[@]}"; do
  name="${entry%%:*}"
  ip="${entry##*:}"
  echo "    server ${name} ${ip}:5432 check port 8008" >> /etc/haproxy/haproxy.cfg
done

VRRP_ID_APP="${VRRP_ID_BASE}"
VRRP_ID_DATA="$((VRRP_ID_BASE + 1))"

cat > /etc/keepalived/keepalived.conf <<EOF
global_defs {
    enable_script_security
    script_user root
}

vrrp_script chk_haproxy {
    script "/bin/pidof haproxy"
    interval 2
    fall 2
    rise 1
    weight 20
}

vrrp_instance VI_APP {
    state ${VRRP_STATE}
    interface ${APP_IFACE}
    virtual_router_id ${VRRP_ID_APP}
    priority ${VRRP_PRIORITY}
    advert_int 1
    unicast_src_ip ${SELF_APP_IP}
    unicast_peer {
        ${PEER_APP_IP}
    }
    virtual_ipaddress {
        ${VIP_APP} dev ${APP_IFACE}
    }
    track_script {
        chk_haproxy
    }
}
EOF

if [[ "${APP_IFACE}" != "${DATA_IFACE}" || "${VIP_APP}" != "${VIP_DATA}" ]]; then
cat >> /etc/keepalived/keepalived.conf <<EOF

vrrp_instance VI_DATA {
    state ${VRRP_STATE}
    interface ${DATA_IFACE}
    virtual_router_id ${VRRP_ID_DATA}
    priority ${VRRP_PRIORITY}
    advert_int 1
    unicast_src_ip ${SELF_DATA_IP}
    unicast_peer {
        ${PEER_DATA_IP}
    }
    virtual_ipaddress {
        ${VIP_DATA} dev ${DATA_IFACE}
    }
    track_script {
        chk_haproxy
    }
}
EOF
fi

haproxy -f /etc/haproxy/haproxy.cfg -D
echo "[haproxy-vip] Đã khởi động HAProxy (${APP_IFACE}: ${VIP_APP}, ${DATA_IFACE}: ${VIP_DATA})."

cleanup() {
  kill "$(pidof haproxy 2>/dev/null || true)" 2>/dev/null || true
  exit 0
}
trap cleanup TERM INT

exec keepalived -n -l -f /etc/keepalived/keepalived.conf
