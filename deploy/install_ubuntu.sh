#!/usr/bin/env bash
set -Eeuo pipefail

# NSTU Meet — safe first deployment on Ubuntu 24.04.
# Run as root: bash deploy/install_ubuntu.sh
# This script never deletes an existing database or uploads directory.

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this script as root: sudo bash deploy/install_ubuntu.sh" >&2
  exit 1
fi

APP_USER="nstu-meet"
APP_DIR="/opt/nstu-meet"
DATA_DIR="/var/lib/nstu-meet"
ENV_FILE="/etc/nstu-meet.env"
REPO_URL="https://github.com/ggshik369/nstu-meet.git"
BRANCH="${DEPLOY_BRANCH:-vps-deploy}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends git python3 python3-venv python3-pip nginx openssl ca-certificates

if ! id "$APP_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$APP_DIR" --create-home --shell /usr/sbin/nologin "$APP_USER"
fi

install -d -o "$APP_USER" -g "$APP_USER" "$APP_DIR" "$DATA_DIR" "$DATA_DIR/uploads"

if [[ -d "$APP_DIR/.git" ]]; then
  git -C "$APP_DIR" fetch origin
  git -C "$APP_DIR" checkout "$BRANCH"
  git -C "$APP_DIR" pull --ff-only origin "$BRANCH"
else
  if [[ -n "$(find "$APP_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    echo "ERROR: $APP_DIR is not empty and is not a Git repository; refusing to overwrite it." >&2
    exit 1
  fi
  git clone --branch "$BRANCH" --depth 1 "$REPO_URL" "$APP_DIR"
fi

if [[ ! -f "$ENV_FILE" ]]; then
  SECRET="$(openssl rand -hex 32)"
  cat > "$ENV_FILE" <<EOF
SECRET_KEY=$SECRET
DATABASE_PATH=$DATA_DIR/nstu_meet.sqlite3
UPLOAD_DIR=$DATA_DIR/uploads
COOKIE_SECURE=0
PUBLIC_BASE_URL=http://5.231.255.2
EOF
  chmod 600 "$ENV_FILE"
  unset SECRET
fi

chown root:"$APP_USER" "$ENV_FILE"
chmod 640 "$ENV_FILE"

python3 -m venv "$APP_DIR/.venv"
"$APP_DIR/.venv/bin/pip" install --upgrade pip
"$APP_DIR/.venv/bin/pip" install -r "$APP_DIR/requirements.txt"

chown -R "$APP_USER":"$APP_USER" "$APP_DIR" "$DATA_DIR"

install -m 0644 "$APP_DIR/deploy/nstu-meet.service" /etc/systemd/system/nstu-meet.service
install -m 0644 "$APP_DIR/deploy/nginx-nstu-meet.conf" /etc/nginx/sites-available/nstu-meet
ln -sfn /etc/nginx/sites-available/nstu-meet /etc/nginx/sites-enabled/nstu-meet
rm -f /etc/nginx/sites-enabled/default

systemctl daemon-reload
nginx -t
systemctl enable --now nstu-meet
systemctl enable nginx
systemctl reload nginx

echo
echo "Deployment setup finished. Check:"
echo "  systemctl status nstu-meet --no-pager"
echo "  curl -fsS http://127.0.0.1/health/db"
echo "Public test URL: http://5.231.255.2"
echo
echo "IMPORTANT: COOKIE_SECURE=0 is temporary until HTTPS is configured."
echo "Do not configure payments until HTTPS and payment notifications are tested."
