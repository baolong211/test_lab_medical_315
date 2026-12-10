#!/usr/bin/env bash
set -euo pipefail

# Điều khiển luật định tuyến và tường lửa WAN giữa Site A và Site B
STATE_FILE="/tmp/wan.state"

apply_rules() {
  # Đặt chính sách mặc định chặn tất cả lưu lượng chuyển tiếp (default-deny)
  iptables -P FORWARD DROP
  iptables -F FORWARD
  iptables -F INPUT
  iptables -t nat -F PREROUTING
  iptables -t nat -F POSTROUTING

  # Cho phép các phiên đã thiết lập
  iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

  # Chỉ mở các cổng nghiệp vụ hợp lệ giữa vùng Dữ liệu Site A <-> Site B
  iptables -A FORWARD -s 172.16.30.0/24 -d 172.16.130.0/24 -p tcp -m multiport --dports 5432,8008,9000 -j ACCEPT
  iptables -A FORWARD -s 172.16.130.0/24 -d 172.16.30.0/24 -p tcp -m multiport --dports 5432,8008,9000 -j ACCEPT

  # Chỉ mở các cổng giám sát/sao lưu giữa vùng Quản trị Site A <-> Site B
  iptables -A FORWARD -s 172.16.40.0/24 -d 172.16.140.0/24 -p tcp -m multiport --dports 3001,9000,9090,9093 -j ACCEPT
  iptables -A FORWARD -s 172.16.140.0/24 -d 172.16.40.0/24 -p tcp -m multiport --dports 3001,9000,9090,9093 -j ACCEPT

  # Chuyển tiếp cổng qua wan-router (DNAT + MASQUERADE) để container nội bộ kết nối xuyên Site
  iptables -t nat -A PREROUTING -d 172.16.30.254 -p tcp --dport 5432 -j DNAT --to-destination 172.16.130.100:5432
  iptables -t nat -A PREROUTING -d 172.16.30.254 -p tcp --dport 9000 -j DNAT --to-destination 172.16.130.50:9000
  iptables -t nat -A PREROUTING -d 172.16.40.254 -p tcp --dport 3001 -j DNAT --to-destination 172.16.140.50:3001
  iptables -t nat -A PREROUTING -d 172.16.130.254 -p tcp --dport 5432 -j DNAT --to-destination 172.16.30.100:5432

  iptables -t nat -A POSTROUTING -s 172.16.0.0/16 -d 172.16.0.0/16 -j MASQUERADE

  echo "UP" > "${STATE_FILE}"
  echo "[wan-router] Đã áp dụng tường lửa WAN (trạng thái: UP)."
}

cut_wan() {
  iptables -I FORWARD 1 -j DROP
  iptables -I INPUT 1 -p tcp -m multiport --dports 5432,8008,9000,3001 -j DROP
  echo "CUT" > "${STATE_FILE}"
  echo "[wan-router] Đã CẮT đường truyền WAN giữa Site A và Site B (trạng thái: CUT)."
}

status_wan() {
  local state="UNKNOWN"
  [[ -f "${STATE_FILE}" ]] && state="$(cat "${STATE_FILE}")"
  echo "WAN_STATE=${state}"
  iptables -S FORWARD
}

case "${1:-status}" in
  apply|restore)
    apply_rules
    ;;
  cut)
    cut_wan
    ;;
  status)
    status_wan
    ;;
  *)
    echo "Cách dùng: $0 {apply|cut|restore|status}" >&2
    exit 1
    ;;
esac
