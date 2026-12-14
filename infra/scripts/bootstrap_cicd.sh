#!/usr/bin/env bash
set -euo pipefail

# Khởi tạo GitLab CE, người dùng theo vai trò (cio, lead1, dev1, qc1), Protected Branch/Tag,
# lịch kiểm thử QC 12h/17h và đăng ký GitLab Runner tự động
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

set -a
# shellcheck disable=SC1091
source runtime/cicd.secrets.env
set +a

GITLAB_URL="http://172.16.40.80:8088"
mkdir -p runtime/cicd

echo "[cicd_bootstrap] 1. Chờ GitLab CE sẵn sàng (lần đầu khởi tạo Omnibus cần ~3-5 phút)..."
GITLAB_READY=false
for i in $(seq 1 90); do
  if docker run --rm --network net-a-mgmt his-tools:local curl -sf "${GITLAB_URL}/-/readiness" >/dev/null 2>&1; then
    GITLAB_READY=true
    break
  fi
  if [[ "$(docker inspect -f '{{.State.Restarting}}' his-gitlab-a 2>/dev/null || echo false)" == "true" ]]; then
    echo "[cicd_bootstrap] LỖI: Container his-gitlab-a bị Restarting! Log gần nhất:" >&2
    docker logs --tail 20 his-gitlab-a >&2 || true
    exit 1
  fi
  if (( i % 6 == 0 )); then
    echo "[cicd_bootstrap]    Đang chờ GitLab CE khởi động (${i}/90)..."
  fi
  sleep 5
done
[[ "${GITLAB_READY}" == "true" ]] || { echo "[cicd_bootstrap] LỖI: GitLab CE không sẵn sàng sau 450s!" >&2; exit 1; }

echo "[cicd_bootstrap] 2. Đảm bảo tài khoản root & Root Personal Access Token trên GitLab..."
if ! docker run --rm --network net-a-mgmt -e "TOKEN=${GITLAB_ROOT_TOKEN}" his-tools:local \
  curl -sf -H "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" "${GITLAB_URL}/api/v4/user" >/dev/null 2>&1; then
  if ! docker exec his-gitlab-a gitlab-rails runner "exit(User.find_by_username('root') ? 0 : 1)" >/dev/null 2>&1; then
    echo "[cicd_bootstrap]    Khởi tạo lại user root mặc định (db:seed_fu)..."
    docker exec -e "GITLAB_ROOT_PASSWORD=${GITLAB_ROOT_PASS}" -e "GITLAB_ROOT_EMAIL=root@his.internal" \
      his-gitlab-a gitlab-rake db:seed_fu
  fi
  docker exec -i -e "TOKEN=${GITLAB_ROOT_TOKEN}" his-gitlab-a gitlab-rails runner - <<'RUBY'
u = User.find_by_username('root')
raise 'Missing root user' if u.nil?
existing = PersonalAccessToken.find_by_token(ENV['TOKEN'])
if existing.nil?
  pat = u.personal_access_tokens.create!(
    name: 'his-bootstrap-root',
    scopes: ['api', 'read_repository', 'write_repository', 'create_runner'],
    expires_at: 365.days.from_now.to_date
  )
  pat.set_token(ENV['TOKEN'])
  pat.save!
end
RUBY
fi

echo "[cicd_bootstrap] 3. Tạo tài khoản RBAC (cio, lead1, dev1, qc1), dự án his-platform & nhãn..."
docker run --rm -i --network net-a-mgmt \
  -v "${PROJECT_DIR}:/workspace" \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "GITLAB_CIO_PASS=${GITLAB_CIO_PASS}" \
  -e "GITLAB_LEAD_PASS=${GITLAB_LEAD_PASS}" \
  -e "GITLAB_DEV_PASS=${GITLAB_DEV_PASS}" \
  -e "GITLAB_QC_PASS=${GITLAB_QC_PASS}" \
  his-tools:local python3 - <<'PYEOF'
import datetime
import os
import pathlib
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
ROOT_TOKEN = os.environ["GITLAB_ROOT_TOKEN"]

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": ROOT_TOKEN}, timeout=20.0) as c:
    # Bật webhook cục bộ và tắt đăng ký tự do
    c.put("/application/settings", json={
        "allow_local_requests_from_web_hooks_and_services": True,
        "signup_enabled": False,
    }).raise_for_status()

    role_defs = [
        ("cio", "CIO HIS", "cio@his.internal", os.environ["GITLAB_CIO_PASS"], 40),
        ("lead1", "Tech Lead HIS", "lead1@his.internal", os.environ["GITLAB_LEAD_PASS"], 30),
        ("dev1", "Developer HIS", "dev1@his.internal", os.environ["GITLAB_DEV_PASS"], 30),
        ("qc1", "QC Engineer HIS", "qc1@his.internal", os.environ["GITLAB_QC_PASS"], 30),
    ]

    users_map = {}
    for uname, name, email, pwd, _ in role_defs:
        r = c.get("/users", params={"username": uname})
        r.raise_for_status()
        found = r.json()
        if found:
            users_map[uname] = found[0]["id"]
        else:
            cr = c.post("/users", json={
                "username": uname,
                "name": name,
                "email": email,
                "password": pwd,
                "skip_confirmation": True,
                "force_random_password": False,
                "reset_password": False,
            })
            cr.raise_for_status()
            users_map[uname] = cr.json()["id"]

    # Đọc token đã lưu để tránh cấp lại nếu vẫn còn hiệu lực
    tok_path = pathlib.Path("/workspace/runtime/cicd/tokens.env")
    saved = {}
    if tok_path.exists():
        for line in tok_path.read_text(encoding="utf-8").splitlines():
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                saved[k.strip()] = v.strip()

    def ensure_user_pat(uname: str, env_key: str) -> str:
        existing = saved.get(env_key, "")
        if existing:
            chk = httpx.get(f"{BASE}/user", headers={"PRIVATE-TOKEN": existing}, timeout=10.0)
            if chk.status_code == 200:
                return existing
        exp = (datetime.date.today() + datetime.timedelta(days=360)).isoformat()
        pr = c.post(f"/users/{users_map[uname]}/personal_access_tokens", json={
            "name": f"his-auto-{uname}",
            "expires_at": exp,
            "scopes": ["api", "read_repository", "write_repository"],
        })
        pr.raise_for_status()
        return pr.json()["token"]

    cio_tok = ensure_user_pat("cio", "CIO_TOKEN")
    dev1_tok = ensure_user_pat("dev1", "DEV1_TOKEN")
    qc1_tok = ensure_user_pat("qc1", "QC1_TOKEN")

    # Tạo/lấy project root/his-platform
    encoded_path = urllib.parse.quote("root/his-platform", safe="")
    p_resp = c.get(f"/projects/{encoded_path}")
    if p_resp.status_code == 200:
        proj = p_resp.json()
    else:
        cp = c.post("/projects", json={
            "name": "his-platform",
            "path": "his-platform",
            "visibility": "internal",
            "initialize_with_readme": False,
            "default_branch": "main",
        })
        cp.raise_for_status()
        proj = cp.json()
    pid = proj["id"]

    # Phân quyền thành viên: chỉ cio là Maintainer (40), dev1/lead1/qc1 là Developer (30)
    for uname, _, _, _, lvl in role_defs:
        uid = users_map[uname]
        mr = c.get(f"/projects/{pid}/members/{uid}")
        if mr.status_code == 200:
            if mr.json().get("access_level") != lvl:
                c.put(f"/projects/{pid}/members/{uid}", json={"access_level": lvl}).raise_for_status()
        else:
            c.post(f"/projects/{pid}/members", json={"user_id": uid, "access_level": lvl}).raise_for_status()

    # Nhãn phục vụ QC và nhánh khẩn
    existing_labels = {lb["name"] for lb in c.get(f"/projects/{pid}/labels", params={"per_page": 100}).json()}
    for lb_name, color, desc in [
        ("on-QC", "#16a34a", "Smoke test môi trường QC đã đạt"),
        ("qc-failed", "#dc2626", "Kiểm thử tự động QC thất bại"),
        ("emergency-back-merge", "#d97706", "MR tự động đồng bộ ngược từ nhánh khẩn cio/* về develop"),
    ]:
        if lb_name not in existing_labels:
            c.post(f"/projects/{pid}/labels", json={"name": lb_name, "color": color, "description": desc}).raise_for_status()

    tok_path.write_text(
        f"GITLAB_PROJECT_ID={pid}\n"
        f"CIO_TOKEN={cio_tok}\n"
        f"DEV1_TOKEN={dev1_tok}\n"
        f"QC1_TOKEN={qc1_tok}\n",
        encoding="utf-8",
        newline="\n",
    )
    os.chmod(tok_path, 0o600)
    print(f"[cicd_bootstrap] Project his-platform id={pid}, users=cio(40),lead1(30),dev1(30),qc1(30).")
PYEOF

set -a
# shellcheck disable=SC1091
source runtime/cicd/tokens.env
set +a

echo "[cicd_bootstrap] 4. Đẩy mã nguồn khởi tạo (nhánh main và develop) nếu repository còn trống..."
HAS_MAIN="$(docker run --rm --network net-a-mgmt his-tools:local \
  curl -s -o /dev/null -w '%{http_code}' -H "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" \
  "${GITLAB_URL}/api/v4/projects/${GITLAB_PROJECT_ID}/repository/branches/main")"

if [[ "${HAS_MAIN}" != "200" ]]; then
  docker run --rm --network net-a-mgmt \
    -v "${PROJECT_DIR}:/workspace:ro" \
    -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
    his-tools:local bash -c '
      set -euo pipefail
      rm -rf /tmp/gl-seed && mkdir -p /tmp/gl-seed
      cp -r /workspace/app /workspace/.gitlab-ci.yml /workspace/README.md /tmp/gl-seed/
      cd /tmp/gl-seed
      git init -b main
      git config user.name "HIS Bootstrap"
      git config user.email "bootstrap@his.internal"
      git add -A
      git commit -m "chore: initial HIS application and CI/CD pipeline"
      git remote add origin "http://oauth2:${GITLAB_ROOT_TOKEN}@172.16.40.80:8088/root/his-platform.git"
      git push -u origin main
      git checkout -b develop
      git push -u origin develop
    '
fi

echo "[cicd_bootstrap] 5. Khóa Protected Branch (main, develop, cio/*), Protected Tag (v*), biến CI & lịch QC 12h/17h..."
docker run --rm -i --network net-a-mgmt \
  -e "GITLAB_URL=${GITLAB_URL}" \
  -e "GITLAB_ROOT_TOKEN=${GITLAB_ROOT_TOKEN}" \
  -e "GITLAB_PROJECT_ID=${GITLAB_PROJECT_ID}" \
  -e "HOST_PROJECT_DIR=${PROJECT_DIR}" \
  his-tools:local python3 - <<'PYEOF'
import os
import urllib.parse
import httpx

BASE = f"{os.environ['GITLAB_URL']}/api/v4"
PID = os.environ["GITLAB_PROJECT_ID"]
ROOT_TOKEN = os.environ["GITLAB_ROOT_TOKEN"]
HOST_DIR = os.environ["HOST_PROJECT_DIR"]

with httpx.Client(base_url=BASE, headers={"PRIVATE-TOKEN": ROOT_TOKEN}, timeout=20.0) as c:
    # Protected branches: main (chỉ Maintainer/cio merge, cấm push trực tiếp), develop (Dev/Maintainer merge), cio/* (chỉ cio push/merge)
    desired_branches = [
        ("main", 0, 40),
        ("develop", 0, 30),
        ("cio/*", 40, 40),
    ]
    for bname, push_lvl, merge_lvl in desired_branches:
        enc = urllib.parse.quote(bname, safe="")
        c.delete(f"/projects/{PID}/protected_branches/{enc}")
        pr = c.post(f"/projects/{PID}/protected_branches", json={
            "name": bname,
            "push_access_level": push_lvl,
            "merge_access_level": merge_lvl,
            "allow_force_push": False,
        })
        pr.raise_for_status()

    # Protected tag v* chỉ Maintainer (cio) được tạo
    c.delete(f"/projects/{PID}/protected_tags/{urllib.parse.quote('v*', safe='')}")
    tr = c.post(f"/projects/{PID}/protected_tags", json={
        "name": "v*",
        "create_access_level": 40,
    })
    tr.raise_for_status()

    # Biến CI/CD cấp dự án
    ci_vars = [
        ("HOST_PROJECT_DIR", HOST_DIR, False),
        ("GITLAB_BOT_TOKEN", ROOT_TOKEN, True),
        ("GITLAB_API_URL", BASE, False),
    ]
    for key, val, masked in ci_vars:
        vr = c.get(f"/projects/{PID}/variables/{key}")
        payload = {"key": key, "value": val, "protected": False, "masked": masked}
        if vr.status_code == 200:
            c.put(f"/projects/{PID}/variables/{key}", json=payload).raise_for_status()
        else:
            c.post(f"/projects/{PID}/variables", json=payload).raise_for_status()

    # Lịch QC tự động 12h & 17h hằng ngày (Asia/Ho_Chi_Minh) trên nhánh develop
    existing_scheds = {s["description"]: s for s in c.get(f"/projects/{PID}/pipeline_schedules").json()}
    for desc, cron_expr in [("QC-Auto-12h", "0 12 * * *"), ("QC-Auto-17h", "0 17 * * *")]:
        if desc not in existing_scheds:
            sr = c.post(f"/projects/{PID}/pipeline_schedules", json={
                "description": desc,
                "ref": "develop",
                "cron": cron_expr,
                "cron_timezone": "Asia/Ho_Chi_Minh",
                "active": True,
            })
            sr.raise_for_status()
            sid = sr.json()["id"]
            c.post(f"/projects/{PID}/pipeline_schedules/{sid}/variables", json={"key": "RUN_QC", "value": "true"}).raise_for_status()

print("[cicd_bootstrap] Đã cấu hình xong Protected Branches, Protected Tags, biến CI và lịch QC 12h/17h.")
PYEOF

echo "[cicd_bootstrap] 6. Đăng ký GitLab Runner (his-gitlab-runner-a) với his-tools:local..."
HELPER_IMAGE="registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v17.8.3"
docker image inspect "${HELPER_IMAGE}" >/dev/null 2>&1 || docker pull "${HELPER_IMAGE}" >/dev/null

ONLINE_COUNT="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf -H "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" "${GITLAB_URL}/api/v4/runners/all" \
  | docker run --rm -i his-tools:local jq '[.[] | select(.description == "his-docker-runner" and .status == "online")] | length')"

if [[ "${ONLINE_COUNT}" -lt 1 ]]; then
  RUNNER_TOKEN="$(docker run --rm --network net-a-mgmt his-tools:local \
    curl -sf -X POST -H "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" -H "Content-Type: application/json" \
    -d '{"runner_type":"instance_type","run_untagged":true,"description":"his-docker-runner"}' \
    "${GITLAB_URL}/api/v4/user/runners" | docker run --rm -i his-tools:local jq -r '.token')"
  [[ -n "${RUNNER_TOKEN}" && "${RUNNER_TOKEN}" != "null" ]] || { echo "[cicd_bootstrap] LỖI: Không lấy được runner token!" >&2; exit 1; }

  docker exec his-gitlab-runner-a sh -c 'rm -f /etc/gitlab-runner/config.toml'
  docker exec his-gitlab-runner-a gitlab-runner register \
    --non-interactive \
    --url "${GITLAB_URL}" \
    --token "${RUNNER_TOKEN}" \
    --executor "docker" \
    --docker-image "his-tools:local" \
    --docker-pull-policy "if-not-present" \
    --docker-network-mode "net-a-mgmt" \
    --docker-volumes "/var/run/docker.sock:/var/run/docker.sock" \
    --docker-volumes "${PROJECT_DIR}:${PROJECT_DIR}" >/dev/null
  docker restart his-gitlab-runner-a >/dev/null

  RUNNER_OK=false
  for _ in $(seq 1 20); do
    CNT="$(docker run --rm --network net-a-mgmt his-tools:local curl -sf -H "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" "${GITLAB_URL}/api/v4/runners/all" \
      | docker run --rm -i his-tools:local jq '[.[] | select(.description == "his-docker-runner" and .status == "online")] | length')"
    if [[ "${CNT}" -ge 1 ]]; then
      RUNNER_OK=true
      break
    fi
    sleep 2
  done
  [[ "${RUNNER_OK}" == "true" ]] || { echo "[cicd_bootstrap] LỖI: GitLab Runner chưa lên trạng thái online!" >&2; exit 1; }
fi

if docker exec his-gitlab-runner-a grep -q 'pull_policy = \["never"\]' /etc/gitlab-runner/config.toml 2>/dev/null; then
  docker exec his-gitlab-runner-a sed -i 's/pull_policy = \["never"\]/pull_policy = ["if-not-present"]/g' /etc/gitlab-runner/config.toml
  docker restart his-gitlab-runner-a >/dev/null
fi

echo "[cicd_bootstrap] Hoàn tất! GitLab CE (http://localhost:8088), RBAC cio và GitLab Runner đã sẵn sàng."
