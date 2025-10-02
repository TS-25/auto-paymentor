#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Paymenter Billing Panel Installer (Release Version)
# - Nginx + PHP + SSL (self-signed)
# - MariaDB DB + user
# - .env configuration
# - Admin account auto-creation
# - systemd service for queue worker
# - cronjob for scheduler
# ============================================================



# --- Ask user input ---
read -rp "Enter your domain (example: billing.example.com): " DOMAIN
DOMAIN=${DOMAIN:-billing.local}
read -rp "Enter PHP version (default: 8.1): " PHP_VERSION
PHP_VERSION=${PHP_VERSION:-8.1}
read -rp "Enter Paymenter MySQL database name (default: paymenter): " DB_NAME
DB_NAME=${DB_NAME:-paymenter}
read -rp "Enter Paymenter MySQL username (default: paymenter): " DB_USER
DB_USER=${DB_USER:-paymenter}
read -rp "Enter Paymenter MySQL password (auto-generate if blank): " DB_PASS
DB_PASS=${DB_PASS:-$(openssl rand -hex 12)}
read -rp "Enter Admin Email (default: admin@${DOMAIN}): " ADMIN_EMAIL
ADMIN_EMAIL=${ADMIN_EMAIL:-admin@${DOMAIN}}
read -rp "Enter Admin Password (leave blank to auto-generate): " ADMIN_PASS
ADMIN_PASS=${ADMIN_PASS:-$(openssl rand -hex 10)}

echo
echo ">>> Installing Paymenter for domain: ${DOMAIN}"
echo ">>> PHP version: ${PHP_VERSION}"
echo ">>> Database: ${DB_NAME} (user: ${DB_USER}, pass: ${DB_PASS})"
echo ">>> Admin account: ${ADMIN_EMAIL} / ${ADMIN_PASS}"
echo

# --- Install dependencies ---
export DEBIAN_FRONTEND=noninteractive
apt update
apt install -y nginx mariadb-server git unzip curl ca-certificates gnupg lsb-release

# --- PHP + extensions ---
apt install -y "php${PHP_VERSION}-fpm" "php${PHP_VERSION}-cli" \
  "php${PHP_VERSION}-gd" "php${PHP_VERSION}-mbstring" "php${PHP_VERSION}-xml" \
  "php${PHP_VERSION}-curl" "php${PHP_VERSION}-mysql" "php${PHP_VERSION}-zip" \
  "php${PHP_VERSION}-bcmath" "php${PHP_VERSION}-intl"

# --- Composer ---
if ! command -v composer >/dev/null 2>&1; then
  curl -sS https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer
fi

# --- Setup database ---
mysql -u root <<MYSQL_SCRIPT
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
MYSQL_SCRIPT

echo "✅ Database and user created."

# --- Setup webroot from release ---
WEBROOT="/var/www/paymenter"
rm -rf "${WEBROOT}"
mkdir -p "${WEBROOT}"
cd "${WEBROOT}"

curl -Lo paymenter.tar.gz https://github.com/paymenter/paymenter/releases/latest/download/paymenter.tar.gz
tar -xzvf paymenter.tar.gz --strip-components=1
rm paymenter.tar.gz

composer install --no-interaction --prefer-dist --optimize-autoloader

# --- Environment setup ---
cp -n .env.example .env

sed -i "s|APP_URL=.*|APP_URL=https://${DOMAIN}|" .env
sed -i "s|DB_DATABASE=.*|DB_DATABASE=${DB_NAME}|" .env
sed -i "s|DB_USERNAME=.*|DB_USERNAME=${DB_USER}|" .env
sed -i "s|DB_PASSWORD=.*|DB_PASSWORD=${DB_PASS}|" .env

php artisan key:generate || true
php artisan migrate --seed --force

# --- Create admin user ---
php artisan user:create \
  --email="${ADMIN_EMAIL}" \
  --name="Administrator" \
  --password="${ADMIN_PASS}" \
  --admin=1 || true

# --- Permissions ---
chown -R www-data:www-data "${WEBROOT}"
chmod -R 755 "${WEBROOT}"

# --- SSL certificate ---
CERT_DIR="/etc/certs/paymenter"
mkdir -p "${CERT_DIR}"
cd "${CERT_DIR}"
openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 \
  -subj "/C=NA/ST=NA/L=NA/O=NA/CN=${DOMAIN}" \
  -keyout privkey.pem -out fullchain.pem

# --- Nginx config ---
NGINX_CONF="/etc/nginx/sites-available/paymenter.conf"
tee "${NGINX_CONF}" > /dev/null <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    return 301 https://\$server_name\$request_uri;
}

server {
    listen 443 ssl http2;
    server_name ${DOMAIN};

    root ${WEBROOT}/public;
    index index.php;

    ssl_certificate ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;

    client_max_body_size 100m;
    client_body_timeout 120s;
    sendfile off;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php${PHP_VERSION}-fpm.sock;
        fastcgi_index index.php;
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF

ln -sf "${NGINX_CONF}" /etc/nginx/sites-enabled/paymenter.conf

# --- Test & restart ---
nginx -t && systemctl restart nginx
systemctl enable --now "php${PHP_VERSION}-fpm"

# --- Systemd service for queue worker ---
SERVICE_FILE="/etc/systemd/system/paymenter-worker.service"
tee "${SERVICE_FILE}" > /dev/null <<EOF
[Unit]
Description=Paymenter Queue Worker
After=network.target

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php ${WEBROOT}/artisan queue:work --sleep=3 --tries=3 --timeout=90
WorkingDirectory=${WEBROOT}
StandardOutput=syslog
StandardError=syslog
SyslogIdentifier=paymenter-worker

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reexec
systemctl enable --now paymenter-worker

# --- Cronjob for scheduler ---
CRON_JOB="* * * * * www-data php ${WEBROOT}/artisan schedule:run >> /dev/null 2>&1"
( crontab -u www-data -l 2>/dev/null | grep -v "artisan schedule:run" ; echo "${CRON_JOB}" ) | crontab -u www-data -

echo
echo "✅ Paymenter Billing Panel installed successfully!"
echo "------------------------------------------"
echo " 🌐 URL: https://${DOMAIN}"
echo " 📂 Webroot: ${WEBROOT}"
echo " ⚙️ Nginx config: ${NGINX_CONF}"
echo " 📜 SSL cert: ${CERT_DIR}/fullchain.pem"
echo
echo "🔑 Database info:"
echo "   DB: ${DB_NAME}"
echo "   User: ${DB_USER}"
echo "   Pass: ${DB_PASS}"
echo
echo "👤 Admin login:"
echo "   Email: ${ADMIN_EMAIL}"
echo "   Pass: ${ADMIN_PASS}"
echo
echo "⚙️ Services:"
echo "   - Queue worker: systemctl status paymenter-worker"
echo "   - Cron scheduler: runs every minute as www-data"
