output "db_connect_host" {
  value = local.db_connect_host
}

output "network_name" {
  value = docker_network.env_net.name
}

output "pg_primary_ip" {
  value = "172.16.${var.subnet_octet}.21"
}
