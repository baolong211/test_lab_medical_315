output "dmz_name" {
  value = docker_network.dmz.name
}

output "app_name" {
  value = docker_network.app.name
}

output "data_name" {
  value = docker_network.data.name
}

output "mgmt_name" {
  value = docker_network.mgmt.name
}

output "dmz_id" {
  value = docker_network.dmz.id
}

output "app_id" {
  value = docker_network.app.id
}

output "data_id" {
  value = docker_network.data.id
}

output "mgmt_id" {
  value = docker_network.mgmt.id
}
