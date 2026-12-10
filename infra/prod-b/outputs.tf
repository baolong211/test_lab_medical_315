output "rustfs_site_b" {
  value = "http://172.16.130.50:9000"
}

output "pg_standby_nodes" {
  value = [for i in range(var.db_nodes) : "his-pg-b${i + 1} (172.16.130.${21 + i})"]
}

output "db_vip_b" {
  value = "172.16.120.100:5432"
}

output "gateway_vip_b" {
  value = "https://172.16.110.100:443"
}
