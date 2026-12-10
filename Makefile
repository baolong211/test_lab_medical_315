SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

# Image đóng gói toàn bộ công cụ vận hành để không cài phụ thuộc lên máy host
TOOLS_IMAGE := his-tools:local
TOOLS_RUN := docker run --rm \
	-v "$(CURDIR):/workspace" \
	-v /var/run/docker.sock:/var/run/docker.sock \
	-w /workspace \
	$(TOOLS_IMAGE)

.PHONY: help tools-build tools-check tools-shell scan-secrets \
        up destroy wan-cut wan-restore dns-site-a dns-site-b verify-net

help: ## In danh sách lệnh và mô tả
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

tools-build: ## Build image công cụ his-tools:local (OpenTofu, step, trivy, gitleaks, promtool...)
	docker build -t $(TOOLS_IMAGE) tools/

tools-check: ## Kiểm tra phiên bản toàn bộ công cụ trong his-tools:local
	@$(TOOLS_RUN) bash -c '\
		set -e; \
		echo "tofu:     $$(tofu version | head -n 1)"; \
		echo "step:     $$(step version | head -n 1)"; \
		echo "gitleaks: $$(gitleaks version)"; \
		echo "trivy:    $$(trivy --version | head -n 1)"; \
		echo "promtool: $$(promtool --version 2>&1 | head -n 1)"; \
		echo "sloth:    $$(sloth version 2>&1 | head -n 1)"; \
		echo "restic:   $$(restic version)"; \
		echo "age:      $$(age --version)"; \
		echo "psql:     $$(psql --version)"; \
		echo "nmap:     $$(nmap --version | head -n 1)"; \
		echo "dig:      $$(dig -v 2>&1 | head -n 1)"; \
		echo "pytest:   $$(pytest --version)"; \
		echo "git-filter-repo: $$(git-filter-repo --version)" \
	'

tools-shell: ## Mở shell tương tác bên trong container his-tools:local
	docker run --rm -it \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		$(TOOLS_IMAGE) bash

scan-secrets: ## Quét lộ bí mật toàn bộ thư mục dự án bằng gitleaks
	@$(TOOLS_RUN) bash -c 'if [ -d .git ]; then gitleaks detect --source . -v; else gitleaks detect --no-git --source . -v; fi'

# --- Hạ tầng, mạng 2 Site & kiểm chứng ---
up: ## Dựng toàn bộ hệ thống bằng 1 lệnh
	@echo "Chưa cấu hình module OpenTofu (infra/core)."

destroy: ## Hủy sạch toàn bộ hệ thống bằng 1 lệnh
	@echo "Chưa cấu hình module OpenTofu (infra/core)."

wan-cut: ## Mô phỏng cắt đứt kết nối WAN giữa Site A và Site B
	@echo "Chưa cấu hình wan-router (infra/core)."

wan-restore: ## Khôi phục kết nối WAN giữa Site A và Site B
	@echo "Chưa cấu hình wan-router (infra/core)."

dns-site-a: ## Trỏ CoreDNS his.internal về Site A
	@echo "Chưa cấu hình CoreDNS (infra/core)."

dns-site-b: ## Trỏ CoreDNS his.internal về Site B
	@echo "Chưa cấu hình CoreDNS (infra/core)."

verify-net: ## Kiểm chứng mạng 4 vùng, wan-router, CoreDNS và step-ca
	@echo "Chưa cấu hình module mạng (infra/core)."
