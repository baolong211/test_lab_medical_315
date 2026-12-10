#!/usr/bin/env bash
set -euo pipefail

# Khởi động OpenSSH Bastion đã cấu hình cứng (chỉ nhận chứng chỉ ngắn hạn OpenBao SSH CA + ghi phiên)
mkdir -p /run/sshd /etc/ssh/ca /var/log/his-audit/sessions
usermod -p '*' ops

if [[ ! -f /etc/ssh/ssh_host_ed25519_key ]]; then
  ssh-keygen -A >/dev/null
fi

if [[ ! -f /etc/ssh/ca/openbao_ssh_ca.pub ]]; then
  touch /etc/ssh/ca/openbao_ssh_ca.pub
  chmod 0644 /etc/ssh/ca/openbao_ssh_ca.pub
fi

chown root:ops /var/log/his-audit /var/log/his-audit/sessions
chmod 1775 /var/log/his-audit /var/log/his-audit/sessions
touch /var/log/his-audit/bastion-sessions.jsonl
chown root:ops /var/log/his-audit/bastion-sessions.jsonl
chmod 0660 /var/log/his-audit/bastion-sessions.jsonl

cat > /etc/ssh/sshd_config <<'EOF'
Port 22
Protocol 2
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key

PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
UsePAM no
PubkeyAuthentication yes
AuthorizedKeysFile none
TrustedUserCAKeys /etc/ssh/ca/openbao_ssh_ca.pub
AllowUsers ops

PermitEmptyPasswords no
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
GatewayPorts no
MaxAuthTries 3
MaxSessions 2
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
SyslogFacility AUTHPRIV
LogLevel VERBOSE
Banner /etc/issue.net

KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com

ForceCommand /usr/local/bin/bastion-session-recorder.sh
EOF

printf 'WARNING: HIS Management Bastion - All sessions are recorded and audited.\n' > /etc/issue.net
chmod 0644 /etc/ssh/sshd_config /etc/issue.net

/usr/sbin/sshd -t
exec /usr/sbin/sshd -D -e
