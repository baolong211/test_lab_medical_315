variable "env_name" {
  description = "Tên môi trường (dev, qc, stag)"
  type        = string
}

variable "subnet_octet" {
  description = "Octet thứ 3 riêng cho mạng nội bộ của môi trường (vd 51, 52, 53)"
  type        = number
}

variable "app_gateway_ip" {
  description = "IP trên mạng net-a-app để Nginx Gateway kết nối tới app môi trường này"
  type        = string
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

variable "db_nodes" {
  description = "Số nút DB (1 = đơn nút, 3 = cụm Patroni HA + HAProxy VIP — nâng bậc chỉ đổi biến)"
  type        = number
  default     = 1
}

variable "app_replicas" {
  description = "Số container ứng dụng"
  type        = number
  default     = 1
}

variable "vrrp_id_base" {
  description = "VRRP router ID cơ sở khi bật DB HA (>= 2 nút)"
  type        = number
  default     = 71
}
