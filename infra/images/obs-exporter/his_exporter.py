#!/usr/bin/env python3
"""Exporter nhe (OSS) thu thap chi so Nghiep vu (Lop 4), Backup WORM, DR Standby & Auth Anomaly."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import time
import urllib.request
import boto3
import psycopg2

DB_HOST = os.environ.get("DB_HOST", "172.16.20.100")
DB_PORT = int(os.environ.get("DB_PORT", "5432"))
DB_NAME = os.environ.get("DB_NAME", "his_db")
DB_USER = os.environ.get("DB_USER", "postgres")
DB_PASS = os.environ.get("DB_PASS", "")
DB_SSL_CA = os.environ.get("DB_SSL_CA", "/certs-ro/root_ca.crt")

S3_ENDPOINT = os.environ.get("S3_ENDPOINT", "http://172.16.130.50:9000")
S3_AK = os.environ.get("S3_AK", "")
S3_SK = os.environ.get("S3_SK", "")
WORM_BUCKET = os.environ.get("WORM_BUCKET", "his-pg-worm")

PATRONI_B_URLS = [u.strip() for u in os.environ.get("PATRONI_B_URLS", "http://172.16.130.21:8008,http://172.16.130.22:8008").split(",") if u.strip()]
RUNTIME_DIR = os.environ.get("RUNTIME_DIR", "/runtime-ro")
AUDIT_DIR = os.environ.get("AUDIT_DIR", "/audit-ro")
ORDERS_BASELINE_HOUR = float(os.environ.get("ORDERS_BASELINE_HOUR", "10"))
PORT = int(os.environ.get("EXPORTER_PORT", "9199"))

SCRAPE_ERRORS = 0


def collect_metrics():
    global SCRAPE_ERRORS
    lines = []

    # 1. Chi so nghiep vu Lop 4: phieu kham PostgreSQL
    try:
        conn = psycopg2.connect(
            host=DB_HOST,
            port=DB_PORT,
            dbname=DB_NAME,
            user=DB_USER,
            password=DB_PASS,
            sslmode="verify-full",
            sslrootcert=DB_SSL_CA,
            connect_timeout=3,
        )
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT COUNT(*), COUNT(*) FILTER (WHERE created_at >= NOW() - INTERVAL '1 hour') FROM orders;")
                total_orders, last_hour = cur.fetchone()
        conn.close()
        lines.extend([
            "# HELP his_orders_total Tong so phieu kham trong CSDL PROD",
            "# TYPE his_orders_total gauge",
            f"his_orders_total {int(total_orders)}",
            "# HELP his_orders_last_hour So phieu kham tao trong 1 gio gan nhat",
            "# TYPE his_orders_last_hour gauge",
            f"his_orders_last_hour {int(last_hour)}",
            "# HELP his_orders_baseline_hour Nguong tham chieu cung khung gio tuan truoc",
            "# TYPE his_orders_baseline_hour gauge",
            f"his_orders_baseline_hour {ORDERS_BASELINE_HOUR}",
        ])
    except Exception:
        SCRAPE_ERRORS += 1

    # 2. Chi so Backup WORM tren Site B RustFS
    try:
        s3 = boto3.client(
            "s3",
            endpoint_url=S3_ENDPOINT,
            aws_access_key_id=S3_AK,
            aws_secret_access_key=S3_SK,
            region_name="us-east-1",
        )
        versions = s3.list_object_versions(Bucket=WORM_BUCKET).get("Versions", [])
        non_empty = [v for v in versions if v.get("Size", 0) > 0]
        latest_ts = max((v["LastModified"].timestamp() for v in non_empty), default=0.0)
        lines.extend([
            "# HELP his_backup_worm_objects_total So ban sao luu WORM hop le tren Site B",
            "# TYPE his_backup_worm_objects_total gauge",
            f"his_backup_worm_objects_total {len(non_empty)}",
            "# HELP his_backup_last_success_timestamp_seconds Thoi diem ban sao luu WORM thanh cong gan nhat (epoch)",
            "# TYPE his_backup_last_success_timestamp_seconds gauge",
            f"his_backup_last_success_timestamp_seconds {latest_ts:.0f}",
        ])
    except Exception:
        SCRAPE_ERRORS += 1

    # 3. Ket qua dien tap khoi phuc tu dong (neu da chay it nhat 1 lan)
    drill_path = os.path.join(RUNTIME_DIR, "dr-drill-latest.json")
    if os.path.isfile(drill_path):
        try:
            with open(drill_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            val = 1 if data.get("status") == "PASS" else 0
            lines.extend([
                "# HELP his_dr_drill_last_status Trang thai dien tap DR gan nhat (1=PASS, 0=FAIL)",
                "# TYPE his_dr_drill_last_status gauge",
                f"his_dr_drill_last_status {val}",
            ])
        except Exception:
            SCRAPE_ERRORS += 1

    # 4. Do tre nhan ban Site B Standby (Patroni REST API)
    lag_sec = 999.0
    for url in PATRONI_B_URLS:
        try:
            with urllib.request.urlopen(f"{url}/cluster", timeout=2) as resp:
                cluster = json.loads(resp.read().decode("utf-8"))
            members = cluster.get("members", [])
            standby = next((m for m in members if m.get("role") == "standby_leader" and m.get("state") in ("running", "streaming")), None)
            if standby is not None:
                lag_mb = float(standby.get("lag") or 0)
                lag_sec = 0.0 if lag_mb <= 0 else lag_mb * 2.0
                break
        except Exception:
            continue
    lines.extend([
        "# HELP his_standby_replication_lag_seconds Do tre uoc tinh cua Site B Standby (999 neu mat ket noi)",
        "# TYPE his_standby_replication_lag_seconds gauge",
        f"his_standby_replication_lag_seconds {lag_sec:.1f}",
    ])

    # 5. Dem so lan dang nhap quan tri VPN bi tu choi tu audit log
    denied_cnt = 0
    vpn_log = os.path.join(AUDIT_DIR, "vpn-auth.jsonl")
    if os.path.isfile(vpn_log):
        try:
            with open(vpn_log, "r", encoding="utf-8") as f:
                for line in f:
                    if '"status":"denied"' in line or '"status": "denied"' in line:
                        denied_cnt += 1
        except Exception:
            SCRAPE_ERRORS += 1
    lines.extend([
        "# HELP his_admin_auth_denied_total Tong so lan xac thuc VPN 2FA quan tri bi tu choi",
        "# TYPE his_admin_auth_denied_total counter",
        f"his_admin_auth_denied_total {denied_cnt}",
        "# HELP his_exporter_scrape_errors_total Tong so loi thu thap trong his_exporter",
        "# TYPE his_exporter_scrape_errors_total counter",
        f"his_exporter_scrape_errors_total {SCRAPE_ERRORS}",
    ])
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_GET(self):
        if self.path == "/health":
            body = b'{"status":"ok"}\n'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if self.path == "/metrics":
            body = collect_metrics().encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        self.send_response(404)
        self.end_headers()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.serve_forever()
