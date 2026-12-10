variable "state_passphrase" {
  type      = string
  sensitive = true
}

variable "host_project_dir" {
  type = string
}

variable "pg_superuser_pass" {
  type      = string
  sensitive = true
}

variable "pg_repl_pass" {
  type      = string
  sensitive = true
}

variable "app_db_pass" {
  type      = string
  sensitive = true
}

variable "session_secret" {
  type      = string
  sensitive = true
}

variable "env_name" {
  type = string
}

variable "subnet_octet" {
  type = number
}

variable "app_gateway_ip" {
  type = string
}

variable "db_nodes" {
  type    = number
  default = 1
}

variable "app_replicas" {
  type    = number
  default = 1
}

variable "vrrp_id_base" {
  type    = number
  default = 75
}
