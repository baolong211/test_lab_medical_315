FROM alpine:3.20

RUN apk add --no-cache haproxy keepalived bash curl iproute2

COPY entrypoint.sh /usr/local/bin/haproxy-vip-entrypoint.sh
RUN chmod +x /usr/local/bin/haproxy-vip-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/haproxy-vip-entrypoint.sh"]
