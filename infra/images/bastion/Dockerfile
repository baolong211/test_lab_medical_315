FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    openssh-server \
    openssh-client \
    bsdutils \
    curl \
    jq \
    lynis \
    ca-certificates \
    iproute2 \
    netcat-openbsd \
    procps \
    && rm -rf /var/lib/apt/lists/*

# Tài khoản vận hành quyền tối thiểu (khóa mật khẩu, chỉ đăng nhập bằng SSH CA từ OpenBao)
RUN useradd -m -s /bin/bash ops && usermod -p '*' ops \
    && mkdir -p /run/sshd /etc/ssh/ca /var/log/his-audit/sessions

COPY bastion-session-recorder.sh /usr/local/bin/bastion-session-recorder.sh
COPY entrypoint.sh /usr/local/bin/bastion-entrypoint.sh
RUN chmod +x /usr/local/bin/bastion-session-recorder.sh /usr/local/bin/bastion-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/bastion-entrypoint.sh"]
