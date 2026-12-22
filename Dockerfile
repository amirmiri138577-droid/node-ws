# Pin the upstream node version for reproducible Railway/VPS deployments.
# Override at build time when upgrading: --build-arg PASARGUARD_NODE_IMAGE=pasarguard/node:vX.Y.Z
ARG PASARGUARD_NODE_IMAGE=pasarguard/node:v0.5.4
FROM ${PASARGUARD_NODE_IMAGE}

# The upstream image contains the node binary, Xray and runtime dependencies.
# Nginx exposes a WebSocket inbound over Railway HTTPS; Supervisor manages both.
RUN apk add --no-cache openssl nginx supervisor

COPY entrypoint.sh /entrypoint.sh
COPY default.conf.template /etc/nginx/default.conf.template
COPY ws.inc /etc/nginx/ws.inc
COPY core.json.template /etc/core.json.template
RUN sed -i 's/worker_connections [0-9]*;/worker_connections 8192;/' /etc/nginx/nginx.conf \
 && sed -i '1i worker_rlimit_nofile 32768;' /etc/nginx/nginx.conf
COPY supervisord.conf /etc/supervisord.conf
RUN chmod 0755 /entrypoint.sh

# PasarGuard Node serves gRPC/TLS on a raw TCP port. Railway's TCP Proxy maps
# its generated public host:port to this fixed internal port.
ENV NODE_HOST=0.0.0.0 \
    SERVICE_PORT=62050 \
    SSL_CERT_FILE=/var/lib/pg-node/certs/ssl_cert.pem \
    SSL_KEY_FILE=/var/lib/pg-node/certs/ssl_key.pem \
    GENERATED_CONFIG_PATH=/var/lib/pg-node/generated \
    SERVICE_PROTOCOL=grpc

EXPOSE 2053 62050

ENTRYPOINT ["/entrypoint.sh"]
