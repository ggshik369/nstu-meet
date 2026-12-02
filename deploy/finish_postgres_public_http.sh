#!/usr/bin/env bash
set -Eeuo pipefail

# Switch existing NSTU Meet VPS installation from SQLite to a fresh local PostgreSQL.
# Public HTTP hostname uses nip.io; no paid domain and no HTTPS setup in this script.
[[ "$EUID" -eq 0 ]] || { echo "Run as root."; exit 1; }

APP_DIR="/opt/nstu-meet"
APP_USER="nstu-meet"
ENV_FILE="/etc/nstu-meet.env"
DOMAIN="nstumeet.5.231.255.2.nip.io"
NGINX_SITE="/etc/nginx/sites-available/nstu-meet"

echo "[1/6] Updating app code from GitHub branch vps-deploy..."
runuser -u "$APP_USER" -- git -C "$APP_DIR" fetch origin
runuser -u "$APP_USER" -- git -C "$APP_DIR" checkout vps-deploy
runuser -u "$APP_USER" -- git -C "$APP_DIR" pull --ff-only origin vps-deploy

echo "[2/6] Installing PostgreSQL..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y postgresql postgresql-contrib nginx
systemctl enable --now postgresql

echo "[3/6] Creating a new EMPTY PostgreSQL database..."
DB_PASSWORD="$(openssl rand -hex 32)"
sudo -u postgres psql -v ON_ERROR_STOP=1 -c "DO \\$\\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'nstumeet_app') THEN CREATE ROLE nstumeet_app LOGIN PASSWORD '$DB_PASSWORD'; ELSE ALTER ROLE nstumeet_app WITH LOGIN PASSWORD '$DB_PASSWORD'; END IF; END \\$\\$;"
sudo -u postgres dropdb --if-exists nstumeet
sudo -u postgres createdb -O nstumeet_app nstumeet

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
set_env COOKIE_SECURE "0"
set_env PUBLIC_BASE_URL "http://$DOMAIN"
set_env YANDEX_REDIRECT_URI "http://$DOMAIN/auth/yandex/callback"
unset DB_PASSWORD

echo "[4/6] Configuring public Nginx HTTP access..."
cat > "$NGINX_SITE" <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $DOMAIN _;
    client_max_body_size 35m;
    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host \\$host;
        proxy_set_header X-Real-IP \\$remote_addr;
        proxy_set_header X-Forwarded-For \\$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \\$scheme;
        proxy_read_timeout 120s;
    }
}
NGINX
ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/nstu-meet
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

echo "[5/6] Restarting application..."
systemctl restart nstu-meet
systemctl enable nstu-meet

echo "[6/6] Checking local app and database..."
sleep 3
systemctl --no-pager --full status nstu-meet || true
curl -fsS http://127.0.0.1:8000/health/db

echo
echo "SETUP FINISHED"
echo "Public URL: http://$DOMAIN"
echo "Fresh PostgreSQL database: nstumeet"
echo "Allow inbound TCP port 80 in the VDS firewall."
echo "NOTE: HTTP is unencrypted; do not use real/reused passwords until HTTPS is enabled."
