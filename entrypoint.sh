#!/bin/bash
# WordPress (nginx + PHP-FPM + MariaDB + Redis) w jednym kontenerze Pterodactyla.
# Dziala jako uid 988, root FS tylko do odczytu: wszystko w /home/container.
set -u

ROOT=/home/container
cd "$ROOT" || exit 1
export HOME="$ROOT"

WWW=$ROOT/www
RUN=$ROOT/run
ETC=$ROOT/etc
LOG=$ROOT/logs
DATA=$ROOT/mysql
RDATA=$ROOT/redis
TMP=$ROOT/tmp
SECRETS=$ROOT/.wp-secrets
CREDS=$ROOT/CREDENTIALS.txt
BACKUPS=$ROOT/backups

PORT="${SERVER_PORT:-8080}"
PUBLIC_HOST="${PUBLIC_HOST:-localhost}"
# SITE_URL puste = http://<PUBLIC_HOST>:<port glownej alokacji>
SITE_URL="${SITE_URL:-http://$PUBLIC_HOST:$PORT}"
SITE_URL="${SITE_URL%/}"
export SITE_URL
WP_TITLE="${WP_TITLE:-WordPress}"
WP_ADMIN_USER="${WP_ADMIN_USER:-wpadmin}"
WP_ADMIN_EMAIL="${WP_ADMIN_EMAIL:-admin@example.com}"
WP_ADMIN_PASSWORD="${WP_ADMIN_PASSWORD:-}"
WP_LOCALE="${WP_LOCALE:-pl_PL}"
DB_MODE="${DB_MODE:-internal}"
REDIS_ENABLED="${REDIS_ENABLED:-1}"
PMA_ENABLED="${PMA_ENABLED:-1}"
REDIS_MAXMEMORY="${REDIS_MAXMEMORY:-128mb}"
UPLOAD_LIMIT="${UPLOAD_LIMIT:-64M}"
PHP_MEMORY_LIMIT="${PHP_MEMORY_LIMIT:-256M}"
PHP_MAX_CHILDREN="${PHP_MAX_CHILDREN:-8}"
INNODB_BUFFER="${INNODB_BUFFER:-128M}"
TZ="${TZ:-Europe/Warsaw}"
export TZ

log() { echo "[WP] $*"; }
rand() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "${1:-24}"; }

mkdir -p "$WWW" "$RUN" "$ETC" "$LOG" "$DATA" "$RDATA" "$TMP" "$BACKUPS" \
         "$TMP/nginx_body" "$TMP/nginx_fcgi" "$TMP/nginx_proxy" "$TMP/nginx_uwsgi" "$TMP/nginx_scgi"
chmod 700 "$TMP"
# Wings montuje /tmp jako tmpfs 100 MB; WP-CLI/PHP rozpakowuja tam WordPressa, wiec
# pliki tymczasowe trzymamy na dysku serwera.
export TMPDIR="$TMP"
export WP_CLI_CACHE_DIR="$ROOT/.wp-cli/cache"
mkdir -p "$WP_CLI_CACHE_DIR"

# ---- sekrety: generowane raz, trzymane w /home/container/.wp-secrets (600) ----
[ -f "$SECRETS" ] || {
  umask 077
  { echo "DB_PASS=$(rand 28)"; echo "ROOT_PASS=$(rand 28)"; echo "ADMIN_PASS=$(rand 20)"; } > "$SECRETS"
}
# shellcheck disable=SC1090
. "$SECRETS"
if [ "$DB_MODE" = "external" ]; then
  W_DBHOST="${DB_HOST:-127.0.0.1}:${DB_PORT:-3306}"
  W_DBNAME="${DB_NAME:-wordpress}"; W_DBUSER="${DB_USER:-wordpress}"; W_DBPASS="${DB_PASSWORD:-}"
else
  W_DBHOST="localhost:$RUN/mysql.sock"
  W_DBNAME=wordpress; W_DBUSER=wordpress; W_DBPASS="$DB_PASS"
fi

# ---- konfiguracje ----
cat > "$ETC/mysql.cnf" <<EOF
[client]
socket=$RUN/mysql.sock

[mysqld]
datadir=$DATA
socket=$RUN/mysql.sock
pid-file=$RUN/mysql.pid
tmpdir=$TMP
skip-networking
character-set-server=utf8mb4
collation-server=utf8mb4_unicode_ci
innodb_buffer_pool_size=$INNODB_BUFFER
innodb_log_file_size=48M
max_connections=60
log_error=$LOG/mysql-error.log
EOF

cat > "$ETC/php.ini" <<EOF
memory_limit=$PHP_MEMORY_LIMIT
upload_max_filesize=$UPLOAD_LIMIT
post_max_size=$UPLOAD_LIMIT
max_execution_time=120
date.timezone=$TZ
sys_temp_dir=$TMP
mysqli.default_socket=$RUN/mysql.sock
pdo_mysql.default_socket=$RUN/mysql.sock
upload_tmp_dir=$TMP
session.save_path=$TMP
expose_php=0
opcache.enable=1
opcache.memory_consumption=128
opcache.max_accelerated_files=10000
opcache.validate_timestamps=1
opcache.revalidate_freq=60
EOF

cat > "$ETC/php-fpm.conf" <<EOF
[global]
pid=$RUN/php-fpm.pid
error_log=$LOG/php-fpm.log
daemonize=no

[www]
listen=$RUN/php-fpm.sock
pm=dynamic
pm.max_children=$PHP_MAX_CHILDREN
pm.start_servers=2
pm.min_spare_servers=1
pm.max_spare_servers=3
pm.max_requests=500
clear_env=no
catch_workers_output=yes
php_admin_value[error_log]=$LOG/php-error.log
php_admin_flag[log_errors]=on
EOF

PMA_BLOCK=""
if [ "$PMA_ENABLED" = 1 ] && [ -d /opt/phpmyadmin ]; then
  PMA_BLOCK=$(cat <<NGX
    location = /phpmyadmin { return 301 /phpmyadmin/; }
    location ^~ /phpmyadmin/ {
      root /opt;
      index index.php;
      location ~ \.php\$ {
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:$RUN/php-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTPS \$fwd_https;
        fastcgi_read_timeout 300;
      }
    }
NGX
)
  [ -n "${PMA_SECRET:-}" ] || { PMA_SECRET=$(rand 32); echo "PMA_SECRET=$PMA_SECRET" >> "$SECRETS"; }
  mkdir -p "$TMP/pma"
  if [ "$DB_MODE" = external ]; then PMA_HOST="${DB_HOST:-127.0.0.1}"; PMA_PORT="${DB_PORT:-3306}"; else PMA_HOST=localhost; PMA_PORT=""; fi
  cat > "$ETC/pma-config.inc.php" <<PHP
<?php
\$cfg['blowfish_secret'] = '$PMA_SECRET';
\$cfg['Servers'][1]['auth_type'] = 'cookie';
\$cfg['Servers'][1]['host'] = '$PMA_HOST';
\$cfg['Servers'][1]['port'] = '$PMA_PORT';
\$cfg['Servers'][1]['AllowNoPassword'] = false;
\$cfg['Servers'][1]['AllowRoot'] = false;
\$cfg['TempDir'] = '$TMP/pma';
\$cfg['UploadDir'] = '';
\$cfg['SaveDir'] = '';
\$cfg['VersionCheck'] = false;
\$cfg['SendErrorReports'] = 'never';
\$cfg['ShowServerInfo'] = false;
PHP
fi

cat > "$ETC/nginx.conf" <<EOF
worker_processes 2;
pid $RUN/nginx.pid;
error_log $LOG/nginx-error.log warn;

events { worker_connections 1024; }

http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  client_body_temp_path $TMP/nginx_body;
  fastcgi_temp_path $TMP/nginx_fcgi;
  proxy_temp_path $TMP/nginx_proxy;
  uwsgi_temp_path $TMP/nginx_uwsgi;
  scgi_temp_path $TMP/nginx_scgi;

  access_log off;
  sendfile on;
  keepalive_timeout 65;
  server_tokens off;
  client_max_body_size $UPLOAD_LIMIT;
  gzip on;
  gzip_types text/plain text/css application/json application/javascript text/xml application/xml image/svg+xml;

  set_real_ip_from 127.0.0.1;
  set_real_ip_from 10.0.0.0/8;
  set_real_ip_from 172.16.0.0/12;
  set_real_ip_from 192.168.0.0/16;
  real_ip_header X-Forwarded-For;
  real_ip_recursive on;

  map \$http_x_forwarded_proto \$fwd_https { default off; https on; }

  server {
    listen $PORT default_server;
    listen [::]:$PORT default_server;
    server_name _;
    root $WWW;
    index index.php;

    location = /favicon.ico { log_not_found off; }
    location = /robots.txt  { try_files \$uri /index.php?\$args; }
    location ~ /\.(?!well-known) { deny all; }
    location ~* /(?:uploads|files)/.*\.php\$ { deny all; }
    location / { try_files \$uri \$uri/ /index.php?\$args; }

$PMA_BLOCK
    location ~ \.php\$ {
      include /etc/nginx/fastcgi_params;
      fastcgi_split_path_info ^(.+\.php)(/.+)\$;
      try_files \$uri =404;
      fastcgi_pass unix:$RUN/php-fpm.sock;
      fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
      fastcgi_param HTTPS \$fwd_https;
      fastcgi_read_timeout 120;
      fastcgi_buffers 16 16k;
      fastcgi_buffer_size 32k;
    }

    location ~* \.(css|js|jpg|jpeg|png|gif|ico|svg|webp|avif|woff2?)\$ {
      expires 30d;
      add_header Cache-Control "public";
      try_files \$uri =404;
    }
  }
}
EOF

cat > "$ETC/redis.conf" <<EOF
port 0
unixsocket $RUN/redis.sock
unixsocketperm 770
dir $RDATA
pidfile $RUN/redis.pid
logfile $LOG/redis.log
daemonize no
save ""
appendonly no
maxmemory $REDIS_MAXMEMORY
maxmemory-policy allkeys-lru
EOF

MYSQL_ARGS=(--defaults-file="$ETC/mysql.cnf")
wp_cli() { php -d memory_limit=512M /usr/local/bin/wp --path="$WWW" "$@"; }

# ---- zatrzymanie ----
PIDS_STOPPED=0
cleanup() {
  [ "$PIDS_STOPPED" = 1 ] && return
  PIDS_STOPPED=1
  log "zatrzymywanie uslug..."
  [ -f "$RUN/nginx.pid" ] && kill -QUIT "$(cat "$RUN/nginx.pid")" 2>/dev/null
  [ -f "$RUN/php-fpm.pid" ] && kill -QUIT "$(cat "$RUN/php-fpm.pid")" 2>/dev/null
  if [ "$REDIS_ENABLED" = 1 ] && [ -S "$RUN/redis.sock" ]; then
    redis-cli -s "$RUN/redis.sock" shutdown nosave 2>/dev/null
  fi
  if [ "$DB_MODE" != "external" ] && [ -S "$RUN/mysql.sock" ]; then
    mariadb-admin "${MYSQL_ARGS[@]}" -uroot -p"$ROOT_PASS" shutdown 2>/dev/null \
      || mariadb-admin "${MYSQL_ARGS[@]}" -uroot shutdown 2>/dev/null
    for _ in $(seq 1 25); do [ -S "$RUN/mysql.sock" ] || break; sleep 1; done
  fi
  log "zatrzymano."
  exit 0
}
trap cleanup SIGTERM SIGINT

# ---- Redis ----
if [ "$REDIS_ENABLED" = 1 ]; then
  rm -f "$RUN/redis.sock"
  redis-server "$ETC/redis.conf" >> "$LOG/redis-stdout.log" 2>&1 &
  for _ in $(seq 1 20); do [ -S "$RUN/redis.sock" ] && break; sleep 0.5; done
  if [ -S "$RUN/redis.sock" ]; then log "Redis dziala (gniazdo unix, bez portu TCP)"; else log "UWAGA: Redis nie wystartowal, patrz logs/redis.log"; fi
fi

# ---- MariaDB ----
if [ "$DB_MODE" != "external" ]; then
  FIRST_DB=0
  if [ ! -d "$DATA/mysql" ]; then
    FIRST_DB=1
    log "inicjalizacja bazy MariaDB..."
    mariadb-install-db "${MYSQL_ARGS[@]}" --datadir="$DATA" --auth-root-authentication-method=normal --skip-test-db >> "$LOG/mysql-install.log" 2>&1 \
      || { log "BLAD: mariadb-install-db, patrz logs/mysql-install.log"; tail -5 "$LOG/mysql-install.log"; exit 1; }
  fi
  rm -f "$RUN/mysql.sock"
  mariadbd "${MYSQL_ARGS[@]}" >> "$LOG/mysql-stdout.log" 2>&1 &
  for _ in $(seq 1 60); do
    { mariadb-admin "${MYSQL_ARGS[@]}" -uroot ping >/dev/null 2>&1 \
      || mariadb-admin "${MYSQL_ARGS[@]}" -uroot -p"$ROOT_PASS" ping >/dev/null 2>&1; } && break
    sleep 1
  done
  if [ ! -S "$RUN/mysql.sock" ]; then log "BLAD: MariaDB nie wystartowala, patrz logs/mysql-error.log"; tail -5 "$LOG/mysql-error.log" 2>/dev/null; exit 1; fi
  if [ "$FIRST_DB" = 1 ]; then
    mariadb "${MYSQL_ARGS[@]}" -uroot <<SQL
CREATE DATABASE IF NOT EXISTS wordpress CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'wordpress'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER 'wordpress'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON wordpress.* TO 'wordpress'@'localhost';
ALTER USER 'root'@'localhost' IDENTIFIED BY '$ROOT_PASS';
FLUSH PRIVILEGES;
SQL
    log "baza 'wordpress' i uzytkownik 'wordpress' utworzone"
  fi
  log "MariaDB dziala (gniazdo unix, bez portu TCP)"
fi

# ---- WordPress: pierwsza instalacja ----
EXTRA_PHP=$(cat <<'PHP'
define('WP_REDIS_SCHEME', 'unix');
define('WP_REDIS_PATH', getenv('WP_REDIS_SOCKET') ?: '/home/container/run/redis.sock');
define('WP_REDIS_PREFIX', 'wp_');
define('WP_REDIS_DATABASE', 0);
define('DISABLE_WP_CRON', true);
define('FS_METHOD', 'direct');
define('WP_AUTO_UPDATE_CORE', 'minor');
if (getenv('SITE_URL')) {
    define('WP_HOME', rtrim(getenv('SITE_URL'), '/'));
    define('WP_SITEURL', rtrim(getenv('SITE_URL'), '/'));
}
if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    $_SERVER['HTTPS'] = 'on';
}
PHP
)

if [ ! -f "$WWW/wp-load.php" ]; then
  log "pobieranie WordPressa ($WP_LOCALE)..."
  wp_cli core download --locale="$WP_LOCALE" --force >> "$LOG/wp-install.log" 2>&1 \
    || wp_cli core download --force >> "$LOG/wp-install.log" 2>&1 \
    || { log "BLAD: nie udalo sie pobrac WordPressa"; tail -5 "$LOG/wp-install.log"; rm -rf "$WWW"/* ; exit 1; }
  wp_cli core version >/dev/null 2>&1 || { log "BLAD: pobrany WordPress jest niekompletny"; rm -rf "$WWW"/* ; exit 1; }
fi
export WP_REDIS_SOCKET="$RUN/redis.sock"
if [ ! -f "$WWW/wp-config.php" ]; then
  log "tworzenie wp-config.php (baza: $W_DBNAME @ $([ "$DB_MODE" = external ] && echo zewnetrzna || echo kontener))"
  wp_cli config create --dbname="$W_DBNAME" --dbuser="$W_DBUSER" --dbpass="$W_DBPASS" \
      --dbhost="$W_DBHOST" --dbcharset=utf8mb4 --skip-check --extra-php >> "$LOG/wp-install.log" 2>&1 <<< "$EXTRA_PHP" \
    || { log "BLAD: wp config create"; tail -5 "$LOG/wp-install.log"; exit 1; }
fi
if ! wp_cli core is-installed >/dev/null 2>&1; then
  log "instalacja WordPressa ($SITE_URL)..."
  GENERATED=0
  if [ -z "$WP_ADMIN_PASSWORD" ]; then WP_ADMIN_PASSWORD="$ADMIN_PASS"; GENERATED=1; fi
  wp_cli core install --url="$SITE_URL" --title="$WP_TITLE" --admin_user="$WP_ADMIN_USER" \
      --admin_password="$WP_ADMIN_PASSWORD" --admin_email="$WP_ADMIN_EMAIL" --skip-email >> "$LOG/wp-install.log" 2>&1 \
    || { log "BLAD: wp core install, patrz logs/wp-install.log"; tail -8 "$LOG/wp-install.log"; exit 1; }
  wp_cli rewrite structure '/%postname%/' >> "$LOG/wp-install.log" 2>&1
  wp_cli option update timezone_string "$TZ" >> "$LOG/wp-install.log" 2>&1
  (
    umask 077
    {
      echo "WordPress: $SITE_URL"
      echo "Panel:     $SITE_URL/wp-admin/"
      echo "Admin:     $WP_ADMIN_USER"
      if [ "$GENERATED" = 1 ]; then echo "Haslo:     $WP_ADMIN_PASSWORD (wygenerowane; zmien po zalogowaniu)"; else echo "Haslo:     (to z zmiennej WP_ADMIN_PASSWORD)"; fi
      if [ "$DB_MODE" = external ]; then echo "Baza:      zewnetrzna ($W_DBHOST, $W_DBNAME, $W_DBUSER)"
      else echo "Baza:      w kontenerze, baza=wordpress uzytkownik=wordpress haslo=$DB_PASS (root: $ROOT_PASS), tylko gniazdo unix"; fi
      if [ "$PMA_ENABLED" = 1 ]; then
        echo "phpMyAdmin: $SITE_URL/phpmyadmin/  (uzytkownik: $W_DBUSER, haslo jak do bazy; root jest zablokowany)"
      fi
    } > "$CREDS"
  )
  log "dane logowania zapisane w pliku CREDENTIALS.txt (menedzer plikow serwera)"
fi

# ---- Redis Object Cache ----
if [ "$REDIS_ENABLED" = 1 ] && [ -S "$RUN/redis.sock" ]; then
  if ! wp_cli plugin is-installed redis-cache >/dev/null 2>&1; then
    wp_cli plugin install redis-cache --activate >> "$LOG/wp-install.log" 2>&1 || log "UWAGA: instalacja wtyczki redis-cache nie powiodla sie"
  fi
  wp_cli plugin is-active redis-cache >/dev/null 2>&1 || wp_cli plugin activate redis-cache >> "$LOG/wp-install.log" 2>&1
  wp_cli redis enable >> "$LOG/wp-install.log" 2>&1
  wp_cli redis status 2>/dev/null | grep -E "Status|Drop-in" | sed 's/^/[WP] redis: /'
fi

# ---- PHP-FPM + nginx ----
rm -f "$RUN/php-fpm.sock"
php-fpm8.3 --nodaemonize --fpm-config "$ETC/php-fpm.conf" -c "$ETC/php.ini" >> "$LOG/php-fpm-stdout.log" 2>&1 &
for _ in $(seq 1 20); do [ -S "$RUN/php-fpm.sock" ] && break; sleep 0.5; done
nginx -c "$ETC/nginx.conf" -e "$LOG/nginx-error.log" -g 'daemon off;' >> "$LOG/nginx-stdout.log" 2>&1 &
for _ in $(seq 1 20); do [ -f "$RUN/nginx.pid" ] && break; sleep 0.5; done

# WP-Cron zamiast wywolywania przy kazdym zadaniu HTTP
( while sleep 300; do wp_cli cron event run --due-now >/dev/null 2>&1; done ) &

for _ in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/wp-login.php" 2>/dev/null)
  [ "$code" = 200 ] && break; sleep 1
done
log "adres strony: $SITE_URL (port kontenera $PORT)"
log "WORDPRESS READY"

# ---- konsola panelu (stdin) ----
help_txt() {
  echo "[WP] polecenia: wp <args> | redis <args> | sql <zapytanie> | backup | status | stop"
}
while true; do
  if read -r -t 2 line; then
    case "$line" in
      stop|exit|quit) cleanup ;;
      help|"?") help_txt ;;
      status)
        pgrep -x nginx >/dev/null && echo "[WP] nginx: ok" || echo "[WP] nginx: BRAK"
        pgrep -f php-fpm >/dev/null && echo "[WP] php-fpm: ok" || echo "[WP] php-fpm: BRAK"
        [ "$DB_MODE" = external ] || { pgrep -x mariadbd >/dev/null && echo "[WP] mariadb: ok" || echo "[WP] mariadb: BRAK"; }
        [ "$REDIS_ENABLED" != 1 ] || { pgrep -x redis-server >/dev/null && echo "[WP] redis: ok" || echo "[WP] redis: BRAK"; } ;;
      wp\ *)    ( eval "wp_cli ${line#wp }" 2>&1 ) ;;
      redis\ *) ( eval "redis-cli -s $RUN/redis.sock ${line#redis }" 2>&1 ) ;;
      sql\ *)   mariadb "${MYSQL_ARGS[@]}" -uroot -p"$ROOT_PASS" -e "${line#sql }" 2>&1 ;;
      backup)
        f="$BACKUPS/db-$(date +%Y%m%d-%H%M%S).sql.gz"
        if [ "$DB_MODE" = external ]; then wp_cli db export - 2>/dev/null | gzip > "$f"
        else mariadb-dump "${MYSQL_ARGS[@]}" -uroot -p"$ROOT_PASS" --single-transaction wordpress 2>/dev/null | gzip > "$f"; fi
        echo "[WP] kopia bazy: $f ($(du -h "$f" | cut -f1))" ;;
      "") ;;
      *) echo "[WP] nieznane polecenie, wpisz: help" ;;
    esac
  else
    rc=$?
    [ "$rc" -gt 128 ] || sleep 2   # >128 = timeout odczytu, inaczej stdin zamkniety
  fi
  pgrep -x nginx >/dev/null || { log "nginx padl, koncze"; cleanup; }
done
