#!/usr/bin/env bash
set -euo pipefail
umask 077
export AWS_PAGER=""

# 1. Перевірка доступу до MySQL і визначення бакета
config_dir=${BACKUP_CONFIG_DIR:-/etc/db-lab6}
config="$config_dir/backup.cnf"
if [[ ! -r $config ]]; then
    printf 'Немає доступу до %s. Запустіть скрипт із sudo на EC2 Магазину.\n' "$config" >&2
    exit 1
fi
bucket=$(sed -n 's/^RECEIPTS_BUCKET=//p' "$config_dir/service.env")
if [[ -z $bucket ]]; then
    printf 'У конфігурації Магазину відсутня назва бакета S3.\n' >&2
    exit 1
fi

# 2. Створення одного стисненого дампа трьох баз
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
name="db-lab6-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 4).sql.gz"
archive="$temp/$name"
mariadb-dump --defaults-file="$config" --single-transaction --quick \
    --skip-lock-tables --skip-triggers --no-tablespaces \
    --databases shop warehouse bank | gzip > "$archive"
gzip -t "$archive"

# 3. Завантаження в S3 та перевірка розміру об’єкта
key="backups/$name"
aws s3 cp "$archive" "s3://$bucket/$key" --region us-east-1 --only-show-errors
remote_size=$(aws s3api head-object --bucket "$bucket" --key "$key" --region us-east-1 \
    --query ContentLength --output text)
local_size=$(wc -c < "$archive" | tr -d '[:space:]')
if [[ $remote_size != "$local_size" ]]; then
    printf 'Розмір архіву в S3 не збігається з локальним.\n' >&2
    exit 1
fi
printf 'Резервна копія: s3://%s/%s\n' "$bucket" "$key"
