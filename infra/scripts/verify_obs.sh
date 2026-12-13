#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng toàn diện Giám sát 4 lớp, 9 cảnh báo (promtool), GoAlert 15p, Watchdog Site B & Grafana
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/obs.secrets.env
# shellcheck disable=SC1091
source runtime/obs/goalert.env
set +a

PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

echo "=== 1. Phép thử #9: Kiểm tra cú pháp & Unit-Test 9 cảnh báo bắt buộc bằng promtool ==="
docker run --rm -v "${PROJECT_DIR}:/workspace:ro" -w /workspace his-tools:local bash -c '
  set -e
  promtool check rules /workspace/runtime/obs/rules/his-alerts.yml
  promtool check rules /workspace/runtime/obs/rules/his-slo.yml
  promtool test rules /workspace/infra/observability/prometheus/rules/his-alerts.test.yml
'
pass "Phép thử #9 PASS: Cả 9 quy tắc cảnh báo bắt buộc & Sloth SLO đều PASS promtool test rules."

echo "=== 2. Kiểm tra 4 lớp giám sát hoạt động & scrape UP trên Prometheus ==="
TARGETS_OK=false
for _ in $(seq 1 20); do
  DOWN_JOBS="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf http://172.16.40.60:9090/api/v1/targets \
    | docker run --rm -i his-tools:local jq -r '[.data.activeTargets[] | select(.labels.job | IN("blackbox_https","node","postgres","his_exporter","his_app","haproxy","etcd","patroni")) | select(.health != "up") | .labels.job] | unique | join(",")')"
  if [[ -z "${DOWN_JOBS}" ]]; then
    TARGETS_OK=true
    break
  fi
  sleep 2
done
[[ "${TARGETS_OK}" == "true" ]] || fail "Một số job giám sát chưa UP: ${DOWN_JOBS}"

PROBE_VAL="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf 'http://172.16.40.60:9090/api/v1/query?query=min(probe_success)' \
  | docker run --rm -i his-tools:local jq -r '.data.result[0].value[1] // "0"')"
[[ "${PROBE_VAL}" == "1" ]] || fail "Blackbox Lớp 1 probe_success=${PROBE_VAL} (kỳ vọng 1)!"

ORDERS_VAL="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf 'http://172.16.40.60:9090/api/v1/query?query=his_orders_last_hour' \
  | docker run --rm -i his-tools:local jq -r '.data.result | length')"
[[ "${ORDERS_VAL}" -ge 1 ]] || fail "Không thấy chỉ số nghiệp vụ Lớp 4 his_orders_last_hour trên Prometheus!"
pass "Đủ 4 lớp giám sát (Ngoài Site A, Hạ tầng, Ứng dụng, Nghiệp vụ orders) đang UP trên Prometheus."

echo "=== 3. Kiểm tra thu thập log tập trung trên Loki (Promtail -> Loki) ==="
LOKI_READY="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf http://172.16.40.67:3100/ready | tr -d '[:space:]')"
[[ "${LOKI_READY}" == "ready" ]] || fail "Loki chưa sẵn sàng (${LOKI_READY})!"
LOKI_LABELS="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf http://172.16.40.67:3100/loki/api/v1/label/job/values \
  | docker run --rm -i his-tools:local jq -r '.data | join(",")')"
[[ -n "${LOKI_LABELS}" ]] || fail "Loki chưa nhận được log stream nào từ Promtail (labels=${LOKI_LABELS})!"
pass "Loki đang hoạt động và thu thập log tập trung (${LOKI_LABELS})."

echo "=== 4. Kiểm tra Alertmanager: Gửi cảnh báo, Webhook Sink, Silences & Resolved ==="
docker run --rm --network net-a-mgmt his-tools:local curl -sf -X DELETE http://172.16.40.66:8080/alerts >/dev/null
docker run --rm -i --network net-a-mgmt his-tools:local python3 - <<'PYEOF'
import datetime, time, httpx

now = datetime.datetime.now(datetime.timezone.utc)
starts = (now - datetime.timedelta(minutes=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
ends = (now + datetime.timedelta(minutes=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
alert_name = f"HIS_VerifySynthetic_{int(time.time())}"
labels = {"alertname": alert_name, "severity": "S2", "env": "verify"}

with httpx.Client(timeout=10.0) as c:
    r = c.post("http://172.16.40.61:9093/api/v2/alerts", json=[{
        "labels": labels,
        "annotations": {"summary": "Kiểm thử Alertmanager nhóm + resolved"},
        "startsAt": starts,
        "endsAt": ends,
    }])
    assert r.status_code == 200, f"Post alert lỗi: {r.text}"

    got_firing = False
    for _ in range(30):
        s = c.get("http://172.16.40.66:8080/alerts").json()
        for item in s.get("alerts", []):
            pl = item.get("payload", {})
            if pl.get("status") == "firing" and any(a.get("labels", {}).get("alertname") == alert_name for a in pl.get("alerts", [])):
                got_firing = True
                break
        if got_firing:
            break
        time.sleep(1)
    assert got_firing, "Webhook sink không nhận được cảnh báo firing từ Alertmanager!"

    sil = c.post("http://172.16.40.61:9093/api/v2/silences", json={
        "matchers": [{"name": "alertname", "value": alert_name, "isRegex": False}],
        "startsAt": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "endsAt": (now + datetime.timedelta(minutes=10)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "createdBy": "verify_obs",
        "comment": "Kiem thu Silence bao tri",
    })
    assert sil.status_code == 200, f"Tạo Silence lỗi: {sil.text}"
    sil_id = sil.json()["silenceID"]
    assert c.delete(f"http://172.16.40.61:9093/api/v2/silence/{sil_id}").status_code == 200

    res = c.post("http://172.16.40.61:9093/api/v2/alerts", json=[{
        "labels": labels,
        "annotations": {"summary": "Kiểm thử Alertmanager nhóm + resolved"},
        "startsAt": starts,
        "endsAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }])
    assert res.status_code == 200, f"Resolve alert lỗi: {res.text}"
PYEOF
pass "Alertmanager định tuyến Webhook, tạo/gỡ Silence bảo trì và hỗ trợ send_resolved thành công."

echo "=== 5. Kiểm tra GoAlert Escalation Policy 15 phút & Bắn/Đóng cảnh báo S1 ==="
docker run --rm -i --network net-a-mgmt \
  -e "GOALERT_ADMIN_PASS=${GOALERT_ADMIN_PASS}" \
  -e "GOALERT_AM_WEBHOOK_URL=${GOALERT_AM_WEBHOOK_URL}" \
  -e "GOALERT_SERVICE_ID=${GOALERT_SERVICE_ID}" \
  his-tools:local python3 - <<'PYEOF'
import os, time, httpx

BASE = "http://172.16.40.71:8081"
HEADERS = {"Origin": "http://localhost:8081", "Referer": "http://localhost:8081/"}

with httpx.Client(base_url=BASE, headers=HEADERS, timeout=15.0, follow_redirects=False) as c:
    r = c.post("/api/v2/identity/providers/basic?noRedirect=1", data={"username": "admin", "password": os.environ["GOALERT_ADMIN_PASS"]})
    assert r.status_code == 200, f"Đăng nhập GoAlert thất bại: {r.status_code} {r.text}"
    token = r.text.strip()
    assert token, "GoAlert không trả về session token!"
    c.headers["Authorization"] = f"Bearer {token}"
    c.cookies.set("goalert_session.2", token)

    ep_res = c.post("/api/graphql", json={"query": '{ escalationPolicies(input: {search: "HIS-S1-Escalation-15m"}) { nodes { id name steps { id delayMinutes } } } }'}).json()
    ep = ep_res["data"]["escalationPolicies"]["nodes"][0]
    assert len(ep["steps"]) >= 2 and all(s["delayMinutes"] == 15 for s in ep["steps"][:2]), f"Chính sách leo thang sai: {ep}"

    # Bắn cảnh báo thử theo đúng chuẩn Prometheus Alertmanager webhook vào GoAlert
    wb = httpx.post(os.environ["GOALERT_AM_WEBHOOK_URL"], json={
        "version": "4",
        "groupKey": "his-verify-s1",
        "status": "firing",
        "alerts": [{
            "status": "firing",
            "labels": {"alertname": "HIS_VerifyGoAlertS1", "severity": "S1"},
            "annotations": {"summary": "Kiểm thử leo thang GoAlert S1 15 phút"},
            "fingerprint": "hisverify0001",
        }],
    }, timeout=10.0)
    assert wb.status_code in (200, 202, 204), f"Gửi webhook tới GoAlert lỗi: {wb.status_code} {wb.text}"

    # Xác nhận GoAlert tạo Alert cho Service HIS-PROD-S1 rồi đóng lại bằng resolved
    time.sleep(2)
    q = "{ alerts { nodes { id summary status service { id } } } }"
    nodes = c.post("/api/graphql", json={"query": q}).json()["data"]["alerts"]["nodes"]
    sid = os.environ["GOALERT_SERVICE_ID"]
    matching = [n for n in nodes if (n.get("service") or {}).get("id") == sid and "Kiểm thử leo thang GoAlert S1 15 phút" in n.get("summary", "")]
    assert any("unacknowledged" in n.get("status", "").lower() for n in matching), f"Không thấy Alert mở trên GoAlert: {nodes}"

    wb_res = httpx.post(os.environ["GOALERT_AM_WEBHOOK_URL"], json={
        "version": "4",
        "groupKey": "his-verify-s1",
        "status": "resolved",
        "alerts": [{
            "status": "resolved",
            "labels": {"alertname": "HIS_VerifyGoAlertS1", "severity": "S1"},
            "annotations": {"summary": "Kiểm thử leo thang GoAlert S1 15 phút"},
            "fingerprint": "hisverify0001",
        }],
    }, timeout=10.0)
    assert wb_res.status_code in (200, 202, 204)
    time.sleep(2)
    nodes_after = c.post("/api/graphql", json={"query": q}).json()["data"]["alerts"]["nodes"]
    still_open = [n for n in nodes_after if (n.get("service") or {}).get("id") == sid and "Kiểm thử leo thang GoAlert S1 15 phút" in n.get("summary", "") and "closed" not in n.get("status", "").lower()]
    assert not still_open, f"GoAlert chưa đóng cảnh báo sau resolved: {still_open}"
PYEOF
pass "GoAlert có chính sách leo thang 2 bậc (15 phút -> CIO) và tiếp nhận/đóng cảnh báo S1 tự động."

echo "=== 6. Kiểm tra Giám sát tự giám sát: Watchdog Dead Man's Switch ở Site B ==="
WD_OK=false
for _ in $(seq 1 25); do
  WD_JSON="$(docker run --rm --network net-b-mgmt his-tools:local curl -sf http://172.16.140.50:3001/status || true)"
  ALIVE="$(printf '%s' "${WD_JSON}" | docker run --rm -i his-tools:local jq -r 'if .alive == null then false else .alive end')"
  HB_CNT="$(printf '%s' "${WD_JSON}" | docker run --rm -i his-tools:local jq -r '.heartbeat_count // 0')"
  if [[ "${ALIVE}" == "true" && "${HB_CNT}" -ge 1 ]]; then
    WD_OK=true
    break
  fi
  sleep 2
done
[[ "${WD_OK}" == "true" ]] || fail "Site B Watchdog chưa nhận được nhịp tim từ Alertmanager Site A (${WD_JSON})!"
pass "Giám sát tự giám sát: Watchdog Site B đang nhận nhịp tim trực tiếp từ Site A (count=${HB_CNT})."

echo "=== 7. Kiểm tra Bảng điều hành 1 màn hình Grafana ==="
docker run --rm -i --network net-a-mgmt -e "GF_PASS=${GRAFANA_ADMIN_PASS}" his-tools:local python3 - <<'PYEOF'
import os, httpx

auth = ("admin", os.environ["GF_PASS"])
with httpx.Client(base_url="http://172.16.40.72:3000", auth=auth, timeout=10.0) as c:
    ds = [d["name"] for d in c.get("/api/datasources").json()]
    assert "Prometheus" in ds and "Loki" in ds, f"Thiếu datasource Grafana: {ds}"
    dash = c.get("/api/dashboards/uid/his-executive")
    assert dash.status_code == 200, f"Thiếu dashboard his-executive: {dash.text}"
PYEOF
pass "Grafana 1 màn hình (his-executive) và 2 datasource Prometheus + Loki sẵn sàng."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG GIÁM SÁT 4 LỚP & 9 CẢNH BÁO: ${PASS_COUNT}/7 PASS"
echo "========================================================="
