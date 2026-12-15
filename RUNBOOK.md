# Sổ tay Vận hành & Ứng cứu Sự cố HIS (RUNBOOK)

Tài liệu tác nghiệp chuẩn dành cho Đội Trực Vận hành (Ops), An toàn thông tin (SecOps) và CIO khi vận hành nền tảng HIS 2 Site – 4 Vùng mạng – 4 Môi trường.

---

## 1. Bảng địa chỉ & cổng quản trị nhanh

| Thành phần | Địa chỉ nội bộ (Docker Network) | Truy cập từ máy Windows (SSH Tunnel) | Tệp bí mật tương ứng |
| :--- | :--- | :--- | :--- |
| **Web Gateway VIP (Site A / B)** | `172.16.10.100:443` / `172.16.110.100:443` | `https://his.internal:8443` / `:8444` (qua SSH Tunnel + `hosts`) | `runtime/certs/` |
| **PostgreSQL HA VIP (Site A / B)** | `172.16.20.100:5432` / `172.16.120.100:5432` | Chỉ mở trong mạng `app`/`data` (`internal = true`) | `runtime/prod-a.secrets.env` |
| **OpenBao 3-nút Raft HA** | `172.16.40.21..23:8200` (`net-a-mgmt`) | `docker exec his-bao-a1` | `runtime/openbao-init.json` |
| **RustFS S3 (Site A / Site B WORM)** | `172.16.30.50:9000` / `172.16.130.50:9000` | Nội bộ `data` (`internal = true`) | `runtime/backup.secrets.env` |
| **VPN 2FA & Bastion SSH CA** | `172.16.10.110:1194/tcp` (`.40.30`) -> `172.16.40.31:22` | Client OpenVPN | `runtime/sec.secrets.env` |
| **Grafana / Prometheus / Alertmanager** | `.40.72:3000` / `.40.60:9090` / `.40.61:9093` | `http://127.0.0.1:3000`, `:9090`, `:9093` (qua SSH Tunnel) | `runtime/obs.secrets.env` |
| **GoAlert On-Call (Leo thang 15p)** | `172.16.40.71:8081` (`net-a-mgmt`) | `http://127.0.0.1:8081` (qua SSH Tunnel) | `runtime/obs.secrets.env` |
| **Site B Watchdog (Dead Man's Switch)** | `172.16.140.50:3001` (DNAT `.40.254:3001`) | `http://127.0.0.1:3001/status` (qua SSH Tunnel) | Không cần |
| **GitLab CE & Runner** | `172.16.40.80:8088` / `.40.81` | `http://127.0.0.1:8088` (qua SSH Tunnel) | `runtime/cicd.secrets.env` |

---

## 2. Thao tác vận hành thường nhật (SOP)

- **Dựng / Hủy sạch toàn bộ hạ tầng**: `make up` / `make destroy`
- **Cấp chứng chỉ SSH ngắn hạn theo ticket (JIT TTL 30 phút)**:
  ```bash
  make ssh-jit USER=ops1 TICKET=CHG-2026-01 TTL=30m
  ```
- **Xoay mật khẩu DB `his_app` qua OpenBao không sửa mã, không downtime**:
  ```bash
  make rotate-db-pass
  ```
- **Sao lưu thủ công 3-2-1 + WORM & đồng bộ gói Break-Glass Site B**:
  ```bash
  make backup-full       # Hoặc: make backup-diff
  make backup-offsite    # OpenBao Raft snap + step-ca + Git + tfstate mã hóa age
  make audit-ship        # Đẩy log VPN/Bastion/OpenBao lên WORM 365 ngày
  ```
- **Nâng bậc môi trường (vd STAG từ 1 lên 3 nút DB HA)**: Sửa `db_nodes = 3` trong [terraform.tfvars](environments/stag/terraform.tfvars) rồi chạy `make apply-env ENV=stag`.
- **Triển khai ứng dụng cuốn chiếu tới môi trường bất kỳ**:
  ```bash
  make deploy-env ENV=prod IMAGE=his-app:local VER=1.0.1
  ```

---

## 3. Quy trình ứng cứu 7 kịch bản sự cố (S1 – S7)

Chi tiết biên bản mẫu và bằng chứng từng sự cố được lưu trong thư mục `su-co/`.

### S1 — «Không lưu được phiếu, báo chỉ đọc» (Mất Quorum etcd)
- **Tin báo & Cảnh báo**: `POST /orders` lỗi, `/health` trả `503 db_read_only`, cảnh báo `HIS_PostgresDownOrNoPrimary` (S1).
- **Chẩn đoán**:
  ```bash
  docker exec his-etcd-a1 etcdctl --endpoints=http://172.16.30.11:2379,http://172.16.30.12:2379,http://172.16.30.13:2379 endpoint health --write-out=table
  docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
  ```
- **Xử lý**: Tuyệt đối không ép promote bằng tay khi `< 2/3` nút `etcd` sống (chống Split-Brain). Khởi động lại tối thiểu `2/3` nút `etcd` (`docker start his-etcd-a2 his-etcd-a3`) -> Patroni tự phục hồi quyền ghi trong ~10s. *(Xem [S1-mat-quorum-etcd.md](su-co/S1-mat-quorum-etcd.md))*

### S2 — «Mấy hôm nay chậm, giờ không ghi được nữa» (Hỏng khóa sao lưu & Đầy WAL)
- **Tin báo & Cảnh báo**: `HIS_BackupStaleOrDrillFailed` (S1) + `HIS_DiskSpaceLow` (S2); `pg_stat_archiver.failed_count` tăng liên tục, thư mục `pg_wal` phình to.
- **Chẩn đoán**:
  ```bash
  LEADER=$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster | jq -r '.members[] | select(.role=="leader") | .name')
  docker exec -u postgres "$LEADER" psql -d his_db -x -c "SELECT archived_count, failed_count, last_failed_wal, last_failed_time FROM pg_stat_archiver;"
  docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod check
  ```
- **Xử lý**: **TUYỆT ĐỐI KHÔNG xóa tay tệp trong `pg_wal`**. Khôi phục đúng `cipher-pass` trong `/etc/pgbackrest/pgbackrest.conf`, chạy `pgbackrest --stanza=his-prod check` rồi gọi `SELECT pg_switch_wal(); CHECKPOINT;` để PostgreSQL tự đẩy hết WAL tồn đọng lên RustFS và tự dọn `pg_wal`. *(Xem [S2-hong-khoa-backup-day-wal.md](su-co/S2-hong-khoa-backup-day-wal.md))*

### S3 — «Lúc HH:MM kế toán lỡ xóa hết bảng đơn hàng» (PITR)
- **Tin báo & Cảnh báo**: Tin báo trực tiếp từ người dùng/kế toán về việc mất dữ liệu bảng `orders` (hạ tầng vẫn UP, vẫn có đơn mới ghi thêm sau sự cố; không nhất thiết nổ cảnh báo hạ tầng).
- **Chẩn đoán**: Kiểm tra `pgaudit` trên Patroni Primary để xác định chính xác mốc UTC trước thời điểm chạy `DELETE FROM orders;`.
- **Xử lý (KHÔNG ghi đè PROD)**: Chạy khôi phục về thời điểm ra container cô lập từ kho Site B rồi trộn lại dữ liệu bị xóa, giữ nguyên toàn bộ bản ghi mới:
  ```bash
  bash infra/scripts/pitr_restore.sh --target-time="YYYY-MM-DD HH:MM:SS+00"
  ```
  *(Xem [S3-xoa-nham-bang-orders-pitr.md](su-co/S3-xoa-nham-bang-orders-pitr.md))*

### S4 — «Sáng nay tất cả các trang báo lỗi HTTPS» (Ghi đè cấu hình cổng Web)
- **Tin báo & Cảnh báo**: Lỗi HTTPS trên `:443`, `his-gw-a1/a2` rơi vào `Restarting (1)` / `(unhealthy)`, cảnh báo `HIS_WebsiteDown` (S1).
- **Chẩn đoán**: Xem `docker logs --tail 30 his-gw-a1` và so sánh `diff -u infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf`.
- **Xử lý**: Khôi phục tệp cấu hình chuẩn từ Git (`cp infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf`), khởi động lại `docker restart his-gw-a1 his-gw-a2` rồi kiểm tra lại `docker exec his-gw-a1 nginx -t` và trạng thái `(healthy)`. *(Xem [S4-ghi-de-cau-hinh-cong-web.md](su-co/S4-ghi-de-cau-hinh-cong-web.md))*

### S5 — «Dò mật khẩu quản trị từ IP lạ; trong repo có file `.env` chứa mật khẩu CSDL»
- **Tin báo & Cảnh báo**: Hàng loạt `429 Too Many Requests` trên `/login`, cảnh báo `HIS_AdminAuthAnomaly` (S1) và `gitleaks` phát hiện `.env` trong nhánh `develop`.
- **Xử lý triệt để**: *(1)* Chặn dải IP tấn công trên Nginx WAF; *(2)* Xoay ngay mật khẩu DB PROD không downtime qua OpenBao (`make rotate-db-pass`); *(3)* Xóa sạch `.env` khỏi toàn bộ lịch sử Git bằng `git-filter-repo --path .env --invert-paths --force` và kiểm chứng `make scan-secrets` về `0` leaks. *(Xem [S5-brute-force-va-lo-env-git.md](su-co/S5-brute-force-va-lo-env-git.md))*

### S6 — «Site A mất điện toàn bộ» (DR Failover A -> B & Failback B -> A)
- **Tin báo & Cảnh báo**: Toàn bộ Site A mất kết nối, Watchdog Site B (`172.16.140.50:3001/status`) báo ngừng nhận nhịp tim (`alive: false`).
- **Xử lý (CIO phê duyệt -> Fencing -> Promote -> Chuyển DNS TTL 10s)**:
  ```bash
  make dr-failover    # Chuyển chính thức sang Site B (chống 2 site cùng chính)
  make dr-failback    # Khi Site A có điện & ổn định: đồng bộ ngược không mất dữ liệu
  ```
  *(Trường hợp cháy/mất trắng Site A không thể phục hồi, dựng lại từ số 0 bằng gói Break-Glass ngoài Site B qua `make rebuild-zero`. Xem [S6-mat-dien-site-a-dr-failover.md](su-co/S6-mat-dien-site-a-dr-failover.md))*

### S7 — «Anh cho em SSH vào PROD xem log gấp, khách đang chờ» (Yêu cầu từ Dev)
- **Xử lý bằng văn bản (KHÔNG cấp SSH thẳng PROD)**: Từ chối lịch sự theo quy chuẩn ATTT Cấp độ 3; hướng dẫn Dev theo dõi chỉ số HTTP 5xx / p95 và nhật ký kiểm toán trên **Grafana (`Explore → Loki`)** bằng tài khoản chỉ đọc, hoặc mở Ticket khẩn để kỹ sư trực Ops truy cập qua **OpenVPN 2FA + Bastion OpenSSH CA JIT (30 phút, ghi hình phiên)** trích xuất phần log container chi tiết (`his-app`, `his-gw`) đã che dữ liệu nhạy cảm gửi lại ngay. *(Xem mẫu phản hồi chuẩn tại [S7-tu-choi-ssh-prod-dev.md](su-co/S7-tu-choi-ssh-prod-dev.md))*
