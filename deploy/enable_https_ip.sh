#!/usr/bin/env bash
set -Eeuo pipefail

# Enable trusted HTTPS directly on the VPS public IPv4 address.
# Requires Certbot >= 5.4 and Let's Encrypt short-lived IP certificates.
if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root." >&2
  exit 1
fi

# Pull the latest InstaMeet branding from the deployment branch before enabling TLS.
if [[ -d /opt/nstu-meet/.git ]]; then
  runuser -u nstu-meet -- git -C /opt/nstu-meet pull --ff-only origin vps-deploy
fi

IP="5.231.255.2"
WEBROOT="/var/www/certbot"
NGINX_SITE="/etc/nginx/sites-available/nstu-meet"
ENV_FILE="/etc/nstu-meet.env"

echo "[1/6] Installing Certbot..."
apt-get update
apt-get install -y snapd
systemctl enable --now snapd.socket
if ! snap list certbot >/dev/null 2>&1; then
  snap install core
  snap refresh core
  snap install --classic certbot
fi
ln -sf /snap/bin/certbot /usr/bin/certbot

CERTBOT_VERSION="$(certbot --version 2>&1)"
echo "$CERTBOT_VERSION"
if ! certbot --help all 2>&1 | grep -q -- '--ip-address'; then
  echo "Installed Certbot does not support IP certificates. Need Certbot 5.4 or newer." >&2
  exit 1
fi

echo "[2/6] Preparing HTTP validation..."
install -d -m 0755 "$WEBROOT/.well-known/acme-challenge"
cat > "$NGINX_SITE" <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    client_max_body_size 35m;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
        default_type text/plain;
    }

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 120s;
        proxy_connect_timeout 30s;
    }
}
NGINX
nginx -t
systemctl reload nginx

echo "[3/6] Requesting Let's Encrypt IP certificate..."
certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
  --preferred-profile shortlived --webroot --webroot-path "$WEBROOT" \
  --ip-address "$IP"

CERT_DIR="/etc/letsencrypt/live/$IP"
test -s "$CERT_DIR/fullchain.pem"
test -s "$CERT_DIR/privkey.pem"

echo "[4/6] Enabling HTTPS and HTTP redirect..."
cat > "$NGINX_SITE" <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $IP;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name $IP;

    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_timeout 1d;
    ssl_session_cache shared:TLS:10m;

    client_max_body_size 35m;

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 120s;
        proxy_connect_timeout 30s;
    }
}
NGINX

nginx -t
systemctl reload nginx

echo "[5/6] Securing Flask cookies and setting public URL..."
if [[ -f "$ENV_FILE" ]]; then
  if grep -q '^COOKIE_SECURE=' "$ENV_FILE"; then
    sed -i 's/^COOKIE_SECURE=.*/COOKIE_SECURE=1/' "$ENV_FILE"
  else
    echo 'COOKIE_SECURE=1' >> "$ENV_FILE"
  fi
  if grep -q '^PUBLIC_BASE_URL=' "$ENV_FILE"; then
    sed -i "s#^PUBLIC_BASE_URL=.*#PUBLIC_BASE_URL=https://$IP#" "$ENV_FILE"
  else
    echo "PUBLIC_BASE_URL=https://$IP" >> "$ENV_FILE"
  fi
fi
systemctl restart nstu-meet

echo "[6/6] Configuring automatic certificate renewal..."
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx <<'HOOK'
#!/bin/sh
systemctl reload nginx
HOOK
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx
systemctl enable --now snap.certbot.renew.timer 2>/dev/null || true

echo
echo "HTTPS SETUP FINISHED"
echo "Open: https://$IP"
echo "Certificate renewal is managed by Certbot's timer."
echo "If the browser cannot connect, allow inbound TCP ports 80 and 443 in the VDS firewall."
