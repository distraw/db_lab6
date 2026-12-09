# 1. Налаштування Bash і регіону AWS
set -euo pipefail
umask 077
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1

# 2. Спільна функція очікування готовності MySQL та API
wait_for() {
    local attempts=$1 attempt
    shift
    for (( attempt=1; attempt<attempts; attempt++ )); do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 4
    done
    "$@"
}

# 3. Завантаження конфігурації з S3 та сертифіката RDS
config_dir=/etc/db-lab6
install -d -m 0700 "$config_dir"
setup_env=$(mktemp)
trap 'rm -f -- "$setup_env"' EXIT
curl -fSs --retry 10 --retry-all-errors --retry-max-time 90 --max-time 15 "$CONFIG_URL" -o "$setup_env"
source "$setup_env"
grep -E '^(DB_|RECEIPTS_BUCKET=|WAREHOUSE_URL=|BANK_URL=)' "$setup_env" > "$config_dir/service.env"
printf 'AWS_REGION=%s\nAWS_DEFAULT_REGION=%s\n' "$AWS_REGION" "$AWS_DEFAULT_REGION" >> "$config_dir/service.env"
chmod 0600 "$config_dir/service.env"
curl -fSs --retry 5 --max-time 15 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o "$DB_CA"
chmod 0644 "$DB_CA"

# 4. Встановлення системних залежностей
install_packages() {
    local attempt
    for (( attempt=1; attempt<=8; attempt++ )); do
        if dnf --refresh install -y "$@"; then
            return 0
        fi
        printf '[%s] Встановлення пакетів не вдалося. Спроба %s із 8.\n' "$ROLE" "$attempt" >&2
        if (( attempt < 8 )); then
            sleep 5
        fi
    done
    return 1
}

packages=(git python3-pip mariadb105)
if [[ $ROLE == shop ]]; then
    packages+=(awscli-2)
fi
install_packages "${packages[@]}"

# 5. Створення трьох баз MySQL та їхніх користувачів на етапі запуску Магазину
if [[ $ROLE == shop ]]; then
    export MYSQL_PWD=$ADMIN_PASSWORD
    mysql_cli=(mysql --host="$DB_HOST" --port="$DB_PORT" --user=labadmin --connect-timeout=5
        --ssl-ca="$DB_CA" --ssl-verify-server-cert)
    wait_for 90 "${mysql_cli[@]}" -e 'SELECT 1'
    "${mysql_cli[@]}" <<SQL
CREATE DATABASE IF NOT EXISTS shop;
CREATE DATABASE IF NOT EXISTS warehouse;
CREATE DATABASE IF NOT EXISTS bank;
CREATE USER IF NOT EXISTS 'shop'@'%' IDENTIFIED BY '$DB_PASSWORD';
CREATE USER IF NOT EXISTS 'warehouse'@'%' IDENTIFIED BY '$WAREHOUSE_PASSWORD';
CREATE USER IF NOT EXISTS 'bank'@'%' IDENTIFIED BY '$BANK_PASSWORD';
CREATE USER IF NOT EXISTS 'labbackup'@'%' IDENTIFIED BY '$BACKUP_PASSWORD' REQUIRE SSL;
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE ON shop.* TO 'shop'@'%';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE ON warehouse.* TO 'warehouse'@'%';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE ON bank.* TO 'bank'@'%';
GRANT SELECT, SHOW VIEW ON shop.* TO 'labbackup'@'%';
GRANT SELECT, SHOW VIEW ON warehouse.* TO 'labbackup'@'%';
GRANT SELECT, SHOW VIEW ON bank.* TO 'labbackup'@'%';
SQL
    # Окремий файл доступу до MySQL лише для користувача root.
    cat > "$config_dir/backup.cnf" <<CONFIG
[client]
host=$DB_HOST
port=$DB_PORT
user=labbackup
password=$BACKUP_PASSWORD
ssl-ca=$DB_CA
ssl-verify-server-cert
CONFIG
    chmod 0600 "$config_dir/backup.cnf"
    unset MYSQL_PWD ADMIN_PASSWORD WAREHOUSE_PASSWORD BANK_PASSWORD BACKUP_PASSWORD
fi
rm -f -- "$setup_env"

# 6. Перевірка доступу сервісу до його бази
export MYSQL_PWD=$DB_PASSWORD
wait_for 90 mysql --host="$DB_HOST" --port="$DB_PORT" --user="$DB_USER" --connect-timeout=5 \
    --ssl-ca="$DB_CA" --ssl-verify-server-cert "$DB_NAME" -e 'SELECT 1'
unset MYSQL_PWD DB_PASSWORD

# 7. Клонування репозиторію та встановлення залежностей Python
useradd --system --shell /sbin/nologin db-lab6
git clone --depth 1 "$REPO" /opt/db-lab6
python3 -m venv /opt/db-lab6/.venv
/opt/db-lab6/.venv/bin/python -m pip install -r /opt/db-lab6/requirements.txt
chmod -R a+rX /opt/db-lab6
if ! runuser -u db-lab6 -- test -r "$DB_CA"; then
    printf '[%s] Користувач db-lab6 не може прочитати TLS-сертифікат %s.\n' "$ROLE" "$DB_CA" >&2
    exit 1
fi

# 8. Очікування готовності API Складу та Банку перед запуском Магазину
if [[ $ROLE == shop ]]; then
    printf 'Waiting API warehouse: %s/health\n' "$WAREHOUSE_URL"
    wait_for 90 curl -fsS --max-time 4 "$WAREHOUSE_URL/health"
    printf 'Waiting API bank: %s/health\n' "$BANK_URL"
    wait_for 90 curl -fsS --max-time 4 "$BANK_URL/health"
fi

# 9. Налаштування та запуск сервісу через systemd
cat > /etc/systemd/system/db-lab6.service <<UNIT
[Unit]
Description=DB Lab 6 $ROLE
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=db-lab6
WorkingDirectory=/opt/db-lab6
EnvironmentFile=$config_dir/service.env
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=/opt/db-lab6/.venv/bin/python -m uvicorn app.$ROLE:app --host 0.0.0.0 --port $PORT
StandardOutput=journal+console
StandardError=journal+console
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
if ! systemctl enable --now db-lab6.service ||
    ! wait_for 15 curl -fsS --max-time 2 "http://127.0.0.1:$PORT/health"; then
    printf '[%s] Сервіс не запустився на порту %s. Журнал служби:\n' "$ROLE" "$PORT" >&2
    journalctl -b -u db-lab6.service -n 60 --no-pager >&2 || true
    exit 1
fi
printf '[%s] API відповідає на порту %s.\n' "$ROLE" "$PORT"
