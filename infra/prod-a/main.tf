# Hạ tầng PROD Site A: 3x etcd, 3x Patroni/PG16, 2x HAProxy+Keepalived VIP, 3x OpenBao Raft HA, 2x HIS App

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

locals {
  etcd_count       = var.db_nodes >= 3 ? 3 : 1
  etcd_cluster_str = join(",", [for i in range(local.etcd_count) : "etcd-a${i + 1}=http://172.16.30.${11 + i}:2380"])
  etcd_hosts_str   = join(",", [for i in range(local.etcd_count) : "172.16.30.${11 + i}:2379"])
  pg_backends_str  = join(",", [for i in range(var.db_nodes) : "his-pg-a${i + 1}:172.16.30.${21 + i}"])
  haproxy_count    = var.db_nodes >= 2 ? 2 : 1
  sync_mode_str    = var.db_nodes >= 2 ? "true" : "false"
}

resource "docker_image" "etcd" {
  name         = "quay.io/coreos/etcd:v3.5.17"
  keep_locally = true
}

resource "docker_image" "openbao" {
  name         = "openbao/openbao:2.1.0"
  keep_locally = true
}

resource "docker_image" "rustfs" {
  name         = "rustfs/rustfs:1.0.7"
  keep_locally = true
}

# --- Volumes lưu trữ bền vững ---
resource "docker_volume" "etcd_data" {
  count = local.etcd_count
  name  = "his_etcd_a${count.index + 1}"
}

resource "docker_volume" "pg_data" {
  count = var.db_nodes
  name  = "his_pg_a${count.index + 1}"
}

resource "docker_volume" "bao_data" {
  count = 3
  name  = "his_bao_a${count.index + 1}"
}

resource "docker_volume" "bao_audit" {
  name = "his_bao_audit"
}

resource "docker_volume" "prod_app_secrets" {
  name = "his_prod_app_secrets"
}

resource "docker_volume" "rustfs_a_data" {
  name = "his_rustfs_a_data"
}

resource "docker_volume" "vpn_pki" {
  name = "his_vpn_pki"
}

resource "docker_volume" "bastion_ca" {
  name = "his_bastion_ca"
}

resource "docker_volume" "sec_audit" {
  name = "his_sec_audit"
}

# --- Kho lưu trữ S3 RustFS tại Site A (Repo 1 pgBackRest, 100% OSS Apache-2.0) ---
resource "docker_container" "rustfs_a" {
  name    = "his-rustfs-a"
  image   = docker_image.rustfs.image_id
  restart = "unless-stopped"
  command = ["/data"]

  env = [
    "RUSTFS_ACCESS_KEY=${var.rustfs_access_key}",
    "RUSTFS_SECRET_KEY=${var.rustfs_secret_key}",
    "RUSTFS_CONSOLE_ENABLE=true",
  ]

  mounts {
    target = "/data"
    source = docker_volume.rustfs_a_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_data.name
    ipv4_address = "172.16.30.50"
  }
}

# --- 1. Cụm etcd 3 nút (Bộ bầu chọn Raft cho Patroni) ---
resource "docker_container" "etcd" {
  count   = local.etcd_count
  name    = "his-etcd-a${count.index + 1}"
  image   = docker_image.etcd.image_id
  restart = "unless-stopped"

  command = ["/usr/local/bin/etcd"]

  env = [
    "ETCD_NAME=etcd-a${count.index + 1}",
    "ETCD_DATA_DIR=/etcd-data",
    "ETCD_LISTEN_CLIENT_URLS=http://0.0.0.0:2379",
    "ETCD_ADVERTISE_CLIENT_URLS=http://172.16.30.${11 + count.index}:2379",
    "ETCD_LISTEN_PEER_URLS=http://0.0.0.0:2380",
    "ETCD_INITIAL_ADVERTISE_PEER_URLS=http://172.16.30.${11 + count.index}:2380",
    "ETCD_INITIAL_CLUSTER=${local.etcd_cluster_str}",
    "ETCD_INITIAL_CLUSTER_TOKEN=his-prod-etcd",
    "ETCD_INITIAL_CLUSTER_STATE=new",
    "ETCD_ENABLE_V2=false",
  ]

  mounts {
    target = "/etcd-data"
    source = docker_volume.etcd_data[count.index].name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_data.name
    ipv4_address = "172.16.30.${11 + count.index}"
  }
}

# --- 2. Cụm PostgreSQL 16 HA (Patroni, nhân bản đồng bộ, TLS verify-full, pgaudit) ---
resource "docker_container" "pg" {
  count      = var.db_nodes
  name       = "his-pg-a${count.index + 1}"
  image      = "his-patroni-pg16:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.etcd]

  env = [
    "PATRONI_SCOPE=his-prod-pg",
    "PATRONI_NAME=his-pg-a${count.index + 1}",
    "NODE_IP=172.16.30.${21 + count.index}",
    "ETCD_HOSTS=${local.etcd_hosts_str}",
    "PG_SUPERUSER_PASS=${var.pg_superuser_pass}",
    "PG_REPL_PASS=${var.pg_repl_pass}",
    "PG_REWIND_PASS=${var.pg_superuser_pass}",
    "SYNC_MODE=${local.sync_mode_str}",
    "BACKUP_ENABLED=true",
    "BACKUP_STANZA=his-prod",
    "BACKUP_CIPHER_PASS=${var.pgbackrest_cipher_pass}",
    "S3_ACCESS_KEY=${var.rustfs_access_key}",
    "S3_SECRET_KEY=${var.rustfs_secret_key}",
    "S3_REPO1_ENDPOINT=http://172.16.30.50:9000",
    "S3_REPO1_BUCKET=his-backups-a",
    "S3_REPO2_ENDPOINT=http://172.16.30.254:9000",
    "S3_REPO2_BUCKET=his-backups-b",
  ]

  mounts {
    target = "/var/lib/postgresql/data"
    source = docker_volume.pg_data[count.index].name
    type   = "volume"
  }

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_data.name
    ipv4_address = "172.16.30.${21 + count.index}"
  }
}

# --- 3. Cặp HAProxy + Keepalived VIP (1 địa chỉ duy nhất cho App, tự bám Primary mới) ---
resource "docker_container" "haproxy" {
  count      = local.haproxy_count
  name       = "his-haproxy-a${count.index + 1}"
  image      = "his-haproxy-vip:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.pg]

  capabilities {
    add = ["CAP_NET_ADMIN", "CAP_NET_BROADCAST", "CAP_NET_RAW"]
  }

  env = [
    "APP_SUBNET_PREFIX=172.16.20.",
    "DATA_SUBNET_PREFIX=172.16.30.",
    "VIP_APP=172.16.20.100/24",
    "VIP_DATA=172.16.30.100/24",
    "SELF_APP_IP=172.16.20.${101 + count.index}",
    "PEER_APP_IP=172.16.20.${count.index == 0 ? 102 : 101}",
    "SELF_DATA_IP=172.16.30.${101 + count.index}",
    "PEER_DATA_IP=172.16.30.${count.index == 0 ? 102 : 101}",
    "VRRP_STATE=${count.index == 0 ? "MASTER" : "BACKUP"}",
    "VRRP_PRIORITY=${count.index == 0 ? 101 : 100}",
    "VRRP_ID_BASE=51",
    "PG_BACKENDS=${local.pg_backends_str}",
  ]

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.${101 + count.index}"
  }

  networks_advanced {
    name         = data.docker_network.a_data.name
    ipv4_address = "172.16.30.${101 + count.index}"
  }
}

# --- 4. Kho bí mật OpenBao 3 nút Raft HA (MPL-2.0) ---
resource "docker_container" "openbao" {
  count   = 3
  name    = "his-bao-a${count.index + 1}"
  image   = docker_image.openbao.image_id
  restart = "unless-stopped"
  command = ["server"]

  env = [
    "BAO_API_ADDR=http://172.16.40.${21 + count.index}:8200",
    "BAO_CLUSTER_ADDR=http://172.16.40.${21 + count.index}:8201",
    "BAO_LOCAL_CONFIG=${jsonencode({
      ui            = true
      disable_mlock = true
      api_addr      = "http://172.16.40.${21 + count.index}:8200"
      cluster_addr  = "http://172.16.40.${21 + count.index}:8201"
      listener = [{
        tcp = {
          address     = "0.0.0.0:8200"
          tls_disable = 1
        }
      }]
      storage = {
        raft = {
          path    = "/openbao/file"
          node_id = "bao-a${count.index + 1}"
          retry_join = [
            { leader_api_addr = "http://172.16.40.21:8200" },
            { leader_api_addr = "http://172.16.40.22:8200" },
            { leader_api_addr = "http://172.16.40.23:8200" },
          ]
        }
      }
    })}",
  ]

  mounts {
    target = "/openbao/file"
    source = docker_volume.bao_data[count.index].name
    type   = "volume"
  }

  mounts {
    target = "/openbao/audit"
    source = docker_volume.bao_audit.name
    type   = "volume"
  }

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.${21 + count.index}"
  }

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.${21 + count.index}"
  }
}

# --- 5. Cụm Ứng dụng HIS PROD (>= 2 bản trên 2 nút độc lập) ---
resource "docker_container" "app" {
  count      = var.app_replicas
  name       = "his-app-a${count.index + 1}"
  image      = "his-app:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.haproxy, docker_container.openbao]

  env = [
    "PORT=3000",
    "APP_ENV=prod",
    "APP_VERSION=1.0.0",
    "NODE_NAME=his-app-a${count.index + 1}",
    "DB_HOST=172.16.20.100",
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
    source    = docker_volume.prod_app_secrets.name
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
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.${31 + count.index}"
  }
}

# --- 6. Cặp Cổng Web HA (Nginx + ModSecurity OWASP CRS WAF + Keepalived VIP :443) ---
resource "docker_container" "gateway" {
  count      = 2
  name       = "his-gw-a${count.index + 1}"
  image      = "his-gateway-waf:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.app]

  capabilities {
    add = ["CAP_NET_ADMIN", "CAP_NET_BROADCAST", "CAP_NET_RAW"]
  }

  env = [
    "DMZ_SUBNET_PREFIX=172.16.10.",
    "VIP_DMZ=172.16.10.100/24",
    "SELF_DMZ_IP=172.16.10.${101 + count.index}",
    "PEER_DMZ_IP=172.16.10.${count.index == 0 ? 102 : 101}",
    "VRRP_STATE=${count.index == 0 ? "MASTER" : "BACKUP"}",
    "VRRP_PRIORITY=${count.index == 0 ? 101 : 100}",
    "VRRP_ID=61",
  ]

  mounts {
    target    = "/certs-ro"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/etc/nginx/conf.d"
    source    = "${var.host_project_dir}/runtime/nginx/conf.d"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = data.docker_network.a_dmz.name
    ipv4_address = "172.16.10.${101 + count.index}"
  }

  networks_advanced {
    name         = data.docker_network.a_app.name
    ipv4_address = "172.16.20.${11 + count.index}"
  }
}

# --- 7. Bastion OpenSSH (nằm riêng trong vùng Quản trị, xác thực bằng SSH CA OpenBao & ghi phiên) ---
resource "docker_container" "bastion_a" {
  name    = "his-bastion-a"
  image   = "his-bastion:local"
  restart = "unless-stopped"

  mounts {
    target = "/etc/ssh/ca"
    source = docker_volume.bastion_ca.name
    type   = "volume"
  }

  mounts {
    target = "/var/log/his-audit"
    source = docker_volume.sec_audit.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.31"
  }
}

# --- 8. Cổng VPN + 2FA TOTP (DMZ -> vùng Quản trị, tường lửa chỉ cho phép tới Bastion :22) ---
resource "docker_container" "vpn_a" {
  name       = "his-vpn-a"
  image      = "his-vpn-2fa:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.bastion_a]

  capabilities {
    add = ["CAP_NET_ADMIN"]
  }

  devices {
    host_path      = "/dev/net/tun"
    container_path = "/dev/net/tun"
    permissions    = "rwm"
  }

  sysctls = {
    "net.ipv4.ip_forward" = "1"
  }

  env = [
    "VPN_OPS_USER=ops1",
    "VPN_OPS_PASS=${var.vpn_ops_pass}",
    "VPN_OPS_TOTP_SECRET=${var.vpn_ops_totp_secret}",
    "VPN_PUBLIC_IP=172.16.10.110",
    "BASTION_IP=172.16.40.31",
  ]

  mounts {
    target = "/etc/openvpn/pki"
    source = docker_volume.vpn_pki.name
    type   = "volume"
  }

  mounts {
    target = "/var/log/his-audit"
    source = docker_volume.sec_audit.name
    type   = "volume"
  }

  mounts {
    target = "/vpn-export"
    source = "${var.host_project_dir}/runtime/vpn"
    type   = "bind"
  }

  networks_advanced {
    name         = data.docker_network.a_dmz.name
    ipv4_address = "172.16.10.110"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.30"
  }
}
