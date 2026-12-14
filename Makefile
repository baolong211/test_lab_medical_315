
SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

# Image đóng gói toàn bộ công cụ vận hành để không cài phụ thuộc lên máy host
TOOLS_IMAGE   := his-tools:local
WAN_IMAGE     := his-wan-router:local
APP_IMAGE     := his-app:local
PATRONI_IMAGE := his-patroni-pg16:local
HAPROXY_IMAGE := his-haproxy-vip:local
GW_IMAGE      := his-gateway-waf:local
VPN_IMAGE     := his-vpn-2fa:local
BASTION_IMAGE := his-bastion:local
OBS_EXP_IMAGE := his-obs-exporter:local
TOOLS_RUN := docker run --rm \
	-v "$(CURDIR):/workspace" \
	-v /var/run/docker.sock:/var/run/docker.sock \
	-w /workspace \
	$(TOOLS_IMAGE)

.PHONY: help tools-build tools-check tools-shell scan-secrets \
        app-build app-test infra-images \
        up destroy apply-env deploy-env wan-cut wan-restore wan-status dns-site-a dns-site-b \
        rotate-db-pass backup-full backup-diff backup-offsite \
        ssh-jit audit-ship hardening-audit obs-test-rules rebuild-zero \
        dr-drill dr-failover dr-failback verify-net verify-ha verify-web verify-dr verify-sec verify-obs verify-cicd verify-chaos verify-all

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
	@$(TOOLS_RUN) bash -c 'git config --global --add safe.directory /workspace; if [ -d .git ]; then gitleaks detect --source . -v; else gitleaks detect --no-git --source . -v; fi'

# --- Hạ tầng, mạng 2 Site & kiểm chứng ---
infra-images: ## Build các image hạ tầng (tools, wan-router, app, patroni-pg16, haproxy-vip, gateway-waf, vpn-2fa, bastion)
	@if ! docker image inspect $(TOOLS_IMAGE) >/dev/null 2>&1 || ! docker run --rm $(TOOLS_IMAGE) bash -c 'command -v docker >/dev/null && python3 -c "import boto3" && test -d /root/.cache/trivy/db' >/dev/null 2>&1; then $(MAKE) tools-build; fi
	docker build -t $(WAN_IMAGE) infra/core/wan-router/
	docker build -t $(APP_IMAGE) app/
	docker build -t $(PATRONI_IMAGE) infra/images/patroni-pg16/
	docker build -t $(HAPROXY_IMAGE) infra/images/haproxy-vip/
	docker build -t $(GW_IMAGE) infra/images/gateway-waf/
	docker build -t $(VPN_IMAGE) infra/images/vpn-2fa/
	docker build -t $(BASTION_IMAGE) infra/images/bastion/
	docker build -t $(OBS_EXP_IMAGE) infra/images/obs-exporter/

up: infra-images ## Dựng toàn bộ hệ thống (Lõi 2 Site + PROD A/B HA + WAF + Backup 3-2-1 + DEV/QC/STAG) bằng 1 lệnh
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
	bash infra/scripts/issue_certs.sh
	@set -a; source runtime/prod-a.secrets.env; source runtime/backup.secrets.env; source runtime/sec.secrets.env; set +a; \
	STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
	docker run --rm \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		-e "TF_VAR_host_project_dir=$(CURDIR)" \
		-e "TF_VAR_state_passphrase=$$STATE_PASS" \
		-e "TF_VAR_pg_superuser_pass=$$PG_SUPERUSER_PASS" \
		-e "TF_VAR_pg_repl_pass=$$PG_REPL_PASS" \
		-e "TF_VAR_session_secret=$$SESSION_SECRET" \
		-e "TF_VAR_rustfs_access_key=$$S3_ACCESS_KEY" \
		-e "TF_VAR_rustfs_secret_key=$$S3_SECRET_KEY" \
		-e "TF_VAR_pgbackrest_cipher_pass=$$PGBACKREST_CIPHER_PASS" \
		-e "TF_VAR_vpn_ops_pass=$$VPN_OPS_PASS" \
		-e "TF_VAR_vpn_ops_totp_secret=$$VPN_OPS_TOTP_SECRET" \
		$(TOOLS_IMAGE) bash -c 'set -e; tofu -chdir=/workspace/infra/prod-a init -input=false; tofu -chdir=/workspace/infra/prod-a apply -auto-approve -input=false'
	bash infra/scripts/bootstrap_prod_a.sh
	@set -a; source runtime/prod-a.secrets.env; source runtime/backup.secrets.env; set +a; \
	STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
	docker run --rm \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		-e "TF_VAR_host_project_dir=$(CURDIR)" \
		-e "TF_VAR_state_passphrase=$$STATE_PASS" \
		-e "TF_VAR_pg_superuser_pass=$$PG_SUPERUSER_PASS" \
		-e "TF_VAR_pg_repl_pass=$$PG_REPL_PASS" \
		-e "TF_VAR_session_secret=$$SESSION_SECRET" \
		-e "TF_VAR_rustfs_access_key=$$S3_ACCESS_KEY" \
		-e "TF_VAR_rustfs_secret_key=$$S3_SECRET_KEY" \
		-e "TF_VAR_pgbackrest_cipher_pass=$$PGBACKREST_CIPHER_PASS" \
		$(TOOLS_IMAGE) bash -c 'set -e; tofu -chdir=/workspace/infra/prod-b init -input=false; tofu -chdir=/workspace/infra/prod-b apply -auto-approve -input=false'
	bash infra/scripts/bootstrap_backup.sh
	bash infra/scripts/ship_audit_worm.sh
	bash infra/scripts/backup_offsite.sh
	bash infra/scripts/apply_env.sh dev
	bash infra/scripts/apply_env.sh qc
	bash infra/scripts/apply_env.sh stag
	bash infra/scripts/prepare_obs_configs.sh
	@set -a; source runtime/prod-a.secrets.env; source runtime/backup.secrets.env; source runtime/obs.secrets.env; set +a; \
	STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
	docker run --rm \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		-e "TF_VAR_host_project_dir=$(CURDIR)" \
		-e "TF_VAR_state_passphrase=$$STATE_PASS" \
		-e "TF_VAR_pg_superuser_pass=$$PG_SUPERUSER_PASS" \
		-e "TF_VAR_rustfs_access_key=$$S3_ACCESS_KEY" \
		-e "TF_VAR_rustfs_secret_key=$$S3_SECRET_KEY" \
		-e "TF_VAR_goalert_db_pass=$$GOALERT_DB_PASS" \
		-e "TF_VAR_goalert_enc_key=$$GOALERT_ENC_KEY" \
		-e "TF_VAR_grafana_admin_pass=$$GRAFANA_ADMIN_PASS" \
		$(TOOLS_IMAGE) bash -c 'set -e; tofu -chdir=/workspace/infra/observability init -input=false; tofu -chdir=/workspace/infra/observability apply -auto-approve -input=false'
	bash infra/scripts/bootstrap_obs.sh
	@set -a; source runtime/cicd.secrets.env; set +a; \
	STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
	docker run --rm \
		-v "$(CURDIR):/workspace" \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-w /workspace \
		-e "TF_VAR_host_project_dir=$(CURDIR)" \
		-e "TF_VAR_state_passphrase=$$STATE_PASS" \
		-e "TF_VAR_gitlab_root_pass=$$GITLAB_ROOT_PASS" \
		$(TOOLS_IMAGE) bash -c 'set -e; tofu -chdir=/workspace/infra/cicd init -input=false; tofu -chdir=/workspace/infra/cicd apply -auto-approve -input=false'
	bash infra/scripts/bootstrap_cicd.sh

apply-env: ## Áp dụng cấu hình & nâng bậc cho 1 môi trường riêng (vd: make apply-env ENV=stag)
	bash infra/scripts/apply_env.sh "$(ENV)"

deploy-env: ## Triển khai ứng dụng HIS tới 1 môi trường (vd: make deploy-env ENV=prod IMAGE=his-app:local VER=1.0.0)
	bash infra/scripts/deploy_env.sh "$(ENV)" "$(IMAGE)" --app-version "$(or $(VER),1.0.0)"

destroy: ## Hủy sạch toàn bộ hạ tầng bằng 1 lệnh (OpenTofu)
	@docker rm -f $$(docker ps -a --format '{{.Names}}' | grep -E '^his-(app-|dev-app-|qc-app-|stag-app-|cicd-|pitr-|dr-drill-|vpn-test-)') >/dev/null 2>&1 || true
	@if [ -f runtime/state.passphrase ]; then \
		STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
		if [ -f "infra/cicd/terraform.tfstate" ]; then \
			docker run --rm \
				-v "$(CURDIR):/workspace" \
				-v /var/run/docker.sock:/var/run/docker.sock \
				-w /workspace \
				-e "TF_VAR_host_project_dir=$(CURDIR)" \
				-e "TF_VAR_state_passphrase=$$STATE_PASS" \
				-e "TF_VAR_gitlab_root_pass=dummy" \
				$(TOOLS_IMAGE) bash -c 'tofu -chdir=/workspace/infra/cicd init -input=false && tofu -chdir=/workspace/infra/cicd destroy -auto-approve -input=false'; \
		fi; \
		if [ -f "infra/observability/terraform.tfstate" ]; then \
			docker run --rm \
				-v "$(CURDIR):/workspace" \
				-v /var/run/docker.sock:/var/run/docker.sock \
				-w /workspace \
				-e "TF_VAR_host_project_dir=$(CURDIR)" \
				-e "TF_VAR_state_passphrase=$$STATE_PASS" \
				-e "TF_VAR_pg_superuser_pass=dummy" \
				-e "TF_VAR_rustfs_access_key=dummy" \
				-e "TF_VAR_rustfs_secret_key=dummy" \
				-e "TF_VAR_goalert_db_pass=dummy" \
				-e "TF_VAR_goalert_enc_key=dummy" \
				-e "TF_VAR_grafana_admin_pass=dummy" \
				$(TOOLS_IMAGE) bash -c 'tofu -chdir=/workspace/infra/observability init -input=false && tofu -chdir=/workspace/infra/observability destroy -auto-approve -input=false'; \
		fi; \
		for env in dev qc stag; do \
			if [ -f "environments/$$env/terraform.tfstate" ]; then \
				docker run --rm \
					-v "$(CURDIR):/workspace" \
					-v /var/run/docker.sock:/var/run/docker.sock \
					-w /workspace \
					-e "TF_VAR_host_project_dir=$(CURDIR)" \
					-e "TF_VAR_state_passphrase=$$STATE_PASS" \
					-e "TF_VAR_pg_superuser_pass=dummy" \
					-e "TF_VAR_pg_repl_pass=dummy" \
					-e "TF_VAR_app_db_pass=dummy" \
					-e "TF_VAR_session_secret=dummy" \
					$(TOOLS_IMAGE) bash -c "tofu -chdir=/workspace/environments/$$env init -input=false && tofu -chdir=/workspace/environments/$$env destroy -auto-approve -input=false"; \
			fi; \
		done; \
	fi
	@if [ -f infra/prod-b/terraform.tfstate ] && [ -f runtime/state.passphrase ]; then \
		STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
		docker run --rm \
			-v "$(CURDIR):/workspace" \
			-v /var/run/docker.sock:/var/run/docker.sock \
			-w /workspace \
			-e "TF_VAR_host_project_dir=$(CURDIR)" \
			-e "TF_VAR_state_passphrase=$$STATE_PASS" \
			-e "TF_VAR_pg_superuser_pass=dummy" \
			-e "TF_VAR_pg_repl_pass=dummy" \
			-e "TF_VAR_session_secret=dummy" \
			-e "TF_VAR_rustfs_access_key=dummy" \
			-e "TF_VAR_rustfs_secret_key=dummy" \
			-e "TF_VAR_pgbackrest_cipher_pass=dummy" \
			$(TOOLS_IMAGE) bash -c 'tofu -chdir=/workspace/infra/prod-b init -input=false && tofu -chdir=/workspace/infra/prod-b destroy -auto-approve -input=false'; \
	fi
	@if [ -f infra/prod-a/terraform.tfstate ] && [ -f runtime/state.passphrase ]; then \
		STATE_PASS="$$(tr -d '\r\n' < runtime/state.passphrase)"; \
		docker run --rm \
			-v "$(CURDIR):/workspace" \
			-v /var/run/docker.sock:/var/run/docker.sock \
			-w /workspace \
			-e "TF_VAR_host_project_dir=$(CURDIR)" \
			-e "TF_VAR_state_passphrase=$$STATE_PASS" \
			-e "TF_VAR_pg_superuser_pass=dummy" \
			-e "TF_VAR_pg_repl_pass=dummy" \
			-e "TF_VAR_session_secret=dummy" \
			-e "TF_VAR_rustfs_access_key=dummy" \
			-e "TF_VAR_rustfs_secret_key=dummy" \
			-e "TF_VAR_pgbackrest_cipher_pass=dummy" \
			-e "TF_VAR_vpn_ops_pass=dummy" \
			-e "TF_VAR_vpn_ops_totp_secret=dummy" \
			$(TOOLS_IMAGE) bash -c 'tofu -chdir=/workspace/infra/prod-a init -input=false && tofu -chdir=/workspace/infra/prod-a destroy -auto-approve -input=false'; \
	fi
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
	@rm -rf runtime/coredns runtime/certs runtime/nginx runtime/openbao-init.json runtime/prod-a.secrets.env runtime/envs.secrets.env runtime/backup.secrets.env runtime/sec.secrets.env runtime/obs.secrets.env runtime/obs runtime/cicd.secrets.env runtime/cicd runtime/deploy-*.last-good runtime/load-test-report.json runtime/chaos-restore-check runtime/vpn runtime/ssh-jit runtime/ssh-jit-test runtime/hardening-report.json runtime/breakglass.age.key runtime/dr-drill-latest.json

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

rotate-db-pass: ## Xoay mật khẩu PostgreSQL qua OpenBao không sửa mã, không downtime
	bash infra/scripts/rotate_db_pass.sh

backup-full: ## Chạy sao lưu đầy đủ 3-2-1 (Site A + Site B + WORM Object Lock)
	bash infra/scripts/backup_now.sh full

backup-diff: ## Chạy sao lưu chênh lệch hằng ngày (Site A + Site B + WORM)
	bash infra/scripts/backup_now.sh diff

backup-offsite: ## Đồng bộ gói phục hồi từ số 0 (OpenBao, step-ca, Git, tfstate) sang Site B bằng restic
	bash infra/scripts/backup_offsite.sh

dr-drill: ## Chạy diễn tập khôi phục tự động tại Site B (xuất PASS/FAIL)
	bash infra/scripts/dr_drill.sh

dr-failover: ## Chuyển Site chính thức sang Site B (có Fencing chống Split-Brain)
	bash infra/scripts/dr_failover_to_b.sh

dr-failback: ## Chuyển ngược hệ thống về Site A khi Site A ổn định
	bash infra/scripts/dr_failback_to_a.sh

verify-net: ## Kiểm chứng mạng 4 vùng, wan-router, CoreDNS và step-ca
	bash infra/scripts/verify_net.sh

verify-ha: ## Kiểm chứng OpenBao HA, Patroni HA (Phép thử #1) và xoay mật khẩu (Phép thử #8e)
	bash infra/scripts/verify_ha.sh

verify-web: ## Kiểm chứng Gateway WAF (nmap, SQLi/XSS, brute-force), 4 môi trường và Phép thử #2
	bash infra/scripts/verify_web.sh

verify-dr: ## Kiểm chứng WORM Object Lock, DR Drill, PITR (Phép thử #4) và Site A <-> Site B (Phép thử #3)
	bash infra/scripts/verify_dr.sh

ssh-jit: ## Cấp chứng chỉ SSH ngắn hạn qua OpenBao SSH CA (vd: make ssh-jit USER=ops1 TICKET=CHG-01 TTL=30m)
	bash infra/scripts/issue_ssh_jit.sh --user="$(or $(USER),ops1)" --ticket="$(or $(TICKET),CHG-MANUAL)" --ttl="$(or $(TTL),30m)"

audit-ship: ## Đóng gói mã hóa và đẩy audit log tập trung (OpenBao + VPN + Bastion) lên WORM Site B
	bash infra/scripts/ship_audit_worm.sh

hardening-audit: ## Chạy Lynis và kiểm tra các chốt hardening CIS trên Bastion/App/DB
	bash infra/scripts/run_hardening_audit.sh

verify-sec: ## Kiểm chứng VPN 2FA, Bastion SSH CA JIT, ghi phiên, audit WORM và hardening Lynis
	bash infra/scripts/verify_sec.sh

obs-test-rules: ## Kiểm tra cú pháp và chạy promtool test rules cho 9 cảnh báo bắt buộc + SLO
	@$(TOOLS_RUN) bash -c 'set -e; promtool check rules /workspace/infra/observability/prometheus/rules/his-alerts.yml; promtool test rules /workspace/infra/observability/prometheus/rules/his-alerts.test.yml'

verify-obs: ## Kiểm chứng Giám sát 4 lớp, 9 cảnh báo (Phép thử #9), GoAlert 15p, Watchdog Site B & Grafana
	bash infra/scripts/verify_obs.sh

verify-cicd: ## Kiểm chứng GitLab CE, RBAC cio, MR Gate, QC 12h/17h, nhánh khẩn và Phép thử #6, #7
	bash infra/scripts/verify_cicd.sh

rebuild-zero: ## Dựng lại Site A từ con số 0 chỉ từ kho Break-Glass Site B (Phép thử #5)
	bash infra/scripts/rebuild_from_zero.sh

verify-chaos: ## Diễn tập sự cố S1/S6, tải chuẩn 7.000 lượt khám (#10), gói #5 & nâng bậc IaC
	bash infra/scripts/verify_chaos_and_load.sh

verify-all: ## Chạy tuần tự toàn bộ bộ kiểm thử nghiệm thu (#1 đến #10 + bảo mật + CI/CD + Chaos)
	$(MAKE) app-test
	$(MAKE) scan-secrets
	$(MAKE) verify-net
	$(MAKE) verify-ha
	$(MAKE) verify-web
	$(MAKE) verify-dr
	$(MAKE) verify-sec
	$(MAKE) verify-obs
	$(MAKE) verify-cicd
	$(MAKE) verify-chaos
