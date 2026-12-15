# Biên Bản Xử Lý Sự Cố S3 — Xóa nhầm toàn bộ bảng đơn hàng & Khôi phục PITR

> **Tin báo nhận được**: «Lúc 15:27 kế toán lỡ xóa hết bảng đơn hàng»  
> **Cách tự gây trên lab**: Xóa toàn bộ bảng `orders` (`DELETE FROM orders;`), sau đó hệ thống vẫn tiếp tục ghi thêm 200 dòng mới.

---

## 0. Kịch bản tự gây sự cố trên lab
1. **Xác định Patroni Leader, chèn 5 dòng đánh dấu trước sự cố & lưu mốc UTC `$T_BEFORE`**:
   ```bash
   LEADER=$(docker exec his-pg-a1 curl -sf http://127.0.0.1:8008/cluster | jq -r '.members[] | select(.role=="leader") | .name')
   docker exec -i -u postgres "$LEADER" psql -d his_db <<'SQL'
   DELETE FROM orders WHERE patient_code LIKE 'PITR-%';
   INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
   SELECT 'PITR-CU-' || g, 'Ho so truoc xoa #' || g, 'Xet nghiem mau', 200000, 'completed', 'ketoan-test'
   FROM generate_series(1, 5) AS g;
   SELECT pg_switch_wal();
   SQL
   sleep 3
   T_BEFORE=$(docker exec -u postgres "$LEADER" psql -d his_db -tAc "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS+00');" | tr -d '\r\n')
   echo "T_BEFORE=$T_BEFORE | Gio VN: $(TZ=Asia/Ho_Chi_Minh date '+%Y-%m-%d %H:%M:%S %Z')"
   ```
2. **Xóa toàn bộ bảng `orders`, sau đó tiếp tục ghi thêm 200 dòng mới**:
   ```bash
   sleep 3
   docker exec -i -u postgres "$LEADER" psql -d his_db <<'SQL'
   DELETE FROM orders;
   INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
   SELECT 'PITR-MOI-' || g, 'Ho so moi sau su co #' || g, 'Kham moi', 150000, 'pending', 'tiepnhan-moi'
   FROM generate_series(1, 200) AS g;
   SELECT pg_switch_wal();
   SQL
   sleep 5
   ```

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận sự cố**: `2026-12-15 15:27:12 (+07:00)`
- **Hiện tượng nghiệp vụ**: Toàn bộ hồ sơ phiếu khám cũ trong bảng `orders` biến mất; nhân viên tiếp nhận vẫn đang tạo thêm các phiếu khám mới phát sinh sau thời điểm xóa nhầm.
- **Nguồn tin báo & Cảnh báo**: Tiếp nhận từ **tin báo trực tiếp của bộ phận kế toán** (*«Lúc 15:27 kế toán lỡ xóa hết bảng đơn hàng»*). Toàn bộ hạ tầng vẫn `UP` bình thường và cảnh báo `HIS_BusinessOrdersDrop` giữ trạng thái `INACTIVE` vì ngay sau khi xóa nhầm hệ thống vẫn phát sinh 200 đơn mới trong giờ hiện tại (`his_orders_last_hour = 200`). Sự cố thuộc nhóm sai sót dữ liệu (human error), cần xác minh bằng truy vấn bảng và nhật ký `pgaudit`.

![alt text](image-16.png)

---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Kiểm tra số lượng bản ghi hiện tại trong bảng `orders`**:
   ```bash
   docker exec -u postgres "$LEADER" psql -d his_db -c "SELECT COUNT(*) AS tong_hien_tai, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-CU-%') AS dong_cu, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-MOI-%') AS dong_moi FROM orders;"
   ```
2. **Truy vết audit log `pgaudit` trên Patroni Leader để xác định chính xác ai xóa, câu lệnh nào và vào giây nào**:
   ```bash
   docker logs --tail 200 "$LEADER" 2>&1 | grep -i "AUDIT.*DELETE FROM orders"
   ```
   ![alt text](image-17.png)

---

## 3. Nguyên nhân gốc
- Người dùng/tài khoản vận hành đã thực thi câu lệnh `DELETE FROM orders;` **thiếu điều kiện `WHERE`** (hoặc chạy nhầm vào CSDL PROD), làm xóa sạch toàn bộ dữ liệu cũ trước thời điểm `15:27`.

---

## 4. Cách khắc phục (PITR ra máy cô lập — KHÔNG ghi đè PROD)
- **Nguyên tắc sống còn**: **TUYỆT ĐỐI KHÔNG khôi phục đè trực tiếp lên cụm PROD đang chạy**, vì làm thế sẽ xóa sạch toàn bộ 200 dòng đơn hàng mới mà bác sĩ/lễ tân vừa ghi sau thời điểm `15:27`.
- **Các bước thực hiện**:
  1. Xác định mốc thời gian mục tiêu **`$T_BEFORE`** (ngay trước timestamp của dòng `AUDIT: ... DELETE FROM orders` trong log `pgaudit`).
  2. Chạy khôi phục về thời điểm (**PITR**) ra một **container PostgreSQL cô lập** từ kho sao lưu RustFS Site B:
     ```bash
     bash infra/scripts/pitr_restore.sh --target-time="2026-12-15 08:27:05+00"
     ```
     *(Script tự dựng container `his-pg-pitr-temp` riêng trên `net-b-data`, kéo base backup + replay WAL đến đúng giây `$T_BEFORE`, xuất phần dữ liệu `orders` trước khi bị xóa và thực hiện `INSERT ... ON CONFLICT DO NOTHING` trộn lại vào bảng `orders` của PROD.)*

---

## 5. Kiểm tra lại & Bằng chứng Trước / Sau xử lý
```bash
docker exec -u postgres "$LEADER" psql -d his_db -c "SELECT COUNT(*) AS tong_sau_pitr, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-CU-%') AS dong_cu_phuc_hoi, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-MOI-%') AS dong_moi_giu_nguyen FROM orders;"
```

| Hạng mục kiểm tra | Trước khi xử lý (Sau xóa nhầm) | Sau khi xử lý (Sau PITR) |
| :--- | :--- | :--- |
| **Dữ liệu cũ trước `15:27`** | `0/22` bản ghi (mất toàn bộ `DELETE 22`) | Đủ **`22/22`** bản ghi cũ (`17` nền + `5/5` đánh dấu), tổng sau PITR = **`222`** bản ghi |
| **Dữ liệu mới phát sinh sau `15:27`** | `200` bản ghi | Giữ nguyên vẹn `200/200` bản ghi (`0` mất giao dịch mới) |
| **Tình trạng cụm PROD** | Hoạt động bình thường | Không downtime, không ghi đè cụm chính |

![alt text](image-18.png)
![alt text](image-19.png)

---

## 6. Cách chặn tái diễn
1. **Phân quyền tối thiểu (Least Privilege)**: Tài khoản ứng dụng `his_app` và nhân sự nghiệp vụ không được phép chạy `DELETE`/`TRUNCATE` hàng loạt không có điều kiện trên CSDL PROD; chỉ giữ quyền thao tác qua giao diện ứng dụng có kiểm soát.
2. **Xóa mềm (Soft Delete)**: Thiết kế bảng nghiệp vụ quan trọng sử dụng cột `deleted_at` / `status = 'cancelled'` thay vì xóa vật lý (`DELETE`).
3. **Diễn tập khôi phục tự động định kỳ**: Duy trì `infra/scripts/dr_drill.sh` hằng ngày để luôn chắc chắn bản sao lưu + WAL trên Site B có thể PITR thành công bất kỳ lúc nào.
