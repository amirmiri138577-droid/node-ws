#!/bin/sh
set -eu

# -----------------------------
# Portable PasarGuard Node bootstrap
# -----------------------------
# Supported deployment targets:
#   - Railway: set NODE_PUBLIC_HOST to the public domain and attach a volume
#   - VPS/Docker: set NODE_PUBLIC_HOST to the domain/IP used by the panel
#   - Same Railway project only: RAILWAY_PRIVATE_DOMAIN may be used explicitly

DATA_DIR=${DATA_DIR:-/var/lib/pg-node}
CERT_DIR=${CERT_DIR:-$DATA_DIR/certs}
DEFAULT_CERT=$CERT_DIR/ssl_cert.pem
DEFAULT_KEY=$CERT_DIR/ssl_key.pem
CERT=${SSL_CERT_FILE:-$DEFAULT_CERT}
KEY=${SSL_KEY_FILE:-$DEFAULT_KEY}
API_KEY_FILE=${API_KEY_FILE:-$DATA_DIR/api_key.txt}
CERT_HOST_FILE=${CERT_HOST_FILE:-$DATA_DIR/.certificate-host}
SETUP_INFO_FILE=${SETUP_INFO_FILE:-$DATA_DIR/connection-info.txt}
SETUP_PRINTED_FILE=${SETUP_PRINTED_FILE:-$DATA_DIR/.connection-info-printed}

# PasarGuard Node exposes a raw TCP gRPC/TLS listener. Railway's public TCP
# proxy port is separate from the internal service port and is only used in
# the panel connection details.
SERVICE_PORT=${SERVICE_PORT:-62050}
NODE_PUBLIC_PORT=${NODE_PUBLIC_PORT:-$SERVICE_PORT}
export SERVICE_PORT
export NODE_HOST=${NODE_HOST:-0.0.0.0}
export SERVICE_PROTOCOL=${SERVICE_PROTOCOL:-grpc}

AUTO_GENERATE_CERT=${AUTO_GENERATE_CERT:-true}
REGENERATE_CERT_ON_HOST_CHANGE=${REGENERATE_CERT_ON_HOST_CHANGE:-true}
PRINT_CONNECTION_INFO=${PRINT_CONNECTION_INFO:-true}

umask 077
mkdir -p "$DATA_DIR" "$CERT_DIR" "$(dirname "$CERT")" "$(dirname "$KEY")"
chmod 0700 "$DATA_DIR" "$CERT_DIR" 2>/dev/null || true

fail() {
  echo "[pasarguard-node] ERROR: $*" >&2
  exit 1
}

is_uuid() {
  printf '%s' "$1" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$'
}

is_hostname_or_ipv4() {
  # OpenSSL config below supports DNS names and IPv4 addresses. IPv6 requires
  # an explicit certificate supplied through SSL_CERT_FILE/SSL_KEY_FILE.
  printf '%s' "$1" | grep -Eq '^([A-Za-z0-9][A-Za-z0-9.-]*|([0-9]{1,3}\.){3}[0-9]{1,3})$'
}

# NODE_PUBLIC_HOST is the certificate SAN and the address to enter in a panel.
# It must be a bare hostname/IP, not https://host:port.
CERT_HOST=${NODE_PUBLIC_HOST:-${RAILWAY_PUBLIC_DOMAIN:-${RAILWAY_PRIVATE_DOMAIN:-node}}}
[ -n "$CERT_HOST" ] || fail "NODE_PUBLIC_HOST cannot be empty"
is_hostname_or_ipv4 "$CERT_HOST" || fail "NODE_PUBLIC_HOST must be a bare DNS name or IPv4 address (no scheme or port): $CERT_HOST"

# Validate the port before handing it to the upstream Go process.
printf '%s' "$SERVICE_PORT" | grep -Eq '^[0-9]+$' || fail "SERVICE_PORT must be numeric: $SERVICE_PORT"
[ "$SERVICE_PORT" -ge 1 ] 2>/dev/null && [ "$SERVICE_PORT" -le 65535 ] 2>/dev/null || fail "port out of range: $SERVICE_PORT"
printf '%s' "$NODE_PUBLIC_PORT" | grep -Eq '^[0-9]+$' || fail "NODE_PUBLIC_PORT must be numeric: $NODE_PUBLIC_PORT"
[ "$NODE_PUBLIC_PORT" -ge 1 ] 2>/dev/null && [ "$NODE_PUBLIC_PORT" -le 65535 ] 2>/dev/null || fail "public port out of range: $NODE_PUBLIC_PORT"

# API_KEY is required by upstream and must be a UUID. A generated key is saved
# on the persistent volume so the panel connection survives restarts.
api_key_created=false
if [ -n "${API_KEY:-}" ]; then
  is_uuid "$API_KEY" || fail "API_KEY must be a valid UUID"
elif [ -s "$API_KEY_FILE" ]; then
  API_KEY=$(tr -d '\r\n' < "$API_KEY_FILE")
  is_uuid "$API_KEY" || fail "stored API key is not a valid UUID: $API_KEY_FILE"
else
  API_KEY=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)
  if [ -z "$API_KEY" ]; then
    RANDOM_HEX=$(openssl rand -hex 16)
    API_KEY=$(printf '%s-%s-4%s-8%s-%s' \
      "$(printf '%s' "$RANDOM_HEX" | cut -c1-8)" \
      "$(printf '%s' "$RANDOM_HEX" | cut -c9-12)" \
      "$(printf '%s' "$RANDOM_HEX" | cut -c13-15)" \
      "$(printf '%s' "$RANDOM_HEX" | cut -c16-18)" \
      "$(printf '%s' "$RANDOM_HEX" | cut -c19-30)")
  fi
  is_uuid "$API_KEY" || fail "could not generate a valid UUID API key"
  printf '%s\n' "$API_KEY" > "$API_KEY_FILE"
  chmod 0600 "$API_KEY_FILE" 2>/dev/null || true
  api_key_created=true
fi
export API_KEY

# If this wrapper previously generated a certificate and its public hostname
# changes, regenerate it. User-supplied certificates without our marker are
# never overwritten automatically.
cert_created=false
cert_host_changed=false
if [ -f "$CERT_HOST_FILE" ] && [ "$(cat "$CERT_HOST_FILE" 2>/dev/null || true)" != "$CERT_HOST" ]; then
  cert_host_changed=true
fi

if [ "$AUTO_GENERATE_CERT" = "true" ] && [ "$cert_host_changed" = "true" ] && [ "$REGENERATE_CERT_ON_HOST_CHANGE" = "true" ] && [ -f "$DATA_DIR/.generated-certificate" ]; then
  rm -f "$CERT" "$KEY"
fi

if [ "$AUTO_GENERATE_CERT" = "true" ] && { [ ! -s "$CERT" ] || [ ! -s "$KEY" ]; }; then
  echo "[pasarguard-node] generating self-signed certificate for $CERT_HOST"
  OPENSSL_CONFIG=/tmp/node-openssl.cnf
  {
    printf '%s\n' '[req]'
    printf '%s\n' 'distinguished_name = req_distinguished_name'
    printf '%s\n' 'x509_extensions = v3_req'
    printf '%s\n' 'prompt = no'
    printf '%s\n' '[req_distinguished_name]'
    printf 'CN = %s\n' "$CERT_HOST"
    printf '%s\n' '[v3_req]'
    printf '%s\n' 'subjectAltName = @alt_names'
    printf '%s\n' '[alt_names]'
    if printf '%s' "$CERT_HOST" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
      printf 'IP.1 = %s\n' "$CERT_HOST"
    else
      printf 'DNS.1 = %s\n' "$CERT_HOST"
    fi
  } > "$OPENSSL_CONFIG"

  openssl req -x509 -newkey rsa:2048 -nodes -days "${CERT_VALIDITY_DAYS:-825}" \
    -keyout "$KEY" -out "$CERT" \
    -config "$OPENSSL_CONFIG" -extensions v3_req 2>/dev/null \
    || fail "failed to generate TLS certificate"
  rm -f "$OPENSSL_CONFIG"
  printf '%s\n' "$CERT_HOST" > "$CERT_HOST_FILE"
  touch "$DATA_DIR/.generated-certificate"
  chmod 0600 "$KEY" "$CERT_HOST_FILE" "$DATA_DIR/.generated-certificate" 2>/dev/null || true
  chmod 0644 "$CERT" 2>/dev/null || true
  cert_created=true
fi

[ -s "$CERT" ] || fail "TLS certificate not found: $CERT"
[ -s "$KEY" ] || fail "TLS private key not found: $KEY"

# Keep a local, root-readable setup file for VPS/Docker users. It is never
# printed on every restart unless explicitly requested.
# Refresh the file on every start so a changed public TCP proxy port is reflected.
{
  printf '%s\n' '# PasarGuard Node connection details'
  printf 'Address: %s\n' "$CERT_HOST"
  printf 'Port: %s\n' "$NODE_PUBLIC_PORT"
  printf 'Internal service port: %s\n' "$SERVICE_PORT"
  printf 'Protocol: %s\n' "$SERVICE_PROTOCOL"
  printf 'API Key: %s\n' "$API_KEY"
  printf '%s\n' 'Certificate:'
  cat "$CERT"
} > "$SETUP_INFO_FILE"
chmod 0600 "$SETUP_INFO_FILE" 2>/dev/null || true

if [ "$PRINT_CONNECTION_INFO" = "true" ] && { [ "$cert_created" = "true" ] || [ "$api_key_created" = "true" ] || [ "${FORCE_PRINT_CONNECTION_INFO:-false}" = "true" ]; }; then
  echo "================================================================"
  echo "PasarGuard Node is ready to add to any reachable PasarGuard panel"
  echo "Address : $CERT_HOST"
  echo "Port    : $NODE_PUBLIC_PORT"
  echo "Internal: $SERVICE_PORT"
  echo "Protocol: $SERVICE_PROTOCOL"
  echo "API Key : $API_KEY"
  echo "Certificate (paste the complete PEM into the panel):"
  cat "$CERT"
  echo "Connection details are also stored at: $SETUP_INFO_FILE"
  echo "================================================================"
  touch "$SETUP_PRINTED_FILE"
fi

# ----- Xray WebSocket / HTTPUpgrade front door -----
# Random paths are generated once and kept on the volume.
PATHS_FILE=$DATA_DIR/paths.env
if [ ! -s "$PATHS_FILE" ]; then
  for k in PRO FLASH FIRE DIAMOND NIGHT; do
    printf 'P_%s=/%s\n' "$k" "$(openssl rand -hex 8)"
  done > "$PATHS_FILE"
fi
. "$PATHS_FILE"
SED_PATHS="s|__PRO__|$P_PRO|g;s|__FLASH__|$P_FLASH|g;s|__FIRE__|$P_FIRE|g;s|__DIAMOND__|$P_DIAMOND|g;s|__NIGHT__|$P_NIGHT|g"
sed "$SED_PATHS" /etc/nginx/default.conf.template > /etc/nginx/http.d/default.conf
sed "$SED_PATHS" /etc/core.json.template > "$DATA_DIR/core.json"
nginx -t || fail "invalid nginx config"

DOMAIN=${PUBLIC_DOMAIN:-${RAILWAY_PUBLIC_DOMAIN:-YOUR_DOMAIN}}
{
  echo "Hosts: address/SNI/Host=$DOMAIN  port=443  security=tls  ALPN=http/1.1"
  echo "Pro          inbound=Pro     path=$P_PRO?ed=2560      fp=chrome"
  echo "Flash        inbound=Flash   path=$P_FLASH?ed=2560    fp=firefox"
  echo "Fire         inbound=Fire    path=$P_FIRE?ed=2560     fp=safari"
  echo "Diamond      inbound=Diamond path=$P_DIAMOND?ed=2560  fp=edge"
  echo "Night        inbound=Night   path=$P_NIGHT?ed=2560    fp=ios"
  echo "Pro Shield   inbound=Pro     path=$P_PRO?ed=2560      fp=chrome  fragment=on"
  echo "Shield       inbound=Flash   path=$P_FLASH?ed=2560    fp=chrome  fragment=on"
  echo "Shield Night inbound=Night   path=$P_NIGHT?ed=2560    fp=chrome  fragment=on"
  echo "Fragment: packets=tlshello length=100-200 interval=10-20"
} > "$DATA_DIR/panel-hosts.txt"
echo "===== Xray core config (paste into panel) ====="
cat "$DATA_DIR/core.json"
echo "===== Hosts ====="
cat "$DATA_DIR/panel-hosts.txt"

# The gRPC/TLS node API stays on SERVICE_PORT. Nginx separately serves the
# VLESS+WebSocket front door on Railway's HTTP target port (2053).
exec supervisord -n -c /etc/supervisord.conf
