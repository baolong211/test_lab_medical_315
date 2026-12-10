module "env" {
  source            = "../../infra/modules/his-env"
  env_name          = var.env_name
  subnet_octet      = var.subnet_octet
  app_gateway_ip    = var.app_gateway_ip
  host_project_dir  = var.host_project_dir
  pg_superuser_pass = var.pg_superuser_pass
  pg_repl_pass      = var.pg_repl_pass
  app_db_pass       = var.app_db_pass
  session_secret    = var.session_secret
  db_nodes          = var.db_nodes
  app_replicas      = var.app_replicas
  vrrp_id_base      = var.vrrp_id_base
}
