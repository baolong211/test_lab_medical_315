FROM debian:bookworm-slim

# Đóng gói toàn bộ công cụ IaC, bảo mật, DB, kiểm thử (100% mã nguồn mở OSI)
ARG DEBIAN_FRONTEND=noninteractive
ARG TOFU_VERSION=1.13.11
ARG STEP_VERSION=0.31.0
ARG GITLEAKS_VERSION=8.30.1
ARG TRIVY_VERSION=0.77.0
ARG PROMETHEUS_VERSION=3.16.0
ARG SLOTH_VERSION=0.16.0
ARG DOCKER_CLI_VERSION=27.5.1

# 1. Công cụ hệ thống, mạng, DB và sao lưu
RUN apt-get update -y && apt-get install -y --no-install-recommends \
    bash ca-certificates curl gnupg jq openssl git openssh-client \
    nmap dnsutils postgresql-client python3 python3-pip python3-venv \
    age restic iputils-ping netcat-openbsd \
    && rm -rf /var/lib/apt/lists/*

# 2. Môi trường Python riêng cho kiểm thử E2E/HA và xử lý lịch sử Git
RUN python3 -m venv /opt/venv \
    && /opt/venv/bin/pip install --no-cache-dir --upgrade pip \
    && /opt/venv/bin/pip install --no-cache-dir \
       pytest httpx faker pyyaml git-filter-repo boto3
ENV PATH="/opt/venv/bin:${PATH}"

# 3. Cài đặt bộ binary ghim phiên bản cố định
RUN set -eux; \
    mkdir -p /tmp/dl; \
    # OpenTofu (MPL-2.0)
    curl -fsSL "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_linux_amd64.tar.gz" \
      | tar -xz -C /tmp/dl tofu; \
    install -m 0755 /tmp/dl/tofu /usr/local/bin/tofu; \
    # step-cli cho step-ca ACME nội bộ (Apache-2.0)
    curl -fsSL "https://github.com/smallstep/cli/releases/download/v${STEP_VERSION}/step_linux_${STEP_VERSION}_amd64.tar.gz" \
      | tar -xz -C /tmp/dl; \
    install -m 0755 "$(find /tmp/dl -type f -name step | head -n 1)" /usr/local/bin/step; \
    # Gitleaks quét lộ bí mật (MIT)
    curl -fsSL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz" \
      | tar -xz -C /tmp/dl gitleaks; \
    install -m 0755 /tmp/dl/gitleaks /usr/local/bin/gitleaks; \
    # Trivy quét lỗ hổng CVE (Apache-2.0)
    curl -fsSL "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}/trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz" \
      | tar -xz -C /tmp/dl trivy; \
    install -m 0755 /tmp/dl/trivy /usr/local/bin/trivy; \
    # promtool trích từ Prometheus để unit-test rule cảnh báo (Apache-2.0)
    curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/prometheus-${PROMETHEUS_VERSION}.linux-amd64.tar.gz" \
      | tar -xz -C /tmp/dl; \
    install -m 0755 "$(find /tmp/dl -type f -name promtool | head -n 1)" /usr/local/bin/promtool; \
    # Sloth tính SLO 99.9% và p95 < 0.8s (Apache-2.0)
    curl -fsSL "https://github.com/slok/sloth/releases/download/v${SLOTH_VERSION}/sloth-linux-amd64" \
      -o /usr/local/bin/sloth; \
    chmod 0755 /usr/local/bin/sloth; \
    # Docker CLI tĩnh để Runner và script triển khai điều khiển container qua Docker socket (Apache-2.0)
    curl -fsSL "https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_CLI_VERSION}.tgz" \
      | tar -xz -C /tmp/dl docker/docker; \
    install -m 0755 /tmp/dl/docker/docker /usr/local/bin/docker; \
    rm -rf /tmp/dl

# Tải sẵn CSDL lỗ hổng Trivy để job CI/CD trong mạng Quản trị cô lập quét CVE offline
RUN trivy image --download-db-only

RUN git config --global --add safe.directory /workspace

WORKDIR /workspace
ENTRYPOINT []
CMD ["bash"]
