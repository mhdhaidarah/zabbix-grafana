# Install Zabbix

## Option A One Command Install
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/Zabbix/main/install-zabbix.sh | sudo bash
```
At the end it prints the web address, the user `Admin` and its password, and saves them to `/root/zabbix-credentials.txt`.

### Show the login again
```bash
sudo cat /root/zabbix-credentials.txt
```

### Install a specific Zabbix version (default: the newest release)
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/Zabbix/main/install-zabbix.sh | sudo ZABBIX_VERSION=7.0 bash
```

## Option B Manual Install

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

## First Login
### Access using https://<server_ip>
```
User:     Admin
Password: zabbix      (manual install; Option A prints a random one)
```
Change it at once after a manual install: **User settings** -> **Profile** -> **Change password**.
The browser warns about the certificate the first time: it is self-signed. Choose **Advanced** -> **Proceed**.

## Firewall ports
| Port | Used for |
|---|---|
| 443/TCP | Web (through nginx) |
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
sudo tar czf zabbix-config-$(date +%F).tar.gz /etc/zabbix
```

Official documentation: https://www.zabbix.com/documentation/current/manual/installation/install_from_packages
