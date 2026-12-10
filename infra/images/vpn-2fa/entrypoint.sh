#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo OpenVPN + PKI ECDSA + kiểm tra 2FA (mật khẩu + TOTP) + tường lửa mặc định chặn
VPN_OPS_USER="${VPN_OPS_USER:?Thiếu VPN_OPS_USER}"
VPN_OPS_PASS="${VPN_OPS_PASS:?Thiếu VPN_OPS_PASS}"
VPN_OPS_TOTP_SECRET="${VPN_OPS_TOTP_SECRET:?Thiếu VPN_OPS_TOTP_SECRET}"
VPN_PUBLIC_IP="${VPN_PUBLIC_IP:-172.16.10.110}"
BASTION_IP="${BASTION_IP:-172.16.40.31}"

PKI_DIR="/etc/openvpn/pki"
AUDIT_DIR="/var/log/his-audit"
EXPORT_DIR="/vpn-export"

mkdir -p "${PKI_DIR}" "${AUDIT_DIR}" "${EXPORT_DIR}"
touch "${AUDIT_DIR}/vpn-auth.jsonl"

if [[ ! -f "${PKI_DIR}/ca.crt" ]]; then
  openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/ca.key"
  openssl req -new -x509 -days 3650 -key "${PKI_DIR}/ca.key" -out "${PKI_DIR}/ca.crt" \
    -subj "/CN=HIS-VPN-CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"

  openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/server.key"
  openssl req -new -key "${PKI_DIR}/server.key" -out "${PKI_DIR}/server.csr" -subj "/CN=his-vpn-a"
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' > "${PKI_DIR}/server.ext"
  openssl x509 -req -in "${PKI_DIR}/server.csr" -CA "${PKI_DIR}/ca.crt" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
    -out "${PKI_DIR}/server.crt" -days 825 -extfile "${PKI_DIR}/server.ext"

  openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/client.key"
  openssl req -new -key "${PKI_DIR}/client.key" -out "${PKI_DIR}/client.csr" -subj "/CN=${VPN_OPS_USER}"
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n' > "${PKI_DIR}/client.ext"
  openssl x509 -req -in "${PKI_DIR}/client.csr" -CA "${PKI_DIR}/ca.crt" -CAkey "${PKI_DIR}/ca.key" -CAcreateserial \
    -out "${PKI_DIR}/client.crt" -days 365 -extfile "${PKI_DIR}/client.ext"

  openvpn --genkey secret "${PKI_DIR}/ta.key"
  chmod 0600 "${PKI_DIR}/ca.key" "${PKI_DIR}/server.key" "${PKI_DIR}/client.key" "${PKI_DIR}/ta.key"
fi

PASS_SHA256="$(printf '%s' "${VPN_OPS_PASS}" | sha256sum | awk '{print $1}')"
printf '%s:%s:%s\n' "${VPN_OPS_USER}" "${PASS_SHA256}" "${VPN_OPS_TOTP_SECRET}" > /etc/openvpn/users.db
chmod 0600 /etc/openvpn/users.db

cat > /etc/openvpn/server.conf <<EOF
port 1194
proto tcp
dev tun
topology subnet
server 10.8.0.0 255.255.255.0
ca ${PKI_DIR}/ca.crt
cert ${PKI_DIR}/server.crt
key ${PKI_DIR}/server.key
dh none
ecdh-curve prime256v1
tls-crypt ${PKI_DIR}/ta.key
data-ciphers AES-256-GCM:CHACHA20-POLY1305
tls-version-min 1.2
push "route 172.16.40.0 255.255.255.0"
script-security 2
auth-user-pass-verify /usr/local/bin/verify-2fa.sh via-file
username-as-common-name
keepalive 10 60
persist-key
persist-tun
verb 3
EOF

OVPN_FILE="${EXPORT_DIR}/${VPN_OPS_USER}.ovpn"
cat > "${OVPN_FILE}" <<EOF
client
dev tun
proto tcp
remote ${VPN_PUBLIC_IP} 1194
resolv-retry infinite
nobind
persist-key
persist-tun
auth-user-pass
auth-nocache
remote-cert-tls server
data-ciphers AES-256-GCM:CHACHA20-POLY1305
tls-version-min 1.2
verb 3
<ca>
$(cat "${PKI_DIR}/ca.crt")
</ca>
<cert>
$(cat "${PKI_DIR}/client.crt")
</cert>
<key>
$(cat "${PKI_DIR}/client.key")
</key>
<tls-crypt>
$(cat "${PKI_DIR}/ta.key")
</tls-crypt>
EOF
chmod 0644 "${OVPN_FILE}"

# Tường lửa mặc định chặn: từ VPN chỉ được đi duy nhất tới Bastion cổng 22
iptables -P FORWARD DROP
iptables -F FORWARD
iptables -t nat -F POSTROUTING
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -s 10.8.0.0/24 -d "${BASTION_IP}/32" -p tcp --dport 22 -j ACCEPT
iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -d 172.16.40.0/24 -j MASQUERADE

exec openvpn --config /etc/openvpn/server.conf
