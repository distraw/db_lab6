#!/usr/bin/env bash
# 1. Налаштування Bash і регіону AWS
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
umask 077
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""

die() { printf '%s\n' "$*" >&2; exit 1; }

# 2. Перевірка репозиторію та наявності коду сервісів
repo=${REPO_URL:-$(git remote get-url origin 2>/dev/null || true)}
[[ $repo =~ ^https://(github\.com|gitlab\.com)/[a-zA-Z0-9._/-]+$ ]] ||
    die "Укажіть REPO_URL з публічною HTTPS-адресою репозиторію GitHub або GitLab."
[[ ! -e .deploy ]] || die "Є попереднє розгортання. Спочатку виконайте ./down.sh."
for path in requirements.txt app/shop.py app/warehouse.py app/bank.py; do
    [[ -f $path ]] || die "Бракує $path. Спочатку додайте код сервісів."
done

# 3. Налаштування SSH, якщо задано ключ і дозволену IP-адресу
key_options=()
if [[ -n ${SSH_CIDR:-}${EC2_KEY_NAME:-} ]]; then
    [[ ${SSH_CIDR:-} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ && -n ${EC2_KEY_NAME:-} ]] ||
        die "Для SSH задайте SSH_CIDR з однією адресою /32 та EC2_KEY_NAME."
    aws ec2 describe-key-pairs --key-names "$EC2_KEY_NAME" >/dev/null
    key_options=(--key-name "$EC2_KEY_NAME")
fi

# 4. Визначення AWS-акаунта, VPC і підмереж
account=$(aws sts get-caller-identity --query Account --output text)
[[ $account =~ ^[0-9]{12}$ ]] || die "Не вдалося визначити AWS-акаунт."
vpc=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
[[ $vpc == vpc-* ]] || die "У us-east-1 потрібна стандартна VPC із публічними підмережами."
subnet_pairs=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" Name=default-for-az,Values=true \
    --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text)
subnet_ids=$(awk 'NF == 2 && !seen[$1]++ {printf "%s ", $2}' <<< "$subnet_pairs")
read -r -a subnets <<< "$subnet_ids"
[[ -n $subnet_ids ]] && (( ${#subnets[@]} >= 2 )) || die "Для RDS потрібні підмережі у двох різних зонах доступності."

# 5. Збереження ідентифікатора розгортання та підготовка тимчасових файлів
name="db-lab6-$(openssl rand -hex 6)"
bucket="$name-$account"
tags="Key=LabDeployment,Value=$name"
deployment_tag="{\"Key\":\"LabDeployment\",\"Value\":\"$name\"}"
mkdir .deploy
printf '%s %s\n' "$account" "$name" > .deploy/state
temp=$(mktemp -d)
cleanup() {
    status=$?
    rm -rf -- "$temp"
    if (( status != 0 )); then
        printf 'Розгортання перервано. Для прибирання виконайте ./down.sh.\n' >&2
    fi
}
trap cleanup EXIT

# 6. Створення груп безпеки для трьох EC2 та RDS
create_sg() {
    aws ec2 create-security-group --vpc-id "$vpc" --group-name "$name-$1" \
        --description "Lab 6 $1" --tag-specifications "[{\"ResourceType\":\"security-group\",\"Tags\":[$deployment_tag]}]" \
        --query GroupId --output text
}

shop_sg=$(create_sg shop)
warehouse_sg=$(create_sg warehouse)
bank_sg=$(create_sg bank)
rds_sg=$(create_sg rds)

# 7. Налаштування доступу до Магазину, Складу, Банку та MySQL
aws ec2 authorize-security-group-ingress --group-id "$shop_sg" \
    --protocol tcp --port 8080 --cidr 0.0.0.0/0 >/dev/null
aws ec2 authorize-security-group-ingress --group-id "$warehouse_sg" \
    --protocol tcp --port 8081 --source-group "$shop_sg" >/dev/null
aws ec2 authorize-security-group-ingress --group-id "$bank_sg" \
    --protocol tcp --port 8082 --source-group "$shop_sg" >/dev/null
for sg in "$shop_sg" "$warehouse_sg" "$bank_sg"; do
    aws ec2 authorize-security-group-ingress --group-id "$rds_sg" \
        --protocol tcp --port 3306 --source-group "$sg" >/dev/null
    if [[ -n ${SSH_CIDR:-} ]]; then
        aws ec2 authorize-security-group-ingress --group-id "$sg" \
            --protocol tcp --port 22 --cidr "$SSH_CIDR" >/dev/null
    fi
done

# 8. Створення групи підмереж і запуск MySQL RDS
aws rds create-db-subnet-group --db-subnet-group-name "$name" \
    --db-subnet-group-description "Lab 6 MySQL subnets" --subnet-ids "${subnets[@]}" --tags "$tags" >/dev/null
admin_password=$(openssl rand -hex 16)
aws rds create-db-instance --db-instance-identifier "$name" --engine mysql \
    --db-instance-class db.t3.micro --allocated-storage 20 --storage-type gp3 \
    --master-username labadmin --master-user-password "$admin_password" \
    --db-subnet-group-name "$name" --vpc-security-group-ids "$rds_sg" \
    --no-publicly-accessible --no-multi-az --backup-retention-period 0 \
    --no-deletion-protection --tags "$tags" >/dev/null

# 9. Створення бакета S3 і блокування публічного доступу
aws s3api create-bucket --bucket "$bucket" >/dev/null
aws s3api put-public-access-block --bucket "$bucket" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

# 10. Очікування готовності MySQL RDS та отримання адреси
printf 'Очікування MySQL RDS…\n'
aws rds wait db-instance-available --db-instance-identifier "$name"
db_host=$(aws rds describe-db-instances --db-instance-identifier "$name" \
    --query 'DBInstances[0].Endpoint.Address' --output text)
[[ -n $db_host && $db_host != None ]] || die "RDS не повернув адресу MySQL."

# 11. Підготовка паролів і шаблону конфігурації сервісів
shop_password=$(openssl rand -hex 24)
warehouse_password=$(openssl rand -hex 24)
bank_password=$(openssl rand -hex 24)
backup_password=$(openssl rand -hex 24)

config() {
    printf 'DB_HOST=%s\nDB_PORT=3306\nDB_NAME=%s\nDB_USER=%s\nDB_PASSWORD=%s\nDB_CA=/etc/pki/tls/certs/db-lab6-rds-ca.pem\n' \
        "$db_host" "$1" "$1" "$2" > "$temp/$1.env"
}

# 12. Спільна функція запуску EC2 з конфігурацією із S3 та скриптом user data
launch() {
    local role=$1 sg=$2 port=$3 access_url
    shift 3
    aws s3 cp "$temp/$role.env" "s3://$bucket/bootstrap/$role.env" --only-show-errors || return
    access_url=$(aws s3 presign "s3://$bucket/bootstrap/$role.env" --expires-in 3600) || return
    {
        printf '#!/usr/bin/env bash\nROLE=%q\nPORT=%q\nREPO=%q\nCONFIG_URL=%q\n' \
            "$role" "$port" "$repo" "$access_url"
        cat ec2-bootstrap.sh
    } > "$temp/$role.user-data" || return
    aws ec2 run-instances --count 1 --instance-type t3.micro \
        --image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
        --subnet-id "${subnets[0]}" --security-group-ids "$sg" --associate-public-ip-address \
        --metadata-options 'HttpTokens=required,HttpEndpoint=enabled' \
        --user-data "file://$temp/$role.user-data" \
        --tag-specifications "[{\"ResourceType\":\"instance\",\"Tags\":[$deployment_tag,{\"Key\":\"Name\",\"Value\":\"$name-$role\"}]}]" \
        ${key_options[@]+"${key_options[@]}"} "$@" --query 'Instances[0].[InstanceId,PrivateIpAddress]' --output text
}

# 13. Підготовка конфігурацій Складу та Банку
config warehouse "$warehouse_password"
config bank "$bank_password"

# 14. Запуск EC2 Складу на порту 8081
warehouse=$(launch warehouse "$warehouse_sg" 8081)

# 15. Запуск EC2 Банку на порту 8082
bank=$(launch bank "$bank_sg" 8082)

# 16. Зчитування приватних адрес Складу та Банку
read -r warehouse_id warehouse_ip <<< "$warehouse"
read -r bank_id bank_ip <<< "$bank"

# 17. Налаштування та запуск EC2 Магазину на порту 8080
config shop "$shop_password"
{
    printf 'RECEIPTS_BUCKET=%s\nWAREHOUSE_URL=http://%s:8081\nBANK_URL=http://%s:8082\n' \
        "$bucket" "$warehouse_ip" "$bank_ip"
    printf 'ADMIN_PASSWORD=%s\nWAREHOUSE_PASSWORD=%s\nBANK_PASSWORD=%s\nBACKUP_PASSWORD=%s\n' \
        "$admin_password" "$warehouse_password" "$bank_password" "$backup_password"
} >> "$temp/shop.env"
shop=$(launch shop "$shop_sg" 8080 --iam-instance-profile Name=LabInstanceProfile)
read -r shop_id _ <<< "$shop"

# 18. Очікування запуску EC2 та отримання публічної IP-адреси Магазину
aws ec2 wait instance-running --instance-ids "$shop_id" "$warehouse_id" "$bank_id"
public_ip=$(aws ec2 describe-instances --instance-ids "$shop_id" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
[[ $public_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Магазин не отримав публічну IP-адресу."
url="http://$public_ip:8080"

# 19. Перевірка готовності API, видалення тимчасових конфігурацій із S3 і збереження адреси
printf 'Очікування сервісів на %s…\n' "$url"
for (( attempt=1; attempt<=72; attempt++ )); do
    if curl -fsS --connect-timeout 3 --max-time 5 "$url/health" >/dev/null 2>&1; then
        aws s3 rm "s3://$bucket/bootstrap/" --recursive --only-show-errors
        printf '%s\n' "$url" > .deploy/shop-url
        printf '%s\n' "$bucket" > .deploy/bucket
        printf 'Магазин: %s\nБакет: %s\n' "$url" "$bucket"
        exit 0
    fi
    sleep 5
done
die "Магазин не відповів. Інстанси: $shop_id $warehouse_id $bank_id."
