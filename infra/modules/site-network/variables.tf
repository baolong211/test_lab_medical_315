variable "site_name" {
  description = "Tên định danh site (ví dụ: a hoặc b)"
  type        = string
}

variable "subnet_prefix" {
  description = "Hai octet đầu của dải IP (ví dụ: 172.16)"
  type        = string
}

variable "zone_offset" {
  description = "Độ lệch octet thứ 3 để tách dải Site (0 cho Site A: .10-.40, 100 cho Site B: .110-.140)"
  type        = number
  default     = 0
}
