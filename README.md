# Install Zabbix and Grafana

## Option A One Command Install
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/zabbix-grafana/main/install-zabbix.sh | sudo bash
```
It asks what to install:
```
==> What do you want to install?

   1) Zabbix only
   2) Grafana only
   3) Zabbix + Grafana, connected   (Zabbix at https://<ip>/, Grafana at https://<ip>/grafana/)

Choose 1, 2 or 3 [3]:
```
| Choice | You get |
|---|---|
| 1 | Zabbix at `https://<server-ip>/` |
| 2 | Grafana at `https://<server-ip>/` |
| 3 | Zabbix at `https://<server-ip>/` and Grafana at `https://<server-ip>/grafana/`, the **same user and password**, Grafana already connected to Zabbix, and a starter dashboard (**Dashboards -> Zabbix -> Zabbix overview**) |

At the end it prints the links, the user `Admin` and its password, and saves them to `/root/zabbix-credentials.txt`.
Always the newest Zabbix and Grafana; both keep their data in PostgreSQL; nginx serves https.

### Skip the question
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/zabbix-grafana/main/install-zabbix.sh | sudo INSTALL=both bash
```
`INSTALL=zabbix`, `INSTALL=grafana` or `INSTALL=both`.

### Show the login again
```bash
sudo cat /root/zabbix-credentials.txt
```

### Install a specific Zabbix version (default: the newest release)
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/zabbix-grafana/main/install-zabbix.sh | sudo ZABBIX_VERSION=7.0 bash
```

## Option B Manual Install: Zabbix

### Add the Zabbix repository
The newest version is at https://www.zabbix.com/download (8.0 below: change it if there is a newer one).
Ubuntu 26.04 shown; for 24.04 use `ubuntu24.04` in the file name.
```bash
sudo apt update
sudo apt install -y curl
curl -fsSLO https://repo.zabbix.com/zabbix/8.0/release/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_8.0+ubuntu26.04_all.deb
sudo dpkg -i zabbix-release_latest_8.0+ubuntu26.04_all.deb
sudo apt update
```

### Install Zabbix, PostgreSQL and nginx
```bash
sudo apt install -y postgresql nginx zabbix-server-pgsql zabbix-frontend-php php-pgsql zabbix-nginx-conf zabbix-sql-scripts zabbix-agent2
```

### Create Database with user
```bash
sudo -u postgres createuser --pwprompt zabbix
sudo -u postgres createdb -O zabbix -E Unicode -T template0 zabbix
```

### Load the Zabbix schema
```bash
zcat /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz | psql -h 127.0.0.1 -U zabbix -d zabbix
```

### Test Postgres
```bash
psql --username zabbix --password --host localhost zabbix
```

### Database password for the Zabbix server
```bash
sudo nano /etc/zabbix/zabbix_server.conf
```
```bash
DBPassword=ChangeThisDbPassword
```

### Web frontend database settings
```bash
sudo nano /etc/zabbix/web/zabbix.conf.php
```
```php
<?php
$DB['TYPE']     = 'POSTGRESQL';
$DB['SERVER']   = '127.0.0.1';
$DB['PORT']     = '5432';
$DB['DATABASE'] = 'zabbix';
$DB['USER']     = 'zabbix';
$DB['PASSWORD'] = 'ChangeThisDbPassword';
$DB['SCHEMA']   = '';
$ZBX_SERVER_NAME = 'Zabbix';
$IMAGE_FORMAT_DEFAULT = IMAGE_FORMAT_PNG;
```
(Without this file, the web page opens a setup wizard that asks the same questions.)
```bash
sudo chown www-data:www-data /etc/zabbix/web/zabbix.conf.php
```

### Certificate for nginx (self-signed; replace with a real one later)
Replace `192.168.1.20` with your server's IP.
```bash
sudo install -d -m 700 /etc/nginx/ssl
sudo openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=192.168.1.20" \
  -addext "subjectAltName=IP:192.168.1.20" \
  -keyout /etc/nginx/ssl/zabbix-key.pem -out /etc/nginx/ssl/zabbix.pem
```

### nginx: https site
```bash
sudo nano /etc/zabbix/nginx.conf
```
Replace the two commented lines at the top (`# listen 8080;` and `# server_name example.com;`) with:
```nginx
        listen 443 ssl default_server;
        ssl_certificate     /etc/nginx/ssl/zabbix.pem;
        ssl_certificate_key /etc/nginx/ssl/zabbix-key.pem;
        server_name _;
```

### nginx: http redirects to https
```bash
sudo rm -f /etc/nginx/sites-enabled/default
sudo nano /etc/nginx/conf.d/zabbix-http.conf
```
```nginx
server {
    listen 80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}
```

### Start everything
```bash
sudo nginx -t
sudo systemctl enable --now zabbix-server zabbix-agent2 nginx php8.5-fpm
sudo systemctl restart zabbix-server zabbix-agent2 nginx php8.5-fpm
```
(`php8.5-fpm` on Ubuntu 26.04; `php8.3-fpm` on 24.04.)

## Option B Manual Install: Grafana

### Add the Grafana repository and install
```bash
sudo apt install -y gnupg
sudo install -d -m 755 /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg.key | sudo gpg --dearmor -o /etc/apt/keyrings/grafana.gpg
echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" | sudo tee /etc/apt/sources.list.d/grafana.list
sudo apt update
sudo apt install -y grafana
```

### Database for Grafana
```bash
sudo -u postgres createuser --pwprompt grafana
sudo -u postgres createdb -O grafana grafana
```

### Grafana settings
```bash
sudo nano /etc/grafana/grafana.ini
```
```ini
[server]
http_addr = 127.0.0.1
http_port = 3000
root_url = https://192.168.1.20/grafana/
serve_from_sub_path = true

[database]
type = postgres
host = 127.0.0.1:5432
name = grafana
user = grafana
password = ChangeThisGrafanaDbPassword

[security]
admin_user = Admin
admin_password = SameAsYourZabbixPassword

[users]
allow_sign_up = false
```
Grafana alone (no Zabbix): use `root_url = https://192.168.1.20/` and `serve_from_sub_path = false`.

### nginx: Grafana under /grafana/
In `/etc/zabbix/nginx.conf`, inside the `server { ... }` block, add:
```nginx
        location ^~ /grafana/ {
                proxy_pass http://127.0.0.1:3000;
                proxy_set_header Host $http_host;
                proxy_set_header X-Forwarded-Proto https;
                proxy_http_version 1.1;
                proxy_set_header Upgrade $http_upgrade;
                proxy_set_header Connection "upgrade";
        }
```
Also add `listen 127.0.0.1:8080;` under the `listen 443 ...` line, so Grafana can call the Zabbix API on this server.
```bash
sudo nginx -t && sudo systemctl reload nginx
sudo systemctl enable --now grafana-server
```

### Connect Grafana to Zabbix
1. In Zabbix, create a user for Grafana: **Users -> Users -> Create user** (`grafana`), then on its **API tokens** tab, create a token and copy it. (The installer gives this user a read-only role: API limited to `*.get`, no web access.)
2. Install the Zabbix plugin:
```bash
sudo grafana cli plugins install alexanderzobnin-zabbix-app
sudo systemctl restart grafana-server
```
3. In Grafana: **Administration -> Plugins -> Zabbix -> Enable**.
4. **Connections -> Data sources -> Add -> Zabbix**: URL `http://127.0.0.1:8080/api_jsonrpc.php`, Auth type **API token**, paste the token, **Save & test**.

## First Login
| | Link | User | Password |
|---|---|---|---|
| Zabbix | `https://<server_ip>/` | `Admin` | printed by the installer (manual install: `zabbix`) |
| Grafana | `https://<server_ip>/grafana/` (alone: `https://<server_ip>/`) | `Admin` | printed by the installer (the same as Zabbix) |

After a manual install, change Zabbix's default password at once: **User settings** -> **Profile** -> **Change password**.
The browser warns about the certificate the first time: it is self-signed. Choose **Advanced** -> **Proceed**.

## Firewall ports
| Port | Used for |
|---|---|
| 443/TCP | Web: Zabbix and Grafana (through nginx) |
| 80/TCP | Redirects to https |
| 10051/TCP | Agents and proxies send data to the server |

```bash
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw allow 10051/tcp
```

## Backup
```bash
sudo -u postgres pg_dump -Fc zabbix > zabbix-$(date +%F).dump
sudo -u postgres pg_dump -Fc grafana > grafana-$(date +%F).dump
sudo tar czf zabbix-config-$(date +%F).tar.gz /etc/zabbix /etc/grafana /var/lib/grafana/plugins
```

Official documentation: Zabbix https://www.zabbix.com/documentation/current/manual/installation/install_from_packages · Grafana https://grafana.com/docs/grafana/latest/setup-grafana/installation/debian/ · Zabbix plugin https://grafana.com/docs/plugins/alexanderzobnin-zabbix-app/latest/
