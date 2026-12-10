#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng Cổng Web HA + WAF + 4 môi trường:
# - Phép thử #8a: nmap quét cổng từ ngoài DMZ -> chỉ mở duy nhất 443
# - Phép thử #8b: TLS, HSTS, Security Headers, WAF chặn SQLi/XSS (403)
# - E2E Smoke test trên cả 4 môi trường (PROD, DEV, QC, STAG) qua HTTPS + CoreDNS
# - Phép thử #8c: Giới hạn tần suất /login chống dò mật khẩu (429)
# - Phép thử #2: Tắt 1 máy App + 1 máy Gateway -> người dùng không thấy lỗi

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
# shellcheck disable=SC1091
source runtime/envs.secrets.env
set +a

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
  docker start his-app-a1 his-gw-a1 >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== 1. Phép thử #8a: Quét cổng từ ngoài vào VIP 172.16.10.100 ==="
NMAP_OUT="$(docker run --rm --network net-a-dmz his-tools:local \
  nmap -Pn -n -p 22,80,443,3000,5432,8200,9000 172.16.10.100)"
echo "${NMAP_OUT}" | grep -E "PORT|tcp"
echo "${NMAP_OUT}" | grep -qE "^443/tcp\s+open" || fail "Cổng 443 không mở trên VIP 172.16.10.100!"
if echo "${NMAP_OUT}" | grep -E "^(22|80|3000|5432|8200|9000)/tcp\s+open"; then
  fail "Phát hiện cổng khác 443 bị mở ra ngoài DMZ!"
fi
pass "Phép thử #8a PASS: Chỉ duy nhất cổng 443/tcp mở ra ngoài."

echo "=== 2. Phép thử #8b: Kiểm tra HSTS, Security Headers và WAF chặn SQLi / XSS ==="
HEADERS="$(docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
  curl -sSD - -o /dev/null --cacert /workspace/runtime/certs/root_ca.crt https://his.internal/login)"
for h in "strict-transport-security:" "x-frame-options: DENY" "x-content-type-options: nosniff" "content-security-policy:"; do
  echo "${HEADERS}" | grep -qi "${h}" || fail "Thiếu header bảo mật: ${h}"
done

SQLI_CODE="$(docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
  curl -s -o /dev/null -w '%{http_code}' --cacert /workspace/runtime/certs/root_ca.crt \
  'https://his.internal/orders?id=1%20OR%201=1--')"
[[ "${SQLI_CODE}" == "403" ]] || fail "WAF không chặn SQL Injection (HTTP ${SQLI_CODE}, kỳ vọng 403)!"

XSS_CODE="$(docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
  curl -s -o /dev/null -w '%{http_code}' --cacert /workspace/runtime/certs/root_ca.crt \
  'https://his.internal/login?q=%3Cscript%3Ealert(1)%3C/script%3E')"
[[ "${XSS_CODE}" == "403" ]] || fail "WAF không chặn XSS (HTTP ${XSS_CODE}, kỳ vọng 403)!"
pass "Phép thử #8b PASS: Đủ HSTS/Security Headers, WAF chặn SQLi (${SQLI_CODE}) và XSS (${XSS_CODE})."

echo "=== 3. Kiểm tra E2E Smoke qua HTTPS trên đủ 4 môi trường (PROD, DEV, QC, STAG) ==="
run_smoke() {
  local url="$1" user="$2" pass_val="$3"
  docker run --rm --network net-a-dmz --dns 172.16.10.53 \
    -v "${PROJECT_DIR}:/workspace:ro" -w /workspace \
    -e "BASE_URL=${url}" \
    -e "SMOKE_USER=${user}" \
    -e "SMOKE_PASS=${pass_val}" \
    -e "CA_CERT_PATH=/workspace/runtime/certs/root_ca.crt" \
    his-tools:local pytest -q -p no:cacheprovider app/tests/e2e_smoke.py
}

run_smoke "https://his.internal"      "doctor1" "${SEED_STAFF_PASS}"
run_smoke "https://dev.his.internal"  "doctor1" "${DEV_SEED_STAFF_PASS}"
run_smoke "https://qc.his.internal"   "qc"      "${QC_SEED_QC_PASS}"
run_smoke "https://stag.his.internal" "doctor1" "${STAG_SEED_STAFF_PASS}"
pass "E2E Smoke PASS qua HTTPS (TLS thật từ step-ca) trên cả 4 môi trường PROD / DEV / QC / STAG."

echo "=== 4. Phép thử #8c: Kiểm tra giới hạn tần suất /login chặn dò mật khẩu ==="
RATE_CODES="$(docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}:/workspace:ro" his-tools:local \
  bash -c 'for i in $(seq 1 10); do curl -s -o /dev/null -w "%{http_code} " --cacert /workspace/runtime/certs/root_ca.crt -X POST -H "Content-Type: application/json" -d "{\"username\":\"admin\",\"password\":\"wrong\"}" https://his.internal/login; done')"
echo "Mã phản hồi 10 lần dò mật khẩu liên tiếp: ${RATE_CODES}"
echo "${RATE_CODES}" | grep -q "429" || fail "Không thấy mã 429 khi dò mật khẩu liên tiếp vào /login!"
pass "Phép thử #8c PASS: Đã chặn dò mật khẩu bằng HTTP 429."

echo "=== 5. Phép thử #2: Tắt 1 máy App (his-app-a1) và 1 máy Gateway (his-gw-a1) ==="
docker run --rm -i --network net-a-dmz --dns 172.16.10.53 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "${PROJECT_DIR}:/workspace:ro" \
  his-tools:local python3 - <<'PYEOF'
import subprocess, time
import httpx

ca = "/workspace/runtime/certs/root_ca.crt"

def check_burst(label, count=10, pause=0.4):
    errors = []
    with httpx.Client(base_url="https://his.internal", verify=ca, timeout=3.0) as c:
        for idx in range(count):
            try:
                r = c.get("/health")
                if r.status_code != 200:
                    errors.append(f"#{idx}: HTTP {r.status_code}")
            except Exception as exc:
                errors.append(f"#{idx}: {exc}")
            time.sleep(pause)
    assert not errors, f"[{label}] Có lỗi người dùng thấy: {errors}"
    print(f"[{label}] {count}/{count} request thành công (200 OK), 0 lỗi.")

# 1) Tắt 1 máy App (his-app-a1)
subprocess.run(["curl", "-sf", "--unix-socket", "/var/run/docker.sock", "-X", "POST", "http://localhost/containers/his-app-a1/kill"], check=True)
check_burst("Sau khi tắt his-app-a1", count=10, pause=0.3)

# 2) Tắt luôn Gateway chính (his-gw-a1) -> Keepalived chuyển VIP sang his-gw-a2
subprocess.run(["curl", "-sf", "--unix-socket", "/var/run/docker.sock", "-X", "POST", "http://localhost/containers/his-gw-a1/kill"], check=True)
# Đợi Keepalived advert_int (1-3s) chuyển VIP sang his-gw-a2
deadline = time.monotonic() + 8.0
while time.monotonic() < deadline:
    try:
        r = httpx.get("https://his.internal/health", verify=ca, timeout=1.5)
        if r.status_code == 200:
            break
    except Exception:
        pass
    time.sleep(0.3)

check_burst("Sau khi tắt cả his-app-a1 + his-gw-a1", count=10, pause=0.3)
PYEOF

docker start his-app-a1 his-gw-a1 >/dev/null
pass "Phép thử #2 PASS: Tắt 1 App + 1 Gateway, người dùng vẫn 100% thành công (0 lỗi)."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG WEB GATEWAY WAF & 4 MÔI TRƯỜNG: ${PASS_COUNT}/5 PASS"
echo "========================================================="
