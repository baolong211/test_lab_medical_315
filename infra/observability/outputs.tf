output "grafana_url" {
  value = "http://localhost:3000"
}

output "prometheus_url" {
  value = "http://localhost:9090"
}

output "alertmanager_url" {
  value = "http://localhost:9093"
}

output "goalert_url" {
  value = "http://localhost:8081"
}

output "loki_url" {
  value = "http://172.16.40.67:3100"
}

output "watchdog_b_url" {
  value = "http://172.16.140.50:3001/status"
}
