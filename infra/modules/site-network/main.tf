# Module tái sử dụng tạo 4 vùng mạng cô lập cho một Site: DMZ, Ứng dụng, Dữ liệu, Quản trị

resource "docker_network" "dmz" {
  name     = "net-${var.site_name}-dmz"
  driver   = "bridge"
  internal = false

  ipam_config {
    subnet  = "${var.subnet_prefix}.${var.zone_offset + 10}.0/24"
    gateway = "${var.subnet_prefix}.${var.zone_offset + 10}.1"
  }
}

resource "docker_network" "app" {
  name     = "net-${var.site_name}-app"
  driver   = "bridge"
  internal = true

  ipam_config {
    subnet  = "${var.subnet_prefix}.${var.zone_offset + 20}.0/24"
    gateway = "${var.subnet_prefix}.${var.zone_offset + 20}.1"
  }
}

resource "docker_network" "data" {
  name     = "net-${var.site_name}-data"
  driver   = "bridge"
  internal = true

  ipam_config {
    subnet  = "${var.subnet_prefix}.${var.zone_offset + 30}.0/24"
    gateway = "${var.subnet_prefix}.${var.zone_offset + 30}.1"
  }
}

resource "docker_network" "mgmt" {
  name     = "net-${var.site_name}-mgmt"
  driver   = "bridge"
  internal = true

  ipam_config {
    subnet  = "${var.subnet_prefix}.${var.zone_offset + 40}.0/24"
    gateway = "${var.subnet_prefix}.${var.zone_offset + 40}.1"
  }
}
