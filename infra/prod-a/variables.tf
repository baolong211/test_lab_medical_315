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
  description = "Mật khẩu tài khoản postgres của cụm Patroni"
  type        = string
  sensitive   = true
}

variable "pg_repl_pass" {
  description = "Mật khẩu tài khoản nhân bản replicator"
  type        = string
  sensitive   = true
}

variable "session_secret" {
  description = "Khóa ký session cookie của ứng dụng HIS PROD"
  type        = string
  sensitive   = true
}

variable "db_nodes" {
  description = "Số lượng nút PostgreSQL (3 = HA đồng bộ không SPOF)"
  type        = number
  default     = 3
}

variable "app_replicas" {
  description = "Số bản ứng dụng HIS PROD chạy song song"
  type        = number
  default     = 2
}

variable "rustfs_access_key" {
  description = "Access key kho lưu trữ S3 RustFS (Site A & Site B)"
  type        = string
  sensitive   = true
}

variable "rustfs_secret_key" {
  description = "Secret key kho lưu trữ S3 RustFS (Site A & Site B)"
  type        = string
  sensitive   = true
}

variable "pgbackrest_cipher_pass" {
  description = "Khóa mã hóa AES-256 cho pgBackRest do công ty tự giữ"
  type        = string
  sensitive   = true
}

variable "vpn_ops_pass" {
  description = "Mật khẩu lớp 1 của tài khoản VPN quản trị"
  type        = string
  sensitive   = true
}

variable "vpn_ops_totp_secret" {
  description = "Khóa bí mật TOTP Base32 lớp 2 của tài khoản VPN quản trị"
  type        = string
  sensitive   = true
}
