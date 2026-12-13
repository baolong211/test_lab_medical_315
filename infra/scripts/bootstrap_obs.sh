#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo người dùng & chính sách leo thang 15 phút trên GoAlert, nạp Alertmanager & chờ 4 lớp sẵn sàng
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/obs.secrets.env
set +a

echo "[obs_bootstrap] 1. Chờ GoAlert sẵn sàng..."
GOALERT_READY=false
for _ in $(seq 1 40); do
  if docker run --rm --network net-a-mgmt his-tools:local curl -sf http://172.16.40.71:8081/health >/dev/null 2>&1; then
    GOALERT_READY=true
    break
  fi
  sleep 2
done
[[ "${GOALERT_READY}" == "true" ]] || { echo "[obs_bootstrap] LỖI: GoAlert không khởi động được!" >&2; exit 1; }

echo "[obs_bootstrap] 2. Khởi tạo tài khoản quản trị & người trực S1 trên GoAlert..."
DB_URL="postgres://goalert:${GOALERT_DB_PASS}@172.16.40.70:5432/goalert?sslmode=disable"
ensure_goalert_user() {
  local out rc
  set +e
  out="$(docker exec his-goalert-a /usr/bin/goalert add-user --db-url "${DB_URL}" "$@" 2>&1)"
  rc=$?
  set -e
  if [[ "${rc}" -ne 0 ]]; then
    if printf '%s' "${out}" | grep -qiE 'already exists|duplicate key'; then
      return 0
    fi
    printf '%s\n' "${out}" >&2
    exit "${rc}"
  fi
}

ensure_goalert_user --admin --user admin --email admin@his.internal --pass "${GOALERT_ADMIN_PASS}"
ensure_goalert_user --user ops_primary --email ops-primary@his.internal --pass "${GOALERT_ADMIN_PASS}"
ensure_goalert_user --admin --user ops_backup_cio --email cio@his.internal --pass "${GOALERT_ADMIN_PASS}"

echo "[obs_bootstrap] 3. Cấu hình Escalation Policy 15 phút (HIS-S1-Escalation-15m) & Prometheus Webhook..."
docker run --rm -i --network net-a-mgmt \
  -v "${PROJECT_DIR}:/workspace" \
  -e "GOALERT_ADMIN_PASS=${GOALERT_ADMIN_PASS}" \
  his-tools:local python3 - <<'PYEOF'
import json
import os
import httpx

BASE = "http://172.16.40.71:8081"
HEADERS = {"Origin": "http://localhost:8081", "Referer": "http://localhost:8081/"}

with httpx.Client(base_url=BASE, headers=HEADERS, timeout=15.0, follow_redirects=False) as c:
    r = c.post("/api/v2/identity/providers/basic?noRedirect=1", data={"username": "admin", "password": os.environ["GOALERT_ADMIN_PASS"]})
    assert r.status_code == 200, f"Đăng nhập GoAlert thất bại: {r.status_code} {r.text}"
    token = r.text.strip()
    assert token, "GoAlert không trả về session token!"
    c.headers["Authorization"] = f"Bearer {token}"
    c.cookies.set("goalert_session.2", token)

    def gql(query, variables=None):
        resp = c.post("/api/graphql", json={"query": query, "variables": variables or {}})
        assert resp.status_code == 200, f"GraphQL HTTP {resp.status_code}: {resp.text}"
        data = resp.json()
        if data.get("errors"):
            raise RuntimeError(f"GraphQL errors: {data['errors']}")
        return data["data"]

    users_data = gql("{ users(input: {first: 20}) { nodes { id name email } } }")["users"]["nodes"]
    u_primary = next((u["id"] for u in users_data if u.get("email") == "ops-primary@his.internal"), users_data[0]["id"])
    u_backup = next((u["id"] for u in users_data if u.get("email") == "cio@his.internal"), users_data[0]["id"])

    ep_list = gql("{ escalationPolicies(input: {search: \"HIS-S1-Escalation-15m\"}) { nodes { id name steps { id delayMinutes } } } }")["escalationPolicies"]["nodes"]
    ep = next((p for p in ep_list if p["name"] == "HIS-S1-Escalation-15m"), None)
    if not ep:
        ep = gql(
            "mutation($input: CreateEscalationPolicyInput!) { createEscalationPolicy(input: $input) { id name } }",
            {"input": {"name": "HIS-S1-Escalation-15m", "description": "Bao nguoi truc chinh, sau 15 phut khong ACK leo thang CIO", "repeat": 1}},
        )["createEscalationPolicy"]

        target_enum = gql('{ __type(name: "TargetType") { enumValues { name } } }')["__type"]["enumValues"]
        user_target_type = next((e["name"] for e in target_enum if e["name"].lower() == "user"), "user")
        step_fields = [f["name"] for f in gql('{ __type(name: "CreateEscalationPolicyStepInput") { inputFields { name } } }')["__type"]["inputFields"]]

        for uid in (u_primary, u_backup):
            step_in = {"escalationPolicyID": ep["id"], "delayMinutes": 15}
            if "targets" in step_fields:
                step_in["targets"] = [{"type": user_target_type, "id": uid}]
            else:
                step_in["target"] = {"type": user_target_type, "id": uid}
            gql("mutation($input: CreateEscalationPolicyStepInput!) { createEscalationPolicyStep(input: $input) { id delayMinutes } }", {"input": step_in})

    svc_list = gql("{ services(input: {search: \"HIS-PROD-S1\"}) { nodes { id name integrationKeys { id name type href } } } }")["services"]["nodes"]
    svc = next((s for s in svc_list if s["name"] == "HIS-PROD-S1"), None)
    if not svc:
        svc = gql(
            "mutation($input: CreateServiceInput!) { createService(input: $input) { id name integrationKeys { id name type href } } }",
            {"input": {"name": "HIS-PROD-S1", "description": "Dich vu HIS PROD cap do khan S1", "escalationPolicyID": ep["id"]}},
        )["createService"]

    keys = svc.get("integrationKeys") or []
    am_key = next((k for k in keys if "prometheus" in k.get("type", "").lower()), None)
    if not am_key:
        ik_enums = gql('{ __type(name: "IntegrationKeyType") { enumValues { name } } }')["__type"]["enumValues"]
        am_type = next((e["name"] for e in ik_enums if "prometheus" in e["name"].lower()), "prometheusAlertmanager")
        am_key = gql(
            "mutation($input: CreateIntegrationKeyInput!) { createIntegrationKey(input: $input) { id name type href } }",
            {"input": {"serviceID": svc["id"], "name": "Alertmanager-S1", "type": am_type}},
        )["createIntegrationKey"]

    href = am_key["href"]
    if href.startswith("/"):
        webhook_url = f"http://172.16.40.71:8081{href}"
    elif "://localhost:8081" in href:
        webhook_url = href.replace("://localhost:8081", "://172.16.40.71:8081")
    else:
        webhook_url = href

    with open("/workspace/runtime/obs/goalert.env", "w", encoding="utf-8", newline="\n") as f:
        f.write(f"GOALERT_SERVICE_ID={svc['id']}\n")
        f.write(f"GOALERT_EP_ID={ep['id']}\n")
        f.write(f"GOALERT_AM_WEBHOOK_URL={webhook_url}\n")
    print(f"[obs_bootstrap] GoAlert Service={svc['id']} EP={ep['id']} Webhook={webhook_url}")
PYEOF

echo "[obs_bootstrap] 4. Render lại Alertmanager với URL GoAlert và reload Prometheus/Alertmanager..."
bash infra/scripts/prepare_obs_configs.sh

for _ in $(seq 1 20); do
  if docker run --rm --network net-a-mgmt his-tools:local curl -sf -X POST http://172.16.40.61:9093/-/reload >/dev/null 2>&1 \
    && docker run --rm --network net-a-mgmt his-tools:local curl -sf -X POST http://172.16.40.60:9090/-/reload >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

for check in "http://172.16.40.60:9090/-/ready" "http://172.16.40.61:9093/-/ready" "http://172.16.40.67:3100/ready" "http://172.16.40.72:3000/api/health"; do
  OK=false
  for _ in $(seq 1 25); do
    if docker run --rm --network net-a-mgmt his-tools:local curl -sf "${check}" >/dev/null 2>&1; then
      OK=true
      break
    fi
    sleep 2
  done
  [[ "${OK}" == "true" ]] || { echo "[obs_bootstrap] LỖI: Endpoint ${check} chưa sẵn sàng!" >&2; exit 1; }
done

docker run --rm --network net-b-mgmt his-tools:local curl -sf http://172.16.140.50:3001/health >/dev/null \
  || { echo "[obs_bootstrap] LỖI: Site B Watchdog (172.16.140.50:3001) chưa sẵn sàng!" >&2; exit 1; }

echo "[obs_bootstrap] Hoàn tất! Prometheus, Alertmanager, Loki, GoAlert, Site B Watchdog và Grafana đã sẵn sàng."
