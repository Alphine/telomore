#!/usr/bin/env bash
# Runs on the VPS (as root), from the unpacked upload folder given as $1. Idempotent: first run sets up,
# later runs update. Touches only studylab.id paths; nginx and php-fpm are reloaded only if their config tests pass.
set -euo pipefail
SRC="$1"
WWW=/var/www/studylab.id
APP=/opt/telomore
ENVF=/etc/telomore.env

id studylab >/dev/null 2>&1 || useradd --system --home-dir "$APP" --shell /usr/sbin/nologin studylab

echo "== static site"
mkdir -p "$WWW/focilab_cache"
rm -rf "$WWW/public_html.new"
mkdir "$WWW/public_html.new"
tar xzf "$SRC/site.tar.gz" -C "$WWW/public_html.new"
find "$WWW/public_html.new" -type d -exec chmod 755 {} +
find "$WWW/public_html.new" -type f -exec chmod 644 {} +
rm -rf "$WWW/public_html.old"
if [ -d "$WWW/public_html" ]; then mv "$WWW/public_html" "$WWW/public_html.old"; fi
mv "$WWW/public_html.new" "$WWW/public_html"
chown studylab:studylab "$WWW/focilab_cache"

echo "== backend"
mkdir -p "$APP"
rm -rf "$APP/src" "$APP/backend" "$APP/configs" "$APP/foci" "$APP/docs"
tar xzf "$SRC/app.tar.gz" -C "$APP"
mkdir -p "$APP/data" "$APP/experiments/runs"
[ -x "$APP/.venv/bin/python" ] || python3.11 -m venv "$APP/.venv"
"$APP/.venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check -r "$APP/requirements.txt"
"$APP/.venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check --no-deps -e "$APP"
chown -R studylab:studylab "$APP/data" "$APP/experiments"
chmod 750 "$APP/data"

if [ ! -f "$ENVF" ]; then
  echo "== creating $ENVF (secrets generated here, never printed)"
  ( umask 077
    {
      echo "SECRET_KEY=$(python3 -c 'import secrets;print(secrets.token_urlsafe(48))')"
      echo "TELOMERE_IP_SALT=$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
      echo "TELOMERE_TRUST_PROXY=1"
      echo "TELOMERE_TRUSTED_HOPS=1"
      echo "FRONTEND_BASE_URL=https://studylab.id/telomore"
      echo "# TELOMERE_ADMIN_USERS=you@example.com"
      echo "# RESEND_API_KEY="
    } > "$ENVF" )
fi

echo "== service"
install -m 644 "$SRC/telomore.service" /etc/systemd/system/telomore.service
systemctl daemon-reload
systemctl enable -q telomore
systemctl restart telomore

echo "== php pool"
install -m 644 "$SRC/studylab-pool.conf" /etc/php/8.1/fpm/pool.d/studylab.conf
if php-fpm8.1 -t; then systemctl reload php8.1-fpm; else rm /etc/php/8.1/fpm/pool.d/studylab.conf; echo "php-fpm config test failed, pool removed"; exit 1; fi

echo "== nginx"
AVAIL=/etc/nginx/sites-available/studylab.id.conf
ENABLED=/etc/nginx/sites-enabled/studylab.id.conf
# once certbot has added TLS lines, keep the server's file
if [ -f "$AVAIL" ] && grep -q "managed by Certbot" "$AVAIL"; then
  echo "vhost already has TLS: left as is"
else
  install -m 644 "$SRC/studylab.id.nginx.conf" "$AVAIL"
  ln -sfn "$AVAIL" "$ENABLED"
fi
if nginx -t; then systemctl reload nginx; else rm -f "$ENABLED"; echo "nginx test failed: studylab.id disabled, other sites untouched"; exit 1; fi

echo "== health"
for i in $(seq 1 30); do
  if curl -fsS -m 3 http://127.0.0.1:8010/api/health; then echo; break; fi
  if [ "$i" = 30 ]; then echo "backend did not answer"; journalctl -u telomore -n 30 --no-pager; exit 1; fi
  sleep 2
done
