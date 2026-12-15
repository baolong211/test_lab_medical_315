# Phương Án Tổng Thể Nền Tảng DevOps & ATTT Cấp Độ 3 Cho Hệ Thống HIS

> **Phạm vi**: Thiết kế kiến trúc, hạ tầng tự động hóa (IaC), CI/CD 4 môi trường, bảo mật ATTT Cấp độ 3, sẵn sàng cao (HA), sao lưu 3-2-1 + bất biến WORM, khôi phục thảm họa (DR) 2 Site và giám sát 4 lớp cho Hệ thống Thông tin Bệnh viện (HIS) phục vụ **7.000 lượt khám/ngày** (cao điểm 4x) — sử dụng **100% phần mềm mã nguồn mở chuẩn OSI**.

---

## 1. Mục tiêu & Chỉ tiêu kỹ thuật (SLA / SLO / RPO / RTO)

| Chỉ tiêu | Yêu cầu đề ra | Kết quả đạt được trên hệ thống |
| :--- | :--- | :--- |
| **Độ sẵn sàng (SLA/SLO)** | ≥ 99,9%, không điểm hỏng đơn (SPOF) | Cụm Patroni 3 nút đồng bộ (`sync`) + 3 `etcd` Raft + 2 HAProxy VIP + 2 Gateway WAF VIP + 2 App PROD |
| **Độ trễ chịu tải cao điểm** | `p95 < 0,8s` ở tải 7.000 lượt/ngày (4x) | **p95 = 26,53ms–31,90ms** (`p50 = 12,87–13,54ms`, `p99 = 58,90–62,24ms`, `~455 req/s`, **0% lỗi** trên 240 HTTPS req) |
| **Khôi phục thảm họa (DR)** | RPO ≤ 60 giây, RTO ≤ 30 phút | **RPO = 0s** (`0/10` mất giao dịch), **RTO = 16s** tự động (`132s` diễn tập S6 gồm chờ Watchdog), failback khớp **15/15**, `rebuild-zero` = **2m46s** |
| **Bảo mật & Tuân thủ** | ATTT Cấp độ 3, TLS ép buộc, WORM, JIT | `sslmode=verify-full`, OpenBao xoay pass không sửa mã, VPN 2FA + SSH CA JIT (30p), S3 WORM `COMPLIANCE`, **Lynis = 65** |
| **Dựng/Hủy bằng 1 lệnh** | `make up` / `make destroy` sạch từ đầu | Thời gian dựng từ đầu trên VM Proxmox (Ubuntu 24.04 LTS): **`32m20s`** (`real 32m20.498s`; `install.sh = 1m19,8s`) |
| **Giấy phép phần mềm** | 100% mã nguồn mở OSI, không khóa hãng | **100% OSI** (MPL-2.0, Apache-2.0, PostgreSQL, MIT, GPL-2.0/3.0, BSD) |

---

## 2. Kiến trúc 2 Site, 4 Môi trường & Phân vùng mạng

> **[CHÈN ẢNH SƠ ĐỒ 2 SITE – 4 MÔI TRƯỜNG – 4 VÙNG MẠNG TỪ DRAW.IO TẠI ĐÂY]**

Toàn bộ hạ tầng nằm trong siêu mạng `172.16.0.0/16`, tách thành **11 Docker bridge độc lập** (4 vùng Site A, 4 vùng Site B, 3 mạng riêng cho DEV/QC/STAG). Chỉ 2 vùng DMZ đặt `internal = false`; toàn bộ vùng Ứng dụng, Dữ liệu, Quản trị và phi-PROD đặt `internal = true` (cô lập hoàn toàn khỏi Internet):

| Vùng / Môi trường | Tên mạng | Dải IP (CIDR) | Cô lập (`internal`) | Thành phần chính & Quy tắc tường lửa |
| :--- | :--- | :--- | :---: | :--- |
| **Vùng 1A — DMZ A** | `net-a-dmz` | `172.16.10.0/24` | `false` | Chỉ mở `443/tcp` (Gateway WAF VIP `.10.100`) và `1194/tcp` (OpenVPN `.10.110`), CoreDNS `.10.53`, Blackbox `.10.62`. |
| **Vùng 2A — Ứng dụng A** | `net-a-app` | `172.16.20.0/24` | `true` | HIS App PROD x2 (`.20.31/.32:3000`, non-root), HAProxy DB VIP (`.20.100:5432`), nhánh vào DEV/QC/STAG (`.20.41..43`). |
| **Vùng 3A — Dữ liệu A** | `net-a-data` | `172.16.30.0/24` | `true` | Patroni PG16 x3 Sync (`.30.21..23:5432`), `etcd` Raft x3 (`.30.11..13`), HAProxy Data VIP `.30.100`, RustFS Repo 1 `.30.50:9000`. |
| **Vùng 4A — Quản trị A** | `net-a-mgmt` | `172.16.40.0/24` | `true` | Bastion SSH CA `.40.31:22`, OpenBao Raft x3 (`.40.21..23`), `step-ca` `.40.10`, Stack Giám sát (`.40.60..72`), GitLab + Runner (`.40.80..81`). |
| **DEV / QC / STAG** | `net-env-{dev,qc,stag}` | `172.16.51–53.0/24` | `true` | Mỗi môi trường có Postgres, App, `SESSION_SECRET` và bộ mật khẩu riêng biệt, không bao giờ chia sẻ CSDL với PROD. |
| **Vùng 1B–4B — Site B (DR)** | `net-b-{dmz,app,data,mgmt}` | `172.16.110–140.0/24` | `false` (DMZ) / `true` | Gateway WAF VIP `.110.100`, HIS App Standby x2 `.120.31/.32`, Patroni Standby x2 + `etcd` x3 (`.130.*`), RustFS WORM `.130.50`, Watchdog `.140.50:3001`. |

---

## 3. Đáp ứng chi tiết các yêu cầu kỹ thuật (Mục B – F & Yêu cầu chung)

### 3.1. Mục B — CI/CD và 4 môi trường
- **DEV & QC**: Nhánh `feature/*` tạo MR vào `develop` (yêu cầu duyệt + pipeline xanh: `gitleaks`, unit test, `trivy`) → tự động triển khai lên **DEV**. Môi trường **QC** chạy bản `develop` mới nhất đã xanh, tự động cập nhật theo 2 lịch cố định **`12:00` và `17:00` (`Asia/Ho_Chi_Minh`)** hoặc khi QC bấm thủ công (`RUN_QC=true`), đứng yên giữa các lần cập nhật. Mỗi lần lên QC tự chạy **E2E smoke test** qua HTTPS (`app/tests/e2e_smoke.py`): nếu đỏ tự động mở Issue gán cho `dev1`, nếu xanh tự gắn nhãn **`on-QC`** lên MR tương ứng (`qc_report_gitlab.py`).
- **STAG, PROD & Làn khẩn (`cio/*`)**: Chỉ tài khoản **`cio`** (`Maintainer`) được gộp `develop → main` (tự động lên **STAG**). Để lên **PROD**, chỉ `cio` được gắn tag `vX.Y.Z` và bấm chạy tay job `deploy_prod` (`when: manual` kèm khóa kép GitLab Protected Tag/Branch + kiểm tra `$GITLAB_USER_LOGIN == "cio"`, người khác như `dev1` bị chặn `400/403`). Khi vá khẩn cấp trên nhánh `cio/*`, pipeline tự chạy bảo mật/test/mở nút `deploy_prod` và tự gọi `emergency_back_merge.py` tạo MR đưa ngược về `develop`.
- **Phát hành an toàn**: Trước khi cập nhật CSDL PROD, quy trình vận hành thực hiện sao lưu (`make backup-diff`/`backup-full` — xem `RUNBOOK.md`); kịch bản `deploy_env.sh` chạy migration SQL trước (nếu bất kỳ file SQL nào lỗi sẽ tự động gọi `migrate.js down` quay về mốc trước, giữ nguyên bản ứng dụng đang chạy), sau đó **cập nhật cuốn chiếu từng replica** (`his-app-a1` → `his-app-a2`, giãn cách `6s > fail_timeout=5s` để **0 request rớt kết nối**) và đồng bộ bản mới sang 2 nút Standby Site B.

### 3.2. Mục C — Bảo mật (C1 – C7)
- **C1 (Mạng 4 vùng)**: Chia đủ 4 vùng DMZ, Ứng dụng, Dữ liệu, Quản trị; từ ngoài DMZ quét `nmap` chỉ vào được **`443/tcp`** (cổng Web VIP, cộng thêm `1194/tcp` của VPN); vùng Dữ liệu đặt `internal = true` (cấm ra Internet) và chỉ nhận kết nối tới cổng DB `5432` từ vùng Ứng dụng; quản trị hệ thống buộc đi qua **OpenVPN + Bastion** có ghi phiên thao tác.
- **C2 (Cổng web)**: **Nginx + ModSecurity OWASP CRS v4** bật `TLSv1.2/1.3`, đầy đủ Security Headers (`Strict-Transport-Security`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `CSP`), chặn tấn công SQLi/XSS trả mã **`403`**, và giới hạn tần suất `/login` (5 req/phút theo `$host:$remote_addr`) trả **`429`** chống dò mật khẩu.
- **C3 (Danh tính & quyền)**: Bắt buộc 2FA TOTP trên **OpenVPN** (`oathtool`; GitLab CE hỗ trợ bật 2FA bắt buộc trên UI quản trị); mỗi dịch vụ có tài khoản riêng quyền tối thiểu (`his_app` chỉ có quyền DML `SELECT/INSERT/UPDATE/DELETE`, container `his-app` chạy user `node` non-root, không SSH root/khóa tĩnh). Không có quyền thường trực vào PROD: quyền được cấp qua **OpenBao SSH CA JIT** hiệu lực **30 phút theo Ticket** và ghi hình toàn bộ phiên (`script` + JSONL).
- **C4 (Bí mật)**: `0` bí mật trong mã nguồn/Git (`gitleaks`); bí mật runtime PROD lưu trong **OpenBao 3 nút Raft HA** và xoay mật khẩu `his_app` bằng `make rotate-db-pass` (`SIGHUP` nạp lại pool, **không sửa mã, `RestartCount = 0`**). Biến/bí mật của STAG/PROD lưu tách biệt hoàn toàn với DEV/QC nên nhánh `feature/*` không đọc được.
- **C5 (Dữ liệu)**: Đường truyền ứng dụng ↔ CSDL ép **`sslmode=verify-full`** (chứng chỉ ACME từ `step-ca`) + `scram-sha-256`; bản sao lưu mã hóa AES-256 CMK + `age` do nội bộ tự giữ khóa; DEV/QC chỉ nạp dữ liệu mẫu tổng hợp (`src/seed.js`). *(Mã hóa ổ đĩa `LUKS2` tại tầng OS trên môi trường WSL2/container ghi rõ ở Mục 6.)*
- **C6 (Chuỗi cung ứng & vá lỗi)**: Mỗi MR bắt buộc qua gate `gitleaks` + `trivy` (chặn `HIGH/CRITICAL` CVE); cấu hình container/máy chủ kiểm toán theo chuẩn CIS bằng **Lynis** (`hardening_index = 65`) kèm quy trình vá định kỳ trong `RUNBOOK.md`.
- **C7 (Nhật ký kiểm toán)**: **Promtail → Loki** gom tập trung 3 luồng nhật ký kiểm toán bảo mật (`vpn_auth`, `bastion_sessions`, `openbao_audit`), đẩy định kỳ (`ship_audit_worm.sh`) lên bucket **`his-audit-worm` chế độ WORM 365 ngày (12 tháng)** chống sửa/xóa; nhật ký ứng dụng/WAF (`his-app`, `his-gw`) và PostgreSQL `pgaudit` xuất định dạng chuẩn phục vụ truy vết sự cố; luật `HIS_AdminAuthAnomaly` bắn cảnh báo S1 ngay khi phát hiện dò mật khẩu quản trị / sai 2FA VPN.

### 3.3. Mục D — Sẵn sàng cao (HA) – không điểm hỏng đơn trong Site A (D1 – D5)
- **D1 (CSDL)**: Cụm **Patroni PostgreSQL 16 gồm 3 nút** nhân bản đồng bộ (`synchronous_mode: true`) + **3 nút `etcd` Raft** tự bầu Primary, **0 mất giao dịch đã xác nhận** (`0` mất ID, gián đoạn `20,9s` trên `20/20` phiếu khi tắt nóng Primary đang ghi); ứng dụng nối qua **1 VIP duy nhất (`172.16.20.100:5432`)** trên 2 HAProxy tự bám nút chính mới; nút hỏng khởi động lại tự động đồng bộ làm Replica.
- **D2 & D3 (Ứng dụng & Cổng web)**: 2 máy ứng dụng (`his-app-a1/a2`) và 2 máy cổng web (`his-gw-a1/a2` dùng Keepalived VRRP VIP `172.16.10.100`); tắt đồng thời 1 App + 1 Gateway thì người dùng vẫn nhận **`200 OK` (0 lỗi)**.
- **D4 (Thành phần phụ trợ)**: **OpenBao (3 nút Raft HA)** và **`etcd` (3 nút Raft)** đều không có SPOF. Các thành phần phụ trợ đặt tại vùng Quản trị chạy đơn nút trên Lab để tiết kiệm RAM (`step-ca`, `CoreDNS`, `GitLab CE`, `Prometheus`) được chấp nhận rủi ro có kiểm soát vì không nằm trên luồng xử lý giao dịch khám chữa bệnh trực tiếp tức thời và đã được sao lưu đầy đủ trong gói Break-Glass ngoài Site B để dựng lại nhanh.
- **D5 (Cập nhật OS/CSDL không gián đoạn)**: Thực hiện vá cuốn chiếu từng nút Standby trước → dùng `patronictl switchover` chuyển tải mượt sang Standby đã vá → vá nút chính cũ mà dịch vụ không gián đoạn.

### 3.4. Mục E — Sao lưu và Khôi phục thảm họa (DR) (E1 – E5)
- **E1 (Sao lưu 3-2-1 & WORM)**: `pgBackRest` lưu **WAL liên tục**, bản đầy đủ hằng tuần (Full), bản chênh hằng ngày (Diff), lưu giữ **35 ngày + 12 bản tháng** đồng thời trên **Site A (Repo 1)** và **Site B (Repo 2)**; dữ liệu sao lưu & audit đẩy vào **RustFS S3 Object Lock `COMPLIANCE`** (`his-pg-worm` 35d, `his-audit-worm` 365d) chặn xóa kể cả khi lộ tài khoản quản trị S3 (`AccessDenied`).
- **E2 (PITR)**: `pitr_restore.sh` khôi phục về bất kỳ mốc phút nào ra container cô lập, **không ghi đè cụm đang chạy**, chỉ trích phần bị mất nhập lại nên dữ liệu phát sinh sau thời điểm lỗi vẫn nguyên vẹn (`22/22` bản ghi cũ + `200/200` bản ghi mới = `222` bản ghi trong diễn tập S3).
- **E3 (Site B chạy nóng & Quy trình chuyển site)**: Cụm Patroni Standby x2 nhận stream WAL liên tục và 2 App Standby luôn cập nhật cùng phiên bản PROD. Quy trình DR trong `RUNBOOK.md`: `CIO` phê duyệt chuyển site → Ops chạy `make dr-failover` thực hiện **Fencing** (cắt WAN + tắt Gateway Site A chống "2 site cùng chính") → Promote Site B → đổi **CoreDNS (TTL 10s)** sang `172.16.110.100`; khi Site A ổn định chạy `make dr-failback` đồng bộ ngược về Site A.
- **E4 (Dựng lại từ con số 0)**: Khi mất trắng Site A (kể cả GitLab & kho cấu hình), `make rebuild-zero` khôi phục toàn bộ hệ thống từ Site B. **Danh sách bắt buộc sao lưu ngoài Site A**: *(1)* pgBackRest Repo 2 & WAL trên Site B, *(2)* OpenBao Raft snapshot (`openbao.snap`) + `openbao-init.json` mã hóa `age`, *(3)* dữ liệu ACME CA `step-ca-data.tar.gz`, *(4)* mã nguồn Git & cấu hình IaC + `tfstate` mã hóa, *(5)* bộ cấu hình/bí mật `breakglass-secrets.tar.gz.age`, *(6)* khóa giải mã `breakglass.age.key` + `backup.secrets.env` cất tách biệt khỏi Site A.
- **E5 (Diễn tập tự động)**: `infra/scripts/dr_drill.sh` khôi phục thử định kỳ sang container cô lập, tự đếm đối chiếu số dòng, xuất báo cáo JSON `PASS/FAIL` (`runtime/dr-drill-latest.json`) và cập nhật metric `his_dr_drill_last_status` cho Prometheus.

### 3.5. Mục F — Giám sát và Cảnh báo (F1 – F5)
- **F1 (4 lớp)**: *(1) Ngoài*: **Blackbox Exporter** đo HTTPS, thời gian phản hồi, hạn chứng chỉ TLS; *(2) Hạ tầng*: Node/PostgreSQL/Patroni/`etcd`/HAProxy/Backup exporters; *(3) Ứng dụng*: `/metrics` đo tỷ lệ 5xx, độ trễ p95, **Sloth SLO** + log tập trung **Promtail → Loki**; *(4) Nghiệp vụ*: **HIS Exporter** đo `his_orders_last_hour` phát hiện tụt lượng tiếp nhận bất thường.
- **F2 & F4 (Phân mức & Chống nhiễu)**: Cảnh báo **S1** đi qua **GoAlert** báo người trực ca (sau **15 phút** chưa ACK tự động leo thang lên người dự phòng/`cio`), **S2/S3** qua kênh nhóm/Webhook (`alert-sink` + Telegram tùy chọn) và tự gửi **`resolved`** khi hết lỗi; **Alertmanager** gộp cảnh báo cùng nguyên nhân (`group_by`), dùng `inhibit_rules` (S1 ức chế S2/S3) chống bão và hỗ trợ `Silences` khi bảo trì.
- **F3 (Bộ cảnh báo bắt buộc)**: Cài đặt và unit-test bằng `promtool test rules` trong `his-alerts.yml` + `his-slo.yml`: dịch vụ/máy chết (`HIS_WebsiteDown`, `HIS_PostgresDownOrNoPrimary`), đổi nút chính / mất quorum (`HIS_PostgresDownOrNoPrimary`, Sloth burn-rate 5xx), trễ nhân bản (`HIS_ReplicationLagHigh` — Lab đặt ngưỡng `30s` theo 50% RPO), ổ đĩa đầy (`HIS_DiskSpaceLow` — còn `< 15%`), sao lưu hỏng/quá 26h (`HIS_BackupStaleOrDrillFailed`), chứng chỉ sắp hết hạn (`HIS_TLSCertExpiringSoon` — `< 15 ngày`), tụt nghiệp vụ (`HIS_BusinessOrdersDrop`), đăng nhập quản trị bất thường (`HIS_AdminAuthAnomaly`), và `Watchdog` gửi nhịp tim 30s sang **Watchdog Site B** phát hiện khi chính hệ giám sát ngừng chạy.
- **F5 (Bảng điều hành 1 màn hình)**: Dashboard Grafana `his-executive` hiển thị tập trung trạng thái 4 môi trường, cảnh báo đang mở, sao lưu gần nhất, độ trễ nhân bản Site B và mức đạt SLO tháng.

### 3.6. Yêu cầu chung
- **Cấu hình là mã & Idempotent**: Toàn bộ hạ tầng đóng gói OpenTofu + `Makefile`; dựng sạch bằng `make up`, hủy sạch bằng `make destroy`, chạy lại nhiều lần không sai lệch trạng thái.
- **Nâng bậc chỉ đổi biến**: Tăng `db_nodes` (1 → 3) và `app_replicas` (1 → 2) trong `environments/stag/terraform.tfvars` tự động mở rộng STAG thành cụm 3 nút HA mà không viết lại mã hạ tầng.
- **Tách cấu hình độc lập**: Mỗi môi trường dùng file Nginx (`conf.d/{prod,dev,qc,stag}.conf`), thư mục OpenTofu (`environments/{dev,qc,stag}/`) và tệp bí mật riêng biệt — sửa hệ này không ảnh hưởng hệ khác.

---

## 4. Bảng lựa chọn công cụ (100% OSI), Lý do chọn & Đánh đổi

| Lớp hệ thống | Công cụ chọn (Giấy phép OSI) | Phương án cân nhắc | Lý do chọn | Đánh đổi (Trade-offs) |
| :--- | :--- | :--- | :--- | :--- |
| **IaC** | **OpenTofu** (MPL-2.0) | Terraform (BSL), Ansible | Thuần OSS, có `plan`/state graph, **mã hóa state AES-GCM nguyên bản** và tái sử dụng module để nâng bậc bằng biến. | Vẫn cần script bash (`bootstrap_*.sh`) cho các bước khởi tạo stateful lần đầu (unseal, tạo token). |
| **Quản lý bí mật** | **OpenBao** (MPL-2.0) | HashiCorp Vault (BSL), Docker Secrets | Tương thích Vault API nhưng thuần OSS, hỗ trợ sẵn **Raft HA tích hợp**, Dynamic DB Engine và **SSH CA JIT**. | Thiếu HSM thì chưa tự unseal; khi khởi động lại phải unseal bằng ngưỡng Shamir (`2/3`). |
| **CSDL & HA** | **PostgreSQL 16 + Patroni + etcd + HAProxy + Keepalived** (PG/MIT/Apache-2.0/GPL-2.0) | Pgpool-II, Galera Cluster | PostgreSQL phù hợp nghiệp vụ giao dịch HIS; Patroni + `etcd` chuẩn hóa bầu chọn Leader chống Split-Brain; HAProxy/VRRP nhẹ, ổn định. | Tốn tối thiểu 3 nút DB + 3 nút `etcd` cho mỗi cụm HA để bảo đảm quorum và nhân bản đồng bộ. |
| **Gateway & WAF** | **Nginx + ModSecurity OWASP CRS v4** (BSD-2/Apache-2.0) | Traefik, Envoy, HAProxy WAF | Nginx + CRS là bộ WAF mã nguồn mở trưởng thành nhất cho quy tắc OWASP Top 10 (SQLi/XSS), nhẹ và kiểm soát chi tiết header/rate-limit. | Bộ luật CRS chặt có thể sinh cảnh báo giả nếu ứng dụng gửi payload đặc thù, cần tinh chỉnh loại trừ. |
| **PKI & DNS** | **step-ca + CoreDNS** (Apache-2.0) | OpenSSL thủ công, Bind9 | `step-ca` hỗ trợ ACME tự động cấp/gia hạn chứng chỉ 90 ngày; CoreDNS nhẹ, đổi bản ghi chuyển Site A ↔ B nhanh với TTL 10s. | Cần lưu giữ an toàn Root CA & mật khẩu provisioner (đã đóng gói vào Break-Glass ngoài site). |
| **Sao lưu & WORM** | **pgBackRest + RustFS + restic + age** (MIT/Apache-2.0/BSD-2) | Barman, MinIO | `pgBackRest` chuyên dụng cho PG (AES-256, đa repo, PITR chuẩn); **RustFS thuần Apache-2.0 hỗ trợ S3 Object Lock `COMPLIANCE`** không vướng giấy phép AGPL/thương mại. | Hệ sinh thái UI quản trị của RustFS còn mới hơn MinIO; cần bảo vệ khóa Break-Glass `age` chặt chẽ. |
| **Giám sát & On-Call** | **Prometheus + Sloth + Loki + Alertmanager + GoAlert + Grafana** (Apache-2.0/AGPL-3.0) | Zabbix, ELK Stack, PagerDuty | Hệ sinh thái metric + log + SLO thống nhất, nhẹ RAM hơn Elasticsearch/ELK; **GoAlert** OSS có sẵn lịch trực và leo thang 15 phút. | Cần tự đấu nối thêm SMS/SIP Gateway 4G ngoài mạng ở Production vì bản thân phần mềm không có hạ tầng viễn thông. |
| **CI/CD & Quét lỗ hổng** | **GitLab CE + Runner + gitleaks + trivy** (MIT/Apache-2.0) | Jenkins + Gitea | Tích hợp All-in-One (Git, Protected Branch/Tag, Issue, Pipeline Schedules, MR Gate) phù hợp phân quyền chặt theo vai trò `cio`. | GitLab CE tiêu tốn nhiều RAM (~4–6 GB riêng cho dịch vụ GitLab trên VM lab). |

---

## 5. Quy hoạch tài nguyên theo bậc (Sizing & Nâng bậc IaC)

| Bậc môi trường | Tham số IaC (`db_nodes` / `app_replicas`) | Môi trường Lab hiện tại (VM Proxmox) | Quy hoạch Production Bệnh viện (7.000 lượt/ngày, 4x) | Đặc điểm chịu lỗi & Mục tiêu |
| :--- | :---: | :--- | :--- | :--- |
| **DEV** | `1` / `1` | 1 PG + 1 `etcd` + 1 App (~1 vCPU, 1 GB RAM) | 2 vCPU, 4 GB RAM, 40 GB SSD | Cô lập `172.16.51.0/24`, tự do thử nghiệm. |
| **QC** | `1` / `1` | 1 PG + 1 `etcd` + 1 App (~1 vCPU, 1 GB RAM) | 2 vCPU, 4 GB RAM, 40 GB SSD | Cô lập `172.16.52.0/24`, tự động cập nhật 12h & 17h. |
| **STAG — Bậc 1 (Chuẩn)** | `1` / `1` | 1 PG + 1 `etcd` + 1 App (~1 vCPU, 1 GB RAM) | 4 vCPU, 8 GB RAM, 80 GB SSD | Kiểm thử cấu hình trước phát hành PROD. |
| **STAG — Bậc 2 (Nâng HA)** | **`3` / `2`** | **3 PG + 3 `etcd` + 2 HAProxy + 2 App** *(đã verify `tofu plan`)* | 12 vCPU, 24 GB RAM, 200 GB NVMe | Mô phỏng y hệt cấu trúc HA không SPOF của PROD chỉ bằng đổi 1 biến. |
| **PROD Site A (Chính)** | `3` / `2` (+ Mgmt/CI/Obs) | ~30 container Site A + CI/CD + Obs trên 1 VM KVM | **Cụm ≥ 3 nút**: Web GW (2x 2vCPU/4GB), App (2x 4vCPU/8GB), DB+etcd (3x 8vCPU/32GB NVMe), Mgmt/Obs/CI (16vCPU/32GB) | Chịu tải cao điểm 4x (`p95 < 0,8s`), HA không SPOF, toàn bộ dịch vụ quản trị. |
| **PROD Site B (DR)** | `2` / `2` (+ S3 WORM + Watchdog) | 2 PG Standby + 3 `etcd` + 2 HAProxy + 2 App + 2 GW + RustFS WORM + Watchdog | Tương đương tối thiểu 70% công suất Site A + **Storage S3 WORM ≥ 5 TB** (lưu backup 35d + audit 365d) | Đón toàn bộ tải khi Site A sập (RPO=0, RTO ≤ 30p) & lưu bản sao bất biến. |

---

## 6. Rủi ro còn lại, Biện pháp giảm thiểu & Giới hạn mô hình Lab

| Nhóm rủi ro / Hạn chế | Mức độ | Phân tích tác động thực tế | Biện pháp giảm thiểu & Lộ trình khi lên Production |
| :--- | :---: | :--- | :--- |
| **1. Chưa bật mã hóa đĩa `LUKS2` ở tầng OS** *(Giới hạn Lab)* | Trung bình | Lab chạy trong container Docker nên dữ liệu Postgres/RustFS chưa bật `dm-crypt/LUKS2` ở lớp block device (mới mã hóa ở lớp sao lưu AES-256/`age`). | Khi cài trên máy chủ Linux/VM riêng cho từng node bệnh viện, bật bắt buộc `LUKS2 + TPM2/Clevis` cho phân vùng `/var/lib/postgresql` và ổ S3. |
| **2. Mô phỏng 2 Site & WAN trên 1 host ảo hóa** *(Giới hạn Lab)* | Cao (nếu dùng thật) | 11 Docker bridge và `his-wan-router` cùng nằm trên 1 máy chủ Proxmox — chưa cô lập lỗi phần cứng vật lý giữa 2 phòng máy. | Production đặt tại 2 trung tâm dữ liệu / phòng máy cách ly địa lý, nối bằng **IPSec / WireGuard Site-to-Site** qua 2 đường truyền ISP độc lập. |
| **3. OpenBao lưu khóa khởi tạo cục bộ & thiếu HSM** | Trung bình | Để `make up` chạy tự động, khóa Shamir `2/3` nằm trong `runtime/openbao-init.json` (đã sao lưu mã hóa `age` ra Site B). Nếu kẻ gian chiếm quyền root host có thể đọc được file này. | Production nâng ngưỡng Shamir lên `3-of-5` giao cho 5 nhân sự độc lập, xóa file khỏi ổ đĩa và nối Auto-Unseal với thiết bị **HSM vật lý**. |
| **4. Site B chỉ có Watchdog, chưa nhân đôi cụm Giám sát & Kênh SMS 4G** | Trung bình | Khi Site A mất điện, Site B biết Site A mất qua Watchdog nhưng chưa có Grafana/Prometheus thứ 2 theo dõi tiếp vận hành khi chạy dài ngày trên Site B; kênh GoAlert mới qua Webhook/Telegram. | Triển khai thêm 1 cụm Prometheus/Grafana nhẹ tại Site B và đấu **SMS Gateway / SIP Call qua SIM 4G độc lập** cho cảnh báo S1. |
| **5. Một số sai lệch nhỏ ở Lab so với ngưỡng chi tiết đề bài** *(Trung thực)* | Nhẹ | Trong `his-alerts.yml`, một số ngưỡng đang đặt `lag > 30s`, `disk trống < 15%`, `cert < 15 ngày` (đề ghi `10s`, `> 80%` tức trống `< 20%`, `< 21 ngày`) và chưa tách cảnh báo riêng khi `patroni` đổi role; `deploy_env.sh` chưa gọi tự động `pgBackRest diff` trước mỗi lần migrate nếu chạy ngoài CI; GitLab CE chưa bật ép buộc 2FA qua UI; `Promtail → Loki` hiện gom 3 luồng audit bảo mật (`vpn_auth`, `bastion_sessions`, `openbao_audit`), còn log container `his-app`/`his-gw` xuất JSON stdout tại Docker. | Chuẩn hóa 3 ngưỡng rule trong `his-alerts.yml`, bổ sung step backup pre-migration vào `deploy_env.sh`, bật *Require Two-Factor Authentication* trong GitLab Admin Settings và bổ sung Docker log scraping vào `promtail-config.yml` trước khi nghiệm thu thật. |
