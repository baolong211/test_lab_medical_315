import os
import ssl
import httpx


BASE_URL = os.environ.get("BASE_URL", "http://127.0.0.1:3000").rstrip("/")
SMOKE_USER = os.environ["SMOKE_USER"]
SMOKE_PASS = os.environ["SMOKE_PASS"]
CA_CERT_PATH = os.environ.get("CA_CERT_PATH")
SSL_VERIFY = (
    ssl.create_default_context(cafile=CA_CERT_PATH)
    if CA_CERT_PATH
    else (os.environ.get("SSL_VERIFY", "true").lower() == "true")
)


def test_e2e_smoke_his():
    headers = {"Accept": "application/json"}
    with httpx.Client(base_url=BASE_URL, verify=SSL_VERIFY, timeout=10.0) as client:
        # 1. Kiểm tra /health đạt 200 OK và thời gian phản hồi < 0.8s
        r_health = client.get("/health", headers=headers)
        assert r_health.status_code == 200, f"/health lỗi: {r_health.text}"
        assert r_health.json()["status"] == "ok"
        assert r_health.elapsed.total_seconds() < 0.8

        # 2. Đăng nhập sai phải bị từ chối 401
        r_bad = client.post(
            "/login",
            json={"username": SMOKE_USER, "password": "wrong-password-check"},
            headers=headers,
        )
        assert r_bad.status_code == 401

        # 3. Đăng nhập hợp lệ
        r_login = client.post(
            "/login",
            json={"username": SMOKE_USER, "password": SMOKE_PASS},
            headers=headers,
        )
        assert r_login.status_code == 200, f"Đăng nhập thất bại: {r_login.text}"
        token = r_login.json()["token"]
        auth_headers = {"Accept": "application/json", "Authorization": f"Bearer {token}"}

        # 4. Tạo phiếu khám mới trong bảng orders
        r_create = client.post(
            "/orders",
            json={
                "patient_code": "BN-SMOKE-01",
                "patient_name": "Bệnh nhân Smoke Test (***)",
                "service_name": "Khám tổng quát E2E",
                "amount": 250000,
            },
            headers=auth_headers,
        )
        assert r_create.status_code == 201, f"Tạo phiếu lỗi: {r_create.text}"
        created_id = int(r_create.json()["order"]["id"])

        # 5. Đọc lại danh sách orders xác nhận bản ghi tồn tại
        r_list = client.get("/orders", headers=auth_headers)
        assert r_list.status_code == 200
        ids = [int(item["id"]) for item in r_list.json()["orders"]]
        assert created_id in ids

        # 6. Dọn bản ghi smoke test
        r_del = client.delete(f"/orders/{created_id}", headers=auth_headers)
        assert r_del.status_code == 200

        # 7. Kiểm tra /metrics có đủ chỉ số Lớp 3 & Lớp 4
        r_metrics = client.get("/metrics")
        assert r_metrics.status_code == 200
        assert "his_orders_created_total" in r_metrics.text
        assert "his_http_request_duration_seconds" in r_metrics.text
