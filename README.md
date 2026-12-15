# Nền tảng phát hành & vận hành HIS (2 Site — 4 Vùng mạng — 4 Môi trường)

Hệ thống DevOps cho HIS đáp ứng yêu cầu ATTT Cấp độ 3, Sẵn sàng cao (HA), Sao lưu 3-2-1 + WORM, Khôi phục thảm họa (DR Site A ↔ Site B) và Giám sát 4 lớp — sử dụng **100% phần mềm mã nguồn mở (OSI)**.

## 1. Yêu cầu máy chạy (Host tối thiểu)
- Hệ điều hành Ubuntu Linux (22.04 / 24.04 / 26.04) có `systemd`, `make`, `git` và **Docker Engine CE**.
- Trên máy mới trắng, chạy đúng 1 lần script cài công cụ nền tối thiểu:
  ```bash
  bash install.sh
  ```
- Toàn bộ công cụ vận hành/kiểm thử (`OpenTofu`, `step-cli`, `trivy`, `gitleaks`, `promtool`, `sloth`, `restic`, `psql`, `nmap`, `pytest`...) được đóng gói sẵn trong container `his-tools:local` để giữ máy host sạch sẽ.

## 2. Hướng dẫn chạy nhanh
```bash
make help          # Xem danh sách đầy đủ các lệnh
make tools-build   # Build container công cụ his-tools:local
make tools-check   # Kiểm tra phiên bản các công cụ bên trong his-tools
make scan-secrets  # Quét lộ bí mật bằng gitleaks
make up               # Dựng toàn bộ hệ thống bằng 1 lệnh
make verify-sec       # Kiểm chứng VPN 2FA, Bastion SSH CA JIT, ghi phiên, audit WORM & hardening
make verify-obs       # Kiểm chứng Giám sát 4 lớp, 9 cảnh báo (promtool), GoAlert, Watchdog & Grafana
make verify-cicd      # Kiểm chứng GitLab CE, RBAC cio, MR Gate, QC 12h/17h (#7), nhánh khẩn, Rolling & Rollback (#6)
make verify-chaos     # Diễn tập sự cố S1/S6, tải chuẩn 7.000 lượt khám (#10), gói #5 & nâng bậc IaC
make verify-all       # Chạy toàn bộ bộ kiểm thử nghiệm thu (#1 đến #10 + bảo mật + CI/CD + Chaos)
make rebuild-zero     # Dựng lại Site A từ con số 0 chỉ từ kho Break-Glass Site B (#5)
make obs-test-rules   # Chạy unit-test promtool cho 9 cảnh báo bắt buộc
make ssh-jit          # Cấp chứng chỉ SSH ngắn hạn theo phiên từ OpenBao SSH CA
make audit-ship       # Đẩy audit log tập trung lên kho WORM bất biến Site B
make hardening-audit  # Chạy Lynis + kiểm tra các chốt hardening CIS
make destroy          # Hủy sạch toàn bộ tài nguyên bằng 1 lệnh
```

## 3. Cấu trúc thư mục
- `install.sh`: Cài đặt `make`, `git`, Docker Engine CE trên Ubuntu.
- `Makefile`: Giao diện 1 lệnh điều khiển dựng, hủy, kiểm thử và diễn tập DR.
- `tools/Dockerfile`: Đóng gói bộ công cụ OSS (`his-tools:local`).
- `app/`: Ứng dụng HIS mẫu (Node.js, PostgreSQL, migration SQL, đăng nhập, `/health`, `/metrics`, smoke test).
- `infra/`: Module OpenTofu (`modules/`, `core/`, `prod-a/`, `prod-b/`, `observability/`, `cicd/`), image hạ tầng (`patroni-pg16`, `haproxy-vip`, `gateway-waf`, `vpn-2fa`, `bastion`, `obs-exporter`) và script vận hành/bảo mật/DR/giám sát/CI-CD.
- `.gitlab-ci.yml`: Pipeline CI/CD 4 môi trường (quét `gitleaks` & `trivy`, deploy DEV/QC/STAG, chặn quyền `cio` cho PROD, tự động back-merge nhánh khẩn `cio/*`).
- `environments/`: Cấu hình biến tách riêng cho từng môi trường cô lập (`dev/`, `qc/`, `stag/`), hỗ trợ nâng bậc chỉ bằng đổi biến.
- [`RUNBOOK.md`](RUNBOOK.md): Sổ tay vận hành thường nhật và quy trình ứng cứu 7 sự cố (`S1`–`S7`).
- [`su-co/`](su-co/): 7 biên bản diễn tập và xử lý sự cố Phần G (`S1`–`S7`).
- [`docs/PHUONG_AN_TONG_THE.md`](docs/PHUONG_AN_TONG_THE.md): Phương án tổng thể, đáp ứng B–F, đánh đổi công cụ, quy hoạch tài nguyên & rủi ro còn lại.
- [`docs/HUONG_DAN_TEST_TAY.md`](docs/HUONG_DAN_TEST_TAY.md): Sổ tay tự chạy 10 phép thử & 7 sự cố bằng lệnh tay.

## 4. Truy cập các giao diện Web từ máy Windows sang VM Proxmox sau `make up`

Vì vùng Quản trị (`net-a-mgmt`) đặt `internal = true` để cô lập bảo mật (Docker không tự mở port ra ngoài), cách nhanh và an toàn nhất từ Windows vào giao diện Web là dùng **SSH Port Forwarding**:

### Bước 1 — Mở PowerShell hoặc CMD trên Windows, chạy 1 dòng duy nhất này:
```powershell
ssh -N -L 3000:172.16.40.72:3000 -L 9090:172.16.40.60:9090 -L 9093:172.16.40.61:9093 -L 8081:172.16.40.71:8081 -L 8088:172.16.40.80:8088 -L 3001:172.16.140.50:3001 -L 8443:172.16.10.100:443 -L 8444:172.16.110.100:443 llm@<IP_VM_PROXMOX>
```
- Thay `<IP_VM_PROXMOX>` bằng IP mạng LAN của VM (xem bằng lệnh `hostname -I` trên VM; nếu SSH bằng `root` thì đổi `llm@` thành `root@`).
- Nhập mật khẩu xong thấy con trỏ đứng yên không báo lỗi là đường hầm đã thông — giữ nguyên cửa sổ đó mở trong lúc dùng (xong việc bấm `Ctrl + C` để đóng).

### Bước 2 — Mở 6 giao diện quản trị trên trình duyệt Chrome / Edge Windows

| Dịch vụ | Địa chỉ mở trên trình duyệt | Tài khoản & file mật khẩu (trên VM) |
| :--- | :--- | :--- |
| **Grafana** (Dashboard CIO `his-executive`) | `http://127.0.0.1:3000` | `admin` / `GRAFANA_ADMIN_PASS` (`runtime/obs.secrets.env`) |
| **Prometheus** (Metrics & 9 Alerts) | `http://127.0.0.1:9090` | Không cần đăng nhập |
| **Alertmanager** (Cảnh báo & Silences) | `http://127.0.0.1:9093` | Không cần đăng nhập |
| **GoAlert** (On-Call & Leo thang 15p) | `http://127.0.0.1:8081` | `admin` / `GOALERT_ADMIN_PASS` (`runtime/obs.secrets.env`); xem cảnh báo tại **Services → HIS-PROD-S1 → Alerts** |
| **GitLab CE** (Repo, CI/CD, RBAC) | `http://127.0.0.1:8088` | `root`, `cio`, `lead1`, `dev1`, `qc1` (`runtime/cicd.secrets.env`) |
| **Watchdog Site B** (Dead Man's Switch) | `http://127.0.0.1:3001/status` | Không cần đăng nhập |

### Bước 3 — Mở Web HIS (cả 4 môi trường PROD / DEV / QC / STAG) trên Chrome Windows
1. Mở Notepad bằng quyền **Run as Administrator** → mở `C:\Windows\System32\drivers\etc\hosts`, thêm 1 dòng cuối rồi lưu:
   ```text
   127.0.0.1 his.internal dev.his.internal qc.his.internal stag.his.internal
   ```
2. Mở trên trình duyệt (bấm **Advanced → Proceed** vì chứng chỉ TLS nội bộ `step-ca`):
   - **PROD (Site A)**: `https://his.internal:8443` → user `admin` / `doctor1` / `qc` (mật khẩu `SEED_*` trong `runtime/prod-a.secrets.env`)
   - **PROD (Site B khi chạy DR)**: `https://his.internal:8444` → cùng tài khoản PROD trên
   - **DEV**: `https://dev.his.internal:8443` → mật khẩu `DEV_SEED_*` (`runtime/envs.secrets.env`)
   - **QC**: `https://qc.his.internal:8443` → mật khẩu `QC_SEED_*` (`runtime/envs.secrets.env`)
   - **STAG**: `https://stag.his.internal:8443` → mật khẩu `STAG_SEED_*` (`runtime/envs.secrets.env`)

- **Xem nhanh toàn bộ mật khẩu trên VM**:
  ```bash
  grep -E '^(GRAFANA_ADMIN_PASS|GOALERT_ADMIN_PASS|GITLAB_.*_PASS|SEED_.*_PASS)=' \
    runtime/obs.secrets.env runtime/cicd.secrets.env runtime/prod-a.secrets.env
  ```
- *(Tùy chọn)* Để đẩy thêm cảnh báo về Telegram thật, điền `TELEGRAM_BOT_TOKEN` và `TELEGRAM_CHAT_ID` vào `runtime/obs.secrets.env` rồi chạy `bash infra/scripts/prepare_obs_configs.sh`.

## 5. Quy trình CI/CD & Phân quyền 4 môi trường
- **Phân quyền (RBAC)**: Chỉ `cio` là `Maintainer` được phê duyệt/merge vào `main`, tạo Protected Tag `vX.Y.Z`, mở nhánh khẩn `cio/*` và bấm triển khai `deploy_prod` (`GITLAB_USER_LOGIN=cio`).
- **Tự động hóa QC**: Lịch `0 12 * * *` và `0 17 * * *` (`Asia/Ho_Chi_Minh`) tự triển khai lên QC và chạy smoke test `https://qc.his.internal` (đạt -> gắn nhãn `on-QC`, lỗi -> mở Issue giao cho `dev1`).
- **Rolling Deploy & Auto-Rollback**: `infra/scripts/deploy_env.sh` chạy migration SQL trước (lỗi tự `migrate.js down` về mốc cũ, giữ nguyên app đang chạy) rồi cập nhật cuốn chiếu từng replica không rớt kết nối.
