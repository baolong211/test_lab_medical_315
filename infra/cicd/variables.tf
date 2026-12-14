variable "host_project_dir" {
  type        = string
  description = "Đường dẫn tuyệt đối thư mục dự án trên máy host"
}

variable "state_passphrase" {
  type        = string
  sensitive   = true
  description = "Khóa mã hóa state OpenTofu"
}

variable "gitlab_root_pass" {
  type        = string
  sensitive   = true
  description = "Mật khẩu tài khoản root khởi tạo cho GitLab CE"
}
