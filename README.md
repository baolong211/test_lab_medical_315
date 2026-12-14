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
make verify-cicd      # Kiểm chứng GitLab CE, RBAC cio, MR Gate, QC 12h/17h, nhánh khẩn, Rolling (#6) & Rollback (#7)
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

## 4. Địa chỉ truy cập cục bộ sau khi `make up`
- **GitLab CE (CI/CD 4 môi trường)**: `http://localhost:8088` (tài khoản `root`, `cio`, `lead1`, `dev1`, `qc1` lưu trong `runtime/cicd.secrets.env`)
- **Grafana (Dashboard 1 màn hình)**: `http://localhost:3000` (mật khẩu `GRAFANA_ADMIN_PASS` trong `runtime/obs.secrets.env`)
- **GoAlert (On-Call & Leo thang 15 phút)**: `http://localhost:8081` (mật khẩu `GOALERT_ADMIN_PASS` trong `runtime/obs.secrets.env`)
- **Prometheus / Alertmanager**: `http://localhost:9090` / `http://localhost:9093`
- *(Tùy chọn)* Để đẩy thêm cảnh báo về Telegram thật, điền `TELEGRAM_BOT_TOKEN` và `TELEGRAM_CHAT_ID` vào `runtime/obs.secrets.env` rồi chạy `bash infra/scripts/prepare_obs_configs.sh`.

## 5. Quy trình CI/CD & Phân quyền 4 môi trường
- **Phân quyền (RBAC)**: Chỉ `cio` là `Maintainer` được phê duyệt/merge vào `main`, tạo Protected Tag `vX.Y.Z`, mở nhánh khẩn `cio/*` và bấm triển khai `deploy_prod` (`GITLAB_USER_LOGIN=cio`).
- **Tự động hóa QC**: Lịch `0 12 * * *` và `0 17 * * *` (`Asia/Ho_Chi_Minh`) tự triển khai lên QC và chạy smoke test `https://qc.his.internal` (đạt -> gắn nhãn `on-QC`, lỗi -> mở Issue giao cho `dev1`).
- **Rolling Deploy & Auto-Rollback**: `infra/scripts/deploy_env.sh` chạy migration SQL trước (lỗi tự `migrate.js down` về mốc cũ, giữ nguyên app đang chạy) rồi cập nhật cuốn chiếu từng replica không rớt kết nối.
