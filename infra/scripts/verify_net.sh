#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng toàn bộ hạ tầng lõi: OpenTofu encryption/idempotency, 4 vùng mạng, wan-router, CoreDNS, step-ca
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

LISTENER_NAME="his-verify-b-listener"
cleanup() {
  docker rm -f "${LISTENER_NAME}" >/dev/null 2>&1 || true
  docker exec his-wan-router /usr/local/bin/wan-ctl.sh restore >/dev/null 2>&1 || true
}
trap cleanup EXIT

STATE_PASS="$(tr -d '\r\n' < runtime/state.passphrase)"
STEP_PASS="$(tr -d '\r\n' < runtime/step-ca.password)"

echo "=== 1. Kiểm tra mã hóa OpenTofu state & tính idempotent ==="
grep -q '"encrypted_data"' infra/core/terraform.tfstate || fail "State file chưa được mã hóa!"
if grep -q 'his-coredns' infra/core/terraform.tfstate; then
  fail "Phát hiện dữ liệu plaintext trong terraform.tfstate!"
fi
PLAN_OUT="$(docker run --rm \
  -v "${PROJECT_DIR}:/workspace" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -w /workspace \
  -e "TF_VAR_host_project_dir=${PROJECT_DIR}" \
  -e "TF_VAR_state_passphrase=${STATE_PASS}" \
  -e "TF_VAR_step_ca_password=${STEP_PASS}" \
  his-tools:local \
  tofu -chdir=/workspace/infra/core plan -detailed-exitcode 2>&1)" || {
  echo "${PLAN_OUT}" >&2
  fail "OpenTofu plan báo có thay đổi ngoài ý muốn (không idempotent)!"
}
pass "OpenTofu state đã mã hóa AES-GCM và chạy lại idempotent (0 changes)."

echo "=== 2. Kiểm tra vùng Dữ liệu (net-a-data) bị chặn ra Internet ==="
if docker run --rm --network net-a-data his-tools:local \
  bash -c 'ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || curl -sf --max-time 2 https://1.1.1.1 >/dev/null 2>&1'; then
  fail "Container trong net-a-data vẫn ra được Internet!"
fi
pass "Vùng Dữ liệu net-a-data bị cô lập hoàn toàn khỏi Internet."

echo "=== 3. Kiểm tra tường lửa wan-router và cắt/nối kết nối giữa Site A <-> Site B ==="
docker rm -f "${LISTENER_NAME}" >/dev/null 2>&1 || true
docker run -d --rm --name "${LISTENER_NAME}" --network net-b-data --ip 172.16.130.100 \
  his-tools:local python3 -c '
import socket, threading, time
def serve(port):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", port))
    s.listen(16)
    while True:
        c, _ = s.accept()
        c.sendall(b"OK\n")
        c.close()
for p in (5432, 22):
    threading.Thread(target=serve, args=(p,), daemon=True).start()
time.sleep(120)
' >/dev/null
sleep 1

probe_port() {
  local port="$1"
  docker run --rm --network net-a-data his-tools:local \
    python3 -c "import socket; s=socket.create_connection(('172.16.30.254', ${port}), timeout=2); data=s.recv(16); s.close(); assert b'OK' in data" >/dev/null 2>&1
}

probe_port 5432 || fail "Không kết nối được cổng hợp lệ 5432 từ Site A sang Site B qua wan-router!"
if probe_port 22; then
  fail "Cổng bị cấm (22) vẫn xuyên qua được wan-router!"
fi
pass "wan-router cho phép đúng cổng 5432 và chặn cổng không hợp lệ (22)."

docker exec his-wan-router /usr/local/bin/wan-ctl.sh cut >/dev/null
if probe_port 5432; then
  fail "Sau khi chạy wan-cut mà cổng 5432 vẫn thông!"
fi
docker exec his-wan-router /usr/local/bin/wan-ctl.sh restore >/dev/null
probe_port 5432 || fail "Sau khi chạy wan-restore mà cổng 5432 không thông lại!"
pass "Cắt mạng (wan-cut) đứt tức thì và khôi phục (wan-restore) thông lại ngay."

echo "=== 4. Kiểm tra CoreDNS (TTL 10s, chuyển đổi his.internal Site A <-> Site B) ==="
IP_A="$(docker run --rm --network net-a-dmz his-tools:local dig @172.16.10.53 his.internal +short | tr -d '\r\n')"
[[ "${IP_A}" == "172.16.10.100" ]] || fail "CoreDNS trả về '${IP_A}', kỳ vọng '172.16.10.100'."

bash infra/scripts/switch_dns.sh b >/dev/null
sleep 3
IP_B="$(docker run --rm --network net-a-dmz his-tools:local dig @172.16.10.53 his.internal +short | tr -d '\r\n')"
[[ "${IP_B}" == "172.16.110.100" ]] || fail "Sau switch_dns b, CoreDNS trả về '${IP_B}', kỳ vọng '172.16.110.100'."

bash infra/scripts/switch_dns.sh a >/dev/null
sleep 3
IP_A2="$(docker run --rm --network net-a-dmz his-tools:local dig @172.16.10.53 his.internal +short | tr -d '\r\n')"
[[ "${IP_A2}" == "172.16.10.100" ]] || fail "Sau switch_dns a, CoreDNS trả về '${IP_A2}', kỳ vọng '172.16.10.100'."
pass "CoreDNS phân giải his.internal chính xác và chuyển site A <-> B trong vài giây."

echo "=== 5. Kiểm tra step-ca ACME PKI & cấp phát thử chứng chỉ TLS ==="
for _ in $(seq 1 20); do
  if docker run --rm --network net-a-mgmt his-tools:local curl -skf https://172.16.40.10:9000/health | grep -q '"ok"'; then
    break
  fi
  sleep 2
done
docker run --rm --network net-a-mgmt his-tools:local curl -skf https://172.16.40.10:9000/health | grep -q '"ok"' \
  || fail "step-ca không phản hồi khỏe mạnh ở https://172.16.40.10:9000/health."

ROOT_FP="$(docker exec his-step-ca step certificate fingerprint /home/step/certs/root_ca.crt | tr -d '\r\n')"
CERT_INFO="$(docker run --rm --network net-a-mgmt -v "${PROJECT_DIR}:/workspace" -w /workspace his-tools:local \
  bash -c "set -e
    step ca root /tmp/root_ca.crt --ca-url https://172.16.40.10:9000 --fingerprint '${ROOT_FP}' --force >/dev/null
    step ca certificate his.internal /tmp/test.crt /tmp/test.key \
      --ca-url https://172.16.40.10:9000 --root /tmp/root_ca.crt \
      --provisioner admin --provisioner-password-file /workspace/runtime/step-ca.password --force >/dev/null
    openssl x509 -in /tmp/test.crt -noout -issuer -ext subjectAltName
    rm -f /tmp/root_ca.crt /tmp/test.crt /tmp/test.key
  ")"
echo "${CERT_INFO}" | grep -q "HIS Internal CA" || fail "Issuer không khớp HIS Internal CA: ${CERT_INFO}"
echo "${CERT_INFO}" | grep -q "DNS:his.internal" || fail "SAN không chứa DNS:his.internal: ${CERT_INFO}"
pass "step-ca khỏe mạnh và cấp phát thành công chứng chỉ TLS cho his.internal."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG HẠ TẦNG MẠNG LÕI: ${PASS_COUNT}/6 PASS"
echo "========================================================="
