# Hạ tầng lõi 2 Site: 8 mạng cô lập, WAN Router, CoreDNS và step-ca ACME PKI

module "site_a" {
  source        = "../modules/site-network"
  site_name     = "a"
  subnet_prefix = "172.16"
  zone_offset   = 0
}

module "site_b" {
  source        = "../modules/site-network"
  site_name     = "b"
  subnet_prefix = "172.16"
  zone_offset   = 100
}

resource "docker_image" "coredns" {
  name         = "coredns/coredns:1.11.3"
  keep_locally = true
}

resource "docker_image" "step_ca" {
  name         = "smallstep/step-ca:0.27.4"
  keep_locally = true
}

resource "docker_volume" "step_ca_data" {
  name = "his_step_ca_data"
}

# Bộ định tuyến và tường lửa WAN nối Site A <-> Site B (hỗ trợ cắt/nối kết nối)
resource "docker_container" "wan_router" {
  name    = "his-wan-router"
  image   = "his-wan-router:local"
  restart = "unless-stopped"

  capabilities {
    add = ["CAP_NET_ADMIN"]
  }

  sysctls = {
    "net.ipv4.ip_forward" = "1"
  }

  networks_advanced {
    name         = module.site_a.data_name
    ipv4_address = "172.16.30.254"
  }

  networks_advanced {
    name         = module.site_b.data_name
    ipv4_address = "172.16.130.254"
  }

  networks_advanced {
    name         = module.site_a.mgmt_name
    ipv4_address = "172.16.40.254"
  }

  networks_advanced {
    name         = module.site_b.mgmt_name
    ipv4_address = "172.16.140.254"
  }
}

# DNS nội bộ his.internal (TTL 10s, hỗ trợ chuyển site nhanh)
resource "docker_container" "coredns" {
  name    = "his-coredns"
  image   = docker_image.coredns.image_id
  restart = "unless-stopped"
  command = ["-conf", "/etc/coredns/Corefile"]

  mounts {
    target    = "/etc/coredns/Corefile"
    source    = "${var.host_project_dir}/infra/core/coredns/Corefile"
    type      = "bind"
    read_only = true
  }

  mounts {
    target    = "/etc/coredns/zones"
    source    = "${var.host_project_dir}/runtime/coredns"
    type      = "bind"
    read_only = true
  }

  networks_advanced {
    name         = module.site_a.dmz_name
    ipv4_address = "172.16.10.53"
  }

  networks_advanced {
    name         = module.site_b.dmz_name
    ipv4_address = "172.16.110.53"
  }

  networks_advanced {
    name         = module.site_a.mgmt_name
    ipv4_address = "172.16.40.53"
  }
}

# Internal ACME CA (step-ca) đặt trong vùng Quản trị Site A
resource "docker_container" "step_ca" {
  name    = "his-step-ca"
  image   = docker_image.step_ca.image_id
  restart = "unless-stopped"

  env = [
    "DOCKER_STEPCA_INIT_NAME=HIS Internal CA",
    "DOCKER_STEPCA_INIT_DNS_NAMES=his-step-ca,step-ca.his.internal,172.16.40.10",
    "DOCKER_STEPCA_INIT_PROVISIONER_NAME=admin",
    "DOCKER_STEPCA_INIT_ACME=true",
    "DOCKER_STEPCA_INIT_PASSWORD=${var.step_ca_password}",
  ]

  mounts {
    target = "/home/step"
    source = docker_volume.step_ca_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = module.site_a.mgmt_name
    ipv4_address = "172.16.40.10"
  }
}
