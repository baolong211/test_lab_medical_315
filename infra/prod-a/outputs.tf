output "etcd_ips" {
  value = [for c in docker_container.etcd : c.network_data[0].ip_address]
}

output "pg_nodes" {
  value = [for i in range(var.db_nodes) : "his-pg-a${i + 1} (172.16.30.${21 + i})"]
}

output "db_vip_app" {
  value = "172.16.20.100:5432"
}

output "db_vip_data" {
  value = "172.16.30.100:5432"
}

output "openbao_addrs" {
  value = ["http://172.16.40.21:8200", "http://172.16.40.22:8200", "http://172.16.40.23:8200"]
}

output "app_endpoints" {
  value = [for i in range(var.app_replicas) : "http://172.16.20.${31 + i}:3000"]
}

output "gateway_vip" {
  value = "https://172.16.10.100:443"
}

output "rustfs_site_a" {
  value = "http://172.16.30.50:9000"
}

output "vpn_endpoint" {
  value = "172.16.10.110:1194/tcp"
}

output "bastion_addr" {
  value = "172.16.40.31:22"
}
