#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng toàn diện lớp Bảo mật truy cập & Hardening (Mục C):
# 1. VPN OpenVPN + 2FA TOTP (từ chối OTP sai, cho phép OTP đúng, tường lửa mặc định chặn)
# 2. Bastion OpenSSH cô lập mạng & từ chối khóa SSH tĩnh không ký bởi OpenBao
# 3. Cấp chứng chỉ SSH ngắn hạn từ OpenBao + ghi đầy đủ phiên thao tác Bastion
# 4. Chứng chỉ SSH hết hạn bị từ chối
# 5. Đẩy audit log tập trung (VPN + Bastion + OpenBao) lên S3 WORM Compliance Site B
# 6. Kiểm tra hardening CIS + chỉ số Lynis

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/sec.secrets.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
# shellcheck disable=SC1091
source runtime/backup.secrets.env
set +a

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}" "${PROJECT_DIR}/runtime/ssh-jit-test" "${PROJECT_DIR}/runtime/ssh-jit-exp"
  docker rm -f his-vpn-test-neg his-vpn-test-pos >/dev/null 2>&1 || true
}
trap cleanup EXIT

OVPN_PROFILE="${PROJECT_DIR}/runtime/vpn/${VPN_OPS_USER}.ovpn"
[[ -f "${OVPN_PROFILE}" ]] || fail "Thiếu file cấu hình client OpenVPN tại ${OVPN_PROFILE}!"

echo "=== 1. Kiểm tra VPN + 2FA TOTP (từ chối OTP sai, mở đúng cổng Bastion :22 qua tunnel) ==="
cp "${OVPN_PROFILE}" "${TMP_DIR}/client.ovpn"
printf '%s\n%s\n' "${VPN_OPS_USER}" "${VPN_OPS_PASS}000000" > "${TMP_DIR}/auth-bad.txt"

NEG_LOG="$(docker run --rm --name his-vpn-test-neg --network net-a-dmz \
  --cap-add NET_ADMIN --device /dev/net/tun \
  -v "${TMP_DIR}:/vpn:ro" \
  --entrypoint bash his-vpn-2fa:local -c \
  'timeout 15 openvpn --config /vpn/client.ovpn --auth-user-pass /vpn/auth-bad.txt --auth-retry nointeract --connect-retry-max 1 2>&1 || true')"

echo "${NEG_LOG}" | grep -q "AUTH_FAILED" || { echo "${NEG_LOG}" >&2; fail "VPN không từ chối mã TOTP sai!"; }
docker run --rm -v his_sec_audit:/audit:ro his-tools:local grep -q '"status":"denied"' /audit/vpn-auth.jsonl \
  || fail "Không thấy log từ chối 2FA trong /var/log/his-audit/vpn-auth.jsonl!"

LIVE_OTP="$(docker run --rm --entrypoint oathtool his-vpn-2fa:local --totp -b "${VPN_OPS_TOTP_SECRET}" | tr -d '[:space:]')"
printf '%s\n%s\n' "${VPN_OPS_USER}" "${VPN_OPS_PASS}${LIVE_OTP}" > "${TMP_DIR}/auth-good.txt"

POS_OUT="$(docker run --rm --name his-vpn-test-pos --network net-a-dmz \
  --cap-add NET_ADMIN --device /dev/net/tun \
  -v "${TMP_DIR}:/vpn:ro" \
  --entrypoint bash his-vpn-2fa:local -c 'set -euo pipefail
    openvpn --config /vpn/client.ovpn --auth-user-pass /vpn/auth-good.txt --auth-retry nointeract --daemon --log /tmp/vpn.log
    TUN_OK=false
    for _ in $(seq 1 20); do
      if ip link show tun0 >/dev/null 2>&1 && nc -z -w 2 172.16.40.31 22 >/dev/null 2>&1; then
        TUN_OK=true
        break
      fi
      sleep 1
    done
    if [[ "${TUN_OK}" != "true" ]]; then
      cat /tmp/vpn.log >&2 || true
      exit 1
    fi
    if nc -z -w 3 172.16.40.21 8200 >/dev/null 2>&1; then
      echo "FIREWALL_LEAK_8200" >&2
      exit 2
    fi
    echo "VPN_TUNNEL_AND_FW_OK"
  ')"

echo "${POS_OUT}" | grep -q "VPN_TUNNEL_AND_FW_OK" || fail "Tunnel VPN 2FA hoặc tường lửa mặc định chặn gặp lỗi!"
docker run --rm -v his_sec_audit:/audit:ro his-tools:local grep -q '"status":"success"' /audit/vpn-auth.jsonl \
  || fail "Không thấy log đăng nhập VPN thành công trong vpn-auth.jsonl!"
pass "VPN + 2FA TOTP: Từ chối OTP sai, kết nối thành công với OTP đúng, chỉ mở 172.16.40.31:22 qua tunnel."

echo "=== 2. Kiểm tra cô lập mạng Bastion và từ chối khóa SSH không do OpenBao ký ==="
if docker run --rm --network net-a-dmz his-tools:local nc -z -w 3 172.16.40.31 22 >/dev/null 2>&1; then
  fail "Từ vùng DMZ vẫn chạm được trực tiếp vào Bastion :22 không qua VPN!"
fi

if docker run --rm --network net-a-mgmt his-tools:local bash -c '
  ssh-keygen -q -t ed25519 -N "" -f /tmp/unsigned_key
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i /tmp/unsigned_key ops@172.16.40.31 id
' >/dev/null 2>&1; then
  fail "Bastion lại chấp nhận khóa SSH không được OpenBao ký!"
fi
pass "Bastion cô lập khỏi DMZ và từ chối khóa SSH tĩnh không ký bởi OpenBao."

echo "=== 3. Cấp chứng chỉ SSH JIT từ OpenBao và kiểm chứng ghi phiên thao tác ==="
bash infra/scripts/issue_ssh_jit.sh --user=ops1 --ticket=SEC-VERIFY --ttl=30m --out-dir=runtime/ssh-jit-test
MARKER="HIS-AUDIT-MARKER-$(date +%s)"

SSH_OUT="$(docker run --rm --network net-a-mgmt \
  -v "${PROJECT_DIR}/runtime/ssh-jit-test:/jit-ro:ro" \
  -e "MARKER=${MARKER}" \
  his-tools:local bash -c 'set -euo pipefail
    cp /jit-ro/id_ed25519 /jit-ro/id_ed25519-cert.pub /tmp/
    chmod 0600 /tmp/id_ed25519
    chmod 0644 /tmp/id_ed25519-cert.pub
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i /tmp/id_ed25519 -o CertificateFile=/tmp/id_ed25519-cert.pub \
      ops@172.16.40.31 "echo ${MARKER} && id"
  ')"

echo "${SSH_OUT}" | grep -q "${MARKER}" || fail "Không nhận được kết quả lệnh từ phiên SSH Bastion!"
echo "${SSH_OUT}" | grep -q "uid=" || fail "Không thấy thông tin uid của tài khoản ops!"

docker run --rm -v his_sec_audit:/audit:ro -e "MARKER=${MARKER}" his-tools:local bash -c '
  grep -rq "${MARKER}" /audit/sessions/*.typescript && grep -q "${MARKER}" /audit/bastion-sessions.jsonl
' || fail "Phiên thao tác Bastion chưa được ghi đầy đủ vào transcript + bastion-sessions.jsonl!"
pass "Chứng chỉ OpenBao SSH CA JIT đăng nhập thành công và ghi đủ phiên thao tác (${MARKER})."

echo "=== 4. Kiểm tra từ chối chứng chỉ SSH JIT đã hết hạn ==="
bash infra/scripts/issue_ssh_jit.sh --user=ops1 --ticket=SEC-EXPIRED --ttl=3s --out-dir=runtime/ssh-jit-exp >/dev/null
sleep 6
if docker run --rm --network net-a-mgmt \
  -v "${PROJECT_DIR}/runtime/ssh-jit-exp:/jit-ro:ro" \
  his-tools:local bash -c '
    cp /jit-ro/id_ed25519 /jit-ro/id_ed25519-cert.pub /tmp/
    chmod 0600 /tmp/id_ed25519
    chmod 0644 /tmp/id_ed25519-cert.pub
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i /tmp/id_ed25519 -o CertificateFile=/tmp/id_ed25519-cert.pub \
      ops@172.16.40.31 "id"
  ' >/dev/null 2>&1; then
  fail "Bastion vẫn cho phép chứng chỉ SSH đã hết hạn đăng nhập!"
fi
pass "Chứng chỉ SSH ngắn hạn sau khi hết TTL bị Bastion từ chối."

echo "=== 5. Đẩy audit log tập trung sang kho WORM bất biến Site B (his-audit-worm) ==="
bash infra/scripts/ship_audit_worm.sh

docker run --rm -i --network net-b-data \
  -e "S3_AK=${S3_ACCESS_KEY}" -e "S3_SK=${S3_SECRET_KEY}" \
  his-tools:local python3 - <<'PYEOF'
import os, boto3
from botocore.exceptions import ClientError

s3 = boto3.client("s3", endpoint_url="http://172.16.130.50:9000", aws_access_key_id=os.environ["S3_AK"], aws_secret_access_key=os.environ["S3_SK"], region_name="us-east-1")
versions = s3.list_object_versions(Bucket="his-audit-worm").get("Versions", [])
non_empty = [v for v in versions if v.get("Size", 0) > 0]
assert non_empty, "Không thấy gói audit khác rỗng trong bucket WORM his-audit-worm!"
target = non_empty[-1]
try:
    s3.delete_object(Bucket="his-audit-worm", Key=target["Key"], VersionId=target["VersionId"])
    raise AssertionError("LỖI NGHIÊM TRỌNG: Xóa được object trong bucket WORM his-audit-worm!")
except ClientError as exc:
    print(f"[WORM] Xóa audit log bị từ chối đúng quy định: {exc.response['Error']['Code']} ({target['Key']})")
PYEOF
pass "Audit log tập trung (OpenBao + VPN + Bastion) đã khóa bất biến WORM 365 ngày ở Site B."

echo "=== 6. Kiểm tra Hardening CIS và đo điểm Lynis ==="
bash infra/scripts/run_hardening_audit.sh
AUDIT_STATUS="$(docker run --rm -i his-tools:local jq -r '.status' < runtime/hardening-report.json)"
LYNIS_SCORE="$(docker run --rm -i his-tools:local jq -r '.lynis_hardening_index' < runtime/hardening-report.json)"
[[ "${AUDIT_STATUS}" == "PASS" ]] || fail "Báo cáo hardening trả về ${AUDIT_STATUS}!"
pass "Hardening CIS đạt chuẩn PASS (Lynis hardening_index=${LYNIS_SCORE})."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG BẢO MẬT TRUY CẬP & HARDENING: ${PASS_COUNT}/6 PASS"
echo "========================================================="
