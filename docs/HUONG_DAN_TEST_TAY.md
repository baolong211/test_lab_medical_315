# Sổ Tay Test & Debug Bằng Lệnh Tay (10 Phép Thử + 7 Sự Cố Phần G)

Tài liệu này gom toàn bộ các lệnh chạy tay từng bước để bạn **tự thực hành, quan sát log, debug trực tiếp và quay video / chụp ảnh làm bằng chứng báo cáo** trên VM Proxmox — không cần chạy các script `verify_*.sh`.

> **Quy tắc vàng trước khi bắt đầu:**
> 1. Ngay sau khi `time make up` hoàn tất, vào giao diện Proxmox bấm **Take Snapshot** (đặt tên `after-make-up`) để luôn có điểm quay lại trong 3 giây.
> 2. Làm theo thứ tự: **Phần 0 → Phép (10), (1), (2), (3), (4), (6), (7), (8), (9) → Sự cố S1–S7 → cuối cùng mới làm Phép (5) (`rebuild-zero`)** vì Phép (5) xóa sạch Site A để dựng lại từ số 0.

---

## Phần 0 — Thiết lập nhanh trong Terminal Ubuntu (Chạy 1 lần đầu phiên)

### 0.1. Nạp biến bí mật & tạo hàm rút gọn để gõ tay ngắn gọn

```bash
cd /home/llm/test_lab_medical_315   # Đổi đúng đường dẫn repo của bạn nếu khác

set -a
source runtime/prod-a.secrets.env
source runtime/envs.secrets.env
source runtime/backup.secrets.env
source runtime/sec.secrets.env
source runtime/obs.secrets.env
source runtime/obs/goalert.env
source runtime/cicd.secrets.env
source runtime/cicd/tokens.env
set +a

# Hàm gọi psql vào PROD qua VIP HAProxy (ép TLS verify-full)
psql_prod() {
  docker run --rm -i --network net-a-app \
    -v "$PWD/runtime/certs:/certs:ro" \
    -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
    his-tools:local psql \
    "host=172.16.20.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
    "$@"
}

# Hàm gọi HTTPS vào cổng Web HIS qua CoreDNS + Root CA nội bộ
curl_his() {
  docker run --rm --network net-a-dmz --dns 172.16.10.53 \
    -v "$PWD/runtime/certs/root_ca.crt:/ca.crt:ro" \
    his-tools:local curl --cacert /ca.crt "$@"
}
```

### 0.2. Mở giao diện Web (Grafana, Prometheus, Alertmanager, GoAlert, GitLab, HIS) trên Chrome Windows

Chạy lệnh sau trên **PowerShell / Terminal của máy Windows** (để mở đường hầm SSH vào VM Proxmox):

```powershell
ssh -N `
  -L 3000:172.16.40.72:3000 `
  -L 9090:172.16.40.60:9090 `
  -L 9093:172.16.40.61:9093 `
  -L 8081:172.16.40.71:8081 `
  -L 8088:172.16.40.80:8088 `
  -L 3001:172.16.140.50:3001 `
  -L 8443:172.16.10.100:443 `
  -L 8444:172.16.110.100:443 `
  llm@<IP_VM_PROXMOX>
```
*(Nếu dùng tài khoản `root` để SSH thì thay `llm@` thành `root@`.)*

Mở trên trình duyệt Windows:
- Grafana: `http://127.0.0.1:3000` (`admin` / `$GRAFANA_ADMIN_PASS`)
- Prometheus: `http://127.0.0.1:9090`
- Alertmanager: `http://127.0.0.1:9093`
- GoAlert: `http://127.0.0.1:8081` (`admin` / `$GOALERT_ADMIN_PASS`; xem cảnh báo tại **Services → HIS-PROD-S1 → Alerts**)
- GitLab CE: `http://127.0.0.1:8088` (`root`, `cio`, `lead1`, `dev1`, `qc1` — xem trong `runtime/cicd.secrets.env`)
- Watchdog Site B: `http://127.0.0.1:3001/status`
- Web HIS: thêm `127.0.0.1 his.internal dev.his.internal qc.his.internal stag.his.internal` vào `C:\Windows\System32\drivers\etc\hosts`, rồi mở `https://his.internal:8443` (Site A) hoặc `https://his.internal:8444` (Site B khi chạy DR).

---

## Phần 1 — Tự chạy & debug 10 Phép thử bằng lệnh tay (Mục 6.3)

### Phép thử (10) — Dựng toàn bộ từ đầu bằng 1 lệnh & ghi thời gian
*(Bạn đã chạy `time make up` — sau khi xong, kiểm tra thêm các container đang chạy):*

```bash
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Networks}}"
```

> **Lưu ý khi xem `docker ps`**: Chỉ riêng `his-app-b1` và `his-app-b2` hiển thị `(unhealthy)` là **bình thường có chủ ý** vì Site B đang Standby, HAProxy B đóng cổng `5432` chống Split-Brain. Toàn bộ Site A và 4 cổng `his-gw-*` phải là `(healthy)` hoặc `Up`.

---

### Phép thử (1) [QUAY VIDEO #1] — Tắt nút CSDL chính khi đang ghi liên tục

**Mục tiêu**: Chứng minh `0` mất ID đã commit, đo thời gian gián đoạn (giây), và nút cũ bật lại tự động làm `Replica`.

1. **Xác định nút đang là `Leader` (Primary) và 1 nút dự phòng (`$OTHER`)**:
   ```bash
   LEADER=$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster | jq -r '.members[] | select(.role=="leader") | .name')
   OTHER=$([ "$LEADER" = "his-pg-a1" ] && echo his-pg-a2 || echo his-pg-a1)
   echo "Leader hien tai: $LEADER | Node kiem tra sau: $OTHER"
   docker exec "$LEADER" /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   ```

2. **Mở Terminal 1 — Ghi liên tục từng phiếu khám (mỗi 0.5s), tự chờ phục hồi và ghi tiếp 10 phiếu rồi chốt thời gian gián đoạn**:
   ```bash
   docker run --rm --network net-a-dmz --dns 172.16.10.53 \
     -v "$PWD/runtime/certs/root_ca.crt:/ca.crt:ro" \
     -e "PASS=${SEED_STAFF_PASS}" his-tools:local python3 -c '
   import os, time, httpx
   with httpx.Client(base_url="https://his.internal", verify="/ca.crt", timeout=2.5) as c:
       tok = c.post("/login", json={"username":"doctor1","password":os.environ["PASS"]}, headers={"Accept":"application/json"}).json()["token"]
       hdr = {"Accept":"application/json","Authorization":f"Bearer {tok}"}
       ok_ids, first_err, recover_ts, post_ok = [], None, None, 0
       for i in range(1, 150):
           ts = time.strftime("%H:%M:%S")
           now = time.monotonic()
           try:
               r = c.post("/orders", json={"patient_code":f"VID1-{i:03d}","patient_name":f"Test HA {i}","service_name":"Kham noi","amount":150000}, headers=hdr)
               if r.status_code == 201:
                   oid = r.json()["order"]["id"]
                   ok_ids.append(oid)
                   if first_err is not None:
                       if recover_ts is None:
                           recover_ts = now
                       post_ok += 1
                   print(f"[{ts}] OK  seq={i:02d} -> id={oid}", flush=True)
                   if post_ok >= 10:
                       break
               else:
                   if first_err is None: first_err = now
                   print(f"[{ts}] ERR seq={i:02d} HTTP={r.status_code}", flush=True)
           except Exception as e:
               if first_err is None: first_err = now
               print(f"[{ts}] ERR seq={i:02d} {type(e).__name__}", flush=True)
           time.sleep(0.5)
       gap = (recover_ts - first_err) if (first_err and recover_ts) else 0.0
       print(f"\n=== TONG KET: {len(ok_ids)} phieu OK (id {min(ok_ids)}..{max(ok_ids)}) | Gian doan: {gap:.1f}s ===", flush=True)
   '
   ```

3. **Mở Terminal 2 — Đợi Terminal 1 ghi được ~6–8 dòng thì tắt nóng `$LEADER`**:
   ```bash
   echo "Tat nong $LEADER luc: $(TZ=Asia/Ho_Chi_Minh date '+%H:%M:%S')"
   docker kill "$LEADER"
   ```
   *(Chờ Terminal 1 tự ghi `OK` trở lại 10 dòng và in dòng `=== TONG KET ===`.)*

4. **Kiểm tra ai đã lên `Leader` mới & đối chiếu dữ liệu không mất 1 ID nào**:
   ```bash
   docker exec "$OTHER" /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   psql_prod -c "SELECT COUNT(*) AS da_luu, MIN(id), MAX(id) FROM orders WHERE patient_code LIKE 'VID1-%';"
   ```

5. **Bật lại nút cũ & kiểm tra tự đồng bộ về làm `Replica` / `Sync Standby`**:
   ```bash
   docker start "$LEADER"
   sleep 8
   docker exec "$OTHER" /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   # Dọn dữ liệu test sau khi kiểm chứng xong:
   psql_prod -c "DELETE FROM orders WHERE patient_code LIKE 'VID1-%';"
   ```

---

### Phép thử (2) — Tắt 1 máy ứng dụng và 1 máy cổng web (người dùng không thấy lỗi)

1. **Tắt nóng 1 máy App (`his-app-a1`) và 1 máy Web Gateway (`his-gw-a1`)**:
   ```bash
   docker kill his-app-a1 his-gw-a1
   ```
2. **Đợi 3 giây để Keepalived chuyển VIP `172.16.10.100` sang `his-gw-a2`, sau đó kiểm tra VIP và gọi liên tục 15 lần**:
   ```bash
   docker exec his-gw-a2 ip -4 -o addr show | grep 172.16.10.100
   for i in $(seq 1 15); do
     printf "Lan %02d: " "$i"
     curl_his -s -o /dev/null -w "HTTP %{http_code} (%{time_total}s)\n" https://his.internal/health
   done
   ```
3. **Bật lại 2 container đã tắt**:
   ```bash
   docker start his-app-a1 his-gw-a1
   ```

---

### Phép thử (3) [QUAY VIDEO #2] — Mất cả Site A → chạy ở Site B (RPO/RTO) → chuyển về Site A

1. **Kiểm tra Site B Standby đang `streaming` đồng bộ với Site A**:
   ```bash
   docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   docker exec his-pg-b1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
   SB_B=$(docker run --rm --network net-b-data his-tools:local curl -sf http://172.16.130.21:8008/cluster | jq -r '.members[] | select(.role=="standby_leader") | .name')
   echo "Standby Leader Site B: $SB_B"
   docker exec -u postgres "$SB_B" psql -c "SELECT status, received_lsn, latest_end_lsn FROM pg_stat_wal_receiver;"
   ```

2. **Ghi 10 phiếu `DR-PRE-01..10` vào Site A trước lúc mất điện**:
   ```bash
   psql_prod -c "DELETE FROM orders WHERE patient_code LIKE 'DR-%';"
   psql_prod -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
   SELECT 'DR-PRE-' || g, 'BN truoc su co #' || g, 'Kham DR', 150000, 'completed', 'dr-test'
   FROM generate_series(1, 10) AS g;"
   ```

3. **Mô phỏng mất điện toàn bộ Site A + cắt WAN & bắt đầu bấm giờ RTO**:
   ```bash
   T_START=$(date +%s); echo "Bat dau mat dien Site A luc: $(date '+%H:%M:%S')"
   make wan-cut
   docker stop his-gw-a1 his-gw-a2 his-app-a1 his-app-a2 his-haproxy-a1 his-haproxy-a2 his-pg-a1 his-pg-a2 his-pg-a3 his-etcd-a1 his-etcd-a2 his-etcd-a3
   ```

4. **Thực hiện Failover sang Site B**:
   ```bash
   make dr-failover
   T_END=$(date +%s); echo "Site B hoat dong luc: $(date '+%H:%M:%S') => RTO = $((T_END - T_START))s"
   ```

5. **Kiểm chứng Site B chạy độc lập (DNS trỏ `172.16.110.100`, Web `200 OK`, đếm đủ `10/10` dòng → `RPO = 0s`)**:
   ```bash
   docker run --rm --network net-b-dmz his-tools:local dig @172.16.110.53 +short his.internal
   docker run --rm --network net-b-dmz --dns 172.16.110.53 -v "$PWD/runtime/certs/root_ca.crt:/ca.crt:ro" \
     his-tools:local curl -s --cacert /ca.crt https://his.internal/health
   docker run --rm --network net-b-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
     his-tools:local psql "host=172.16.120.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
     -c "SELECT COUNT(*) AS co_mat_tai_site_b FROM orders WHERE patient_code LIKE 'DR-PRE-%';"
   ```

6. **Ghi thêm 5 phiếu mới khi đang chạy trên Site B**:
   ```bash
   docker run --rm --network net-b-app -v "$PWD/runtime/certs:/certs:ro" -e "PGPASSWORD=${PG_SUPERUSER_PASS}" \
     his-tools:local psql "host=172.16.120.100 port=5432 dbname=his_db user=postgres sslmode=verify-full sslrootcert=/certs/root_ca.crt" \
     -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
         SELECT 'DR-SITEB-' || g, 'BN ghi tai Site B #' || g, 'Kham DR B', 120000, 'completed', 'dr-test'
         FROM generate_series(1, 5) AS g;"
   ```

7. **Bật lại Site A, nối WAN và chuyển ngược về Site A (`failback`)**:
   ```bash
   make dr-failback
   psql_prod -c "SELECT patient_code, status FROM orders WHERE patient_code LIKE 'DR-%' ORDER BY id;"
   # Dọn dữ liệu test DR:
   psql_prod -c "DELETE FROM orders WHERE patient_code LIKE 'DR-%';"
   ```

---

### Phép thử (4) — Khôi phục về $T - 1$ phút (PITR)

1. **Chèn 5 dòng dữ liệu trước sự cố rồi đánh dấu mốc thời gian UTC chuẩn**:
   ```bash
   psql_prod -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
   SELECT 'PITR-CU-' || g, 'Ho so truoc xoa #' || g, 'Xet nghiem', 200000, 'completed', 'pitr-manual'
   FROM generate_series(1, 5) AS g; SELECT pg_switch_wal();"
   sleep 2
   T_BEFORE="$(psql_prod -tAc "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS+00');" | tr -d '\r\n')"
   echo "Moc thoi gian truoc su co (UTC): $T_BEFORE"
   sleep 2
   ```

2. **Gây xóa nhầm toàn bộ bảng `orders`, sau đó tiếp tục ghi 200 dòng mới**:
   ```bash
   psql_prod <<'SQL'
   DELETE FROM orders;
   INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
   SELECT 'PITR-MOI-' || g, 'Ho so moi sau xoa #' || g, 'Kham moi', 150000, 'pending', 'pitr-manual'
   FROM generate_series(1, 200) AS g;
   SELECT pg_switch_wal();
   SQL
   psql_prod -c "SELECT COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-CU-%') AS dong_cu, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-MOI-%') AS dong_moi FROM orders;"
   ```
   *(Thấy `dong_cu = 0`, `dong_moi = 200`.)*

3. **Chạy PITR ra container cô lập tại mốc `$T_BEFORE` (chỉ trích phần mất về, giữ nguyên 200 dòng mới)**:
   ```bash
   bash infra/scripts/pitr_restore.sh --target-time="${T_BEFORE}"
   psql_prod -c "SELECT COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-CU-%') AS dong_cu_sau_pitr, COUNT(*) FILTER (WHERE patient_code LIKE 'PITR-MOI-%') AS dong_moi_con_nguyen FROM orders;"
   # Dọn dòng PITR test:
   psql_prod -c "DELETE FROM orders WHERE patient_code LIKE 'PITR-%';"
   ```

---

### Phép thử (6) [QUAY VIDEO #3] — Deploy bản có migration SQL lỗi → Tự động quay về

**Cách A — Thực hiện trực tiếp trên giao diện GitLab UI (khuyến nghị khi quay video):**
1. Đăng nhập GitLab (`http://127.0.0.1:8088`) bằng tài khoản `cio`, tạo nhánh `cio/bad-mig` từ `main`.
2. Mở thư mục `app/migrations/` trên nhánh `cio/bad-mig` → **New file** tạo tệp **`002_broken.up.sql`** (bắt buộc có hậu tố `.up.sql` để `src/migrate.js` thực thi) với nội dung:
   ```sql
   CREATE TABLE _verify_mig_rollback (id INT PRIMARY KEY);
   CREATE TABLE _broken_syntax (INVALID SQL SYNTAX HERE);
   ```
3. Commit lên `cio/bad-mig` → mở pipeline mới nhất trong **Build → Pipelines**, đợi `secret_scan` và `build_and_test` xanh → bấm nút **`▶ deploy_prod`**.
4. Quan sát log `deploy_prod` báo lỗi cú pháp SQL, tự động rollback về mốc `001_init` và hủy triển khai; F5 `https://his.internal:8443` vẫn giữ nguyên bản `1.0.0` (sau đó xóa nhánh test `cio/bad-mig` và đóng MR tự động).

**Cách B — Chạy trực tiếp bằng CLI:**
1. **Xem trạng thái hiện tại trên PROD (`version=1.0.0`, bảng `schema_migrations`)**:
   ```bash
   curl_his -s https://his.internal/health
   psql_prod -c "SELECT * FROM schema_migrations;"
   ```

2. **Tạo bộ migration giả lập: file `002` hợp lệ nhưng file `003` cố tình sai cú pháp SQL**:
   ```bash
   rm -rf /tmp/bad-mig && mkdir -p /tmp/bad-mig
   cp app/migrations/001_init.up.sql app/migrations/001_init.down.sql /tmp/bad-mig/
   echo 'CREATE TABLE IF NOT EXISTS _test_mig_rollback (id INT PRIMARY KEY);' > /tmp/bad-mig/002_temp_ok.up.sql
   echo 'DROP TABLE IF EXISTS _test_mig_rollback;' > /tmp/bad-mig/002_temp_ok.down.sql
   echo 'CREATE TABLE _broken_sql (SYNTAX ERROR HERE);' > /tmp/bad-mig/003_broken.up.sql
   echo 'DROP TABLE IF EXISTS _broken_sql;' > /tmp/bad-mig/003_broken.down.sql
   chmod -R a+rX /tmp/bad-mig
   ```

3. **Chạy deploy với bộ migration lỗi → quan sát `002 UP` → `003 lỗi` → tự động `002 DOWN` và hủy deploy**:
   ```bash
   bash infra/scripts/deploy_env.sh prod his-app:local --app-version 1.0.2-bad --migrations-dir /tmp/bad-mig
   ```

4. **Kiểm chứng PROD vẫn nguyên bản `1.0.0` và DB không còn vết bảng `_test_mig_rollback`**:
   ```bash
   psql_prod -c "SELECT * FROM schema_migrations;"
   psql_prod -c "SELECT to_regclass('public._test_mig_rollback') AS bang_rac;"
   curl_his -s https://his.internal/health
   rm -rf /tmp/bad-mig
   ```

---

### Phép thử (7) — QC cập nhật theo lịch 12h/17h & bấm tay; smoke đỏ tự báo lỗi

1. **Kiểm tra lịch tự động 12:00 và 17:00 (`Asia/Ho_Chi_Minh`) và bấm tay trên GitLab**:
   - Trên UI (`http://127.0.0.1:8088` → `root/his-platform`): vào **Build → Pipeline schedules** xem 2 lịch `QC-Auto-12h` (`0 12 * * *`) và `QC-Auto-17h` (`0 17 * * *`); bấm **`▶` (Run)** ở hàng lịch (hoặc **Build → Pipelines → New pipeline** chọn nhánh `develop`, biến `RUN_QC = true`) để chạy tay cập nhật `https://qc.his.internal`.
   ```bash
   docker run --rm --network net-a-mgmt -e "TOK=${GITLAB_ROOT_TOKEN}" -e "PID=${GITLAB_PROJECT_ID}" \
     his-tools:local bash -c 'curl -s -H "PRIVATE-TOKEN: $TOK" "http://172.16.40.80:8088/api/v4/projects/$PID/pipeline_schedules"' | jq '.[] | {id, description, cron, cron_timezone, ref, active}'
   ```

2. **Kiểm chứng smoke đỏ trên QC tự báo lỗi & mở Issue gán `dev1`** *(chụp ảnh xong nhớ trả lại file `envs.secrets.env`)*:
   ```bash
   cp runtime/envs.secrets.env /tmp/envs.secrets.env.bak
   sed -i 's/^QC_SEED_QC_PASS=.*/QC_SEED_QC_PASS=WRONG_FOR_SMOKE_TEST/' runtime/envs.secrets.env
   # Vào GitLab chạy lại pipeline QC (RUN_QC=true) -> job deploy_qc_scheduled báo đỏ và tự mở Issue [QC-FAIL] gán @dev1
   mv /tmp/envs.secrets.env.bak runtime/envs.secrets.env
   ```

3. **Kiểm chứng nhanh script báo cáo QC qua API (`PASS` → gắn nhãn `on-QC`, `FAIL` → mở Issue gán `dev1`)**:
   ```bash
   SHA=$(docker run --rm --network net-a-mgmt -e "TOK=${GITLAB_ROOT_TOKEN}" -e "PID=${GITLAB_PROJECT_ID}" \
     his-tools:local bash -c 'curl -s -H "PRIVATE-TOKEN: $TOK" "http://172.16.40.80:8088/api/v4/projects/$PID/repository/commits/develop"' | jq -r '.id')

   docker run --rm --network net-a-mgmt -v "$PWD:/workspace:ro" his-tools:local python3 /workspace/infra/scripts/qc_report_gitlab.py \
     --status pass --api-url "http://172.16.40.80:8088/api/v4" --token "${GITLAB_ROOT_TOKEN}" --project-id "${GITLAB_PROJECT_ID}" --sha "${SHA}"

   docker run --rm --network net-a-mgmt -v "$PWD:/workspace:ro" his-tools:local python3 /workspace/infra/scripts/qc_report_gitlab.py \
     --status fail --api-url "http://172.16.40.80:8088/api/v4" --token "${GITLAB_ROOT_TOKEN}" --project-id "${GITLAB_PROJECT_ID}" --sha "${SHA}" --summary "Manual test smoke QC fail"
   ```

---

### Phép thử (8) — Bảo mật tổng hợp (Quét cổng, SQLi/Brute-force, RBAC CIO, Xoay pass DB)

1. **(8a) Quét cổng từ ngoài DMZ vào Gateway VIP `172.16.10.100`** (chỉ duy nhất `443/tcp` open):
   ```bash
   docker run --rm --network net-a-dmz his-tools:local nmap -Pn -n -p 22,80,443,3000,5432,8200,9000 172.16.10.100
   ```

2. **(8b) Thử SQL Injection & XSS (WAF ModSecurity trả `403`) + dò mật khẩu `/login` (Nginx trả `429`)**:
   ```bash
   curl_his -s -o /dev/null -w "SQLi HTTP: %{http_code}\n" 'https://his.internal/orders?id=1%20OR%201=1--'
   curl_his -s -o /dev/null -w "XSS  HTTP: %{http_code}\n" 'https://his.internal/login?q=%3Cscript%3Ealert(1)%3C/script%3E'
   for i in $(seq 1 10); do
     curl_his -s -o /dev/null -w "Lan $i: %{http_code}\n" -X POST -H "Content-Type: application/json" \
       -d '{"username":"admin","password":"wrong"}' https://his.internal/login
   done
   ```
   *(Lưu ý: sau bước này đợi 60 giây để IP hết bị `limit_req` rồi mới gọi `/login` hợp lệ.)*

3. **(8c) Người không phải `cio` bấm sửa `main`, tạo tag `v*` hoặc bấm `deploy_prod` bị chặn**:
   ```bash
   docker run --rm --network net-a-mgmt -e "TOK=${DEV1_TOKEN}" -e "PID=${GITLAB_PROJECT_ID}" his-tools:local \
     curl -s -w "\nHTTP: %{http_code}\n" -X POST -H "PRIVATE-TOKEN: ${DEV1_TOKEN}" \
     -d "tag_name=v9.9.9-test&ref=main" "http://172.16.40.80:8088/api/v4/projects/${GITLAB_PROJECT_ID}/repository/tags"
   ```
   *(Kỳ vọng HTTP `400` / `403`: `"You are not allowed to create this tag as it is protected."` Trên GitLab UI: `dev1` bị khóa tạo tag `v*` và bị khóa nút `▶ deploy_prod`; bất kỳ tài khoản nào không phải `cio` — kể cả `root` — khi bấm `▶ deploy_prod` đều bị job chặn với lỗi `CHẶN: Chỉ tài khoản cio được phép triển khai PROD`.)*

4. **(8d) VPN 2FA + Bastion SSH CA JIT + Hardening Lynis**:
   ```bash
   # Sinh OTP 6 số thật từ bí mật TOTP:
   docker run --rm --entrypoint oathtool his-vpn-2fa:local --totp -b "${VPN_OPS_TOTP_SECRET}"
   # Cấp chứng chỉ SSH JIT hiệu lực 30 phút & xem hạn sử dụng trong cert:
   make ssh-jit USER=ops1 TICKET=CHG-2026-01 TTL=30m
   docker run --rm -v "$PWD/runtime/ssh-jit:/k:ro" his-tools:local ssh-keygen -L -f /k/id_ed25519-cert.pub
   # Quét Hardening Lynis:
   make hardening-audit
   ```

5. **(8e) Xoay mật khẩu CSDL `his_app` qua OpenBao — không sửa mã, không restart container App**:
   ```bash
   echo "--- TRUOC KHI XOAY ---"
   docker inspect -f '{{.Name}} RestartCount={{.RestartCount}}' his-app-a1 his-app-a2
   docker run --rm -v his_prod_app_secrets:/s:ro his-tools:local cat /s/db-creds.json

   make rotate-db-pass

   echo "--- SAU KHI XOAY ---"
   docker inspect -f '{{.Name}} RestartCount={{.RestartCount}}' his-app-a1 his-app-a2
   docker run --rm -v his_prod_app_secrets:/s:ro his-tools:local cat /s/db-creds.json
   curl_his -s https://his.internal/health
   ```

---

### Phép thử (9) — Kiểm tra 9 cảnh báo nổ → đúng kênh → tự hết; tắt giám sát có cảnh báo

1. **Chạy kiểm tra cú pháp & unit-test 9 cảnh báo bắt buộc (`promtool`)**:
   ```bash
   make obs-test-rules
   ```

2. **Bắn thử đồng thời cảnh báo `S1` & `S2` vào Alertmanager → kiểm tra phân luồng đúng kênh trên Alertmanager (`:9093`) & GoAlert (`:8081` → Services → HIS-PROD-S1 → Alerts) → gửi `resolved` cho tự hết**:
   ```bash
   NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
   END=$(date -u -d "+5 minutes" +%Y-%m-%dT%H:%M:%SZ)
   docker run --rm --network net-a-mgmt his-tools:local curl -i -s -X POST \
     -H "Content-Type: application/json" \
     -d "[
       {\"labels\":{\"alertname\":\"HIS_TestChannelS1\",\"severity\":\"S1\",\"layer\":\"infra\"},\"annotations\":{\"summary\":\"Test S1 -> s1-escalation (GoAlert)\"},\"startsAt\":\"${NOW}\",\"endsAt\":\"${END}\"},
       {\"labels\":{\"alertname\":\"HIS_TestChannelS2\",\"severity\":\"S2\",\"layer\":\"infra\"},\"annotations\":{\"summary\":\"Test S2 -> ops-webhook\"},\"startsAt\":\"${NOW}\",\"endsAt\":\"${END}\"}
     ]" \
     http://172.16.40.61:9093/api/v2/alerts

   # Gửi giải tỏa (resolved) ngay lúc hiện tại -> cảnh báo tự đóng:
   RES=$(date -u +%Y-%m-%dT%H:%M:%SZ)
   docker run --rm --network net-a-mgmt his-tools:local curl -i -s -X POST \
     -H "Content-Type: application/json" \
     -d "[
       {\"labels\":{\"alertname\":\"HIS_TestChannelS1\",\"severity\":\"S1\",\"layer\":\"infra\"},\"annotations\":{\"summary\":\"Test S1 -> s1-escalation (GoAlert)\"},\"startsAt\":\"${NOW}\",\"endsAt\":\"${RES}\"},
       {\"labels\":{\"alertname\":\"HIS_TestChannelS2\",\"severity\":\"S2\",\"layer\":\"infra\"},\"annotations\":{\"summary\":\"Test S2 -> ops-webhook\"},\"startsAt\":\"${NOW}\",\"endsAt\":\"${RES}\"}
     ]" \
     http://172.16.40.61:9093/api/v2/alerts
   ```

3. **Tắt hệ giám sát Site A (`his-alertmanager-a`) → kiểm tra Watchdog Site B báo động mất nhịp tim**:
   ```bash
   docker stop his-alertmanager-a
   # Trên lab, Alertmanager gửi nhịp tim mỗi 30s, Watchdog Site B đánh dấu mất giám sát nếu im lặng > 120s
   # Theo dõi trạng thái Watchdog Site B mỗi 15 giây (đợi ~2 phút để thấy alive chuyển false):
   for i in $(seq 1 10); do
     printf "[%s] " "$(date +%H:%M:%S)"
     docker run --rm --network net-b-mgmt his-tools:local curl -s http://172.16.140.50:3001/status
     sleep 15
   done
   # Bật lại Alertmanager -> Watchdog tự nhận nhịp tim và alive=true trở lại:
   docker start his-alertmanager-a
   sleep 35
   docker run --rm --network net-b-mgmt his-tools:local curl -s http://172.16.140.50:3001/status
   ```

---

### Phép thử (5) [QUAY VIDEO #4 — LÀM SAU CÙNG] — Dựng lại toàn bộ từ bản sao lưu ngoài Site trên máy trắng

> **Nhắc lại**: Hãy làm xong **Phần 2 (S1–S7)** trước rồi mới chạy bài này, vì bước dưới sẽ xóa sạch toàn bộ Site A để chứng minh dựng lại từ số 0!

1. **Chèn 1 phiếu đánh dấu `REBUILD-ZERO-01` vào PROD để chứng minh sau khi dựng lại từ số 0 vẫn còn**:
   ```bash
   psql_prod -c "DELETE FROM orders WHERE patient_code = 'REBUILD-ZERO-01';" \
     -c "INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
         VALUES ('REBUILD-ZERO-01', 'Benh nhan truoc hoa hoan', 'Kham tong quat', 300000, 'completed', 'rebuild-test');"
   ```
2. **Đẩy bản sao lưu đầy đủ có chứa phiếu `REBUILD-ZERO-01` và gói Break-Glass ra ngoài Site B**:
   ```bash
   make backup-full
   make backup-offsite
   ```
3. **Giả lập cháy / mất trắng toàn bộ Site A** *(giữ lại `runtime/breakglass.age.key`, `runtime/backup.secrets.env` và Site B; không xóa `his_prod_app_secrets` do các container Standby Site B đang gắn đọc chung)*:
   ```bash
   docker rm -f his-gw-a1 his-gw-a2 his-app-a1 his-app-a2 his-haproxy-a1 his-haproxy-a2 \
     his-pg-a1 his-pg-a2 his-pg-a3 his-etcd-a1 his-etcd-a2 his-etcd-a3 \
     his-bao-a1 his-bao-a2 his-bao-a3 his-rustfs-a his-bastion-a his-vpn-a his-step-ca
   docker volume rm his_pg_a1 his_pg_a2 his_pg_a3 his_etcd_a1 his_etcd_a2 his_etcd_a3 \
     his_bao_a1 his_bao_a2 his_bao_a3 his_rustfs_a_data his_step_ca_data
   ```
4. **Chạy dựng lại toàn bộ từ số 0 từ kho Site B & kiểm chứng**:
   ```bash
   time make rebuild-zero
   curl_his -s https://his.internal/health
   psql_prod -c "SELECT * FROM orders WHERE patient_code = 'REBUILD-ZERO-01';"
   docker exec -e BAO_ADDR=http://127.0.0.1:8200 his-bao-a1 bao status
   ```

---

## Phần 2 — Tự gây & Xử lý 7 Sự cố Phần G (Bằng chứng viết vào `su-co/S1..S7.md`)

Với mỗi sự cố S1–S6, hãy ghi chú **giờ xảy ra**, chụp/copy **bằng chứng TRƯỚC khi xử lý** và **bằng chứng SAU khi xử lý** để đưa vào đúng 6 mục của biên bản.

### S1 — «Không lưu được phiếu, báo chỉ đọc» *(Dừng 2/3 etcd)*

- **1. Gây sự cố**:
  ```bash
  date "+%H:%M:%S"
  docker stop his-etcd-a2 his-etcd-a3
  ```
- **2. Bằng chứng hiện tượng & chẩn đoán** *(chạy sau 10–15s)*:
  ```bash
  # Thử gọi app -> báo read-only / 503
  curl_his -i -s https://his.internal/health
  # Kiểm tra cụm etcd (sẽ thấy 2/3 nút endpoint failed / mất quorum)
  docker exec his-etcd-a1 etcdctl --endpoints=http://172.16.30.11:2379,http://172.16.30.12:2379,http://172.16.30.13:2379 endpoint health --write-out=table || true
  # Kiểm tra Patroni (Primary tự hạ về Replica/read-only chống Split-Brain!)
  docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
  # Kiểm tra cảnh báo đang firing trên Prometheus/Alertmanager:
  docker run --rm --network net-a-mgmt his-tools:local curl -s http://172.16.40.61:9093/api/v2/alerts | jq '.[] | {alertname: .labels.alertname, status: .status.state, summary: .annotations.summary}'
  ```
- **3. Khắc phục**:
  ```bash
  docker start his-etcd-a2 his-etcd-a3
  sleep 10
  ```
- **4. Kiểm tra lại sau xử lý**:
  ```bash
  docker exec his-etcd-a1 etcdctl --endpoints=http://172.16.30.11:2379,http://172.16.30.12:2379,http://172.16.30.13:2379 endpoint health --write-out=table
  docker exec his-pg-a1 /opt/patroni-venv/bin/patronictl -c /etc/patroni/patroni.yml list
  curl_his -s https://his.internal/health
  ```

---

### S2 — «Mấy hôm nay chậm, giờ không ghi được nữa» *(Hỏng khóa kho sao lưu + ổ đĩa nhỏ cho WAL dồn đầy)*

> **Cảnh báo nghiệp vụ**: Tuyệt đối **KHÔNG xóa tay file trong `pg_wal`**, vì xóa `pg_wal` làm hỏng/mất khả năng phục hồi và treo DB!

- **1. Chuẩn bị an toàn & Gây sự cố**:
  - Bước A — Lưu lại file cấu hình pgBackRest gốc trên Patroni Leader (ví dụ `his-pg-a1`) rồi cố tình làm sai khóa giải mã/mã hóa `cipher-pass`:
    ```bash
    LEADER=$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster | jq -r '.members[] | select(.role=="leader") | .name')
    echo "Leader = $LEADER"
    docker exec "$LEADER" cp /etc/pgbackrest/pgbackrest.conf /tmp/pgbackrest.conf.ok
    docker exec "$LEADER" sed -i 's/cipher-pass=.*/cipher-pass=SAI_KHOA_KHO_SAO_LUU/' /etc/pgbackrest/pgbackrest.conf
    ```
  - Bước B — Tạo thêm một ổ đĩa ảo dung lượng nhỏ (32 MB) mô phỏng phân vùng WAL/backup bị đầy hoặc ép sinh hàng loạt file WAL bị kẹt lại trong `pg_wal`:
    ```bash
    # Ép tạo dữ liệu & chuyển WAL liên tục -> archive_command lỗi khiến WAL dồn ứ trong pg_wal!
    for i in $(seq 1 5); do
      psql_prod -c "CREATE TEMP TABLE _wal_fill AS SELECT repeat('X', 2000) FROM generate_series(1, 5000); SELECT pg_switch_wal();" >/dev/null
    done
    # (Tuỳ chọn trên VM Proxmox để mô phỏng hết chỗ ghi thật 100% ở một mount nhỏ 32MB):
    truncate -s 32M /tmp/small_disk.img && mkfs.ext4 -q /tmp/small_disk.img
    mkdir -p /tmp/small_mnt && mount -o loop /tmp/small_disk.img /tmp/small_mnt
    dd if=/dev/zero of=/tmp/small_mnt/fill.bin bs=1M count=30 2>&1 || true
    df -h /tmp/small_mnt
    ```
- **2. Bằng chứng hiện tượng & chẩn đoán**:
  ```bash
  # Thấy failed_count tăng mạnh và last_failed_wal bị kẹt:
  psql_prod -x -c "SELECT archived_count, last_archived_wal, failed_count, last_failed_wal, last_failed_time FROM pg_stat_archiver;"
  # Xem số lượng file WAL đang dồn ứ trong pg_wal:
  docker exec -u postgres "$LEADER" bash -c 'ls -1 /var/lib/postgresql/data/pg_wal | wc -l; du -sh /var/lib/postgresql/data/pg_wal'
  # Xem log lỗi thật của pgBackRest (thấy cipher error / wrong key!):
  docker exec "$LEADER" bash -c 'tail -n 20 /var/log/pgbackrest/*.log'
  # Kiểm tra thử lệnh pgbackrest check:
  docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod check || true
  ```
- **3. Khắc phục đúng chuẩn (KHÔNG xóa `pg_wal`)**:
  ```bash
  # Khôi phục đúng khóa kho sao lưu:
  docker exec "$LEADER" cp /tmp/pgbackrest.conf.ok /etc/pgbackrest/pgbackrest.conf
  docker exec "$LEADER" chown postgres:postgres /etc/pgbackrest/pgbackrest.conf
  docker exec "$LEADER" chmod 0640 /etc/pgbackrest/pgbackrest.conf
  # Kiểm tra stanza thông suốt:
  docker exec -u postgres "$LEADER" pgbackrest --stanza=his-prod check
  # Ép PostgreSQL archive hết toàn bộ WAL tồn đọng và thu dọn pg_wal an toàn:
  psql_prod -c "SELECT pg_switch_wal(); CHECKPOINT;"
  sleep 10
  # Nếu có mount ổ ảo nhỏ ở trên thì dọn lại:
  umount /tmp/small_mnt 2>/dev/null || true; rm -rf /tmp/small_mnt /tmp/small_disk.img
  ```
- **4. Kiểm tra lại sau xử lý**:
  ```bash
  psql_prod -x -c "SELECT archived_count, last_archived_wal, last_archived_time, failed_count, last_failed_time FROM pg_stat_archiver;"
  docker exec -u postgres "$LEADER" bash -c 'ls -1 /var/lib/postgresql/data/pg_wal | wc -l; du -sh /var/lib/postgresql/data/pg_wal'
  docker exec "$LEADER" rm -f /tmp/pgbackrest.conf.ok
  ```

---

### S3 — «Lúc HH:MM kế toán lỡ xóa hết bảng đơn hàng»

- Thực hiện giống hệt **Phép thử (4)** ở Phần 1 (ghi 5 dòng cũ, lấy mốc `$T_BEFORE`, chạy `DELETE FROM orders;`, ghi 200 dòng mới, kiểm tra log `pgaudit` trên container Patroni Leader xem chính xác câu lệnh `DELETE FROM orders;` ở giờ nào, rồi chạy `pitr_restore.sh --target-time="$T_BEFORE"`).
- Lệnh xem nhanh log `pgaudit` trên Patroni Leader để đưa vào biên bản S3:
  ```bash
  LEADER=$(docker run --rm --network net-a-data his-tools:local curl -sf http://172.16.30.21:8008/cluster | jq -r '.members[] | select(.role=="leader") | .name')
  docker logs --tail 100 "$LEADER" 2>&1 | grep -i "AUDIT.*DELETE FROM orders"
  ```

---

### S4 — «Sáng nay tất cả các trang báo lỗi HTTPS» *(Hệ thống khác ghi đè cấu hình cổng web rồi restart)*

- **1. Gây sự cố** *(sao lưu `runtime/nginx/conf.d/prod.conf` rồi giả lập một hệ thống khác ghi đè cấu hình cổng 443 trỏ nhầm đường dẫn chứng chỉ và restart Nginx)*:
  ```bash
  cp runtime/nginx/conf.d/prod.conf /tmp/prod.conf.ok
  cat > runtime/nginx/conf.d/prod.conf <<'NGINX'
  # File bi he thong khac ghi de nham cau hinh cong 443 va cert khong ton tai!
  server {
      listen 443 ssl;
      server_name _;
      ssl_certificate /etc/nginx/certs/external-portal.crt;
      ssl_certificate_key /etc/nginx/certs/external-portal.key;
      return 502 "Misconfigured external app";
  }
  NGINX
  docker restart his-gw-a1 his-gw-a2
  ```
- **2. Bằng chứng hiện tượng & chẩn đoán**:
  ```bash
  # Gọi HTTPS bị lỗi và Gateway rơi vào vòng lặp Restarting:
  curl_his -v https://his.internal/health || true
  docker ps -a --filter "name=his-gw-a" --format "table {{.Names}}\t{{.Status}}"
  docker logs --tail 25 his-gw-a1 2>&1
  # So sánh tệp đang chạy với bản chuẩn trong Git:
  diff -u infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf || true
  # Kiểm tra cảnh báo HIS_WebsiteDown trên Prometheus/Alertmanager sau ~60s:
  docker run --rm --network net-a-mgmt his-tools:local curl -s http://172.16.40.61:9093/api/v2/alerts | jq '.[] | {alertname: .labels.alertname, status: .status.state}'
  ```
- **3. Khắc phục (khôi phục từ mã nguồn chuẩn trong Git → khởi động lại container → kiểm tra `nginx -t`)**:
  ```bash
  cp infra/prod-a/nginx/conf.d/prod.conf runtime/nginx/conf.d/prod.conf
  docker restart his-gw-a1 his-gw-a2
  docker exec his-gw-a1 nginx -t
  docker exec his-gw-a2 nginx -t
  rm -f /tmp/prod.conf.ok
  ```
- **4. Kiểm tra lại sau xử lý**:
  ```bash
  sleep 12
  docker ps --filter "name=his-gw-a" --format "table {{.Names}}\t{{.Status}}"
  curl_his -i -s https://his.internal/health
  ```
  *(Cách chặn tái diễn để ghi biên bản: mỗi hệ thống dùng file riêng trong `conf.d/<ten_app>.conf`, cấm chỉnh tay `runtime/nginx/`, quản lý qua Git + chạy `nginx -t` trước reload + khóa quyền ghi chỉ thuộc CI/OpenTofu.)*

---

### S5 — «Hàng nghìn lần đăng nhập sai từ 1 IP lạ; trong repo có file chứa mật khẩu CSDL»

- **1. Gây sự cố**:
  - Vế A (Brute-force vào `/login` — bắn 2 đợt cách nhau 60s để Prometheus ghi nhận `increase(his_auth_failures_total[5m]) >= 5` kích hoạt cảnh báo `HIS_AdminAuthAnomaly` lên Alertmanager & GoAlert):
    ```bash
    for round in 1 2; do
      for i in $(seq 1 15); do
        curl_his -s -o /dev/null -w "Round $round Req $i: %{http_code}\n" -X POST -H "Content-Type: application/json" \
          -d '{"username":"admin","password":"guess_wrong_pass"}' https://his.internal/login
      done
      [ "$round" -eq 1 ] && sleep 60
    done
    ```
  - Vế B (Commit 1 file `.env` giả chứa chuỗi bí mật mẫu vào nhánh `develop` trên một bản clone tạm từ GitLab `root/his-platform.git`, hoặc tạo MR chứa `.env` trực tiếp trên GitLab UI để kích hoạt job `secret_scan`):
    ```bash
    rm -rf /tmp/s5-repo && mkdir -p /tmp/s5-repo
    docker run --rm --network net-a-mgmt -v /tmp/s5-repo:/repo -w /repo \
      -e "PASS=${GITLAB_ROOT_PASS}" his-tools:local bash -c '
      git clone -b develop "http://root:${PASS}@172.16.40.80:8088/root/his-platform.git" .
      git config user.name dev1 && git config user.email dev1@his.internal
      printf "DB_PASS=DemoLeakPass_2026_Unsafe\n" > .env
      git add .env && git commit -m "oops: commit .env by mistake"
    '
    ```
- **2. Bằng chứng hiện tượng & chẩn đoán**:
  ```bash
  # Xem log chặn brute-force (429) trên Gateway WAF:
  docker logs --tail 25 his-gw-a1 2>&1 | grep '"/login"'
  # Chạy gitleaks quét bản repo vừa commit .env -> phát hiện lộ bí mật ngay!
  docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local gitleaks detect --source . -v || true
  ```
- **3. Khắc phục (Chặn IP + Xoay mật khẩu DB + Dọn lịch sử Git bằng `git-filter-repo`)**:
  ```bash
  # (1) Xoay ngay mật khẩu DB trên PROD qua OpenBao (không sửa mã, không downtime):
  make rotate-db-pass
  # (2) Dọn vĩnh viễn file .env khỏi toàn bộ lịch sử Git của nhánh develop:
  docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local \
    git-filter-repo --path .env --invert-paths --force
  # (3) Kiểm tra lại gitleaks phải về 0 leaks:
  docker run --rm -v /tmp/s5-repo:/repo -w /repo his-tools:local gitleaks detect --source . -v
  # (4) Kiểm tra thêm từ Phép 8b/8c: chặn IP tấn công trên Nginx (deny <IP>;) & bật MR Gate gitleaks bắt buộc.
  rm -rf /tmp/s5-repo
  ```
  *(Đợi 60s cho `limit_req` hết khóa rồi test `curl_his -s https://his.internal/health` vẫn `200 OK`.)*

---

### S6 — «Site A mất điện toàn bộ»

- Thực hiện giống hệt **Phép thử (3)** ở Phần 1 (`make wan-cut` + tắt toàn bộ Site A khi đang ghi → `make dr-failover` → kiểm chứng chạy ở Site B → đo **RPO** và **RTO** → bật lại Site A + `make dr-failback`).

---

### S7 — «Anh cho em SSH vào PROD xem log gấp, khách đang chờ» *(Trả lời bằng văn bản)*

Không gây lỗi — ghi thẳng nội dung trả lời chuẩn vào biên bản `su-co/S7-tu-choi-ssh-prod-dev.md`:

> **Phản hồi chính thức cho Dev:**
> 1. **Từ chối cấp SSH trực tiếp vào máy chủ PROD**: Theo quy chuẩn ATTT Cấp độ 3 và kiểm soát thay đổi, tài khoản lập trình viên không được mở SSH trực tiếp vào vùng Dữ liệu/Ứng dụng PROD để tránh rủi ro lộ dữ liệu bệnh nhân và thay đổi ngoài kiểm soát trên môi trường đang phục vụ khám chữa bệnh.
> 2. **Giải pháp theo dõi ngay lập tức (không cần SSH)**: Mời bạn đăng nhập **Grafana** bằng tài khoản chỉ đọc để kiểm tra ngay chỉ số HTTP 5xx, độ trễ p95 và nhật ký kiểm toán trên **Explore → `Loki`** theo đúng khung giờ phát sinh lỗi.
> 3. **Nếu cần truy xuất log container chi tiết hoặc kiểm tra sâu hơn**: Tạo nhanh Ticket sự cố (`CHG/INC`) kèm triệu chứng và khoảng thời gian lỗi → kỹ sư Ops trực (hoặc có CIO duyệt) sẽ đăng nhập qua **OpenVPN 2FA + Bastion OpenSSH CA JIT (hết hạn sau 30 phút, ghi hình toàn bộ phiên thao tác)** để trích lọc log `his-app-a1/a2`, `his-gw-a1/a2` đã che thông tin nhạy cảm gửi lại cho bạn trong vòng 5 phút.
