FROM alpine:3.20

RUN apk add --no-cache iptables iproute2 bash curl

COPY wan-ctl.sh /usr/local/bin/wan-ctl.sh
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/wan-ctl.sh /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
