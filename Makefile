SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

# Image đóng gói toàn bộ công cụ vận hành để không cài phụ thuộc lên máy host
TOOLS_IMAGE := his-tools:local
WAN_IMAGE   := his-wan-router:local
APP_IMAGE   := his-app:local
TOOLS_RUN := docker run --rm \
	-v "$(CURDIR):/workspace" \
	-v /var/run/docker.sock:/var/run/docker.sock \
	-w /workspace \
	$(TOOLS_IMAGE)

.PHONY: help tools-build tools-check tools-shell scan-secrets \
        app-build app-test \
        up destroy wan-cut wan-restore wan-status dns-site-a dns-site-b verify-net

help: ## In danh sách lệnh và mô tả
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

tools-build: ## Build image công cụ his-tools:local (OpenTofu, step, trivy, gitleaks, promtool...)
	docker build -t $(TOOLS_IMAGE) tools/

app-build: ## Build Docker image ứng dụng HIS mẫu (Node.js non-root)
	docker build -t $(APP_IMAGE) app/

app-test: app-build ## Chạy unit test ứng dụng HIS và quét CVE bằng Trivy (chặn HIGH/CRITICAL)
	docker run --rm $(APP_IMAGE) node --test tests/unit.test.js
	@$(TOOLS_RUN) trivy image --severity HIGH,CRITICAL --exit-code 1 $(APP_IMAGE)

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
up: ## Dựng toàn bộ hạ tầng lõi bằng 1 lệnh (OpenTofu)
	@if ! docker image inspect $(TOOLS_IMAGE) >/dev/null 2>&1; then $(MAKE) tools-build; fi
	docker build -t $(WAN_IMAGE) infra/core/wan-router/
	bash infra/scripts/init_runtime.sh
	@STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
	STEP_PASS="$$(tr -d '\r\n' < runtime/step-ca.password)"; \
	docker run --rm \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		-e "TF_VAR_host_project_dir=$(CURDIR)" \
		-e "TF_VAR_state_passphrase=$$STATE_PASS" \
		-e "TF_VAR_step_ca_password=$$STEP_PASS" \
		$(TOOLS_IMAGE) bash -c 'set -e; tofu -chdir=/workspace/infra/core init -input=false; tofu -chdir=/workspace/infra/core apply -auto-approve -input=false'

destroy: ## Hủy sạch toàn bộ hạ tầng bằng 1 lệnh (OpenTofu)
	@if [ -f infra/core/terraform.tfstate ] && [ -f runtime/state.passphrase ]; then \
		STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
		STEP_PASS="$$(tr -d '\r\n' < runtime/step-ca.password 2>/dev/null || echo dummy)"; \
		docker run --rm \
			-v "$(CURDIR):/workspace" \
			-v /var/run/docker.sock:/var/run/docker.sock \
			-w /workspace \
			-e "TF_VAR_host_project_dir=$(CURDIR)" \
			-e "TF_VAR_state_passphrase=$$STATE_PASS" \
			-e "TF_VAR_step_ca_password=$$STEP_PASS" \
			$(TOOLS_IMAGE) bash -c 'tofu -chdir=/workspace/infra/core init -input=false && tofu -chdir=/workspace/infra/core destroy -auto-approve -input=false'; \
	else \
		echo "Không có state hạ tầng cần hủy."; \
	fi
	@rm -rf runtime/coredns

wan-cut: ## Mô phỏng cắt đứt kết nối WAN giữa Site A và Site B
	docker exec his-wan-router /usr/local/bin/wan-ctl.sh cut

wan-restore: ## Khôi phục kết nối WAN giữa Site A và Site B
	docker exec his-wan-router /usr/local/bin/wan-ctl.sh restore

wan-status: ## Kiểm tra trạng thái tường lửa wan-router
	docker exec his-wan-router /usr/local/bin/wan-ctl.sh status

dns-site-a: ## Trỏ CoreDNS his.internal về Site A
	bash infra/scripts/switch_dns.sh a

dns-site-b: ## Trỏ CoreDNS his.internal về Site B
	bash infra/scripts/switch_dns.sh b

verify-net: ## Kiểm chứng mạng 4 vùng, wan-router, CoreDNS và step-ca
	bash infra/scripts/verify_net.sh
