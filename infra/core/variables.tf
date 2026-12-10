variable "state_passphrase" {
  description = "Khóa mã hóa state OpenTofu (lấy từ runtime/state.passphrase)"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 16
    error_message = "state_passphrase phải dài tối thiểu 16 ký tự."
  }
}

variable "host_project_dir" {
  description = "Đường dẫn tuyệt đối thư mục dự án trên máy host để bind-mount vào Docker daemon"
  type        = string
}

variable "step_ca_password" {
  description = "Mật khẩu khởi tạo khóa Intermediate CA của step-ca"
  type        = string
  sensitive   = true
}
