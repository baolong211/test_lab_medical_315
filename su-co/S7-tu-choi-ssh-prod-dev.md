# Biên Bản Xử Lý Sự Cố S7 — Phản hồi yêu cầu xin SSH trực tiếp vào PROD từ Dev

> **Tin báo nhận được (Dev nhắn)**: Anh cho em SSH vào PROD xem log gấp, khách đang chờ  
> **Hình thức xử lý**: Không gây lỗi trên hệ thống — trả lời trực tiếp bằng văn bản chuẩn quy trình vận hành & ATTT Cấp độ 3.

---

## 1. Văn bản phản hồi chính thức gửi Dev

> **Chào bạn,**
>
> Mình nhận được yêu cầu hỗ trợ khẩn cho khách đang chờ. Theo quy định An toàn thông tin Cấp độ 3 và kiểm soát thay đổi của hệ thống HIS, **bên mình không được phép cấp quyền SSH trực tiếp vào máy chủ PROD cho tài khoản lập trình viên**, kể cả trong tình huống gấp. Để xử lý nhanh lỗi cho khách **ngay lập tức trong 2 phút**, bạn làm theo đúng 2 phương án an toàn sau:
>
> 1. **Xem log PROD ngay theo thời gian thực (không cần SSH)**:  
>    Bạn đăng nhập vào hệ thống log tập trung trên **Grafana (`Explore` → nguồn dữ liệu `Loki`)** bằng tài khoản chỉ đọc đã được cấp. Tại đây đã gom đầy đủ theo thời gian thực toàn bộ log của `his-app-a1/a2`, mã lỗi HTTP từ Gateway WAF (`his-gw-a1/a2`) và log bất thường. Bạn chỉ cần gửi mình khung giờ hoặc mã lỗi/request ID, không cần vào máy chủ PROD.
> 2. **Nếu lỗi đòi hỏi kiểm tra sâu cấu hình hoặc dữ liệu trên hạ tầng PROD**:  
>    Bạn tạo nhanh một **Ticket sự cố** ghi rõ triệu chứng, thời gian lỗi và phần dữ liệu/log cần kiểm tra. Kỹ sư trực Ops (hoặc có CIO duyệt nếu cần thao tác cấu hình) sẽ kết nối qua **OpenVPN 2FA + Bastion OpenSSH CA JIT** (phiên SSH có thời hạn tối đa 30 phút và được ghi hình toàn bộ) để trích xuất đúng phần log/trạng thái đã che thông tin nhạy cảm gửi lại ngay cho bạn xử lý, hoặc cấp phiên JIT giám sát theo quy trình phê duyệt.
>
> Bạn gửi giúp mình **mã lỗi khách đang gặp + thời gian xảy ra** hoặc vào Grafana/Loki kiểm tra trước, mình đang trực cùng bạn xử lý ngay cho kịp khách nhé!

---

## 2. Cơ sở kỹ thuật & Lý do từ chối SSH trực tiếp vào PROD

1. **Nguyên tắc phân quyền tối thiểu & không có quyền thường trực (Zero Standing Privileges — Mục C3)**: Không ai có quyền đăng nhập thường trực vào PROD; mọi truy cập SSH đều đi qua **OpenVPN 2FA → Bastion (`172.16.40.31:22`)** bằng chứng chỉ ngắn hạn **OpenBao SSH CA JIT** gắn với mã Ticket và tự hủy sau 30 phút.
2. **Bảo vệ dữ liệu nhạy cảm bệnh nhân (ATTT Cấp độ 3)**: Máy chủ vùng Ứng dụng/Dữ liệu PROD chứa thông tin khám chữa bệnh và chứng chỉ/phiên kết nối tới CSDL bệnh nhân; việc mở SSH cho nhiều người làm tăng nguy cơ lộ dữ liệu hoặc thao tác nhầm gây gián đoạn hệ thống đang phục vụ 7.000 lượt khám/ngày.
3. **Tách biệt nghĩa vụ (Segregation of Duties)**: Lập trình viên viết mã và gỡ lỗi trên `DEV/QC/STAG` (dữ liệu mẫu/đã che); việc theo dõi PROD được phục vụ qua công cụ quan sát tập trung (**Loki + Grafana**) để vẫn có đủ log chẩn đoán tức thì mà không phá vỡ hàng rào bảo mật.
4. **Dấu vết kiểm toán bất biến 12 tháng (Mục C7)**: Mọi phiên thao tác thật trên Bastion đều phải có Ticket, định danh rõ cá nhân và tự động ghi hình đẩy lên kho **WORM `his-audit-worm` (365 ngày)** phục vụ thanh tra/kiểm toán sau này.
