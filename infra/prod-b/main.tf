# Site B (DR chạy nóng): RustFS WORM, 3x etcd-b, 2x Patroni Standby PG16, 2x HAProxy VIP, 2x App, 2x Gateway WAF

data "docker_network" "b_dmz" {
  name = "net-b-dmz"
}

data "docker_network" "b_app" {
  name = "net-b-app"
}

data "docker_network" "b_data" {
  name = "net-b-data"
}

data "docker_network" "b_mgmt" {
  name = "net-b-mgmt"
}

locals {
  etcd_cluster_str = join(",", [for i in range(3) : "etcd-b${i + 1}=http://172.16.130.${11 + i}:2380"])
  etcd_hosts_str   = join(",", [for i in range(3) : "172.16.130.${11 + i}:2379"])
  pg_backends_str  = join(",", [for i in range(var.db_nodes) : "his-pg-b${i + 1}:172.16.130.${21 + i}"])
}

resource "docker_volume" "rustfs_b_data" {
  name = "his_rustfs_b_data"
}

resource "docker_volume" "etcd_b_data" {
  count = 3
  name  = "his_etcd_b${count.index + 1}"
}

resource "docker_volume" "pg_b_data" {
  count = var.db_nodes
  name  = "his_pg_b${count.index + 1}"
}

# --- 1. Kho lưu trữ S3 RustFS ngoài Site (hỗ trợ WORM Object Lock Compliance Mode) ---
resource "docker_container" "rustfs_b" {
  name    = "his-rustfs-b"
  image   = "rustfs/rustfs:1.0.7"
  restart = "unless-stopped"
  command = ["/data"]

  env = [
    "RUSTFS_ACCESS_KEY=${var.rustfs_access_key}",
    "RUSTFS_SECRET_KEY=${var.rustfs_secret_key}",
    "RUSTFS_CONSOLE_ENABLE=true",
  ]

  mounts {
    target = "/data"
    source = docker_volume.rustfs_b_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.b_data.name
    ipv4_address = "172.16.130.50"
  }

  networks_advanced {
    name         = data.docker_network.b_mgmt.name
    ipv4_address = "172.16.140.51"
  }
}

# --- 2. Cụm etcd 3 nút độc lập tại Site B ---
resource "docker_container" "etcd_b" {
  count   = 3
  name    = "his-etcd-b${count.index + 1}"
  image   = "quay.io/coreos/etcd:v3.5.17"
  restart = "unless-stopped"
  command = ["/usr/local/bin/etcd"]

  env = [
    "ETCD_NAME=etcd-b${count.index + 1}",
    "ETCD_DATA_DIR=/etcd-data",
    "ETCD_LISTEN_CLIENT_URLS=http://0.0.0.0:2379",
    "ETCD_ADVERTISE_CLIENT_URLS=http://172.16.130.${11 + count.index}:2379",
    "ETCD_LISTEN_PEER_URLS=http://0.0.0.0:2380",
    "ETCD_INITIAL_ADVERTISE_PEER_URLS=http://172.16.130.${11 + count.index}:2380",
    "ETCD_INITIAL_CLUSTER=${local.etcd_cluster_str}",
    "ETCD_INITIAL_CLUSTER_TOKEN=his-prod-etcd-b",
    "ETCD_INITIAL_CLUSTER_STATE=new",
    "ETCD_ENABLE_V2=false",
  ]

  mounts {
    target = "/etcd-data"
    source = docker_volume.etcd_b_data[count.index].name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.b_data.name
    ipv4_address = "172.16.130.${11 + count.index}"
  }
}

# --- 3. Cụm PostgreSQL 16 Standby Cluster tại Site B (nhận stream liên tục từ Site A qua wan-router) ---
resource "docker_container" "pg_b" {
  count      = var.db_nodes
  name       = "his-pg-b${count.index + 1}"
  image      = "his-patroni-pg16:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.etcd_b, docker_container.rustfs_b]

  env = [
    "PATRONI_SCOPE=his-prod-pg-b",
    "PATRONI_NAME=his-pg-b${count.index + 1}",
    "NODE_IP=172.16.130.${21 + count.index}",
    "ETCD_HOSTS=${local.etcd_hosts_str}",
    "PG_SUPERUSER_PASS=${var.pg_superuser_pass}",
    "PG_REPL_PASS=${var.pg_repl_pass}",
    "PG_REWIND_PASS=${var.pg_superuser_pass}",
    "SYNC_MODE=false",
    "STANDBY_HOST=172.16.130.254",
    "STANDBY_PORT=5432",
    "BACKUP_ENABLED=true",
    "BACKUP_STANZA=his-prod",
    "BACKUP_CIPHER_PASS=${var.pgbackrest_cipher_pass}",
    "S3_ACCESS_KEY=${var.rustfs_access_key}",
    "S3_SECRET_KEY=${var.rustfs_secret_key}",
    "S3_REPO1_ENDPOINT=http://172.16.130.50:9000",
    "S3_REPO1_BUCKET=his-backups-b",
  ]

  mounts {
    target = "/var/lib/postgresql/data"
    source = docker_volume.pg_b_data[count.index].name
    type   = "volume"
  }

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.b_data.name
    ipv4_address = "172.16.130.${21 + count.index}"
  }
}

# --- 4. Cặp HAProxy + Keepalived VIP Site B ---
resource "docker_container" "haproxy_b" {
  count      = 2
  name       = "his-haproxy-b${count.index + 1}"
  image      = "his-haproxy-vip:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.pg_b]

  capabilities {
    add = ["CAP_NET_ADMIN", "CAP_NET_BROADCAST", "CAP_NET_RAW"]
  }

  env = [
    "APP_SUBNET_PREFIX=172.16.120.",
    "DATA_SUBNET_PREFIX=172.16.130.",
    "VIP_APP=172.16.120.100/24",
    "VIP_DATA=172.16.130.100/24",
    "SELF_APP_IP=172.16.120.${101 + count.index}",
    "PEER_APP_IP=172.16.120.${count.index == 0 ? 102 : 101}",
    "SELF_DATA_IP=172.16.130.${101 + count.index}",
    "PEER_DATA_IP=172.16.130.${count.index == 0 ? 102 : 101}",
    "VRRP_STATE=${count.index == 0 ? "MASTER" : "BACKUP"}",
    "VRRP_PRIORITY=${count.index == 0 ? 101 : 100}",
    "VRRP_ID_BASE=55",
    "PG_BACKENDS=${local.pg_backends_str}",
  ]

  networks_advanced {
    name         = data.docker_network.b_app.name
    ipv4_address = "172.16.120.${101 + count.index}"
  }

  networks_advanced {
    name         = data.docker_network.b_data.name
    ipv4_address = "172.16.130.${101 + count.index}"
  }
}

# --- 5. Ứng dụng HIS sẵn sàng ở Site B ---
resource "docker_container" "app_b" {
  count      = var.app_replicas
  name       = "his-app-b${count.index + 1}"
  image      = "his-app:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.haproxy_b]

  env = [
    "PORT=3000",
    "APP_ENV=prod",
    "APP_VERSION=1.0.0",
    "NODE_NAME=his-app-b${count.index + 1}",
    "DB_HOST=172.16.120.100",
    "DB_PORT=5432",
    "DB_NAME=his_db",
    "DB_SSL_MODE=verify-full",
    "DB_SSL_SERVERNAME=db-prod.internal",
    "DB_SSL_CA_PATH=/run/certs/root_ca.crt",
    "DB_CREDS_FILE=/run/secrets/db-creds.json",
    "SESSION_SECRET=${var.session_secret}",
  ]

  mounts {
    target    = "/run/secrets"
    source    = "his_prod_app_secrets"
    type      = "volume"
    read_only = true
  }

  mounts {
    target    = "/run/certs"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.b_app.name
    ipv4_address = "172.16.120.${31 + count.index}"
  }
}

# --- 6. Cổng Web WAF HA tại Site B (VIP 172.16.110.100:443) ---
resource "docker_container" "gateway_b" {
  count      = 2
  name       = "his-gw-b${count.index + 1}"
  image      = "his-gateway-waf:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.app_b]

  capabilities {
    add = ["CAP_NET_ADMIN", "CAP_NET_BROADCAST", "CAP_NET_RAW"]
  }

  env = [
    "DMZ_SUBNET_PREFIX=172.16.110.",
    "VIP_DMZ=172.16.110.100/24",
    "SELF_DMZ_IP=172.16.110.${101 + count.index}",
    "PEER_DMZ_IP=172.16.110.${count.index == 0 ? 102 : 101}",
    "VRRP_STATE=${count.index == 0 ? "MASTER" : "BACKUP"}",
    "VRRP_PRIORITY=${count.index == 0 ? 101 : 100}",
    "VRRP_ID=65",
  ]

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/etc/nginx/conf.d"
    source    = "${var.host_project_dir}/infra/prod-b/nginx/conf.d"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.b_dmz.name
    ipv4_address = "172.16.110.${101 + count.index}"
  }

  networks_advanced {
    name         = data.docker_network.b_app.name
    ipv4_address = "172.16.120.${11 + count.index}"
  }
}
