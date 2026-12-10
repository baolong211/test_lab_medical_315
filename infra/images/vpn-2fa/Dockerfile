FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    openvpn \
    oathtool \
    iptables \
    iproute2 \
    openssl \
    jq \
    ca-certificates \
    netcat-openbsd \
    && rm -rf /var/lib/apt/lists/*

COPY verify-2fa.sh /usr/local/bin/verify-2fa.sh
COPY entrypoint.sh /usr/local/bin/vpn-entrypoint.sh
RUN chmod +x /usr/local/bin/verify-2fa.sh /usr/local/bin/vpn-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/vpn-entrypoint.sh"]
