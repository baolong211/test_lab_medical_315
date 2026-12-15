# Biên Bản Xử Lý Sự Cố S2 — Hỏng khóa kho sao lưu khiến WAL dồn đầy ổ CSDL

> **Tin báo nhận được**: Mấy hôm nay chậm, giờ không ghi được nữa

> **Cách tự gây trên lab**: Làm hỏng khóa kho sao lưu `pgBackRest` (`cipher-pass`) kết hợp tạo áp lực WAL / ổ CSDL dung lượng nhỏ cho WAL dồn đầy `pg_wal`.

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận sự cố**: `2026-12-15 14:30:01`
- **Hiện tượng nghiệp vụ**: Hệ thống chậm dần do WAL tích tụ không đẩy đi được, phân vùng ổ nhỏ mô phỏng `/mnt/his-small-wal` đầy **`100%`**, nguy cơ khiến PostgreSQL ngừng nhận ghi.
- **Dấu hiệu & Cảnh báo quan sát được**:
  - **Chỉ số PostgreSQL / Prometheus (`pg_stat_archiver_failed_count`)**: Tiến trình đẩy WAL (`archive_command`) thất bại liên tiếp (`failed_count = 10 → 61`), kẹt cứng tại đoạn `000000020000000000000015`.
  - **Dung lượng ổ đĩa mô phỏng (`/mnt/his-small-wal`)**: Đầy `100%` (`56M Size / 55M Used / 0 Avail`).
  - *Ghi chú trung thực*: 2 luật cảnh báo `HIS_DiskSpaceLow` và `HIS_BackupStaleOrDrillFailed` đã được cài đặt và unit-test (`promtool`) sẵn trong `his-alerts.yml` để tự động bắn khi gắn ổ thật và quá hạn 26h trên Production (trong bài diễn tập nhanh trên lab, `his-node-exp` không gắn `/mnt` host và thời gian mô phỏng `< 26h`).

![alt text](image-15.png)

---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Kiểm tra trạng thái đẩy WAL (`pg_stat_archiver`)**:
   ```bash
   docker exec -u postgres "$LEADER" psql -d his_db -x -c "SELECT archived_count, last_archived_wal, failed_count, last_failed_wal, last_failed_time FROM pg_stat_archiver;"
   ```
   ![alt text](image-13.png)

2. **Kiểm tra số tệp WAL tồn đọng (`.ready`) và dung lượng `pg_wal`**:
   ```bash
   docker exec -u postgres "$LEADER" bash -c 'echo "WAL files: $(ls -1 /var/lib/postgresql/data/pg_wal | grep -E "^[0-9A-F]{24}$" | wc -l)"; echo "Pending .ready: $(ls -1 /var/lib/postgresql/data/pg_wal/archive_status/*.ready 2>/dev/null | wc -l)"; du -sh /var/lib/postgresql/data/pg_wal'
   ```
   ![Số tệp WAL và Pending .ready bị kẹt](image-11.png)

3. **Đọc log lỗi thực tế của `pgBackRest` & chạy `check`**:
   ```bash
   docker exec "$LEADER" bash -c 'tail -n 20 /var/log/pgbackrest/*.log'
   docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod check || true
   ```
   ![Log pgBackRest báo lỗi CryptoError sai khóa mã hóa](image-12.png)

---

## 3. Nguyên nhân gốc
- Khóa mã hóa kho sao lưu (`repo*-cipher-pass` trong `/etc/pgbackrest/pgbackrest.conf`) bị sai lệch làm `archive_command` (`pgbackrest --stanza=his-prod archive-push %p`) **thất bại liên tiếp**.
- Do cơ chế an toàn của PostgreSQL, các tệp WAL **chưa được archive thành công tuyệt đối không được phép xóa/tái sử dụng** (`*.ready` tích tụ trong `pg_wal/archive_status`), dẫn đến thư mục `pg_wal` phình to dần làm chậm I/O và cuối cùng đầy cứng ổ CSDL khiến PostgreSQL ngừng nhận ghi.

---

## 4. Cách khắc phục (An toàn, không làm mất dữ liệu)
- **Nguyên tắc tối quan trọng**: **TUYỆT ĐỐI KHÔNG xóa tay bất kỳ tệp nào trong `/var/lib/postgresql/data/pg_wal/`**, vì làm vậy sẽ đứt chuỗi WAL, làm hỏng cụm PostgreSQL và mất khả năng phục hồi PITR.
- **Các bước xử lý chuẩn**:
  1. *(Nếu ổ đã đầy 100% không mở được shell/log)* Giải phóng tạm tệp không phải dữ liệu DB (log ứng dụng cũ, file tạm `/tmp`) hoặc gắn mở rộng thêm dung lượng tạm để PostgreSQL sống lại.
  2. Khôi phục đúng khóa mã hóa `PGBACKREST_CIPHER_PASS` (và thông số S3 RustFS) trong `/etc/pgbackrest/pgbackrest.conf` (quyền `postgres:postgres`, `0640`).
  3. Kiểm tra lại kết nối & giải mã stanza tới cả Repo 1 (Site A) và Repo 2 (Site B):
     ```bash
     docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod check
     ```
  4. Ép luân chuyển và chạy `CHECKPOINT` để PostgreSQL tự động archive toàn bộ WAL tồn đọng lên kho RustFS rồi tự thu hồi/tái sử dụng `pg_wal`:
     ```bash
     docker exec -u postgres "$LEADER" psql -d his_db -c "SELECT pg_switch_wal(); CHECKPOINT;"
     ```
  5. Chạy 1 bản backup diff xác nhận sao lưu thông suốt hoàn toàn và gỡ ổ đĩa giả lập đầy đĩa:
     ```bash
     docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod backup --type=diff
     umount /mnt/his-small-wal && rmdir /mnt/his-small-wal && rm -f /tmp/his-small-wal.img
     ```

---

## 5. Kiểm tra lại & Bằng chứng Trước / Sau xử lý
```bash
docker exec -u postgres "$LEADER" psql -d his_db -x -c "SELECT archived_count, last_archived_wal, last_archived_time, failed_count, last_failed_time FROM pg_stat_archiver;"
docker exec -u postgres "$LEADER" bash -c 'echo "WAL files: $(ls -1 /var/lib/postgresql/data/pg_wal | grep -E "^[0-9A-F]{24}$" | wc -l)"; echo "Pending .ready: $(ls -1 /var/lib/postgresql/data/pg_wal/archive_status/*.ready 2>/dev/null | wc -l)"; du -sh /var/lib/postgresql/data/pg_wal'
```

| Hạng mục kiểm tra | Trước khi xử lý (Sự cố) | Sau khi xử lý (Phục hồi) |
| :--- | :--- | :--- |
| **`pgbackrest --stanza=his-prod check`** | `ERROR [095] CryptoError: unable to flush` | Thành công `0` lỗi, chạy tiếp `backup --type=diff` thành công |
| **`pg_stat_archiver`** | `archived_count = 26`, kẹt `...000015` (`failed_count = 10 → 61`) | **`archived_count = 41`** (`000000020000000000000022.00000028.backup`), `last_archived_time` (`07:47:25Z`) mới hơn `last_failed_time` (`07:46:34Z`) |
| **WAL chờ đẩy (`Pending .ready`)** | **`10` tệp WAL kẹt** (`20` files, `321M`) | **`0` tệp chờ** *(100% WAL tồn đọng đã đẩy lên kho an toàn, giữ pool WAL tái chế theo `max_wal_size`, không xóa tay tệp nào)* |
| **Ổ đĩa nhỏ `/mnt/his-small-wal`** | `56M / 55M Used` (`100%` đầy) | Đã giải phóng & gỡ an toàn |

![Kết quả khắc phục và kiểm tra SAU xử lý S2](image-14.png)

---

## 6. Cách chặn tái diễn
1. **Cảnh báo sớm ngay từ lần archive lỗi đầu tiên**: Giám sát metric `pg_stat_archiver_failed_count` (hoặc tốc độ tăng `failed_count > 0` trong 15 phút) thay vì đợi đến khi quá 26 giờ hoặc đầy đĩa.
2. **Tách phân vùng riêng & theo dõi ngưỡng đĩa chặt hơn**: Đặt `pg_wal` trên volume/ổ riêng tách khỏi OS/log và cảnh báo sớm khi mức sử dụng ổ đạt `> 80%`.
3. **Quản lý cấu hình & khóa tập trung**: Sinh tệp `pgbackrest.conf` hoàn toàn tự động từ OpenBao / OpenTofu, cấm chỉnh sửa thủ công trên máy chủ CSDL.
