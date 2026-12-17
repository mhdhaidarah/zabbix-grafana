#!/usr/bin/env bash
# Zabbix installer: newest Zabbix server + web frontend + agent 2, with PostgreSQL and nginx, on one Ubuntu/Debian server.
#
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/Zabbix/main/install-zabbix.sh | sudo bash
#
# What it does:
#   - Finds the newest Zabbix release (Zabbix's own version feed) and adds the official Zabbix repository
#   - Installs PostgreSQL, creates the zabbix database + user (random password) and loads the schema
#   - nginx on 443 (https, self-signed until you add a real certificate) with the Zabbix web frontend; 80 redirects
#   - Sets a random password for the Admin user (instead of the well-known "zabbix")
#   - Prints the login and saves it to /root/zabbix-credentials.txt
#
# Run it again on a server where it is already installed: it only prints the login again.
# Options (environment variables):
#   ZABBIX_VERSION=7.0     install this Zabbix series (default: the newest release; 7.0 is the long-term one)
set -euo pipefail

FALLBACK_VERSION="8.0"
CRED_FILE=/root/zabbix-credentials.txt
DB_NAME=zabbix
DB_USER=zabbix

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARNING: $*\033[0m"; }
die()  { echo -e "\033[1;31mERROR: $*\033[0m" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Please run as root:  sudo bash $0"

server_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'; }
rand() { local s; s="$(openssl rand -base64 48 | tr -d '/+=\n')"; echo "${s:0:${1:-20}}"; }

if [ -f "${CRED_FILE}" ] && systemctl is-active --quiet zabbix-server 2>/dev/null; then
  log "Zabbix is already installed on this server"
  cat "${CRED_FILE}"
  exit 0
fi

log "Checking the system"
. /etc/os-release
case "${ID}" in
  ubuntu) DIST=ubuntu ;;
  debian) DIST=debian ;;
  *) die "This installer supports Ubuntu (22.04, 24.04, 26.04) and Debian (12, 13)." ;;
esac
echo "OS: ${PRETTY_NAME}   CPU: $(nproc) cores   RAM: $(free -m | awk 'NR==2{print $2}') MB"
for p in 80 443 10051; do
  if ss -ltnH "sport = :${p}" | grep -q .; then die "Port ${p} is already in use on this server."; fi
done

export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get install -y -q curl ca-certificates openssl >/dev/null

latest_version() {
  # Zabbix's own version feed: the newest series that has a release.
  local v
  v="$(curl -fsSL --max-time 15 https://services.zabbix.com/updates/v1 2>/dev/null \
       | grep -oE '"version": *"[0-9]+\.[0-9]+"' | grep -oE '[0-9]+\.[0-9]+' | sort -V | tail -1)"
  echo "${v:-${FALLBACK_VERSION}}"
}
ZABBIX_VERSION="${ZABBIX_VERSION:-$(latest_version)}"
REL_DEB="zabbix-release_latest_${ZABBIX_VERSION}+${DIST}${VERSION_ID}_all.deb"
REL_URL="https://repo.zabbix.com/zabbix/${ZABBIX_VERSION}/release/${DIST}/pool/main/z/zabbix-release/${REL_DEB}"
if ! curl -fsI --max-time 15 "${REL_URL}" >/dev/null 2>&1; then
  [ "${ZABBIX_VERSION}" = "${FALLBACK_VERSION}" ] || warn "Zabbix ${ZABBIX_VERSION} has no package for ${PRETTY_NAME}; trying ${FALLBACK_VERSION}."
  ZABBIX_VERSION="${FALLBACK_VERSION}"
  REL_DEB="zabbix-release_latest_${ZABBIX_VERSION}+${DIST}${VERSION_ID}_all.deb"
  REL_URL="https://repo.zabbix.com/zabbix/${ZABBIX_VERSION}/release/${DIST}/pool/main/z/zabbix-release/${REL_DEB}"
  curl -fsI --max-time 15 "${REL_URL}" >/dev/null 2>&1 || die "Zabbix has no package for ${PRETTY_NAME}. Use Ubuntu 22.04/24.04/26.04 or Debian 12/13."
fi

log "Adding the official Zabbix ${ZABBIX_VERSION} repository"
tmp="$(mktemp -d)"; curl -fsSL -o "${tmp}/${REL_DEB}" "${REL_URL}"
dpkg -i "${tmp}/${REL_DEB}" >/dev/null; rm -rf "${tmp}"
apt-get update -q >/dev/null

log "Installing Zabbix, PostgreSQL and nginx"
apt-get install -y -q postgresql nginx zabbix-server-pgsql zabbix-frontend-php php-pgsql zabbix-nginx-conf \
  zabbix-sql-scripts zabbix-agent2 >/dev/null
ZBX_VER="$(dpkg-query -W -f='${Version}' zabbix-server-pgsql | sed -E 's/^[0-9]+://; s/-.*//')"
echo "Zabbix ${ZBX_VER}"

log "Creating the PostgreSQL database"
systemctl enable --now postgresql >/dev/null 2>&1
DB_PASS="$(rand 24)"
sudo -u postgres psql -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  ELSE
    ALTER ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  END IF;
END \$\$;
SQL
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1; then
  sudo -u postgres createdb -O "${DB_USER}" -E Unicode -T template0 "${DB_NAME}"
fi
if [ "$(sudo -u postgres psql -d "${DB_NAME}" -tAc "SELECT to_regclass('public.users') IS NOT NULL")" != "t" ]; then
  echo "Loading the Zabbix schema (a minute)"
  zcat /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz \
    | PGPASSWORD="${DB_PASS}" psql -q -h 127.0.0.1 -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 >/dev/null
fi

log "Configuring the Zabbix server and web frontend"
sed -i -E "s|^#? ?DBPassword=.*|DBPassword=${DB_PASS}|" /etc/zabbix/zabbix_server.conf
grep -q "^DBPassword=${DB_PASS}$" /etc/zabbix/zabbix_server.conf || echo "DBPassword=${DB_PASS}" >> /etc/zabbix/zabbix_server.conf
chmod 640 /etc/zabbix/zabbix_server.conf; chgrp zabbix /etc/zabbix/zabbix_server.conf 2>/dev/null || true
cat > /etc/zabbix/web/zabbix.conf.php <<PHP
<?php
// Written by install-zabbix.sh
\$DB['TYPE']        = 'POSTGRESQL';
\$DB['SERVER']      = '127.0.0.1';
\$DB['PORT']        = '5432';
\$DB['DATABASE']    = '${DB_NAME}';
\$DB['USER']        = '${DB_USER}';
\$DB['PASSWORD']    = '${DB_PASS}';
\$DB['SCHEMA']      = '';
\$DB['ENCRYPTION']  = false;
\$DB['KEY_FILE']    = '';
\$DB['CERT_FILE']   = '';
\$DB['CA_FILE']     = '';
\$DB['VERIFY_HOST'] = false;
\$DB['CIPHER_LIST'] = '';
\$DB['VAULT']       = '';
\$DB['VAULT_URL']   = '';
\$DB['VAULT_PREFIX'] = '';
\$DB['VAULT_DB_PATH'] = '';
\$DB['VAULT_TOKEN'] = '';
\$DB['VAULT_APP_ROLE_ID'] = '';
\$DB['VAULT_APP_SECRET_ID'] = '';
\$DB['VAULT_CERT_FILE'] = '';
\$DB['VAULT_KEY_FILE'] = '';
\$ZBX_SERVER_NAME   = 'Zabbix';
\$IMAGE_FORMAT_DEFAULT = IMAGE_FORMAT_PNG;
PHP
chown www-data:www-data /etc/zabbix/web/zabbix.conf.php; chmod 640 /etc/zabbix/web/zabbix.conf.php

log "Setting up nginx (https on 443)"
NAME="$(server_ip)"
install -d -m 700 /etc/nginx/ssl
if [ ! -f /etc/nginx/ssl/zabbix.pem ]; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=${NAME:-zabbix}" \
    -addext "subjectAltName=IP:${NAME:-127.0.0.1}" \
    -keyout /etc/nginx/ssl/zabbix-key.pem -out /etc/nginx/ssl/zabbix.pem 2>/dev/null
  chmod 600 /etc/nginx/ssl/zabbix-key.pem
fi
# Zabbix's own nginx site (/etc/zabbix/nginx.conf) becomes the https site; port 80 only redirects.
sed -i -E 's/^#?[[:space:]]*listen[[:space:]]+[0-9]+;/        listen 443 ssl default_server;\n        listen [::]:443 ssl default_server;\n        ssl_certificate \/etc\/nginx\/ssl\/zabbix.pem;\n        ssl_certificate_key \/etc\/nginx\/ssl\/zabbix-key.pem;\n        ssl_protocols TLSv1.2 TLSv1.3;/' /etc/zabbix/nginx.conf
sed -i -E 's/^#?[[:space:]]*server_name[[:space:]]+.*;/        server_name _;/' /etc/zabbix/nginx.conf
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/conf.d/zabbix-http.conf <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}
NGINX
nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx configuration test failed"; }

log "Starting Zabbix"
PHPFPM="$(systemctl list-unit-files --no-legend 'php*-fpm.service' | awk '{print $1}' | head -1)"
systemctl enable --now zabbix-server zabbix-agent2 nginx "${PHPFPM}" >/dev/null 2>&1
systemctl restart zabbix-server zabbix-agent2 nginx "${PHPFPM}"

log "Setting the Admin password"
ADMIN_PASS="$(rand 16)"
HASH="$(php -r 'echo password_hash($argv[1], PASSWORD_BCRYPT);' "${ADMIN_PASS}")"
sudo -u postgres psql -d "${DB_NAME}" -v ON_ERROR_STOP=1 -q -c "UPDATE users SET passwd = '${HASH}' WHERE username = 'Admin';"

code=000
for _ in $(seq 1 30); do
  code=$(curl -k -s -o /dev/null -w "%{http_code}" --max-time 5 https://127.0.0.1/ || true)
  [ "${code}" = 200 ] && break
  sleep 2
done
[ "${code}" = 200 ] && echo "nginx -> Zabbix: OK" || warn "The Zabbix web page did not answer yet (HTTP ${code}). Check: systemctl status nginx ${PHPFPM} zabbix-server"
systemctl is-active --quiet zabbix-server || warn "zabbix-server is not running. Check: journalctl -u zabbix-server"

umask 077
cat > "${CRED_FILE}" <<CRED
Zabbix ${ZBX_VER} - installed $(date -u +'%Y-%m-%d %H:%M UTC')
Web:        https://${NAME}
User:       Admin
Password:   ${ADMIN_PASS}
Database:   PostgreSQL ${DB_NAME} / user ${DB_USER} / password ${DB_PASS}
CRED
chmod 600 "${CRED_FILE}"
cat <<SUMMARY

======================================================================
 Zabbix is installed and running.

  Web:            https://${NAME}
  User:           Admin
  Password:       ${ADMIN_PASS}

  Database:       PostgreSQL "${DB_NAME}" (user ${DB_USER}, password ${DB_PASS})
  Saved to:       ${CRED_FILE}  (root only)
  Show it again:  sudo cat ${CRED_FILE}

  The certificate is self-signed: the browser warns the first time.
  Agents send data to this server on TCP 10051.
======================================================================
SUMMARY
