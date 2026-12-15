# Biên Bản Xử Lý Sự Cố S1 — Cụm CSDL chuyển sang chỉ đọc (Mất Quorum etcd)

> **Tin báo nhận được**: Không lưu được phiếu, báo chỉ đọc  
> **Cách tự gây trên lab**: Dừng `2/3` thành viên của bộ bầu chọn cụm CSDL `docker stop his-etcd-a2 his-etcd-a3`.

---

## 1. Hiện tượng & Cảnh báo nhận được
- **Giờ ghi nhận sự cố**: `Dec 15, 2026, 11:44 AM`
- **Hiện tượng**: Cổng Web vẫn truy cập trang tĩnh nhưng toàn bộ thao tác ghi phiếu (`POST /orders`) thất bại; endpoint kiểm tra sức khỏe `/health` trả về mã HTTP **`503 Service Unavailable`** với lý do `db_read_only`.
![alt text](image.png)
- **Cảnh báo nhận được**:
  - **Prometheus / Alertmanager (`S1`)**: `HIS_PostgresDownOrNoPrimary` (*"PostgreSQL hoặc cụm Patroni/etcd mất khả năng phục vụ — mất quorum etcd (< 2/3 nút)"*).
  - **GoAlert On-Call**: Bắn thông báo khẩn S1 cho kỹ sư trực ca (tự leo thang lên CIO sau 15 phút nếu chưa ACK).


![alt text](image-1.png)
![alt text](image-4.png)


---

## 2. Chẩn đoán dựa trên bằng chứng (Lệnh & Log)
1. **Kiểm tra trạng thái cụm bầu chọn `etcd`**:
   ```bash
   docker exec his-etcd-a1 etcdctl --endpoints=http://172.16.30.11:2379,http://172.16.30.12:2379,http://172.16.30.13:2379 endpoint health --write-out=table
   ```
   ![alt text](image-2.png)
2. **Kiểm tra vai trò cụm CSDL Patroni & API `/health` ứng dụng**:
   ```bash
   docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   curl_his -i -s https://his.internal/health
   ```
   ![alt text](image-3.png)

---

## 3. Nguyên nhân gốc
- Cụm `etcd` gồm 3 thành viên bị mất `2/3` nút (`his-etcd-a2`, `his-etcd-a3`), chỉ còn `1/3` nút sống nên **không đạt đa số (quorum $\ge 2/3$)** để duy trì hoặc gia hạn khóa bầu chọn Leader.
- Theo thiết kế an toàn chống **Split-Brain** của Patroni, khi mất liên lạc với quorum DCS (`etcd`), nút Primary bắt buộc phải tự hạ quyền về **read-only (`pg_is_in_recovery() = true`)** và HAProxy đóng luồng ghi để bảo vệ toàn vẹn dữ liệu, tuyệt đối không ghi liều khi mất trọng tài.

---

## 4. Cách khắc phục (Không mất dữ liệu)
- **Nguyên tắc an toàn**: Tuyệt đối **không** dùng lệnh `patronictl failover --force` hay chỉnh tay chế độ đọc-ghi của PostgreSQL khi quorum `etcd` chưa hồi phục, vì làm vậy dễ dẫn đến Split-Brain lệch dữ liệu giữa các nút.
- **Các bước xử lý**:
  1. Kiểm tra nguyên nhân dừng của `his-etcd-a2` và `his-etcd-a3` (đĩa, RAM, trạng thái container `docker logs --tail 30 his-etcd-a2`).
  ```text
  Nguyên nhân dừng là các tiến trình bị đóng do nhận lệnh docker stop
  ```
  ![alt text](image-5.png)

  2. Khởi động lại 2 thành viên `etcd` để khôi phục quorum (`3/3` nút sống):
     ```bash
     docker start his-etcd-a2 his-etcd-a3
     ```

  3. Chờ `~5–10 giây` để `etcd` đồng bộ Raft Leader và Patroni tự động nhận lại khóa Primary trên cụm PostgreSQL.

---

## 5. Kiểm tra lại & Bằng chứng Trước / Sau xử lý
1. Kiểm tra cụm `etcd`, Patroni và thử ghi dữ liệu qua HTTPS:
   ```bash
   docker exec his-etcd-a1 etcdctl --endpoints=http://172.16.30.11:2379,http://172.16.30.12:2379,http://172.16.30.13:2379 endpoint health --write-out=table
   docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   curl_his -s https://his.internal/health
   ```

   ![alt text](image-8.png)
   ![alt text](image-9.png)
2. **Bảng đối chiếu Trước / Sau**:

| Hạng mục kiểm tra | Trước khi xử lý (Sự cố) | Sau khi xử lý (Phục hồi) |
| :--- | :--- | :--- |
| **Quorum `etcd`** | 1/3 container Up, 0/3 endpoint healthy (mất quorum Raft) | `3/3` nút `is healthy = true` |
| **Trạng thái Patroni / DB** | Không có Leader, chế độ chỉ đọc | Đủ `Leader` + `Sync Standby` + `Replica` (`streaming`) |
| **Ứng dụng HIS (`/health`)** | HTTP `503` (`db_read_only`) | HTTP `200 OK`, ghi phiếu `POST /orders` thành công |
| **Cảnh báo `HIS_PostgresDownOrNoPrimary`** | `firing` (báo GoAlert) | Tự chuyển `resolved` |

![alt text](image-6.png)
![alt text](image-7.png)

---

## 6. Cách chặn tái diễn
1. **Phân tách vật lý 3 nút `etcd`**: Trên môi trường Production, đặt 3 thành viên `etcd` trên **3 máy chủ vật lý / hypervisor tách biệt nguồn điện và switch mạng**, không đặt chung 1 host.
2. **Cảnh báo sớm trước khi mất quorum**: Thêm luật cảnh báo mức `S2` ngay khi cụm `etcd` rớt `1/3` nút (`sum(etcd_server_has_leader) < 3` hoặc node exporter `up == 0`) để xử lý kịp thời trước khi mất nút thứ hai.
3. **Diễn tập định kỳ**: Đưa kịch bản S1 vào kiểm thử Chaos định kỳ (`make verify-chaos`) nhằm kiểm chứng cơ chế tự khóa ghi và tự phục hồi không cần can thiệp tay.
