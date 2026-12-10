# Module tái sử dụng cho mỗi môi trường cô lập (DEV / QC / STAG)
# Nâng bậc (vd STAG 1 nút -> 3 nút HA) chỉ cần đổi biến db_nodes trong terraform.tfvars

data "docker_network" "a_app" {
  name = "net-a-app"
}

resource "docker_network" "env_net" {
  name     = "net-env-${var.env_name}"
  driver   = "bridge"
  internal = true

  ipam_config {
    subnet  = "172.16.${var.subnet_octet}.0/24"
    gateway = "172.16.${var.subnet_octet}.1"
  }
}

locals {
  etcd_count       = var.db_nodes >= 3 ? 3 : 1
  etcd_cluster_str = join(",", [for i in range(local.etcd_count) : "etcd-${var.env_name}-${i + 1}=http://172.16.${var.subnet_octet}.${11 + i}:2380"])
  etcd_hosts_str   = join(",", [for i in range(local.etcd_count) : "172.16.${var.subnet_octet}.${11 + i}:2379"])
  pg_backends_str  = join(",", [for i in range(var.db_nodes) : "his-${var.env_name}-pg-${i + 1}:172.16.${var.subnet_octet}.${21 + i}"])
  haproxy_count    = var.db_nodes >= 2 ? 2 : 0
  sync_mode_str    = var.db_nodes >= 2 ? "true" : "false"
  db_connect_host  = var.db_nodes >= 2 ? "172.16.${var.subnet_octet}.100" : "172.16.${var.subnet_octet}.21"
}

resource "docker_volume" "etcd_data" {
  count = local.etcd_count
  name  = "his_${var.env_name}_etcd_${count.index + 1}"
}

resource "docker_volume" "pg_data" {
  count = var.db_nodes
  name  = "his_${var.env_name}_pg_${count.index + 1}"
}

resource "docker_container" "etcd" {
  count   = local.etcd_count
  name    = "his-${var.env_name}-etcd-${count.index + 1}"
  image   = "quay.io/coreos/etcd:v3.5.17"
  restart = "unless-stopped"
  command = ["/usr/local/bin/etcd"]

  env = [
    "ETCD_NAME=etcd-${var.env_name}-${count.index + 1}",
    "ETCD_DATA_DIR=/etcd-data",
    "ETCD_LISTEN_CLIENT_URLS=http://0.0.0.0:2379",
    "ETCD_ADVERTISE_CLIENT_URLS=http://172.16.${var.subnet_octet}.${11 + count.index}:2379",
    "ETCD_LISTEN_PEER_URLS=http://0.0.0.0:2380",
    "ETCD_INITIAL_ADVERTISE_PEER_URLS=http://172.16.${var.subnet_octet}.${11 + count.index}:2380",
    "ETCD_INITIAL_CLUSTER=${local.etcd_cluster_str}",
    "ETCD_INITIAL_CLUSTER_TOKEN=his-${var.env_name}-etcd",
    "ETCD_INITIAL_CLUSTER_STATE=new",
    "ETCD_ENABLE_V2=false",
  ]

  mounts {
    target = "/etcd-data"
    source = docker_volume.etcd_data[count.index].name
    type   = "volume"
  }

  networks_advanced {
    name         = docker_network.env_net.name
    ipv4_address = "172.16.${var.subnet_octet}.${11 + count.index}"
  }
}

resource "docker_container" "pg" {
  count      = var.db_nodes
  name       = "his-${var.env_name}-pg-${count.index + 1}"
  image      = "his-patroni-pg16:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.etcd]

  env = [
    "PATRONI_SCOPE=his-${var.env_name}-pg",
    "PATRONI_NAME=his-${var.env_name}-pg-${count.index + 1}",
    "NODE_IP=172.16.${var.subnet_octet}.${21 + count.index}",
    "ETCD_HOSTS=${local.etcd_hosts_str}",
    "PG_SUPERUSER_PASS=${var.pg_superuser_pass}",
    "PG_REPL_PASS=${var.pg_repl_pass}",
    "PG_REWIND_PASS=${var.pg_superuser_pass}",
    "SYNC_MODE=${local.sync_mode_str}",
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
    name         = docker_network.env_net.name
    ipv4_address = "172.16.${var.subnet_octet}.${21 + count.index}"
  }
}

resource "docker_container" "haproxy" {
  count      = local.haproxy_count
  name       = "his-${var.env_name}-haproxy-${count.index + 1}"
  image      = "his-haproxy-vip:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.pg]

  capabilities {
    add = ["CAP_NET_ADMIN", "CAP_NET_BROADCAST", "CAP_NET_RAW"]
  }

  env = [
    "APP_SUBNET_PREFIX=172.16.${var.subnet_octet}.",
    "DATA_SUBNET_PREFIX=172.16.${var.subnet_octet}.",
    "VIP_APP=172.16.${var.subnet_octet}.100/24",
    "VIP_DATA=172.16.${var.subnet_octet}.100/24",
    "SELF_APP_IP=172.16.${var.subnet_octet}.${101 + count.index}",
    "PEER_APP_IP=172.16.${var.subnet_octet}.${count.index == 0 ? 102 : 101}",
    "SELF_DATA_IP=172.16.${var.subnet_octet}.${101 + count.index}",
    "PEER_DATA_IP=172.16.${var.subnet_octet}.${count.index == 0 ? 102 : 101}",
    "VRRP_STATE=${count.index == 0 ? "MASTER" : "BACKUP"}",
    "VRRP_PRIORITY=${count.index == 0 ? 101 : 100}",
    "VRRP_ID_BASE=${var.vrrp_id_base}",
    "PG_BACKENDS=${local.pg_backends_str}",
  ]

  networks_advanced {
    name         = docker_network.env_net.name
    ipv4_address = "172.16.${var.subnet_octet}.${101 + count.index}"
  }
}

resource "docker_container" "app" {
  count      = var.app_replicas
  name       = "his-${var.env_name}-app-${count.index + 1}"
  image      = "his-app:local"
  restart    = "unless-stopped"
  depends_on = [docker_container.pg, docker_container.haproxy]

  env = [
    "PORT=3000",
    "APP_ENV=${var.env_name}",
    "APP_VERSION=1.0.0",
    "NODE_NAME=his-${var.env_name}-app-${count.index + 1}",
    "DB_HOST=${local.db_connect_host}",
    "DB_PORT=5432",
    "DB_NAME=his_db",
    "DB_USER=his_app",
    "DB_PASSWORD=${var.app_db_pass}",
    "DB_SSL_MODE=verify-full",
    "DB_SSL_SERVERNAME=db-prod.internal",
    "DB_SSL_CA_PATH=/run/certs/root_ca.crt",
    "SESSION_SECRET=${var.session_secret}",
  ]

  mounts {
    target    = "/run/certs"
    source    = "${var.host_project_dir}/runtime/certs"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = docker_network.env_net.name
    ipv4_address = "172.16.${var.subnet_octet}.${31 + count.index}"
  }

  dynamic "networks_advanced" {
    for_each = count.index == 0 ? [1] : []
    content {
      name         = data.docker_network.a_app.name
      ipv4_address = var.app_gateway_ip
    }
  }
}
