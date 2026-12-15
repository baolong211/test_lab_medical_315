FROM owasp/modsecurity-crs:4.25.2-nginx-alpine-lts

USER root

RUN apk add --no-cache keepalived iproute2 bash curl

COPY nginx.conf /etc/nginx/nginx.conf
COPY entrypoint.sh /usr/local/bin/gateway-entrypoint.sh
RUN chmod +x /usr/local/bin/gateway-entrypoint.sh

HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=3 \
  CMD pidof nginx >/dev/null && pidof keepalived >/dev/null && curl -ks -o /dev/null --max-time 2 https://127.0.0.1:443/

ENTRYPOINT ["/usr/local/bin/gateway-entrypoint.sh"]
