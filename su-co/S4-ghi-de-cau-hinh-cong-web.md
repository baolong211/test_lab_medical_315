# Biên Bản Xử Lý Sự Cố S4 — Hệ thống khác ghi đè cấu hình cổng Web gây lỗi HTTPS

> **Tin báo nhận được**: Sáng nay tất cả các trang báo lỗi HTTPS   
> **Cách tự gây trên lab**: Giả lập một hệ thống khác dùng chung cổng web ghi đè tệp cấu hình cổng (`runtime/nginx/conf.d/prod.conf`) rồi khởi động lại cổng (`his-gw-a1`, `his-gw-a2`).

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận sự cố**: `2026-12-15 15:50:32`
- **Hiện tượng nghiệp vụ**: Toàn bộ người dùng truy cập `https://his.internal` (và/hoặc các domain qua Gateway) đều bị lỗi HTTPS / từ chối kết nối trên cổng `443`.
- **Cảnh báo nhận được**:
  - **Prometheus / Blackbox Exporter (`S1`)**: `HIS_WebsiteDown` (*"Blackbox probe vào HTTPS VIP Site A trả về lỗi trong 1 phút liên tục"*).
  - **Docker Engine**: Cả `his-gw-a1` và `his-gw-a2` lập tức rơi vào vòng lặp **`Restarting (1)`** do bước `nginx -t` trong entrypoint thất bại vì không tìm thấy chứng chỉ `/etc/nginx/certs/external-portal.crt`.

![alt text](image-20.png)
![alt text](image-21.png)
![alt text](image-22.png)
---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Kiểm tra trạng thái cổng Web & thử kết nối HTTPS**:
   ```bash
   docker ps --filter "name=his-gw-a" --format "table {{.Names}}\t{{.Status}}"
   curl_his -v https://his.internal/health || true
   ```
2. **Kiểm tra cấu hình đang nạp trong Nginx & so sánh (`diff`) với mã nguồn chuẩn trong Git**:
   ```bash
   docker logs --tail 30 his-gw-a1
   diff -u infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf || true
   ```
   ![alt text](image-23.png)
   ![alt text](image-24.png)

---

## 3. Nguyên nhân gốc
- Quy trình triển khai của một hệ thống khác (`external-portal`) dùng chung cụm Web Gateway đã **ghi đè trực tiếp** lên tệp cấu hình `runtime/nginx/conf.d/prod.conf`, xóa mất khối `upstream his_prod_app` và trỏ sai đường dẫn `ssl_certificate` sang `/etc/nginx/certs/external-portal.crt` không tồn tại — khiến `nginx -t` thất bại ngay lúc khởi động và kéo sập toàn bộ các domain dùng chung cổng `:443`.

---

## 4. Cách khắc phục (Nhanh, an toàn, đúng nguồn chuẩn)
1. **Khôi phục đúng tệp cấu hình chuẩn từ mã nguồn Git / OpenTofu** (tuyệt đối không tự gõ sửa vội bằng tay không kiểm chứng):
   ```bash
   cp infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf
   ```
2. **Khởi động lại / nạp lại cấu hình 2 cổng Web**:
   ```bash
   docker restart his-gw-a1 his-gw-a2
   ```
3. **Kiểm tra cú pháp (`nginx -t`) trên cả 2 nút Gateway**:
   ```bash
   docker exec his-gw-a1 nginx -t
   docker exec his-gw-a2 nginx -t
   ```


---

## 5. Kiểm tra lại & Bằng chứng Trước / Sau xử lý
```bash
sleep 12
docker ps --filter "name=his-gw-a" --format "table {{.Names}}\t{{.Status}}"
```

| Hạng mục kiểm tra | Trước khi xử lý (Sự cố) | Sau khi xử lý (Phục hồi) |
| :--- | :--- | :--- |
| **Trạng thái `his-gw-a1/a2`** | `Restarting (1)` (Nginx fail `nginx -t`, không khởi động được) | `Up (healthy)` trên cả 2 nút (`his-gw-a1`, `his-gw-a2`) |
| **Truy cập HTTPS 4 môi trường** | Lỗi HTTPS / `Connection refused` trên toàn bộ cổng `:443` | Cả 4 môi trường (`his / dev / qc / stag.his.internal`) trả **`HTTP 200`**, Grafana Lớp 1 hồi về **`UP`** (`p95 = 9.500 ms`) |
| **Cảnh báo `HIS_WebsiteDown`** | `firing` | Tự động chuyển `resolved` |

![alt text](image-25.png)
![alt text](image-26.png)

---

## 6. Cách chặn tái diễn
1. **Cô lập tệp cấu hình theo từng hệ thống / môi trường**: Mỗi hệ thống chỉ được phép ghi vào tệp riêng (`conf.d/<ten_he_thong>.conf`, ví dụ `his-prod.conf`, `lis.conf`, `pacs.conf`), đúng nguyên tắc *"sửa hệ này không ảnh hưởng hệ khác"*.
2. **Cấm chỉnh sửa trực tiếp trên server**: Mọi thay đổi cấu hình Gateway phải đi qua **GitLab Merge Request** có bước kiểm tra bắt buộc `nginx -t` và chỉ `CI/CD` hoặc `OpenTofu` có quyền cập nhật (gắn mount `:ro` hoặc khóa quyền ghi theo user sở hữu).
3. **Nạp cấu hình không gián đoạn**: Luôn chạy `nginx -t && nginx -s reload` thay vì `restart` thẳng, nếu `nginx -t` lỗi thì hủy thao tác ngay.
