#!/usr/bin/env bash
set -euo pipefail

# Cài đặt công cụ nền tối thiểu trên Ubuntu: make, git, Docker Engine CE
export DEBIAN_FRONTEND=noninteractive
SUDO=$([[ ${EUID} -eq 0 ]] && echo "" || echo "sudo")
TARGET_USER="${SUDO_USER:-$USER}"
. /etc/os-release

# 1. Cài đặt các package cơ bản
${SUDO} apt-get update -y
${SUDO} apt-get install -y ca-certificates curl gnupg make git

# 2. Thêm khóa GPG và kho APT Docker
${SUDO} install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | ${SUDO} gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
${SUDO} chmod a+r /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
  | ${SUDO} tee /etc/apt/sources.list.d/docker.list >/dev/null

# 3. Cài đặt Docker Engine CE và Docker Compose v2
${SUDO} apt-get update -y
${SUDO} apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# 4. Cấp quyền nhóm docker và bật dịch vụ
${SUDO} usermod -aG docker "${TARGET_USER}"
${SUDO} systemctl enable --now docker