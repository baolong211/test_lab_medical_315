env_name       = "stag"
subnet_octet   = 53
app_gateway_ip = "172.16.20.43"

# Nâng bậc STAG lên cụm 3 nút DB HA không SPOF: chỉ cần đổi db_nodes = 3 rồi chạy 'make apply-env ENV=stag'
db_nodes       = 1
app_replicas   = 1
vrrp_id_base   = 75
