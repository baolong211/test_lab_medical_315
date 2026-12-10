#!/usr/bin/env bash
set -euo pipefail

# Xác thực 2 lớp (Mật khẩu + TOTP 6 số) từ file tạm via-file của OpenVPN
CRED_FILE="${1:?Thiếu file thông tin đăng nhập từ OpenVPN}"
CLIENT_IP="${untrusted_ip:-unknown}"
AUDIT_FILE="/var/log/his-audit/vpn-auth.jsonl"
USERS_DB="/etc/openvpn/users.db"

mkdir -p "$(dirname "${AUDIT_FILE}")"

log_event() {
  local status="$1" reason="$2" user_val="${3:-unknown}"
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -cn \
    --arg timestamp "${ts}" \
    --arg user "${user_val}" \
    --arg client_ip "${CLIENT_IP}" \
    --arg status "${status}" \
    --arg reason "${reason}" \
    '{timestamp: $timestamp, event: "vpn_2fa_auth", user: $user, client_ip: $client_ip, status: $status, reason: $reason}' \
    >> "${AUDIT_FILE}"
}

USER_IN="$(sed -n '1p' "${CRED_FILE}" | tr -d '\r\n')"
PASS_OTP="$(sed -n '2p' "${CRED_FILE}" | tr -d '\r\n')"

if [[ -z "${USER_IN}" || ${#PASS_OTP} -lt 7 ]]; then
  log_event "denied" "invalid_format" "${USER_IN:-empty}"
  exit 1
fi

RECORD="$(awk -F: -v u="${USER_IN}" '$1 == u {print $0; exit}' "${USERS_DB}" 2>/dev/null || true)"
if [[ -z "${RECORD}" ]]; then
  log_event "denied" "unknown_user" "${USER_IN}"
  exit 1
fi

IFS=':' read -r _ STORED_HASH TOTP_SECRET <<< "${RECORD}"
PASS_PART="${PASS_OTP:0:${#PASS_OTP}-6}"
OTP_PART="${PASS_OTP: -6}"
PASS_HASH="$(printf '%s' "${PASS_PART}" | sha256sum | awk '{print $1}')"

if [[ "${PASS_HASH}" != "${STORED_HASH}" ]]; then
  log_event "denied" "wrong_password" "${USER_IN}"
  exit 1
fi

if ! oathtool --totp -b -w 1 "${TOTP_SECRET}" | grep -qx "${OTP_PART}"; then
  log_event "denied" "invalid_totp" "${USER_IN}"
  exit 1
fi

log_event "success" "ok" "${USER_IN}"
exit 0
