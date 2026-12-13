variable "state_passphrase" {
  description = "Khóa mã hóa OpenTofu state"
  type        = string
  sensitive   = true
}

variable "host_project_dir" {
  description = "Đường dẫn tuyệt đối thư mục dự án trên máy host"
  type        = string
}

variable "pg_superuser_pass" {
  description = "Mật khẩu tài khoản postgres của cụm Patroni Site A"
  type        = string
  sensitive   = true
}

variable "rustfs_access_key" {
  description = "Access key kho lưu trữ S3 RustFS"
  type        = string
  sensitive   = true
}

variable "rustfs_secret_key" {
  description = "Secret key kho lưu trữ S3 RustFS"
  type        = string
  sensitive   = true
}

variable "goalert_db_pass" {
  description = "Mật khẩu PostgreSQL riêng cho GoAlert"
  type        = string
  sensitive   = true
}

variable "goalert_enc_key" {
  description = "Khóa mã hóa dữ liệu GoAlert"
  type        = string
  sensitive   = true
}

variable "grafana_admin_pass" {
  description = "Mật khẩu tài khoản admin của Grafana"
  type        = string
  sensitive   = true
}
