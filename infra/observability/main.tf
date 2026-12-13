# Hệ thống Giám sát 4 lớp, Cảnh báo thông minh, GoAlert Escalation, Watchdog Site B & Grafana Executive Dashboard

data "docker_network" "a_dmz" {
  name = "net-a-dmz"
}

data "docker_network" "a_app" {
  name = "net-a-app"
}

data "docker_network" "a_data" {
  name = "net-a-data"
}

data "docker_network" "a_mgmt" {
  name = "net-a-mgmt"
}

data "docker_network" "b_data" {
  name = "net-b-data"
}

data "docker_network" "b_mgmt" {
  name = "net-b-mgmt"
}

resource "docker_volume" "prom_data" {
  name = "his_prom_data"
}

resource "docker_volume" "loki_data" {
  name = "his_loki_data"
}

resource "docker_volume" "grafana_data" {
  name = "his_grafana_data"
}

resource "docker_volume" "goalert_db_data" {
  name = "his_goalert_db_data"
}

# --- 1. Blackbox Exporter (Lớp 1: Đo từ ngoài vào HTTPS VIP Site A) ---
resource "docker_container" "blackbox" {
  name    = "his-blackbox-a"
  image   = "prom/blackbox-exporter:v0.26.0"
  restart = "unless-stopped"
  command = ["--config.file=/etc/blackbox_exporter/config.yml"]

  mounts {
    target    = "/etc/blackbox_exporter/config.yml"
    source    = "${var.host_project_dir}/infra/observability/blackbox/blackbox.yml"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_dmz.name
    ipv4_address = "172.16.10.62"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.62"
  }
}

# --- 2. Node Exporter (Lớp 2: CPU / RAM / Ổ đĩa) ---
resource "docker_container" "node_exporter" {
  name    = "his-node-exp"
  image   = "prom/node-exporter:v1.9.0"
  restart = "unless-stopped"

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.63"
  }
}

# --- 3. Postgres Exporter (Lớp 2: Sức khỏe CSDL, Replication lag, Kết nối) ---
resource "docker_container" "postgres_exporter" {
  name    = "his-pg-exp"
  image   = "prometheuscommunity/postgres-exporter:v0.16.0"
  restart = "unless-stopped"

  env = [
    "DATA_SOURCE_NAME=postgresql://postgres:${var.pg_superuser_pass}@172.16.20.100:5432/his_db?sslmode=verify-full&sslrootcert=/certs-ro/root_ca.crt",
  ]

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.64"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.64"
  }
}

# --- 4. HIS Exporter (Lớp 4 nghiệp vụ + Tuổi Backup WORM + DR Drill + VPN Audit) ---
resource "docker_container" "his_obs_exp" {
  name    = "his-obs-exp"
  image   = "his-obs-exporter:local"
  restart = "unless-stopped"
  command = ["python3", "/app/his_exporter.py"]

  env = [
    "DB_HOST=172.16.20.100",
    "DB_PORT=5432",
    "DB_NAME=his_db",
    "DB_USER=postgres",
    "DB_PASS=${var.pg_superuser_pass}",
    "DB_SSL_CA=/certs-ro/root_ca.crt",
    "S3_ENDPOINT=http://172.16.130.50:9000",
    "S3_AK=${var.rustfs_access_key}",
    "S3_SK=${var.rustfs_secret_key}",
    "WORM_BUCKET=his-pg-worm",
    "PATRONI_B_URLS=http://172.16.130.21:8008,http://172.16.130.22:8008",
    "ORDERS_BASELINE_HOUR=10",
  ]

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/runtime-ro"
    source    = "${var.host_project_dir}/runtime"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/audit-ro"
    source    = "his_sec_audit"
    type      = "volume"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.65"
  }

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.65"
  }

  networks_advanced {
    name         = data.docker_network.b_data.name
    ipv4_address = "172.16.130.65"
  }
}

# --- 5. Alert Webhook Sink (nhận payload cảnh báo nội bộ phục vụ kiểm chứng tự động) ---
resource "docker_container" "alert_sink" {
  name    = "his-alert-sink-a"
  image   = "his-obs-exporter:local"
  restart = "unless-stopped"
  command = ["python3", "/app/alert_sink.py"]

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.66"
  }
}

# --- 6. Site B Watchdog (Dead Man's Switch giám sát ngược Site A qua wan-router) ---
resource "docker_container" "watchdog_b" {
  name    = "his-watchdog-b"
  image   = "his-obs-exporter:local"
  restart = "unless-stopped"
  command = ["python3", "/app/watchdog_b.py"]

  networks_advanced {
    name         = data.docker_network.b_mgmt.name
    ipv4_address = "172.16.140.50"
  }
}

# --- 7. Loki + Promtail (Thu thập log bảo mật VPN / Bastion / OpenBao tập trung) ---
resource "docker_container" "loki" {
  name    = "his-loki-a"
  image   = "grafana/loki:3.4.2"
  restart = "unless-stopped"
  command = ["-config.file=/etc/loki/loki-config.yml"]

  mounts {
    target    = "/etc/loki/loki-config.yml"
    source    = "${var.host_project_dir}/infra/observability/loki/loki-config.yml"
    type      = "bind"
    read_only = true
  }

  mounts {
    target = "/loki"
    source = docker_volume.loki_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.67"
  }
}

resource "docker_container" "promtail" {
  name       = "his-promtail-a"
  image      = "grafana/promtail:3.4.2"
  restart    = "unless-stopped"
  depends_on = [docker_container.loki]
  command    = ["-config.file=/etc/promtail/promtail-config.yml"]

  mounts {
    target    = "/etc/promtail/promtail-config.yml"
    source    = "${var.host_project_dir}/infra/observability/promtail/promtail-config.yml"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/var/log/his-audit"
    source    = "his_sec_audit"
    type      = "volume"
    read_only = true
  }

  mounts {
    target    = "/openbao/audit"
    source    = "his_bao_audit"
    type      = "volume"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.68"
  }
}

# --- 8. GoAlert (Apache-2.0): Lịch trực & Leo thang S1 15 phút ---
resource "docker_container" "goalert_db" {
  name    = "his-goalert-db"
  image   = "postgres:16-alpine"
  restart = "unless-stopped"

  env = [
    "POSTGRES_USER=goalert",
    "POSTGRES_DB=goalert",
    "POSTGRES_PASSWORD=${var.goalert_db_pass}",
  ]

  mounts {
    target = "/var/lib/postgresql/data"
    source = docker_volume.goalert_db_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.70"
  }
}

resource "docker_container" "goalert" {
  name       = "his-goalert-a"
  image      = "goalert/goalert:v0.33.0"
  restart    = "unless-stopped"
  depends_on = [docker_container.goalert_db]

  env = [
    "GOALERT_LISTEN=0.0.0.0:8081",
    "GOALERT_DB_URL=postgres://goalert:${var.goalert_db_pass}@172.16.40.70:5432/goalert?sslmode=disable",
    "GOALERT_DATA_ENCRYPTION_KEY=${var.goalert_enc_key}",
    "GOALERT_PUBLIC_URL=http://localhost:8081",
  ]

  ports {
    internal = 8081
    external = 8081
    ip       = "127.0.0.1"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.71"
  }
}

# --- 9. Alertmanager (Gộp, chống bão Inhibit, Silence, Telegram & GoAlert) ---
resource "docker_container" "alertmanager" {
  name    = "his-alertmanager-a"
  image   = "prom/alertmanager:v0.28.1"
  restart = "unless-stopped"
  command = [
    "--config.file=/etc/alertmanager-cfg/alertmanager.yml",
    "--storage.path=/alertmanager",
  ]

  ports {
    internal = 9093
    external = 9093
    ip       = "127.0.0.1"
  }

  mounts {
    target    = "/etc/alertmanager-cfg"
    source    = "${var.host_project_dir}/runtime/obs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.61"
  }
}

# --- 10. Prometheus (Đánh giá 9 quy tắc bắt buộc + Sloth SLO) ---
resource "docker_container" "prometheus" {
  name       = "his-prom-a"
  image      = "prom/prometheus:v3.2.1"
  restart    = "unless-stopped"
  depends_on = [docker_container.alertmanager, docker_container.blackbox, docker_container.his_obs_exp]
  command = [
    "--config.file=/etc/prometheus/prometheus.yml",
    "--storage.tsdb.path=/prometheus",
    "--storage.tsdb.retention.time=30d",
    "--web.enable-lifecycle",
  ]

  ports {
    internal = 9090
    external = 9090
    ip       = "127.0.0.1"
  }

  mounts {
    target    = "/etc/prometheus/prometheus.yml"
    source    = "${var.host_project_dir}/infra/observability/prometheus/prometheus.yml"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/etc/prometheus/rules"
    source    = "${var.host_project_dir}/runtime/obs/rules"
    type      = "bind"
    read_only = true
  }

  mounts {
    target = "/prometheus"
    source = docker_volume.prom_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.60"
  }

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.60"
  }

  networks_advanced {
    name         = data.docker_network.a_data.name
    ipv4_address = "172.16.30.60"
  }

  networks_advanced {
    name         = data.docker_network.a_dmz.name
    ipv4_address = "172.16.10.60"
  }
}

# --- 11. Grafana (Bảng điều hành 1 màn hình: SLO + 4 Lớp + Loki) ---
resource "docker_container" "grafana" {
  name       = "his-grafana-a"
  image      = "grafana/grafana:11.5.2"
  restart    = "unless-stopped"
  depends_on = [docker_container.prometheus, docker_container.loki]

  env = [
    "GF_SECURITY_ADMIN_USER=admin",
    "GF_SECURITY_ADMIN_PASSWORD=${var.grafana_admin_pass}",
    "GF_USERS_ALLOW_SIGN_UP=false",
  ]

  ports {
    internal = 3000
    external = 3000
    ip       = "127.0.0.1"
  }

  mounts {
    target = "/var/lib/grafana"
    source = docker_volume.grafana_data.name
    type   = "volume"
  }

  mounts {
    target    = "/etc/grafana/provisioning/datasources"
    source    = "${var.host_project_dir}/infra/observability/grafana/provisioning/datasources"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/etc/grafana/provisioning/dashboards"
    source    = "${var.host_project_dir}/infra/observability/grafana/provisioning/dashboards"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/var/lib/grafana/dashboards"
    source    = "${var.host_project_dir}/infra/observability/grafana/dashboards"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.72"
  }
}
