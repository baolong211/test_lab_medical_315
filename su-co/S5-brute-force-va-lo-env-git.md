# Biên Bản Xử Lý Sự Cố S5 — Dò mật khẩu quản trị & Lộ tệp `.env` chứa mật khẩu trong Git

> **Tin báo nhận được**: Có hàng nghìn lần đăng nhập sai vào tài khoản quản trị từ một dải IP lạ; trong repo có file chứa mật khẩu CSDL   
> **Cách tự gây trên lab**: Bắn script dò mật khẩu liên tiếp vào `/login` kết hợp commit một tệp `.env` chứa mật khẩu mẫu vào nhánh `develop`.

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận sự cố**: `2026-12-15 16:34:27`
- **Hiện tượng**: Lưu lượng đăng nhập thất bại vào tài khoản `admin` tăng vọt từ một IP ngoài; rà soát nhánh `develop` thấy xuất hiện tệp `.env` chứa mật khẩu ứng dụng/CSDL ở dạng văn bản rõ.
- **Cảnh báo nhận được**:
  - **Nginx / WAF**: Trả mã **`429 Too Many Requests`** từ vùng giới hạn `limit_req zone=his_login`.
  - **Prometheus (`S1`)**: `HIS_AdminAuthAnomaly` (*"Phát hiện đăng nhập quản trị thất bại liên tiếp bất thường"*).

  ![alt text](image-27.png)
  ![alt text](image-28.png)
  ![alt text](image-29.png)
  - **GitLab CI / `gitleaks`**: Phát hiện tệp bí mật trong lịch sử commit nhánh `develop`.

  ![alt text](image-31.png)
  ![alt text](image-32.png)
  ![alt text](image-34.png)

---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Kiểm tra log WAF Gateway & Loki để xác định IP nguồn và tài khoản bị dò**:
   ```bash
   docker logs --tail 40 his-gw-a1 2>&1 | grep '"/login"'
   ```
2. **Quét toàn bộ lịch sử repo để xác định commit, tác giả và nội dung tệp `.env` bị lộ**:
   ```bash
   docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local gitleaks detect --source . -v || true
   ```
3. **Kiểm tra audit log (`pgaudit`, `openbao-audit`)** xem mật khẩu bị lộ đã từng bị kẻ tấn công dùng để đăng nhập trái phép hay chưa.

---

## 3. Nguyên nhân gốc
- **Vế 1**: Tấn công dò mật khẩu (brute-force) tự động nhắm vào giao diện quản trị `/login`.
- **Vế 2**: Lập trình viên đưa nhầm tệp `.env` chứa mật khẩu lên kho Git nhánh `develop` do không dùng kho bí mật hoặc bỏ qua kiểm tra trước khi commit.

---

## 4. Cách khắc phục (Triệt để — Coi bí mật đã lộ hoàn toàn)
> **Nguyên tắc bảo mật bắt buộc**: Một khi mật khẩu đã nằm trong commit Git, **chỉ xóa file `.env` ở commit mới nhất là KHÔNG ĐỦ** vì ai đọc repo vẫn xem lại được trong lịch sử cũ. Phải làm đủ **4 bước**:

1. **Chặn dải IP tấn công ở tầng Gateway**: Bổ sung rule `deny <IP_tan_cong>;` tại cấu hình Nginx Gateway WAF và reload sau `nginx -t` (cùng cơ chế `limit_req` `5r/m` đang khóa luồng `/login`).
2. **Xoay ngay toàn bộ mật khẩu bị nghi lộ (không downtime)**:
   ```bash
   make rotate-db-pass
   ```
   *(OpenBao xoay mật khẩu `his_app` trên PostgreSQL và nạp lại cho `his-app-a1/a2` qua `SIGHUP`, vô hiệu hóa ngay mật khẩu cũ mà không sửa mã hay gián đoạn dịch vụ; đồng thời đổi mật khẩu tài khoản `admin` nếu bị lộ.)*
3. **Xóa sạch vĩnh viễn tệp `.env` khỏi toàn bộ lịch sử Git**:
   ```bash
   docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local \
     git-filter-repo --path .env --invert-paths --force
   ```
4. **Đẩy lại lịch sử đã làm sạch lên nhánh được bảo vệ** (chỉ thực hiện sau khi kiểm soát nhánh) và hủy các token/phiên đăng nhập cũ nghi ngờ.

---

## 5. Kiểm tra lại & Bằng chứng Trước / Sau xử lý
```bash
# Quét lại toàn bộ lịch sử Git -> bắt buộc 0 leaks:
docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local gitleaks detect --source . -v
```

| Hạng mục kiểm tra | Trước khi xử lý (Sự cố) | Sau khi xử lý (Khắc phục) |
| :--- | :--- | :--- |
| **Luồng dò mật khẩu `/login`** | Hàng loạt request tấn công -> bị hãm `429` + cảnh báo `HIS_AdminAuthAnomaly` | IP tấn công bị chặn triệt để, cảnh báo chuyển `resolved` |
| **Quét `gitleaks` trên repo** | Phát hiện file `.env` chứa mật khẩu trong lịch sử commit | **0 leaks** trên toàn bộ lịch sử sau `git-filter-repo` |
| **Mật khẩu DB `his_app`** | Giá trị cũ bị lộ trong `.env` | Đã xoay mới qua OpenBao (`make rotate-db-pass`), `RestartCount = 0` |

![alt text](image-30.png)
![alt text](image-33.png)
![alt text](image-35.png)

---

## 6. Cách chặn tái diễn
1. **Chốt chặn bắt buộc tại Merge Request (CI Gate)**: Bật job `secret_scan` (`gitleaks`) chặn gộp mọi MR chứa bí mật (đã kiểm chứng trên GitLab Runner trong `verify-cicd`).
2. **Khóa `.gitignore` + Pre-commit hook cục bộ**: Luôn loại trừ `.env`, `*.key`, `*.pem`, `runtime/` trong `.gitignore` và cài hook chặn từ máy lập trình viên trước khi `git commit`.
3. **Không dùng mật khẩu tĩnh trong mã nguồn**: Mọi môi trường đều nạp bí mật qua biến môi trường / OpenBao tại thời điểm chạy, tuyệt đối không cấp thông số STAG/PROD cho nhánh `feature/*` hoặc máy dev.
