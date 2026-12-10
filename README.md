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
- `infra/`: Module OpenTofu (`modules/`, `core/`, `prod-a/`, `prod-b/`), image hạ tầng (`patroni-pg16`, `haproxy-vip`, `gateway-waf`, `vpn-2fa`, `bastion`) và script vận hành/bảo mật/DR.
- `environments/`: Cấu hình biến tách riêng cho từng môi trường cô lập (`dev/`, `qc/`, `stag/`), hỗ trợ nâng bậc chỉ bằng đổi biến.
