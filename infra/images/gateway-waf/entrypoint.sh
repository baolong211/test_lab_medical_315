#!/usr/bin/env bash
set -euo pipefail

DMZ_SUBNET_PREFIX="${DMZ_SUBNET_PREFIX:-172.16.10.}"
VIP_DMZ="${VIP_DMZ:?Thiếu VIP_DMZ (vd 172.16.10.100/24)}"
SELF_DMZ_IP="${SELF_DMZ_IP:?Thiếu SELF_DMZ_IP}"
PEER_DMZ_IP="${PEER_DMZ_IP:?Thiếu PEER_DMZ_IP}"
VRRP_STATE="${VRRP_STATE:-BACKUP}"
VRRP_PRIORITY="${VRRP_PRIORITY:-100}"
VRRP_ID="${VRRP_ID:-61}"

# 1. Nạp chứng chỉ TLS từ step-ca
mkdir -p /etc/nginx/certs /var/log/nginx /run
if [[ -f /certs-ro/his-web.crt && -f /certs-ro/his-web.key ]]; then
  cp -f /certs-ro/his-web.crt /etc/nginx/certs/his-web.crt
  cp -f /certs-ro/his-web.key /etc/nginx/certs/his-web.key
  chmod 0644 /etc/nginx/certs/his-web.crt
  chmod 0600 /etc/nginx/certs/his-web.key
fi

# 2. Tạo file cấu hình ModSecurity + OWASP CRS chế độ chặn thực sự (SecRuleEngine On)
MODSEC_BASE="$(find /etc -name "modsecurity.conf" 2>/dev/null | head -n 1 || true)"
CRS_SETUP="$(find /etc /opt -name "crs-setup.conf" 2>/dev/null | head -n 1 || true)"
CRS_RULES_DIR=""
if [[ -n "${CRS_SETUP}" ]]; then
  CRS_RULES_DIR="$(dirname "${CRS_SETUP}")/rules"
fi

{
  if [[ -n "${MODSEC_BASE}" ]]; then
    echo "Include ${MODSEC_BASE}"
  fi
  echo "SecRuleEngine On"
  echo "SecRequestBodyAccess On"
  echo "SecResponseBodyAccess Off"
  echo "SecAuditEngine RelevantOnly"
  echo "SecAuditLogFormat JSON"
  echo "SecAuditLog /dev/stderr"
  if [[ -n "${CRS_SETUP}" && -d "${CRS_RULES_DIR}" ]]; then
    echo "Include ${CRS_SETUP}"
    echo "SecAction \"id:100100,phase:1,pass,t:none,nolog,setvar:'tx.allowed_methods=GET HEAD POST OPTIONS PUT PATCH DELETE'\""
    echo "Include ${CRS_RULES_DIR}/*.conf"
  fi
} > /etc/nginx/modsec-his.conf

# 3. Kiểm tra cú pháp Nginx trước khi khởi động (fail-fast)
nginx -t

# 4. Cấu hình Keepalived VRRP Unicast trên giao diện DMZ
DMZ_IFACE="$(ip -4 -o addr show | awk -v p="${DMZ_SUBNET_PREFIX}" '$4 ~ ("^" p) {print $2; exit}')"
[[ -n "${DMZ_IFACE}" ]] || { echo "Không tìm thấy giao diện DMZ cho ${DMZ_SUBNET_PREFIX}" >&2; exit 1; }

mkdir -p /etc/keepalived
cat > /etc/keepalived/keepalived.conf <<EOF
global_defs {
    enable_script_security
    script_user root
}

vrrp_script chk_nginx {
    script "/bin/pidof nginx"
    interval 2
    fall 2
    rise 1
    weight 20
}

vrrp_instance VI_DMZ {
    state ${VRRP_STATE}
    interface ${DMZ_IFACE}
    virtual_router_id ${VRRP_ID}
    priority ${VRRP_PRIORITY}
    advert_int 1
    unicast_src_ip ${SELF_DMZ_IP}
    unicast_peer {
        ${PEER_DMZ_IP}
    }
    virtual_ipaddress {
        ${VIP_DMZ} dev ${DMZ_IFACE}
    }
    track_script {
        chk_nginx
    }
}
EOF

nginx
echo "[gateway-waf] Đã khởi động Nginx + ModSecurity WAF (${DMZ_IFACE}: ${VIP_DMZ})."

cleanup() {
  nginx -s quit >/dev/null 2>&1 || true
  exit 0
}
trap cleanup TERM INT

exec keepalived -n -l -f /etc/keepalived/keepalived.conf
