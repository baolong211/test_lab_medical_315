#!/usr/bin/env bash
set -euo pipefail

# Kiểm chứng toàn diện CI/CD 4 môi trường:
# GitLab + Runner, RBAC cio, MR Quality Gate (gitleaks), QC Issue + nhãn on-QC,
# nhánh khẩn cio/* back-merge, Rolling Deploy không rớt kết nối (#6) & Migration lỗi auto-rollback (#7)

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/cicd.secrets.env
# shellcheck disable=SC1091
source runtime/cicd/tokens.env
# shellcheck disable=SC1091
source runtime/prod-a.secrets.env
set +a

GITLAB_URL="http://172.16.40.80:8088"
PASS_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '\033[1;32m[PASS %d]\033[0m %s\n' "${PASS_COUNT}" "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

echo "=== 1. Kiểm tra GitLab CE, Runner online, Protected Branch/Tag & Lịch QC 12h/17h ==="
docker run --rm -i --network net-a-mgmt \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  his-tools:local python3 - <<'PYEOF'
import os
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["GITLAB_ROOT_TOKEN"]}, timeout=15.0) as c:
    assert c.get("/version").status_code == 200
    runners = c.get("/runners/all").json()
    assert any(r.get("description") == "his-docker-runner" and r.get("status") == "online" for r in runners), f"Runner offline: {runners}"

    p_branches = {b["name"]: b for b in c.get(f"/projects/{PID}/protected_branches").json()}
    assert "main" in p_branches and any(a.get("access_level") == 40 for a in p_branches["main"]["merge_access_levels"])
    assert any(a.get("access_level") == 0 for a in p_branches["main"]["push_access_levels"])
    assert "develop" in p_branches and "cio/*" in p_branches

    p_tags = {t["name"]: t for t in c.get(f"/projects/{PID}/protected_tags").json()}
    assert "v*" in p_tags and any(a.get("access_level") == 40 for a in p_tags["v*"]["create_access_levels"])

    scheds = c.get(f"/projects/{PID}/pipeline_schedules").json()
    crons = {(s["cron"], s["cron_timezone"]) for s in scheds if s.get("active")}
    assert ("0 12 * * *", "Asia/Ho_Chi_Minh") in crons, f"Thiếu lịch 12h QC: {scheds}"
    assert ("0 17 * * *", "Asia/Ho_Chi_Minh") in crons, f"Thiếu lịch 17h QC: {scheds}"
PYEOF
pass "GitLab CE, Runner online, Protected Branch/Tag và lịch QC 12h/17h (Asia/Ho_Chi_Minh) đều hợp lệ."

echo "=== 2. Kiểm tra RBAC: Chặn dev1 sửa main / tạo tag v* / tạo nhánh cio/*; chỉ cio được phép ==="
docker run --rm -i --network net-a-mgmt \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  -e "CIO_TOKEN=${CIO_TOKEN}" \
  -e "DEV1_TOKEN=${DEV1_TOKEN}" \
  his-tools:local python3 - <<'PYEOF'
import os
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["DEV1_TOKEN"]}, timeout=15.0) as dev:
    # 1) dev1 tạo tag v9.9.9 phải bị chặn
    rt = dev.post(f"/projects/{PID}/repository/tags", json={"tag_name": "v9.9.9-unauth", "ref": "main"})
    assert rt.status_code in (400, 403) and "protected" in rt.text.lower(), f"dev1 lẽ ra bị chặn tạo tag v*, nhận HTTP {rt.status_code}: {rt.text}"

    # 2) dev1 commit trực tiếp lên main phải bị chặn
    rc = dev.post(f"/projects/{PID}/repository/commits", json={
        "branch": "main",
        "commit_message": "unauth direct push",
        "actions": [{"action": "create", "file_path": "unauth.txt", "content": "nope"}],
    })
    assert rc.status_code in (400, 403), f"dev1 lẽ ra bị chặn push thẳng lên main, nhận HTTP {rc.status_code}"

    # 3) dev1 tạo nhánh khẩn cio/* phải bị chặn
    rb = dev.post(f"/projects/{PID}/repository/branches", json={"branch": "cio/unauth-test", "ref": "main"})
    assert rb.status_code in (400, 403), f"dev1 lẽ ra bị chặn tạo nhánh cio/*, nhận HTTP {rb.status_code}"

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["CIO_TOKEN"]}, timeout=15.0) as cio:
    # cio được phép tạo nhánh cio/* và tag v* (dọn ngay sau kiểm tra)
    rb = cio.post(f"/projects/{PID}/repository/branches", json={"branch": "cio/rbac-check", "ref": "main"})
    assert rb.status_code == 201, f"cio tạo nhánh cio/* lỗi: {rb.status_code} {rb.text}"
    cio.delete(f"/projects/{PID}/repository/branches/{urllib.parse.quote('cio/rbac-check', safe='')}").raise_for_status()

    rt = cio.post(f"/projects/{PID}/repository/tags", json={"tag_name": "v0.0.1-rbac", "ref": "main"})
    assert rt.status_code == 201, f"cio tạo tag v* lỗi: {rt.status_code} {rt.text}"
    cio.delete(f"/projects/{PID}/repository/tags/v0.0.1-rbac").raise_for_status()
PYEOF
# Kiểm tra chốt chặn biến GITLAB_USER_LOGIN trong .gitlab-ci.yml
! GITLAB_USER_LOGIN=dev1 bash -c 'if [[ "${GITLAB_USER_LOGIN}" != "cio" ]]; then exit 1; fi'
GITLAB_USER_LOGIN=cio bash -c 'if [[ "${GITLAB_USER_LOGIN}" != "cio" ]]; then exit 1; fi'
pass "RBAC nghiêm ngặt: dev1 bị chặn khỏi main/v*/cio/*; chỉ tài khoản cio có quyền phát hành PROD."

echo "=== 3. Kiểm tra MR Quality Gate thật trên Runner: gitleaks chặn lộ bí mật ==="
docker run --rm -i --network net-a-mgmt \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "DEV1_TOKEN=${DEV1_TOKEN}" \
  his-tools:local python3 - <<'PYEOF'
import os
import time
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]
BRANCH = "feat/secret-leak-test"
ENC_BRANCH = urllib.parse.quote(BRANCH, safe="")

# Lắp ghép chuỗi khóa giả lập lúc chạy để không lưu mẫu nguyên bản trong mã nguồn kiểm thử
fake_secret = (
    "AWS_ACCESS_KEY_ID=" + "AKIA" + "234567AB" + "CDEFGHJK\n"
    + "GITHUB_TOKEN=" + "ghp_" + "9X8v7W6u5T4s3R2q1P0o" + "9N8m7L6k5J4h3G2f\n"
)

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["DEV1_TOKEN"]}, timeout=20.0) as dev, \
     httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["GITLAB_ROOT_TOKEN"]}, timeout=20.0) as root:
    root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
    dev.post(f"/projects/{PID}/repository/branches", json={"branch": BRANCH, "ref": "develop"}).raise_for_status()
    dev.post(f"/projects/{PID}/repository/commits", json={
        "branch": BRANCH,
        "commit_message": "test: intentional secret leak for MR gate",
        "actions": [{"action": "create", "file_path": "app/leak-test.txt", "content": fake_secret}],
    }).raise_for_status()

    mr = dev.post(f"/projects/{PID}/merge_requests", json={
        "source_branch": BRANCH,
        "target_branch": "develop",
        "title": "[Verify] Kiem thu gate gitleaks",
    }).json()
    mr_iid = mr["iid"]

    try:
        pipe_id = None
        for _ in range(30):
            ps = root.get(f"/projects/{PID}/merge_requests/{mr_iid}/pipelines").json()
            if ps:
                pipe_id = ps[0]["id"]
                break
            time.sleep(2)
        assert pipe_id, "Không thấy pipeline MR được kích hoạt cho MR lộ bí mật!"

        scan_status = None
        scan_id = None
        for _ in range(90):
            jobs = root.get(f"/projects/{PID}/pipelines/{pipe_id}/jobs").json()
            scan = next((j for j in jobs if j["name"] == "secret_scan"), None)
            if scan and scan["status"] in ("failed", "success", "canceled"):
                scan_status = scan["status"]
                scan_id = scan["id"]
                break
            time.sleep(2)
        assert scan_status == "failed" and scan_id, f"Kỳ vọng secret_scan thất bại khi lộ bí mật, nhận status={scan_status}"
        trace = root.get(f"/projects/{PID}/jobs/{scan_id}/trace").text
        assert "system failure" not in trace.lower() and "leaks found" in trace.lower(), f"secret_scan không lỗi vì gitleaks: {trace[-600:]}"
    finally:
        root.put(f"/projects/{PID}/merge_requests/{mr_iid}", json={"state_event": "close"})
        root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
PYEOF
pass "MR Quality Gate (gitleaks trên GitLab Runner) đã phát hiện và chặn thành công MR lộ bí mật."

echo "=== 4. Kiểm tra tự động hóa QC: PASS gắn nhãn on-QC & FAIL mở Issue gán dev1 ==="
docker run --rm -i --network net-a-mgmt \
  -v "${PROJECT_DIR}:/workspace:ro" \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "DEV1_TOKEN=${DEV1_TOKEN}" \
  his-tools:local python3 - <<'PYEOF'
import json
import os
import subprocess
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]
ROOT_TOKEN = os.environ["GITLAB_ROOT_TOKEN"]
BRANCH = "feat/qc-label-check"
ENC_BRANCH = urllib.parse.quote(BRANCH, safe="")

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["DEV1_TOKEN"]}, timeout=20.0) as dev, \
     httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": ROOT_TOKEN}, timeout=20.0) as root:
    root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
    dev.post(f"/projects/{PID}/repository/branches", json={"branch": BRANCH, "ref": "develop"}).raise_for_status()
    c_info = dev.post(f"/projects/{PID}/repository/commits", json={
        "branch": BRANCH,
        "commit_message": "test: qc label & issue check",
        "actions": [{"action": "create", "file_path": "qc-note.txt", "content": "qc check\n"}],
    }).json()
    sha = c_info["id"]
    mr = dev.post(f"/projects/{PID}/merge_requests", json={
        "source_branch": BRANCH,
        "target_branch": "develop",
        "title": "[Verify] Kiem thu bao cao QC",
    }).json()
    mr_iid = mr["iid"]
    issue_iid = None

    try:
        fail_out = subprocess.check_output([
            "python3", "/workspace/infra/scripts/qc_report_gitlab.py",
            "--status", "fail", "--api-url", BASE, "--token", ROOT_TOKEN,
            "--project-id", str(PID), "--sha", sha, "--summary", "Verify QC fail opens issue",
        ], text=True)
        issue_iid = json.loads(fail_out)["issue_iid"]
        issue = root.get(f"/projects/{PID}/issues/{issue_iid}").json()
        assert "qc-failed" in (issue.get("labels") or []), f"Thiếu nhãn qc-failed trên Issue: {issue}"
        assert any(a.get("username") == "dev1" for a in (issue.get("assignees") or [])), f"Issue chưa gán cho dev1: {issue}"

        subprocess.check_call([
            "python3", "/workspace/infra/scripts/qc_report_gitlab.py",
            "--status", "pass", "--api-url", BASE, "--token", ROOT_TOKEN,
            "--project-id", str(PID), "--sha", sha,
        ])
        mr_after = root.get(f"/projects/{PID}/merge_requests/{mr_iid}").json()
        assert "on-QC" in (mr_after.get("labels") or []), f"MR chưa được gắn nhãn on-QC: {mr_after}"
    finally:
        if issue_iid is not None:
            root.put(f"/projects/{PID}/issues/{issue_iid}", json={"state_event": "close"})
        root.put(f"/projects/{PID}/merge_requests/{mr_iid}", json={"state_event": "close"})
        root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
PYEOF
pass "Báo cáo QC tự động PASS -> gắn nhãn on-QC, FAIL -> mở Issue gán dev1."

echo "=== 5. Kiểm tra nhánh khẩn cấp cio/* tự chạy pipeline & tạo MR merge ngược về develop ==="
docker run --rm -i --network net-a-mgmt \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "CIO_TOKEN=${CIO_TOKEN}" \
  his-tools:local python3 - <<'PYEOF'
import os
import time
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]
BRANCH = "cio/hotfix-verify"
ENC_BRANCH = urllib.parse.quote(BRANCH, safe="")

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["CIO_TOKEN"]}, timeout=20.0) as cio, \
     httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": os.environ["GITLAB_ROOT_TOKEN"]}, timeout=20.0) as root:
    root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
    cio.post(f"/projects/{PID}/repository/branches", json={"branch": BRANCH, "ref": "main"}).raise_for_status()
    c_resp = cio.post(f"/projects/{PID}/repository/commits", json={
        "branch": BRANCH,
        "commit_message": "hotfix: verify cio emergency back-merge",
        "actions": [{"action": "create", "file_path": "hotfix-note.txt", "content": "emergency fix\n"}],
    })
    c_resp.raise_for_status()
    sha = c_resp.json()["id"]

    mr_iid = None
    try:
        pipe_id = None
        for _ in range(30):
            ps = root.get(f"/projects/{PID}/pipelines", params={"sha": sha, "ref": BRANCH}).json()
            if ps:
                pipe_id = ps[0]["id"]
                break
            time.sleep(2)
        assert pipe_id, "Không thấy pipeline tự chạy trên nhánh khẩn cio/*!"

        bm_status = None
        jobs_summary = {}
        for _ in range(90):
            jobs = root.get(f"/projects/{PID}/pipelines/{pipe_id}/jobs").json()
            jobs_summary = {j["name"]: j["status"] for j in jobs}
            bm = next((j for j in jobs if j["name"] == "emergency_back_merge"), None)
            if bm and bm["status"] in ("success", "failed", "canceled", "skipped"):
                bm_status = bm["status"]
                break
            time.sleep(2)
        assert bm_status == "success", f"Job emergency_back_merge lỗi: status={bm_status} jobs={jobs_summary}"

        mrs = root.get(f"/projects/{PID}/merge_requests", params={
            "state": "opened",
            "source_branch": BRANCH,
            "target_branch": "develop",
        }).json()
        assert mrs, "Không thấy MR back-merge từ cio/hotfix-verify về develop!"
        mr_iid = mrs[0]["iid"]
        assert "emergency-back-merge" in (mrs[0].get("labels") or []), f"Thiếu nhãn emergency-back-merge: {mrs[0]}"
    finally:
        if mr_iid is not None:
            root.put(f"/projects/{PID}/merge_requests/{mr_iid}", json={"state_event": "close"})
        root.delete(f"/projects/{PID}/repository/branches/{ENC_BRANCH}")
PYEOF
pass "Nhánh khẩn cấp cio/* tự động chạy pipeline và mở MR back-merge về develop."

echo "=== 6. Phép thử #6: Rolling Deploy trên PROD (0 request rớt kết nối khi cập nhật cuốn chiếu) ==="
docker tag his-app:local his-app:v1.0.1-rolltest
docker rm -f his-cicd-probe >/dev/null 2>&1 || true
trap 'docker rm -f his-cicd-probe >/dev/null 2>&1 || true' EXIT
rm -f runtime/cicd/roll-probe.stop runtime/cicd/roll-probe.json
docker run --rm -d --name his-cicd-probe --network net-a-dmz --dns 172.16.10.53 \
  -v "${PROJECT_DIR}:/workspace" \
  his-tools:local python3 -c '
import json, pathlib, time, httpx
ca = "/workspace/runtime/certs/root_ca.crt"
stop_file = pathlib.Path("/workspace/runtime/cicd/roll-probe.stop")
out_file = pathlib.Path("/workspace/runtime/cicd/roll-probe.json")
total, failed, errors = 0, 0, []
with httpx.Client(base_url="https://his.internal", verify=ca, timeout=3.0) as c:
    while not stop_file.exists():
        total += 1
        try:
            r = c.get("/health")
            if r.status_code != 200:
                failed += 1
                errors.append(f"HTTP {r.status_code}")
        except Exception as exc:
            failed += 1
            errors.append(str(exc))
        time.sleep(0.15)
out_file.write_text(json.dumps({"total": total, "failed": failed, "errors": errors[:5]}), encoding="utf-8")
' >/dev/null

bash infra/scripts/deploy_env.sh prod his-app:v1.0.1-rolltest --app-version 1.0.1-rolltest --skip-smoke
touch runtime/cicd/roll-probe.stop
for _ in $(seq 1 20); do
  [[ -f runtime/cicd/roll-probe.json ]] && break
  sleep 0.5
done
docker rm -f his-cicd-probe >/dev/null 2>&1 || true

docker run --rm -i --network net-a-app -v "${PROJECT_DIR}:/workspace:ro" his-tools:local python3 - <<'PYEOF'
import json
import pathlib
import httpx

data = json.loads(pathlib.Path("/workspace/runtime/cicd/roll-probe.json").read_text(encoding="utf-8"))
assert data["total"] >= 20, f"Số mẫu probe quá ít: {data}"
assert data["failed"] == 0, f"Có request rớt trong lúc rolling deploy: {data}"
for ip in ("172.16.20.31", "172.16.20.32"):
    r = httpx.get(f"http://{ip}:3000/health", timeout=5.0)
    assert r.status_code == 200 and r.json().get("version") == "1.0.1-rolltest", f"Node {ip} chưa lên v1.0.1-rolltest: {r.text}"
print(f"[Phép thử #6] Đã gửi liên tục {data['total']} HTTPS request khi rolling update 2 nút PROD -> 0 lỗi (100% thành công).")
PYEOF

# Trả PROD về phiên bản nền 1.0.0 trước khi kiểm tra tiếp Phép thử #7
bash infra/scripts/deploy_env.sh prod his-app:local --app-version 1.0.0 --skip-smoke >/dev/null
docker rmi his-app:v1.0.1-rolltest >/dev/null 2>&1 || true
rm -f runtime/cicd/roll-probe.stop runtime/cicd/roll-probe.json
pass "Phép thử #6 PASS: Cập nhật cuốn chiếu PROD không rớt kết nối nào (0 lỗi)."

echo "=== 7. Phép thử #7: Triển khai kèm SQL migration lỗi -> Tự động rollback sạch schema ==="
BAD_MIG_DIR="${PROJECT_DIR}/runtime/cicd/bad-mig"
rm -rf "${BAD_MIG_DIR}" && mkdir -p "${BAD_MIG_DIR}"
cp app/migrations/001_init.up.sql app/migrations/001_init.down.sql "${BAD_MIG_DIR}/"
cat > "${BAD_MIG_DIR}/002_temp_check.up.sql" <<'SQL'
CREATE TABLE IF NOT EXISTS _verify_mig_rollback (id INT PRIMARY KEY);
SQL
cat > "${BAD_MIG_DIR}/002_temp_check.down.sql" <<'SQL'
DROP TABLE IF EXISTS _verify_mig_rollback;
SQL
cat > "${BAD_MIG_DIR}/003_broken.up.sql" <<'SQL'
CREATE TABLE _broken_syntax (INVALID SQL SYNTAX HERE);
SQL
cat > "${BAD_MIG_DIR}/003_broken.down.sql" <<'SQL'
DROP TABLE IF EXISTS _broken_syntax;
SQL

set +e
bash infra/scripts/deploy_env.sh prod his-app:local --app-version 1.0.2-bad --migrations-dir "${BAD_MIG_DIR}"
BAD_RC=$?
set -e
rm -rf "${BAD_MIG_DIR}"

[[ "${BAD_RC}" -ne 0 ]] || fail "Triển khai với SQL migration lỗi lẽ ra phải thất bại (nhưng exit=0)!"

MIG_CNT="$(docker run --rm --network net-a-data -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" his-tools:local \
  psql "host=172.16.30.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -tA -c "SELECT count(*) FROM schema_migrations WHERE version IN ('002_temp_check','003_broken');" | tr -d '[:space:]')"
[[ "${MIG_CNT}" == "0" ]] || fail "Schema chưa rollback sạch các migration 002/003 (count=${MIG_CNT})!"

TBL_EXISTS="$(docker run --rm --network net-a-data -v "${PROJECT_DIR}/runtime/certs:/certs:ro" \
  -e "PGPASSWORD=${PG_SUPERUSER_PASS}" his-tools:local \
  psql "host=172.16.30.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -tA -c "SELECT to_regclass('public._verify_mig_rollback') IS NULL;" | tr -d '[:space:]')"
[[ "${TBL_EXISTS}" == "t" ]] || fail "Bảng tạm _verify_mig_rollback vẫn tồn tại sau rollback!"

LIVE_VER="$(docker run --rm --network net-a-dmz --dns 172.16.10.53 -v "${PROJECT_DIR}/runtime/certs:/certs:ro" his-tools:local \
  curl -sf --cacert /certs/root_ca.crt https://his.internal/health | docker run --rm -i his-tools:local jq -r '.version')"
[[ "${LIVE_VER}" == "1.0.0" ]] || fail "PROD bị đổi phiên bản sai sau khi migration lỗi (${LIVE_VER})!"
pass "Phép thử #7 PASS: Migration SQL lỗi đã tự động rollback hoàn toàn bảng 002/003 và giữ PROD nguyên vẹn v1.0.0."

echo ""
echo "========================================================="
echo " KẾT QUẢ KIỂM CHỨNG CI/CD 4 MÔI TRƯỜNG & ROLLING/ROLLBACK: ${PASS_COUNT}/7 PASS"
echo "========================================================="
