output "site_a_networks" {
  value = {
    dmz  = module.site_a.dmz_name
    app  = module.site_a.app_name
    data = module.site_a.data_name
    mgmt = module.site_a.mgmt_name
  }
}

output "site_b_networks" {
  value = {
    dmz  = module.site_b.dmz_name
    app  = module.site_b.app_name
    data = module.site_b.data_name
    mgmt = module.site_b.mgmt_name
  }
}

output "coredns_ip_site_a_dmz" {
  value = "172.16.10.53"
}

output "step_ca_url" {
  value = "https://172.16.40.10:9000"
}
