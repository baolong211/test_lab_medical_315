#!/usr/bin/env bash
set -euo pipefail

# Cấp phát chứng chỉ TLS nội bộ (90 ngày) từ step-ca cho PostgreSQL verify-full và Web Gateway
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CERT_DIR="${PROJECT_DIR}/runtime/certs"
mkdir -p "${CERT_DIR}"

wait_stepca() {
  for _ in $(seq 1 30); do
    if docker run --rm --network net-a-mgmt his-tools:local curl -skf https://172.16.40.10:9000/health | grep -q '"ok"'; then
      return 0
    fi
    sleep 2
  done
  echo "[issue_certs] LỖI: his-step-ca không sẵn sàng." >&2
  exit 1
}

wait_stepca

# Cấu hình thời hạn tối đa 2200h (lớn hơn 2160h1m do step-cli lùi not-before 1 phút) cho cả authority lẫn provisioners
PATCHED="$(docker run --rm -i -v his_step_ca_data:/home/step his-tools:local python3 - <<'PYEOF'
import json, pathlib
p = pathlib.Path("/home/step/config/ca.json")
cfg = json.loads(p.read_text(encoding="utf-8"))
auth = cfg.setdefault("authority", {})
changed = False

def ensure_claims(obj):
    global changed
    c = obj.setdefault("claims", {})
    if c.get("maxTLSCertDuration") != "2200h" or c.get("defaultTLSCertDuration") != "2160h":
        c["maxTLSCertDuration"] = "2200h"
        c["defaultTLSCertDuration"] = "2160h"
        changed = True

ensure_claims(auth)
for prov in auth.get("provisioners", []):
    ensure_claims(prov)

if changed:
    p.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
    print("CHANGED")
else:
    print("OK")
PYEOF
)"

if [[ "${PATCHED}" == "CHANGED" ]]; then
  echo "[issue_certs] Cập nhật maxTLSCertDuration=2200h cho step-ca và khởi động lại..."
  docker restart his-step-ca >/dev/null
  wait_stepca
fi

ROOT_FP="$(docker exec his-step-ca step certificate fingerprint /home/step/certs/root_ca.crt | tr -d '\r\n')"

docker run --rm --network net-a-mgmt -v "${PROJECT_DIR}:/workspace" -w /workspace his-tools:local \
  bash -c "set -e
    if [[ ! -f /workspace/runtime/certs/root_ca.crt ]]; then
      step ca root /workspace/runtime/certs/root_ca.crt \
        --ca-url https://172.16.40.10:9000 --fingerprint '${ROOT_FP}' --force
    fi

    if [[ ! -f /workspace/runtime/certs/pg-prod.crt || ! -f /workspace/runtime/certs/pg-prod.key ]]; then
      step ca certificate db-prod.internal \
        /workspace/runtime/certs/pg-prod.crt /workspace/runtime/certs/pg-prod.key \
        --san db-prod.internal --san 172.16.20.100 --san 172.16.30.100 \
        --san his-pg-a1 --san his-pg-a2 --san his-pg-a3 \
        --san 172.16.30.21 --san 172.16.30.22 --san 172.16.30.23 \
        --san his-pg-b1 --san his-pg-b2 \
        --san 172.16.120.100 --san 172.16.130.100 \
        --san 172.16.130.21 --san 172.16.130.22 \
        --san 172.16.51.21 --san 172.16.51.100 \
        --san 172.16.52.21 --san 172.16.52.100 \
        --san 172.16.53.21 --san 172.16.53.100 \
        --not-after=2160h \
        --ca-url https://172.16.40.10:9000 --root /workspace/runtime/certs/root_ca.crt \
        --provisioner admin --provisioner-password-file /workspace/runtime/step-ca.password --force
      echo '[issue_certs] Đã cấp chứng chỉ TLS cho cụm PostgreSQL (pg-prod).'
    fi

    if [[ ! -f /workspace/runtime/certs/his-web.crt || ! -f /workspace/runtime/certs/his-web.key ]]; then
      step ca certificate his.internal \
        /workspace/runtime/certs/his-web.crt /workspace/runtime/certs/his-web.key \
        --san his.internal --san dev.his.internal --san qc.his.internal --san stag.his.internal \
        --san 172.16.10.100 --san 172.16.110.100 \
        --not-after=2160h \
        --ca-url https://172.16.40.10:9000 --root /workspace/runtime/certs/root_ca.crt \
        --provisioner admin --provisioner-password-file /workspace/runtime/step-ca.password --force
      echo '[issue_certs] Đã cấp chứng chỉ TLS cho cổng Web Gateway (his-web).'
    fi
    chmod 0755 /workspace/runtime/certs
    chmod 0644 /workspace/runtime/certs/*.crt
    chmod 0600 /workspace/runtime/certs/*.key
  "
