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

variable "session_secret" {
  type      = string
  sensitive = true
}

variable "rustfs_access_key" {
  type      = string
  sensitive = true
}

variable "rustfs_secret_key" {
  type      = string
  sensitive = true
}

variable "pgbackrest_cipher_pass" {
  type      = string
  sensitive = true
}

variable "db_nodes" {
  type    = number
  default = 2
}

variable "app_replicas" {
  type    = number
  default = 2
}
