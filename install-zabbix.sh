#!/usr/bin/env bash
# Zabbix and/or Grafana installer, with PostgreSQL and nginx, on one Ubuntu/Debian server.
#
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/zabbix-grafana/main/install-zabbix.sh | sudo bash
#
# It asks what to install:
#   1) Zabbix only     -> https://<server>/
#   2) Grafana only    -> https://<server>/
#   3) both, connected -> Zabbix at https://<server>/, Grafana at https://<server>/grafana/, same user and password,
#                         Grafana reads Zabbix through a read-only Zabbix account, a starter dashboard included
# Always the newest releases (Zabbix's version feed, Grafana's apt repository); PostgreSQL holds both databases;
# nginx serves https on 443 (self-signed until you add a real certificate), 80 redirects.
# The login (user Admin, random password) is printed at the end and saved to /root/zabbix-credentials.txt.
# Run it again on a server where it is already installed: it only prints the login again.
#
# Options (environment variables):
#   INSTALL=zabbix|grafana|both   skip the question (also what is used when there is no terminal to ask on)
#   ZABBIX_VERSION=7.0            install this Zabbix series (default: the newest release; 7.0 is the long-term one)
set -euo pipefail

FALLBACK_VERSION="8.0"
CRED_FILE=/root/zabbix-credentials.txt



log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARNING: $*\033[0m"; }
die()  { echo -e "\033[1;31mERROR: $*\033[0m" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Please run as root:  sudo bash $0"

server_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'; }
rand() { local s; s="$(openssl rand -base64 48 | tr -d '/+=\n')"; echo "${s:0:${1:-20}}"; }

if [ -f "${CRED_FILE}" ] && { systemctl is-active --quiet zabbix-server 2>/dev/null || systemctl is-active --quiet grafana-server 2>/dev/null; }; then
  log "Already installed on this server"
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
choose() {
  case "${INSTALL:-}" in
    zabbix|grafana|both) echo "${INSTALL}"; return ;;
    "") ;;
    *) die "INSTALL must be zabbix, grafana or both (got: ${INSTALL})" ;;
  esac
  if ! { exec 3</dev/tty; } 2>/dev/null; then
    echo "No terminal to ask on: installing both (set INSTALL=zabbix|grafana|both to choose)." >&2
    echo both; return
  fi
  local ans
  while true; do
    {
      echo
      echo -e "\033[1;36m==> What do you want to install?\033[0m"
      echo
      echo "   1) Zabbix only"
      echo "   2) Grafana only"
      echo "   3) Zabbix + Grafana, connected   (Zabbix at https://<ip>/, Grafana at https://<ip>/grafana/)"
      echo
    } >&2
    read -r -p "Choose 1, 2 or 3 [3]: " ans <&3 || ans=3
    case "${ans:-3}" in
      1) echo zabbix; return ;;
      2) echo grafana; return ;;
      3) echo both; return ;;
      *) echo "Please type 1, 2 or 3." >&2 ;;
    esac
  done
}
MODE="$(choose)"
WITH_ZABBIX=0; WITH_GRAFANA=0
case "${MODE}" in zabbix) WITH_ZABBIX=1 ;; grafana) WITH_GRAFANA=1 ;; both) WITH_ZABBIX=1; WITH_GRAFANA=1 ;; esac
echo "Installing: $( [ ${WITH_ZABBIX} = 1 ] && echo Zabbix)$( [ ${MODE} = both ] && echo ' + ')$( [ ${WITH_GRAFANA} = 1 ] && echo Grafana)"
ports="80 443"; [ ${WITH_ZABBIX} = 1 ] && ports="${ports} 8080 10051"; [ ${WITH_GRAFANA} = 1 ] && ports="${ports} 3000"
for p in ${ports}; do
  if ss -ltnH "sport = :${p}" | grep -q .; then die "Port ${p} is already in use on this server."; fi
done

export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get install -y -q curl ca-certificates openssl gnupg postgresql nginx >/dev/null
systemctl enable --now postgresql >/dev/null 2>&1
NAME="$(server_ip)"
ADMIN_PASS="$(rand 16)"

# One PostgreSQL role + database: create_db <name> <password>
create_db() {
  local db="$1" pass="$2"
  sudo -u postgres psql -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${db}') THEN
    CREATE ROLE ${db} LOGIN PASSWORD '${pass}';
  ELSE
    ALTER ROLE ${db} LOGIN PASSWORD '${pass}';
  END IF;
END \$\$;
SQL
  sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${db}'" | grep -q 1 \
    || sudo -u postgres createdb -O "${db}" -E Unicode -T template0 "${db}"
}

# ------------------------------------------------------------------ certificate (shared by both)
install -d -m 700 /etc/nginx/ssl
if [ ! -f /etc/nginx/ssl/server.pem ]; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=${NAME:-localhost}" \
    -addext "subjectAltName=IP:${NAME:-127.0.0.1}" \
    -keyout /etc/nginx/ssl/server-key.pem -out /etc/nginx/ssl/server.pem 2>/dev/null
  chmod 600 /etc/nginx/ssl/server-key.pem
fi
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/conf.d/00-http-redirect.conf <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}
NGINX

# ------------------------------------------------------------------ Zabbix
ZBX_VER=""; ZDB_PASS=""
if [ ${WITH_ZABBIX} = 1 ]; then
  latest_version() {
    # Zabbix's own version feed: the newest series that has a release.
    local v
    v="$(curl -fsSL --max-time 15 https://services.zabbix.com/updates/v1 2>/dev/null \
         | grep -oE '"version": *"[0-9]+\.[0-9]+"' | grep -oE '[0-9]+\.[0-9]+' | sort -V | tail -1)"
    echo "${v:-${FALLBACK_VERSION}}"
  }
  ZABBIX_VERSION="${ZABBIX_VERSION:-$(latest_version)}"
  rel_url() { echo "https://repo.zabbix.com/zabbix/${1}/release/${DIST}/pool/main/z/zabbix-release/zabbix-release_latest_${1}+${DIST}${VERSION_ID}_all.deb"; }
  if ! curl -fsI --max-time 15 "$(rel_url "${ZABBIX_VERSION}")" >/dev/null 2>&1; then
    [ "${ZABBIX_VERSION}" = "${FALLBACK_VERSION}" ] || warn "Zabbix ${ZABBIX_VERSION} has no package for ${PRETTY_NAME}; trying ${FALLBACK_VERSION}."
    ZABBIX_VERSION="${FALLBACK_VERSION}"
    curl -fsI --max-time 15 "$(rel_url "${ZABBIX_VERSION}")" >/dev/null 2>&1 || die "Zabbix has no package for ${PRETTY_NAME}. Use Ubuntu 22.04/24.04/26.04 or Debian 12/13."
  fi

  log "Adding the official Zabbix ${ZABBIX_VERSION} repository"
  tmp="$(mktemp -d)"; curl -fsSL -o "${tmp}/zabbix-release.deb" "$(rel_url "${ZABBIX_VERSION}")"
  dpkg -i "${tmp}/zabbix-release.deb" >/dev/null; rm -rf "${tmp}"
  apt-get update -q >/dev/null

  log "Installing Zabbix"
  apt-get install -y -q zabbix-server-pgsql zabbix-frontend-php php-pgsql zabbix-nginx-conf zabbix-sql-scripts zabbix-agent2 >/dev/null
  ZBX_VER="$(dpkg-query -W -f='${Version}' zabbix-server-pgsql | sed -E 's/^[0-9]+://; s/-.*//')"
  echo "Zabbix ${ZBX_VER}"

  log "Creating the Zabbix database"
  ZDB_PASS="$(rand 24)"
  create_db zabbix "${ZDB_PASS}"
  if [ "$(sudo -u postgres psql -d zabbix -tAc "SELECT to_regclass('public.users') IS NOT NULL")" != "t" ]; then
    echo "Loading the Zabbix schema (a minute)"
    zcat /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz \
      | PGPASSWORD="${ZDB_PASS}" psql -q -h 127.0.0.1 -U zabbix -d zabbix -v ON_ERROR_STOP=1 >/dev/null
  fi

  log "Configuring the Zabbix server and web frontend"
  sed -i -E "s|^#? ?DBPassword=.*|DBPassword=${ZDB_PASS}|" /etc/zabbix/zabbix_server.conf
  grep -q "^DBPassword=${ZDB_PASS}$" /etc/zabbix/zabbix_server.conf || echo "DBPassword=${ZDB_PASS}" >> /etc/zabbix/zabbix_server.conf
  chmod 640 /etc/zabbix/zabbix_server.conf; chgrp zabbix /etc/zabbix/zabbix_server.conf 2>/dev/null || true
  cat > /etc/zabbix/web/zabbix.conf.php <<PHP
<?php
// Written by install-zabbix.sh
\$DB['TYPE']        = 'POSTGRESQL';
\$DB['SERVER']      = '127.0.0.1';
\$DB['PORT']        = '5432';
\$DB['DATABASE']    = 'zabbix';
\$DB['USER']        = 'zabbix';
\$DB['PASSWORD']    = '${ZDB_PASS}';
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

  # Zabbix's own nginx site becomes the https site. It also answers on 127.0.0.1:8080 (plain http, this server
  # only) for Grafana's API calls.
  sed -i -E 's/^#?[[:space:]]*listen[[:space:]]+[0-9]+;/        listen 443 ssl default_server;\n        listen [::]:443 ssl default_server;\n        listen 127.0.0.1:8080;\n        ssl_certificate \/etc\/nginx\/ssl\/server.pem;\n        ssl_certificate_key \/etc\/nginx\/ssl\/server-key.pem;\n        ssl_protocols TLSv1.2 TLSv1.3;/' /etc/zabbix/nginx.conf
  sed -i -E 's/^#?[[:space:]]*server_name[[:space:]]+.*;/        server_name _;/' /etc/zabbix/nginx.conf
fi

# ------------------------------------------------------------------ Grafana
GRAFANA_VER=""; GDB_PASS=""
if [ ${WITH_GRAFANA} = 1 ]; then
  log "Adding the official Grafana repository"
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg
  echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
  apt-get update -q >/dev/null

  log "Installing Grafana"
  apt-get install -y -q grafana >/dev/null
  GRAFANA_VER="$(dpkg-query -W -f='${Version}' grafana)"
  echo "Grafana ${GRAFANA_VER}"

  log "Creating the Grafana database"
  GDB_PASS="$(rand 24)"
  create_db grafana "${GDB_PASS}"

  if [ "${MODE}" = both ]; then GROOT="https://${NAME}/grafana/"; GSUB=true; else GROOT="https://${NAME}/"; GSUB=false; fi
  # Grafana only listens on 127.0.0.1:3000; nginx serves it. The admin (Admin) gets the same password as Zabbix's.
  install -d -m 755 /etc/systemd/system/grafana-server.service.d
  cat > /etc/systemd/system/grafana-server.service.d/zabbix-grafana.conf <<UNIT
[Service]
Environment=GF_SERVER_HTTP_ADDR=127.0.0.1
Environment=GF_SERVER_HTTP_PORT=3000
Environment=GF_SERVER_ROOT_URL=${GROOT}
Environment=GF_SERVER_SERVE_FROM_SUB_PATH=${GSUB}
Environment=GF_DATABASE_TYPE=postgres
Environment=GF_DATABASE_HOST=127.0.0.1:5432
Environment=GF_DATABASE_NAME=grafana
Environment=GF_DATABASE_USER=grafana
Environment=GF_DATABASE_PASSWORD=${GDB_PASS}
Environment=GF_DATABASE_SSL_MODE=disable
Environment=GF_SECURITY_ADMIN_USER=Admin
Environment=GF_SECURITY_ADMIN_PASSWORD=${ADMIN_PASS}
Environment=GF_USERS_ALLOW_SIGN_UP=false
Environment=GF_ANALYTICS_REPORTING_ENABLED=false
UNIT
  chmod 600 /etc/systemd/system/grafana-server.service.d/zabbix-grafana.conf

  if [ "${MODE}" = grafana ]; then
    cat > /etc/nginx/conf.d/grafana.conf <<'NGINX'
map $http_upgrade $connection_upgrade { default upgrade; '' close; }
server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_certificate     /etc/nginx/ssl/server.pem;
    ssl_certificate_key /etc/nginx/ssl/server-key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
    }
}
NGINX
  else
    # Both: Grafana under /grafana/ inside Zabbix's https site. "^~" so that Zabbix's own regex rules (one blocks
    # every path with "api/", one serves static files) never catch Grafana's requests.
    cat > /etc/nginx/conf.d/00-websocket-map.conf <<'NGINX'
map $http_upgrade $connection_upgrade { default upgrade; '' close; }
NGINX
    python3 - /etc/zabbix/nginx.conf <<'PY'
import sys
p = sys.argv[1]; t = open(p).read()
block = """
        location ^~ /grafana/ {
                proxy_pass http://127.0.0.1:3000;
                proxy_set_header Host $http_host;
                proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                proxy_set_header X-Forwarded-Proto https;
                proxy_http_version 1.1;
                proxy_set_header Upgrade $http_upgrade;
                proxy_set_header Connection $connection_upgrade;
        }
"""
if "/grafana/ {" not in t:
    i = t.index("index   index.php;")
    i = t.index("\n", i) + 1
    t = t[:i] + block + t[i:]
open(p, "w").write(t)
PY
  fi
fi

nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx configuration test failed"; }

# ------------------------------------------------------------------ start
log "Starting the services"
systemctl daemon-reload
units="nginx"
if [ ${WITH_ZABBIX} = 1 ]; then
  PHPFPM="$(systemctl list-unit-files --no-legend 'php*-fpm.service' | awk '{print $1}' | head -1)"
  units="${units} zabbix-server zabbix-agent2 ${PHPFPM}"
fi
[ ${WITH_GRAFANA} = 1 ] && units="${units} grafana-server"
# shellcheck disable=SC2086
systemctl enable ${units} >/dev/null 2>&1
# shellcheck disable=SC2086
systemctl restart ${units}

# The well-known Zabbix default (Admin / zabbix) is replaced by the same random password Grafana got.
if [ ${WITH_ZABBIX} = 1 ]; then
  HASH="$(php -r 'echo password_hash($argv[1], PASSWORD_BCRYPT);' "${ADMIN_PASS}")"
  sudo -u postgres psql -d zabbix -v ON_ERROR_STOP=1 -q -c "UPDATE users SET passwd = '${HASH}' WHERE username = 'Admin';"
fi

wait_http() {  # wait_http <url> <want-regex>
  local code=000
  for _ in $(seq 1 60); do
    code=$(curl -k -s -o /dev/null -w "%{http_code}" --max-time 5 "$1" || true)
    [[ "${code}" =~ $2 ]] && return 0
    sleep 3
  done
  return 1
}

# ------------------------------------------------------------------ connect Grafana to Zabbix
DS_OK=""
if [ "${MODE}" = both ]; then
  log "Connecting Grafana to Zabbix"
  API=http://127.0.0.1:8080/api_jsonrpc.php
  zapi() {  # zapi <session-or-empty> <json body>
    if [ -n "$1" ]; then curl -s --max-time 30 -H 'Content-Type: application/json-rpc' -H "Authorization: Bearer $1" -d "$2" "${API}"
    else curl -s --max-time 30 -H 'Content-Type: application/json-rpc' -d "$2" "${API}"; fi
  }
  jget() {  # jget <path like 0.token> : a value from a JSON-RPC answer's "result" ("" = the result itself)
    python3 -c 'import json,sys
try:
    r = json.load(sys.stdin).get("result")
    for k in [x for x in sys.argv[1].split(".") if x]:
        r = r[int(k)] if isinstance(r, list) else r.get(k)
except Exception:
    r = None
print("" if r is None else r)' "$1"; }
  wait_http "${API}" '^(200|412)$' || true
  SID="$(zapi "" "{\"jsonrpc\":\"2.0\",\"method\":\"user.login\",\"params\":{\"username\":\"Admin\",\"password\":\"${ADMIN_PASS}\"},\"id\":1}" | jget "")"
  [ -n "${SID}" ] || die "Could not log in to the Zabbix API as Admin."
  # A read-only account for Grafana: a Super admin role (sees every host group, also new ones) whose API is
  # limited to *.get methods and with no web access; Grafana uses its API token.
  ROLEID="$(zapi "${SID}" '{"jsonrpc":"2.0","method":"role.get","params":{"filter":{"name":"Grafana read-only"},"output":["roleid"]},"id":2}' | jget "0.roleid")"
  if [ -z "${ROLEID}" ]; then
    ROLEID="$(zapi "${SID}" '{"jsonrpc":"2.0","method":"role.create","params":{"name":"Grafana read-only","type":3,"rules":{"ui.default_access":0,"api.access":1,"api.mode":1,"api":["*.get"],"actions.default_access":0}},"id":3}' | jget "roleids.0")"
  fi
  GID="$(zapi "${SID}" '{"jsonrpc":"2.0","method":"usergroup.get","params":{"filter":{"name":"Grafana"},"output":["usrgrpid"]},"id":4}' | jget "0.usrgrpid")"
  [ -n "${GID}" ] || GID="$(zapi "${SID}" '{"jsonrpc":"2.0","method":"usergroup.create","params":{"name":"Grafana","gui_access":3},"id":5}' | jget "usrgrpids.0")"
  UID_G="$(zapi "${SID}" '{"jsonrpc":"2.0","method":"user.get","params":{"filter":{"username":"grafana"},"output":["userid"]},"id":6}' | jget "0.userid")"
  if [ -z "${UID_G}" ]; then
    UID_G="$(zapi "${SID}" "{\"jsonrpc\":\"2.0\",\"method\":\"user.create\",\"params\":{\"username\":\"grafana\",\"passwd\":\"$(rand 32)Aa1!\",\"roleid\":\"${ROLEID}\",\"usrgrps\":[{\"usrgrpid\":\"${GID}\"}]},\"id\":7}" | jget "userids.0")"
  fi
  TOKID="$(zapi "${SID}" "{\"jsonrpc\":\"2.0\",\"method\":\"token.create\",\"params\":{\"name\":\"grafana-$(date +%s)\",\"userid\":\"${UID_G}\"},\"id\":8}" | jget "tokenids.0")"
  TOKEN="$(zapi "${SID}" "{\"jsonrpc\":\"2.0\",\"method\":\"token.generate\",\"params\":[\"${TOKID}\"],\"id\":9}" | jget "0.token")"
  zapi "${SID}" '{"jsonrpc":"2.0","method":"user.logout","params":[],"id":10}' >/dev/null
  [ -n "${TOKEN}" ] || die "Could not create the Zabbix API token for Grafana."

  echo "Installing the Zabbix plugin for Grafana"
  grafana cli plugins install alexanderzobnin-zabbix-app >/dev/null
  chown -R grafana:grafana /var/lib/grafana/plugins
  install -d -o root -g grafana -m 750 /etc/grafana/provisioning/plugins /etc/grafana/provisioning/datasources \
    /etc/grafana/provisioning/dashboards /var/lib/grafana/dashboards
  cat > /etc/grafana/provisioning/plugins/zabbix.yaml <<'YAML'
apiVersion: 1
apps:
  - type: alexanderzobnin-zabbix-app
    disabled: false
YAML
  cat > /etc/grafana/provisioning/datasources/zabbix.yaml <<YAML
apiVersion: 1
datasources:
  - name: Zabbix
    uid: zabbix
    type: alexanderzobnin-zabbix-datasource
    access: proxy
    url: ${API}
    isDefault: true
    editable: true
    jsonData:
      authType: token
      trends: true
      trendsFrom: 7d
      trendsRange: 4d
      cacheTTL: 1h
    secureJsonData:
      apiToken: ${TOKEN}
YAML
  chmod 640 /etc/grafana/provisioning/datasources/zabbix.yaml; chgrp grafana /etc/grafana/provisioning/datasources/zabbix.yaml
  cat > /etc/grafana/provisioning/dashboards/zabbix.yaml <<'YAML'
apiVersion: 1
providers:
  - name: Zabbix
    folder: Zabbix
    type: file
    allowUiUpdates: true
    options:
      path: /var/lib/grafana/dashboards
YAML
  cat > /var/lib/grafana/dashboards/zabbix-overview.json <<'JSON'
{
  "title": "Zabbix overview",
  "uid": "zabbix-overview",
  "tags": ["zabbix"],
  "timezone": "browser",
  "refresh": "1m",
  "time": { "from": "now-6h", "to": "now" },
  "schemaVersion": 39,
  "panels": [
    {
      "id": 1, "type": "alexanderzobnin-zabbix-triggers-panel", "title": "Current problems",
      "gridPos": { "x": 0, "y": 0, "w": 24, "h": 8 },
      "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
      "targets": [ { "refId": "A", "queryType": "5",
        "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
        "group": { "filter": "/.*/" }, "host": { "filter": "/.*/" }, "application": { "filter": "" },
        "proxy": { "filter": "" }, "trigger": { "filter": "" }, "tags": { "filter": "" },
        "options": { "minSeverity": 0, "acknowledged": 2, "sortProblems": "default", "hostsInMaintenance": false } } ]
    },
    {
      "id": 2, "type": "timeseries", "title": "CPU utilization",
      "gridPos": { "x": 0, "y": 8, "w": 12, "h": 9 },
      "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
      "fieldConfig": { "defaults": { "unit": "percent", "min": 0, "max": 100 }, "overrides": [] },
      "targets": [ { "refId": "A", "queryType": "0",
        "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
        "group": { "filter": "/.*/" }, "host": { "filter": "/.*/" }, "itemTag": { "filter": "" },
        "item": { "filter": "CPU utilization" }, "functions": [], "options": { "showDisabledItems": false } } ]
    },
    {
      "id": 3, "type": "timeseries", "title": "Memory utilization",
      "gridPos": { "x": 12, "y": 8, "w": 12, "h": 9 },
      "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
      "fieldConfig": { "defaults": { "unit": "percent", "min": 0, "max": 100 }, "overrides": [] },
      "targets": [ { "refId": "A", "queryType": "0",
        "datasource": { "type": "alexanderzobnin-zabbix-datasource", "uid": "zabbix" },
        "group": { "filter": "/.*/" }, "host": { "filter": "/.*/" }, "itemTag": { "filter": "" },
        "item": { "filter": "Memory utilization" }, "functions": [], "options": { "showDisabledItems": false } } ]
    }
  ]
}
JSON
  chown -R grafana:grafana /var/lib/grafana/dashboards
  systemctl restart grafana-server
  # Proof: Grafana's own health check of the Zabbix data source.
  if wait_http "http://127.0.0.1:3000/grafana/api/health" '^200$'; then
    for _ in $(seq 1 20); do
      res="$(curl -s --max-time 20 -u "Admin:${ADMIN_PASS}" http://127.0.0.1:3000/grafana/api/datasources/uid/zabbix/health || true)"
      if echo "${res}" | grep -q '"status":"OK"'; then DS_OK=1; break; fi
      sleep 3
    done
  fi
  if [ -n "${DS_OK}" ]; then echo "Grafana -> Zabbix: OK ($(echo "${res}" | sed -nE 's/.*"message":"([^"]*)".*/\1/p'))"
  else warn "Grafana could not reach Zabbix yet: ${res:-no answer}. Check Connections -> Data sources -> Zabbix -> Test."; fi
fi

# ------------------------------------------------------------------ check + summary
[ ${WITH_ZABBIX} = 1 ] && { wait_http "https://127.0.0.1/" '^200$' && echo "nginx -> Zabbix: OK" || warn "The Zabbix web page did not answer yet."; }
if [ ${WITH_GRAFANA} = 1 ]; then
  gurl="https://127.0.0.1/login"; [ "${MODE}" = both ] && gurl="https://127.0.0.1/grafana/login"
  wait_http "${gurl}" '^200$' && echo "nginx -> Grafana: OK" || warn "The Grafana web page did not answer yet."
fi

umask 077
{
  echo "Installed $(date -u +'%Y-%m-%d %H:%M UTC'): $( [ ${WITH_ZABBIX} = 1 ] && echo "Zabbix ${ZBX_VER}")$( [ "${MODE}" = both ] && echo ' + ')$( [ ${WITH_GRAFANA} = 1 ] && echo "Grafana ${GRAFANA_VER}")"
  case "${MODE}" in
    zabbix)  echo "Zabbix:     https://${NAME}/" ;;
    grafana) echo "Grafana:    https://${NAME}/" ;;
    both)    echo "Zabbix:     https://${NAME}/"; echo "Grafana:    https://${NAME}/grafana/" ;;
  esac
  echo "User:       Admin"
  echo "Password:   ${ADMIN_PASS}"
  [ ${WITH_ZABBIX} = 1 ] && echo "Database:   PostgreSQL zabbix / user zabbix / password ${ZDB_PASS}"
  [ ${WITH_GRAFANA} = 1 ] && echo "Database:   PostgreSQL grafana / user grafana / password ${GDB_PASS}"
} > "${CRED_FILE}"
chmod 600 "${CRED_FILE}"

echo
echo "======================================================================"
case "${MODE}" in
  zabbix)  echo " Zabbix is installed and running." ;;
  grafana) echo " Grafana is installed and running." ;;
  both)    echo " Zabbix and Grafana are installed, running and connected." ;;
esac
echo
case "${MODE}" in
  zabbix)  echo "  Zabbix:         https://${NAME}/" ;;
  grafana) echo "  Grafana:        https://${NAME}/" ;;
  both)    echo "  Zabbix:         https://${NAME}/"; echo "  Grafana:        https://${NAME}/grafana/" ;;
esac
echo "  User:           Admin"
echo "  Password:       ${ADMIN_PASS}$( [ "${MODE}" = both ] && echo '   (same for both)')"
echo
echo "  Saved to:       ${CRED_FILE}  (root only, database passwords too)"
echo "  Show it again:  sudo cat ${CRED_FILE}"
[ "${MODE}" = both ] && echo "  Grafana dashboard: Dashboards -> Zabbix -> Zabbix overview"
echo
echo "  The certificate is self-signed: the browser warns the first time."
[ ${WITH_ZABBIX} = 1 ] && echo "  Agents send data to this server on TCP 10051."
echo "======================================================================"
