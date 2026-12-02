#!/usr/bin/env bash
set -Eeuo pipefail

# Finish NSTUMeet VPS setup: local PostgreSQL + free branded DNS + HTTPS.
# Safe for the existing deployment: keeps uploads and existing SQLite file,
# creates a NEW empty PostgreSQL database and switches the app to it.

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root." >&2
  exit 1
fi

APP_DIR="/opt/nstu-meet"
APP_USER="nstu-meet"
ENV_FILE="/etc/nstu-meet.env"
DOMAIN="nstumeet.5.231.255.2.nip.io"
WEBROOT="/var/www/certbot"
NGINX_SITE="/etc/nginx/sites-available/nstu-meet"

echo "[1/7] Updating application from GitHub..."
if [[ -d "$APP_DIR/.git" ]]; then
  runuser -u "$APP_USER" -- git -C "$APP_DIR" fetch origin
  runuser -u "$APP_USER" -- git -C "$APP_DIR" checkout vps-deploy
  runuser -u "$APP_USER" -- git -C "$APP_DIR" pull --ff-only origin vps-deploy
else
  echo "Application Git checkout not found at $APP_DIR" >&2
  exit 1
fi

echo "[2/7] Installing PostgreSQL and Certbot..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y postgresql postgresql-contrib snapd nginx ca-certificates
systemctl enable --now postgresql
systemctl enable --now snapd.socket

echo "[3/7] Creating a NEW empty PostgreSQL database..."
DB_PASSWORD="$(openssl rand -hex 32)"
sudo -u postgres psql -v ON_ERROR_STOP=1 -c "DO \\$\\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'nstumeet_app') THEN CREATE ROLE nstumeet_app LOGIN PASSWORD '$DB_PASSWORD'; ELSE ALTER ROLE nstumeet_app WITH LOGIN PASSWORD '$DB_PASSWORD'; END IF; END \\$\\$;"
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='nstumeet'" | grep -q 1; then
  sudo -u postgres createdb -O nstumeet_app nstumeet
else
  sudo -u postgres psql -c "ALTER DATABASE nstumeet OWNER TO nstumeet_app"
fi

touch "$ENV_FILE"
chmod 600 "$ENV_FILE"
set_env() {
  local key="$1" value="$2"
  if grep -q "^\${key}=" "$ENV_FILE"; then
    sed -i "s#^\${key}=.*#\${key}=\${value}#" "$ENV_FILE"
  else
    printf '%s=%s\\n' "$key" "$value" >> "$ENV_FILE"
  fi
}
set_env DATABASE_URL "postgresql+psycopg://nstumeet_app:$DB_PASSWORD@127.0.0.1:5432/nstumeet"
set_env COOKIE_SECURE "1"
set_env PUBLIC_BASE_URL "https://$DOMAIN"
set_env YANDEX_REDIRECT_URI "https://$DOMAIN/auth/yandex/callback"
unset DB_PASSWORD

echo "[4/7] Installing Certbot..."
if ! snap list certbot >/dev/null 2>&1; then
  snap install core
  snap refresh core
  snap install --classic certbot
fi
ln -sf /snap/bin/certbot /usr/bin/certbot

echo "[5/7] Configuring Nginx for free branded hostname..."
install -d -m 0755 "$WEBROOT/.well-known/acme-challenge"
cat > "$NGINX_SITE" <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $DOMAIN;
    client_max_body_size 35m;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
    }
    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 120s;
    }
}
NGINX
nginx -t
systemctl reload nginx

echo "[6/7] Requesting HTTPS certificate..."
certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \\
  --webroot --webroot-path "$WEBROOT" -d "$DOMAIN"

CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
test -s "$CERT_DIR/fullchain.pem"
test -s "$CERT_DIR/privkey.pem"

cat > "$NGINX_SITE" <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
    }
    location / { return 301 https://\\\$host\\\$request_uri; }
}
server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name $DOMAIN;
    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 35m;
    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host \\\$host;
        proxy_set_header X-Real-IP \\\$remote_addr;
        proxy_set_header X-Forwarded-For \\\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 120s;
    }
}
NGINX
nginx -t
systemctl reload nginx

echo "[7/7] Restarting app and enabling certificate renewal..."
systemctl restart nstu-meet
systemctl enable --now snap.certbot.renew.timer 2>/dev/null || true
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx <<'HOOK'
#!/bin/sh
systemctl reload nginx
HOOK
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx

echo
echo "NSTUMEET DEPLOYMENT COMPLETE"
echo "URL: https://$DOMAIN"
echo "DATABASE: new PostgreSQL database 'nstumeet' on this VPS"
echo "DATABASE_URL saved securely in $ENV_FILE"
echo "Test: curl -fsS https://$DOMAIN/health/db"
echo "Ensure inbound TCP ports 80 and 443 are allowed in the VDS firewall."
