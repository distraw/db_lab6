#!/usr/bin/env bash
# 1. Налаштування Bash і регіону AWS
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""

# 2. Зчитування ідентифікатора розгортання та перевірка AWS-акаунта
if [[ ! -f .deploy/state ]]; then
    printf 'Файл .deploy/state відсутній. Для видалення потрібна папка, з якої запускали up.sh.\n'
    exit 1
fi
read -r owner name < .deploy/state
[[ $owner =~ ^[0-9]{12}$ && $name =~ ^db-lab6-[0-9a-f]{12}$ ]] ||
    { printf 'Некоректний файл .deploy/state.\n' >&2; exit 1; }
account=$(aws sts get-caller-identity --query Account --output text)
[[ $account == "$owner" ]] || { printf 'Розгортання належить іншому AWS-акаунту.\n' >&2; exit 1; }
bucket="$name-$account"
tag="Name=tag:LabDeployment,Values=$name"

# 3. Видалення EC2 Магазину, Складу та Банку
instance_ids=$(aws ec2 describe-instances --filters "$tag" \
    Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
    --query 'Reservations[].Instances[].InstanceId' --output text | tr '\n' ' ')
read -r -a instances <<< "$instance_ids"
if [[ -n $instance_ids ]]; then
    aws ec2 terminate-instances --instance-ids "${instances[@]}" >/dev/null
    aws ec2 wait instance-terminated --instance-ids "${instances[@]}"
fi

# 4. Видалення MySQL RDS без фінального знімка
if db_status=$(aws rds describe-db-instances --db-instance-identifier "$name" \
    --query 'DBInstances[0].DBInstanceStatus' --output text 2>&1); then
    if [[ $db_status != deleting ]]; then
        if [[ $db_status == creating ]]; then
            aws rds wait db-instance-available --db-instance-identifier "$name"
        fi
        aws rds delete-db-instance --db-instance-identifier "$name" \
            --skip-final-snapshot --delete-automated-backups >/dev/null
    fi
    aws rds wait db-instance-deleted --db-instance-identifier "$name"
elif [[ $db_status != *DBInstanceNotFound* ]]; then
    printf '%s\n' "$db_status" >&2
    exit 1
fi

# 5. Видалення групи підмереж RDS
if message=$(aws rds describe-db-subnet-groups --db-subnet-group-name "$name" 2>&1); then
    aws rds delete-db-subnet-group --db-subnet-group-name "$name"
elif [[ $message != *DBSubnetGroupNotFound* ]]; then
    printf '%s\n' "$message" >&2
    exit 1
fi

# 6. Видалення вмісту бакета S3 та самого бакета
if message=$(aws s3api head-bucket --bucket "$bucket" --expected-bucket-owner "$account" 2>&1); then
    aws s3 rm "s3://$bucket/" --recursive --only-show-errors
    aws s3api delete-bucket --bucket "$bucket" --expected-bucket-owner "$account"
elif [[ $message != *'(404)'* && $message != *NoSuchBucket* ]]; then
    printf '%s\n' "$message" >&2
    exit 1
fi

# 7. Видалення вхідних правил груп безпеки
group_ids=$(aws ec2 describe-security-groups --filters "$tag" \
    --query 'SecurityGroups[].GroupId' --output text | tr '\n' ' ')
read -r -a groups <<< "$group_ids"
for sg in ${groups[@]+"${groups[@]}"}; do
    rule_ids=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
        --query 'SecurityGroupRules[?IsEgress==`false`].SecurityGroupRuleId' --output text)
    read -r -a rules <<< "$rule_ids"
    if [[ -n $rule_ids ]]; then
        aws ec2 revoke-security-group-ingress --group-id "$sg" \
            --security-group-rule-ids "${rules[@]}" >/dev/null
    fi
done

# 8. Видалення груп безпеки після звільнення залежних ресурсів
delete_group() {
    local attempt message
    for (( attempt=1; attempt<=24; attempt++ )); do
        if message=$(aws ec2 delete-security-group --group-id "$1" 2>&1); then
            return 0
        fi
        [[ $message == *DependencyViolation* ]] || { printf '%s\n' "$message" >&2; return 1; }
        sleep 5
    done
    printf '%s\n' "$message" >&2
    return 1
}
for sg in ${groups[@]+"${groups[@]}"}; do
    delete_group "$sg"
done

# 9. Видалення локальних даних розгортання
rm -f .deploy/state .deploy/shop-url .deploy/bucket
rmdir .deploy
printf 'Ресурси розгортання %s видалено.\n' "$name"
