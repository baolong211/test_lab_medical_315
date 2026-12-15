# Biên Bản Xử Lý Sự Cố S6 — Mất điện toàn bộ Site A, Chuyển sang Site B & Chuyển ngược về Site A

> **Tin báo nhận được**: Site A mất điện toàn bộ  
> **Cách tự gây trên lab**: Nạp biến mật khẩu từ `runtime/prod-a.secrets.env`, ghi liên tiếp 10 phiếu `DR-PRE-1..10` vào Site A rồi đánh sập toàn bộ 12 container tầng phục vụ Site A (`gw`, `app`, `haproxy`, `pg`, `etcd`) và cắt kết nối WAN (`make wan-cut`) → chuyển vận hành sang Site B → ghi thêm 5 phiếu `DR-SITEB-1..5` trên Site B → bật lại Site A và đồng bộ ngược về Site A.

```bash
set -a; source runtime/prod-a.secrets.env; set +a

docker run --rm --network net-a-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
  his-tools:local psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
  -c "DELETE FROM orders WHERE patient_code LIKE 'DR-%';" \
  -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
      SELECT 'DR-PRE-' || g, 'BN truoc su co #' || g, 'Kham DR', 150000, 'completed', 'dr-test'
      FROM generate_series(1, 10) AS g;"
sleep 1

T_OUTAGE=$(date +%s)
echo "=== T_outage (Gio VN): $(TZ=Asia/Ho_Chi_Minh date '+%Y-%m-%d %H:%M:%S %Z') ==="
make wan-cut
docker stop his-gw-a1 his-gw-a2 his-app-a1 his-app-a2 his-haproxy-a1 his-haproxy-a2 \
  his-pg-a1 his-pg-a2 his-pg-a3 his-etcd-a1 his-etcd-a2 his-etcd-a3
```

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận mất điện Site A ($T_{\text{outage}}$)**: `2026-12-15 17:28:57 +07`
- **Giờ Site B tiếp quản hoàn toàn ($T_{\text{recover}}$)**: `2026-12-15 17:31:09 +07`
- **Hiện tượng nghiệp vụ**: Toàn bộ cổng web, máy ứng dụng, cụm CSDL và đường truyền tại Site A ngưng hoạt động cùng lúc; truy cập Web HIS Site A (`https://his.internal:8443`) mất kết nối hoàn toàn.
- **Cảnh báo nhận được**:
  - **Grafana (`his-executive` Lớp 1)**: Bảng *Cổng Web HTTPS* chuyển sang **`DOWN`** do Blackbox Exporter không kết nối được VIP `172.16.10.100:443`.
  - **Watchdog độc lập tại Site B (`172.16.140.50:3001/status`)**: Ngừng nhận nhịp tim từ Alertmanager Site A sau khi WAN bị cắt (đánh dấu `alive: false` nếu mất liên lạc > 120s).

![alt text](image-36.png)
![alt text](image-37.png)

---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Xác nhận 12 container dịch vụ Site A đã dừng hoàn toàn (`Exited`)**:
   ```bash
   docker ps -a --filter "name=-a" --format "table {{.Names}}\t{{.Status}}" | grep -E "gw|app|haproxy|pg|etcd"
   ```
2. **Kiểm tra cụm dự phòng tại Site B và Watchdog độc lập trước khi kích hoạt DR** (xem trạng thái `Standby Leader` đang nhận WAL và trạng thái Watchdog Site B):
   ```bash
   docker exec his-pg-b1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   docker run --rm --network net-b-mgmt his-tools:local curl -s http://172.16.140.50:3001/status
   ```
  ![alt text](image-38.png)

---

## 3. Nguyên nhân gốc
- Toàn bộ hạ tầng tại trung tâm chính **Site A mất điện và cô lập đường truyền WAN**, làm sập đồng thời Gateway WAF, App, HAProxy, PostgreSQL và cụm etcd tại Site A.

---

## 4. Cách khắc phục (Quy trình DR Site A → B → A chống Split-Brain)
### Giai đoạn 1 — Chuyển vận hành chính thức sang Site B (`Failover`)
1. **Quyết định & Phê duyệt**: Sau khi xác minh Site A không thể phục hồi tức thời, **CIO** phê duyệt kích hoạt phương án DR; kỹ sư trực thực hiện lệnh chuyển đổi chuẩn và đo `RTO` / `RPO`:
   ```bash
   make dr-failover
   T_RECOVER=$(date +%s)
   echo "=== T_recover (Gio VN): $(TZ=Asia/Ho_Chi_Minh date '+%Y-%m-%d %H:%M:%S %Z') ==="
   echo "=== RTO = $((T_RECOVER - T_OUTAGE)) giay (nguong <= 1800s) ==="

   docker run --rm --network net-b-dmz his-tools:local dig @172.16.110.53 +short his.internal
   docker exec his-pg-b1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   docker run --rm --network net-b-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
     his-tools:local psql "host=172.16.120.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
     -c "SELECT COUNT(*) AS co_mat_tai_site_b FROM orders WHERE patient_code LIKE 'DR-PRE-%';"
   ```
2. **Chuỗi hành động an toàn tự động bên trong `dr_failover_to_b.sh`**:
   - **Fencing (Chống "2 site cùng làm chính")**: Cắt kết nối WAN và buộc tắt các nút Gateway Site A để bảo đảm khi điện Site A có lại đột ngột cũng không tạo ra Primary thứ hai.
   - **Promote Site B**: Kích hoạt Patroni Site B lên `Leader (Primary)`, HAProxy B mở cổng `5432`, ứng dụng `his-app-b1/b2` phục vụ bình thường.
   - **Chuyển DNS nội bộ**: Cập nhật CoreDNS (`TTL = 10s`) trỏ `his.internal -> 172.16.110.100` (Gateway WAF Site B); truy cập Web HIS Site B (`https://his.internal:8444`) thấy đủ `10/10` phiếu `DR-PRE-1..10`.

### Giai đoạn 2 — Vận hành & ghi phát sinh trên Site B
1. Trong thời gian Site A bảo trì, người dùng vẫn tiếp tục tạo thêm 5 phiếu khám mới `DR-SITEB-1..5` trực tiếp trên cụm Site B (`host=172.16.120.100`) và kiểm tra hiển thị trên Web Site B (`https://his.internal:8444`):
   ```bash
   docker run --rm --network net-b-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
     his-tools:local psql "host=172.16.120.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
     -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
         SELECT 'DR-SITEB-' || g, 'BN ghi tai Site B #' || g, 'Kham DR B', 120000, 'completed', 'dr-test'
         FROM generate_series(1, 5) AS g;"
   ```

### Giai đoạn 3 — Bật lại Site A & Chuyển ngược về Site A (`Failback`)
1. Khi nguồn điện và mạng Site A ổn định, thực thi quy trình đồng bộ ngược có kiểm soát để không làm mất 5 phiếu `DR-SITEB-1..5` đã ghi thêm trên Site B:
   ```bash
   make dr-failback
   ```
   *(Nối lại WAN, khởi động etcd Site A, đóng băng ghi Gateway Site B, dùng `pg_basebackup` sao chép nguyên trạng CSDL từ Site B về `his-pg-a1`, thăng cấp lại Site A thành Primary có `sync_standby`, bootstrap lại Site B về `Standby Leader` đang `streaming` và trả CoreDNS `his.internal -> 172.16.10.100`.)*

---

## 5. Kiểm tra lại & Số đo RPO / RTO đo được
1. **Kiểm chứng sau khi chuyển ngược về Site A**: Kiểm tra DNS trả về `172.16.10.100`, trạng thái Patroni cả Site A & Site B, đối chiếu đủ `10` phiếu trước sự cố + `5` phiếu ghi trên Site B (`15/15`), và mở lại Web HIS Site A (`https://his.internal:8443`):
   ```bash
   docker run --rm --network net-a-dmz his-tools:local dig @172.16.10.53 +short his.internal
   docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   docker exec his-pg-b1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   docker run --rm --network net-a-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
     his-tools:local psql "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
     -c "SELECT COUNT(*) FILTER (WHERE patient_code LIKE 'DR-PRE-%') AS truoc_su_co,
                COUNT(*) FILTER (WHERE patient_code LIKE 'DR-SITEB-%') AS ghi_tai_site_b,
                COUNT(*) FILTER (WHERE patient_code LIKE 'DR-%') AS tong_dr
         FROM orders;"
   ```
2. **Bảng số đo RPO / RTO & Đối chiếu Trước / Sau** *(kèm video quay màn hình Phép thử 3)*:

| Chỉ tiêu DR | Ngưỡng yêu cầu | Kết quả đo thực tế trên hệ thống |
| :--- | :---: | :--- |
| **RPO (Mất dữ liệu)** | `≤ 60 giây` | **`0 giây`** *(mất `0/10` giao dịch — `co_mat_tai_site_b = 10`, đủ `DR-PRE-1..10`, ID `223–232`)* |
| **RTO (Thời gian chuyển sang Site B)** | `≤ 30 phút (1800s)` | **`132 giây`** *(~2 phút 12 giây, gồm cả thời gian đợi Watchdog Site B vượt ngưỡng `124s` xác minh mất Site A)* |
| **Chuyển ngược về Site A (Failback)** | Không mất dữ liệu phát sinh ở Site B | Khớp **`15/15`** bản ghi (`10` trước sự cố + `5` ghi tại Site B) |

![alt text](image-41.png)
![alt text](image-40.png)
![alt text](image-42.png)

---

## 6. Cách chặn tái diễn & Giảm thiểu thiệt hại
1. **Nguồn điện & đường truyền dự phòng ở Site A**: Trang bị tối thiểu 2 nguồn cấp UPS + máy phát điện tự động và 2 đường WAN ISP độc lập để giảm xác suất mất toàn bộ Site A.
2. **Giám sát độ trễ nhân bản liên tục**: Giữ cảnh báo `HIS_ReplicationLagHigh` để bảo đảm Site B luôn bám sát LSN của Site A (giữ RPO ~ 0).
3. **Diễn tập DR định kỳ hằng quý**: Chạy `make verify-dr` / diễn tập chuyển A → B → A định kỳ để bảo đảm quy trình Fencing và DNS TTL 10s luôn thông suốt.
