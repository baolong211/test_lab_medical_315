FROM owasp/modsecurity-crs:4.25.2-nginx-alpine-lts

USER root

RUN apk add --no-cache keepalived iproute2 bash curl

COPY nginx.conf /etc/nginx/nginx.conf
COPY entrypoint.sh /usr/local/bin/gateway-entrypoint.sh
RUN chmod +x /usr/local/bin/gateway-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/gateway-entrypoint.sh"]
