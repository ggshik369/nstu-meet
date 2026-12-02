#!/usr/bin/env bash
set -Eeuo pipefail

# Configure NSTU Meet with a fresh local PostgreSQL database and public HTTPS.
[[ "$EUID" -eq 0 ]] || { echo "Run as root."; exit 1; }

APP_DIR="/opt/nstu-meet"
APP_USER="nstu-meet"
ENV_FILE="/etc/nstu-meet.env"
DOMAIN="nstumeet.5.231.255.2.nip.io"
NGINX_SITE="/etc/nginx/sites-available/nstu-meet"

echo "[1/7] Updating app code from GitHub branch vps-deploy..."
runuser -u "$APP_USER" -- git -C "$APP_DIR" fetch origin
runuser -u "$APP_USER" -- git -C "$APP_DIR" checkout vps-deploy
runuser -u "$APP_USER" -- git -C "$APP_DIR" pull --ff-only origin vps-deploy

echo "[2/7] Installing PostgreSQL, Nginx and Certbot..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y postgresql postgresql-contrib nginx certbot python3-certbot-nginx
systemctl enable --now postgresql

echo "[3/7] Creating a new EMPTY PostgreSQL database..."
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
set_env COOKIE_SECURE "1"
set_env PUBLIC_BASE_URL "https://$DOMAIN"
set_env YANDEX_REDIRECT_URI "https://$DOMAIN/auth/yandex/callback"
unset DB_PASSWORD

echo "[4/7] Configuring temporary HTTP site for certificate issuance..."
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

echo "[5/7] Restarting application and requesting a free Let's Encrypt certificate..."
systemctl restart nstu-meet
systemctl enable nstu-meet
certbot --nginx --non-interactive --agree-tos --register-unsafely-without-email --redirect -d "$DOMAIN"

echo "[6/7] Enabling automatic certificate renewal..."
systemctl enable --now certbot.timer
certbot renew --dry-run

echo "[7/7] Checking HTTPS and database..."
curl -fsS "https://$DOMAIN/health/db"

echo
echo "SETUP FINISHED"
echo "Public URL: https://$DOMAIN"
echo "Fresh PostgreSQL database: nstumeet"
echo "Allow inbound TCP ports 80 and 443 in the VDS firewall."
echo "If Yandex OAuth is used, set its callback URL to: https://$DOMAIN/auth/yandex/callback"
