#!/usr/bin/env bash
# ==============================================================================
# AWS 收费资源批量清理脚本
# 支持：CloudFront/OAC/OAI、S3、EventBridge、SNS、SQS、Lambda、RDS、
#       VPC/Endpoint、IAM、Secrets Manager、KMS
# 支持 dry-run / force-delete，多区域
# 依赖：aws cli v2, jq
# 用法:
# ./aws_cleanup.sh [--dry-run | --force-delete] [-r region1,region2]
# ==============================================================================
set -euo pipefail

MODE="dry-run"
TARGET_REGIONS=""
FAIL_COUNT=0

log_info() { echo -e "\n\033[1;34m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
log_err()  { echo -e "\033[1;31m[ERROR]\033[0m $*"; }

filter_valid() {
    local item
    for item in "$@"; do
        [[ -z "$item" || "$item" == "None" || "$item" == "null" ]] && continue
        echo "$item"
    done
}

execute_or_print() {
    local desc="$1"
    shift
    if [[ "$MODE" == "dry-run" ]]; then
        echo "  [DRY-RUN] 发现资源: $desc"
        echo "            -> 命令: $*"
    else
        echo "  [DELETE] $desc"
        if ! "$@"; then
            log_warn "删除失败: $desc"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        fi
    fi
}

wait_for_resource() {
    local desc="$1"
    local cmd="$2"
    local expect_status="$3"
    local max_retry=20
    local sleep_sec=3
    local status=""
    log_info "等待 $desc 状态=$expect_status，最多等待 $((max_retry*sleep_sec))s"
    for ((i=0; i<max_retry; i=i+1)); do
        status=$(eval "$cmd" 2>/dev/null || true)
        if [[ "$status" == "$expect_status" ]]; then
            log_info "$desc 已到达目标状态 $expect_status"
            return 0
        fi
        sleep "$sleep_sec"
    done
    log_err "$desc 等待超时，当前状态: $status"
    return 1
}

pre_check() {
    log_info "前置校验：AWS 身份鉴权"
    if ! aws sts get-caller-identity >/dev/null 2>&1; then
        log_err "AWS 鉴权失败！请检查 ~/.aws/credentials / 环境变量 AWS_ACCESS_KEY_ID"
        exit 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_err "缺少依赖 jq，请先安装 jq"
        exit 1
    fi
    log_info "账号身份校验通过"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            MODE="dry-run"
            shift
            ;;
        --force-delete)
            MODE="delete"
            shift
            ;;
        -r|--region)
            if [[ $# -lt 2 ]]; then
                echo "用法: $0 [--dry-run|--force-delete] [-r region1,region2]"
                exit 1
            fi
            TARGET_REGIONS="$2"
            shift 2
            ;;
        -h|--help)
            echo "用法: $0 [--dry-run|--force-delete] [-r region1,region2]"
            exit 0
            ;;
        *)
            log_err "未知参数: $1"
            echo "用法: $0 [--dry-run|--force-delete] [-r region1,region2]"
            exit 1
            ;;
    esac
done

if [[ -n "$TARGET_REGIONS" ]]; then
    REGIONS=$(echo "$TARGET_REGIONS" | tr ',' ' ')
else
    REGIONS=$(aws ec2 describe-regions --query "Regions[].RegionName" --output text 2>/dev/null || true)
fi

# ==============================================================================
# 全局 CloudFront 清理（必须放在 S3 之前）
# ==============================================================================
cleanup_cloudfront() {
    log_info "=== 全局 CloudFront 清理 ==="

    local dist_ids
    dist_ids=$(aws cloudfront list-distributions \
        --query "DistributionList.Items[].Id" --output text 2>/dev/null || true)

    for dist_id in $(filter_valid $dist_ids); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: CloudFront Distribution: $dist_id"
            echo "            -> 步骤: Enabled=false -> wait deployed -> delete-distribution"
            continue
        fi

        log_info "处理 CloudFront Distribution: $dist_id"
        local cfg_json etag enabled tmp_cfg
        tmp_cfg="/tmp/cf-${dist_id}-disabled.json"

        cfg_json=$(aws cloudfront get-distribution-config --id "$dist_id" --output json 2>/dev/null || true)
        if [[ -z "$cfg_json" || "$cfg_json" == "None" ]]; then
            log_warn "无法获取 CloudFront $dist_id 配置"
            FAIL_COUNT=$((FAIL_COUNT + 1))
            continue
        fi

        etag=$(echo "$cfg_json" | jq -r '.ETag' 2>/dev/null || true)
        enabled=$(echo "$cfg_json" | jq -r '.DistributionConfig.Enabled' 2>/dev/null || true)

        if [[ "$enabled" == "true" ]]; then
            log_info "CloudFront $dist_id 当前 Enabled=true，先禁用..."
            echo "$cfg_json" | jq '.DistributionConfig | .Enabled = false' > "$tmp_cfg"

            if ! aws cloudfront update-distribution \
                --id "$dist_id" \
                --distribution-config "file://${tmp_cfg}" \
                --if-match "$etag" >/dev/null; then
                log_warn "禁用 CloudFront $dist_id 失败"
                FAIL_COUNT=$((FAIL_COUNT + 1))
                rm -f "$tmp_cfg"
                continue
            fi

            if ! aws cloudfront wait distribution-deployed --id "$dist_id"; then
                log_warn "等待 CloudFront $dist_id 部署超时"
                FAIL_COUNT=$((FAIL_COUNT + 1))
                rm -f "$tmp_cfg"
                continue
            fi
        fi

        etag=$(aws cloudfront get-distribution --id "$dist_id" \
            --query 'ETag' --output text 2>/dev/null || true)

        if [[ -n "$etag" && "$etag" != "None" && "$etag" != "null" ]]; then
            if ! aws cloudfront delete-distribution --id "$dist_id" --if-match "$etag"; then
                log_warn "删除 CloudFront Distribution $dist_id 失败"
                FAIL_COUNT=$((FAIL_COUNT + 1))
            fi
        else
            log_warn "无法获取 CloudFront $dist_id 的 ETag，跳过删除"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        fi

        rm -f "$tmp_cfg"
    done

    local oac_ids
    oac_ids=$(aws cloudfront list-origin-access-controls \
        --query "OriginAccessControlList.Items[].Id" --output text 2>/dev/null || true)

    for oac_id in $(filter_valid $oac_ids); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: CloudFront OAC: $oac_id"
            echo "            -> 命令: aws cloudfront delete-origin-access-control --id $oac_id --if-match <ETag>"
            continue
        fi

        local oac_etag
        oac_etag=$(aws cloudfront get-origin-access-control --id "$oac_id" \
            --query 'ETag' --output text 2>/dev/null || true)

        if [[ -n "$oac_etag" && "$oac_etag" != "None" ]]; then
            execute_or_print "CloudFront OAC: $oac_id" \
                aws cloudfront delete-origin-access-control --id "$oac_id" --if-match "$oac_etag"
        else
            log_warn "无法获取 OAC $oac_id 的 ETag，跳过"
        fi
    done

    local oai_ids
    oai_ids=$(aws cloudfront list-cloud-front-origin-access-identities \
        --query "CloudFrontOriginAccessIdentityList.Items[].Id" --output text 2>/dev/null || true)

    for oai_id in $(filter_valid $oai_ids); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: CloudFront OAI: $oai_id"
            echo "            -> 命令: aws cloudfront delete-cloud-front-origin-access-identity --id $oai_id --if-match <ETag>"
            continue
        fi

        local oai_etag
        oai_etag=$(aws cloudfront get-cloud-front-origin-access-identity --id "$oai_id" \
            --query 'ETag' --output text 2>/dev/null || true)

        if [[ -n "$oai_etag" && "$oai_etag" != "None" ]]; then
            execute_or_print "CloudFront OAI: $oai_id" \
                aws cloudfront delete-cloud-front-origin-access-identity --id "$oai_id" --if-match "$oai_etag"
        else
            log_warn "无法获取 OAI $oai_id 的 ETag，跳过"
        fi
    done
}

# ==============================================================================
# 全局 S3 清理
# ==============================================================================
# ==============================================================================
# 全局 S3 清理
# ==============================================================================
cleanup_s3() {
    log_info "=== 全局 S3 存储桶清理 ==="
    local all_buckets
    all_buckets=$(aws s3api list-buckets --query "Buckets[].Name" --output text 2>/dev/null || true)

    for bucket in $(filter_valid $all_buckets); do
        local bucket_region
        bucket_region=$(aws s3api get-bucket-location --bucket "$bucket" --output text 2>/dev/null || true)
        if [[ -z "$bucket_region" || "$bucket_region" == "None" ]]; then
            bucket_region="us-east-1"
        fi

        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: S3桶[$bucket]，区域:$bucket_region"
            echo "            -> 步骤: 删除 replication 配置（如有）-> 清空 Versions/DeleteMarkers -> aws s3 rb --force"
            continue
        fi

        # 1) 若桶有 CRR/SRR 复制配置，先删除，避免删桶时被引用阻塞
        local repl_cfg
        repl_cfg=$(aws s3api get-bucket-replication \
            --bucket "$bucket" \
            --region "$bucket_region" 2>/dev/null || true)
        if [[ -n "$repl_cfg" && "$repl_cfg" != "None" ]]; then
            log_info "删除 S3[$bucket] replication 配置"
            aws s3api delete-bucket-replication \
                --bucket "$bucket" \
                --region "$bucket_region" >/dev/null 2>&1 \
                || log_warn "删除 S3[$bucket] replication 配置失败"
        fi

        # 2) 清空版本化桶：Versions + DeleteMarkers
        log_info "清空版本化桶 $bucket"
        local ver_json
        ver_json=$(aws s3api list-object-versions \
            --bucket "$bucket" \
            --region "$bucket_region" \
            --output json 2>/dev/null || true)

        if [[ -n "$ver_json" ]]; then
            local versions_arr
            versions_arr=$(echo "$ver_json" | jq -c '.Versions[]? | {Key:.Key,VersionId:.VersionId}' | jq -s '.' 2>/dev/null || echo '[]')
            if [[ "$versions_arr" != "[]" && -n "$versions_arr" ]]; then
                aws s3api delete-objects \
                    --bucket "$bucket" \
                    --region "$bucket_region" \
                    --delete "{\"Objects\": $versions_arr}" >/dev/null 2>&1 \
                    || log_warn "删除 S3[$bucket] Versions 失败"
            fi

            local markers_arr
            markers_arr=$(echo "$ver_json" | jq -c '.DeleteMarkers[]? | {Key:.Key,VersionId:.VersionId}' | jq -s '.' 2>/dev/null || echo '[]')
            if [[ "$markers_arr" != "[]" && -n "$markers_arr" ]]; then
                aws s3api delete-objects \
                    --bucket "$bucket" \
                    --region "$bucket_region" \
                    --delete "{\"Objects\": $markers_arr}" >/dev/null 2>&1 \
                    || log_warn "删除 S3[$bucket] DeleteMarkers 失败"
            fi
        fi

        # 3) 删除桶本身（--force 会兜底删非版本化对象）
        execute_or_print "S3桶[$bucket]，区域:$bucket_region" aws s3 rb "s3://$bucket" --force
    done
}

# ==============================================================================
# 全局 IAM 清理
# ==============================================================================
cleanup_iam() {
    log_info "=== 全局 IAM 清理 ==="

    # ------------------------------------------------------------------
    # 1. 删除非服务关联角色
    #    排除：
    #      - /aws-service-role/、/service-role/ 下的服务关联角色
    #      - AWSServiceRole*、AWSReservedSSO_*、OrganizationAccountAccessRole、aws-*
    # ------------------------------------------------------------------
    local roles
    roles=$(aws iam list-roles --output json 2>/dev/null | jq -r '
        .Roles[]?
        | select(((.Path // "") | contains("/aws-service-role/")) | not)
        | select(((.Path // "") | contains("/service-role/")) | not)
        | select(.RoleName | startswith("AWSServiceRole") | not)
        | select(.RoleName | startswith("AWSReservedSSO_") | not)
        | select(.RoleName | startswith("OrganizationAccountAccessRole") | not)
        | select(.RoleName | startswith("aws-") | not)
        | .RoleName
    ' 2>/dev/null || true)

    for role in $(filter_valid $roles); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: IAM Role: $role"
            echo "            -> 步骤: 移除权限边界 -> detach 托管策略 -> 删内联策略 -> 移除实例配置文件 -> delete-role"
            continue
        fi

        log_info "清理 IAM Role: $role"

        # 0) 移除权限边界（Lab 12 场景；带边界的角色不能直接 delete-role）
        local boundary_arn
        boundary_arn=$(aws iam get-role --role-name "$role" \
            --query 'Role.PermissionsBoundary.PermissionsBoundaryArn' \
            --output text 2>/dev/null || true)
        if [[ -n "$boundary_arn" && "$boundary_arn" != "None" ]]; then
            log_info "移除角色权限边界: $role -> $boundary_arn"
            aws iam delete-role-permissions-boundary \
                --role-name "$role" >/dev/null 2>&1 \
                || log_warn "移除角色权限边界失败: $role"
        fi

        # 1) detach 托管策略
        local attached
        attached=$(aws iam list-attached-role-policies --role-name "$role" \
            --query "AttachedPolicies[].PolicyArn" --output text 2>/dev/null || true)
        for arn in $(filter_valid $attached); do
            aws iam detach-role-policy \
                --role-name "$role" \
                --policy-arn "$arn" >/dev/null 2>&1 || true
        done

        # 2) 删除内联策略
        local inline
        inline=$(aws iam list-role-policies --role-name "$role" \
            --query "PolicyNames[]" --output text 2>/dev/null || true)
        for pn in $(filter_valid $inline); do
            aws iam delete-role-policy \
                --role-name "$role" \
                --policy-name "$pn" >/dev/null 2>&1 || true
        done

        # 3) 移除实例配置文件
        local ips
        ips=$(aws iam list-instance-profiles-for-role --role-name "$role" \
            --query "InstanceProfiles[].InstanceProfileName" --output text 2>/dev/null || true)
        for ip in $(filter_valid $ips); do
            aws iam remove-role-from-instance-profile \
                --instance-profile-name "$ip" \
                --role-name "$role" >/dev/null 2>&1 || true
            aws iam delete-instance-profile \
                --instance-profile-name "$ip" >/dev/null 2>&1 || true
        done

        # 4) 删除角色（忽略受保护/已不存在）
        if ! aws iam delete-role --role-name "$role" 2>/tmp/iam_delete_err; then
            if grep -qE "UnmodifiableEntity|NoSuchEntity" /tmp/iam_delete_err; then
                log_warn "跳过受保护/已不存在的 IAM Role: $role"
            else
                log_warn "删除失败: IAM Role: $role"
                FAIL_COUNT=$((FAIL_COUNT + 1))
            fi
        fi
    done

    # ------------------------------------------------------------------
    # 2. 删除本地策略（Scope=Local）
    #    删除前先解除 user / group / role 绑定
    #    这样能覆盖 Lab 12 里挂在 dev-alice 上的 saa-lab12-alice-assume 等策略
    # ------------------------------------------------------------------
    local policies
    policies=$(aws iam list-policies --scope Local --output json 2>/dev/null \
        | jq -r '.Policies[]?.Arn' 2>/dev/null || true)

    for arn in $(filter_valid $policies); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: IAM Local Policy: $arn"
            echo "            -> 步骤: detach user/group/role -> delete-policy"
            continue
        fi

        local entities
        entities=$(aws iam list-entities-for-policy \
            --policy-arn "$arn" \
            --output json 2>/dev/null || true)

        local users groups rps
        users=$(echo "$entities" | jq -r '.PolicyUsers[]?.UserName' 2>/dev/null || true)
        groups=$(echo "$entities" | jq -r '.PolicyGroups[]?.GroupName' 2>/dev/null || true)
        rps=$(echo "$entities" | jq -r '.PolicyRoles[]?.RoleName' 2>/dev/null || true)

        # 解除 user 绑定（Lab 12 dev-alice 场景）
        for u in $(filter_valid $users); do
            aws iam detach-user-policy \
                --user-name "$u" \
                --policy-arn "$arn" >/dev/null 2>&1 \
                || log_warn "解绑 user 策略失败: $u / $arn"
        done

        # 解除 group 绑定
        for g in $(filter_valid $groups); do
            aws iam detach-group-policy \
                --group-name "$g" \
                --policy-arn "$arn" >/dev/null 2>&1 \
                || log_warn "解绑 group 策略失败: $g / $arn"
        done

        # 解除 role 绑定（大多数已随角色删除，这里兜底）
        for r in $(filter_valid $rps); do
            aws iam detach-role-policy \
                --role-name "$r" \
                --policy-arn "$arn" >/dev/null 2>&1 \
                || log_warn "解绑 role 策略失败: $r / $arn"
        done

        # 现在可以删策略
        execute_or_print "IAM Local Policy: $arn" aws iam delete-policy --policy-arn "$arn"
    done
}

# ==============================================================================
# 单区域清理
# ==============================================================================
cleanup_region() {
    local region="$1"
    log_info "==================== 区域: $region ===================="

    # 1. ASG
    local asgs
    asgs=$(aws autoscaling describe-auto-scaling-groups --region "$region" --query "AutoScalingGroups[].AutoScalingGroupName" --output text 2>/dev/null || true)
    for asg in $(filter_valid $asgs); do
        execute_or_print "ASG: $asg" aws autoscaling delete-auto-scaling-group --region "$region" --auto-scaling-group-name "$asg" --force-delete
    done

    # 2. ALB / NLB
    local lbs
    lbs=$(aws elbv2 describe-load-balancers --region "$region" --query "LoadBalancers[].LoadBalancerArn" --output text 2>/dev/null || true)
    for lb in $(filter_valid $lbs); do
        execute_or_print "负载均衡器: $lb" aws elbv2 delete-load-balancer --region "$region" --load-balancer-arn "$lb"
        if [[ "$MODE" == "delete" ]]; then
            aws elbv2 wait load-balancer-deleted --region "$region" --load-balancer-arns "$lb" >/dev/null 2>&1 || true
        fi
    done

    # 3. Target Group
    local tgs
    tgs=$(aws elbv2 describe-target-groups --region "$region" --query "TargetGroups[].TargetGroupArn" --output text 2>/dev/null || true)
    for tg in $(filter_valid $tgs); do
        execute_or_print "TargetGroup: $tg" aws elbv2 delete-target-group --region "$region" --target-group-arn "$tg"
    done

    # 4. RDS
    local rds_replicas
    rds_replicas=$(aws rds describe-db-instances --region "$region" \
        --query "DBInstances[?ReadReplicaSourceDBInstanceIdentifier!=null].DBInstanceIdentifier" --output text 2>/dev/null || true)

    for db in $(filter_valid $rds_replicas); do
        execute_or_print "RDS只读副本: $db" \
            aws rds delete-db-instance --region "$region" --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups
        if [[ "$MODE" == "delete" ]]; then
            aws rds wait db-instance-deleted --region "$region" --db-instance-identifier "$db" || true
        fi
    done

    local rds_instances
    rds_instances=$(aws rds describe-db-instances --region "$region" \
        --query "DBInstances[?ReadReplicaSourceDBInstanceIdentifier==null].DBInstanceIdentifier" --output text 2>/dev/null || true)

    for db in $(filter_valid $rds_instances); do
        execute_or_print "RDS实例: $db" \
            aws rds delete-db-instance --region "$region" --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups
        if [[ "$MODE" == "delete" ]]; then
            aws rds wait db-instance-deleted --region "$region" --db-instance-identifier "$db" || true
        fi
    done

    # 4.1 RDS DB Subnet Group
    local rds_dsgs
    rds_dsgs=$(aws rds describe-db-subnet-groups --region "$region" \
        --query "DBSubnetGroups[?DBSubnetGroupName!='default'].DBSubnetGroupName" --output text 2>/dev/null || true)
    for dsg in $(filter_valid $rds_dsgs); do
        execute_or_print "RDS子网组: $dsg" \
            aws rds delete-db-subnet-group --region "$region" --db-subnet-group-name "$dsg"
    done

    # 5. ElastiCache
    local cache_clusters
    cache_clusters=$(aws elasticache describe-cache-clusters --region "$region" --query "CacheClusters[].CacheClusterId" --output text 2>/dev/null || true)
    for cluster in $(filter_valid $cache_clusters); do
        execute_or_print "ElastiCache集群: $cluster" aws elasticache delete-cache-cluster --region "$region" --cache-cluster-id "$cluster"
    done

    # 6. EventBridge
    log_info "清理 EventBridge ($region)"

    local default_rules
    default_rules=$(aws events list-rules --region "$region" --event-bus-name default --output json 2>/dev/null \
        | jq -r '.Rules[]? | select(.ManagedBy == null or .ManagedBy == "") | .Name' 2>/dev/null || true)
    for rule in $(filter_valid $default_rules); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: EventBridge Rule (default): $rule"
            echo "            -> 步骤: remove-targets -> delete-rule"
            continue
        fi

        local target_ids
        target_ids=$(aws events list-targets-by-rule --region "$region" --rule "$rule" --event-bus-name default \
            --query "Targets[].Id" --output text 2>/dev/null || true)
        if [[ -n "$target_ids" && "$target_ids" != "None" ]]; then
            aws events remove-targets --region "$region" --rule "$rule" --event-bus-name default --ids $target_ids >/dev/null 2>&1 || true
        fi

        execute_or_print "EventBridge Rule (default): $rule" \
            aws events delete-rule --region "$region" --name "$rule" --event-bus-name default --force
    done

    local buses
    buses=$(aws events list-event-buses --region "$region" --output json 2>/dev/null \
        | jq -r '.EventBuses[]? | select(.Name != "default") | .Name' 2>/dev/null || true)
    for bus in $(filter_valid $buses); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: EventBridge Event Bus: $bus"
        fi

        local rules
        rules=$(aws events list-rules --region "$region" --event-bus-name "$bus" --output json 2>/dev/null \
            | jq -r '.Rules[]? | .Name' 2>/dev/null || true)

        for rule in $(filter_valid $rules); do
            if [[ "$MODE" == "dry-run" ]]; then
                echo "  [DRY-RUN] 发现资源: EventBridge Rule: $bus/$rule"
                echo "            -> 步骤: remove-targets -> delete-rule"
                continue
            fi

            local target_ids
            target_ids=$(aws events list-targets-by-rule --region "$region" --rule "$rule" --event-bus-name "$bus" \
                --query "Targets[].Id" --output text 2>/dev/null || true)
            if [[ -n "$target_ids" && "$target_ids" != "None" ]]; then
                aws events remove-targets --region "$region" --rule "$rule" --event-bus-name "$bus" --ids $target_ids >/dev/null 2>&1 || true
            fi

            execute_or_print "EventBridge Rule: $bus/$rule" \
                aws events delete-rule --region "$region" --name "$rule" --event-bus-name "$bus" --force
        done

        execute_or_print "EventBridge Event Bus: $bus" \
            aws events delete-event-bus --region "$region" --name "$bus"
    done

    local archives
    archives=$(aws events list-archives --region "$region" --query "Archives[].ArchiveName" --output text 2>/dev/null || true)
    for a in $(filter_valid $archives); do
        execute_or_print "EventBridge Archive: $a" aws events delete-archive --region "$region" --archive-name "$a"
    done

    local api_dests
    api_dests=$(aws events list-api-destinations --region "$region" --query "ApiDestinations[].Name" --output text 2>/dev/null || true)
    for d in $(filter_valid $api_dests); do
        execute_or_print "EventBridge API Destination: $d" aws events delete-api-destination --region "$region" --name "$d"
    done

    local connections
    connections=$(aws events list-connections --region "$region" --query "Connections[].Name" --output text 2>/dev/null || true)
    for c in $(filter_valid $connections); do
        execute_or_print "EventBridge Connection: $c" aws events delete-connection --region "$region" --name "$c"
    done

    # 7. SNS
    log_info "清理 SNS ($region)"
    local topics
    topics=$(aws sns list-topics --region "$region" --query "Topics[].TopicArn" --output text 2>/dev/null || true)
    for topic_arn in $(filter_valid $topics); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: SNS Topic: $topic_arn"
            echo "            -> 步骤: unsubscribe all -> delete-topic"
            continue
        fi

        local subs
        subs=$(aws sns list-subscriptions-by-topic --region "$region" --topic-arn "$topic_arn" \
            --query "Subscriptions[].SubscriptionArn" --output text 2>/dev/null || true)
        for sub in $(filter_valid $subs); do
            if [[ "$sub" == "PendingConfirmation" || "$sub" == "None" ]]; then
                continue
            fi
            aws sns unsubscribe --region "$region" --subscription-arn "$sub" >/dev/null 2>&1 || true
        done

        execute_or_print "SNS Topic: $topic_arn" \
            aws sns delete-topic --region "$region" --topic-arn "$topic_arn"
    done

    # 8. Lambda
    local esms
    esms=$(aws lambda list-event-source-mappings --region "$region" \
        --query "EventSourceMappings[].UUID" --output text 2>/dev/null || true)
    for esm in $(filter_valid $esms); do
        execute_or_print "Lambda Event Source Mapping: $esm" \
            aws lambda delete-event-source-mapping --region "$region" --uuid "$esm"
    done

    local lambdas
    lambdas=$(aws lambda list-functions --region "$region" --query "Functions[].FunctionName" --output text 2>/dev/null || true)
    for fn in $(filter_valid $lambdas); do
        execute_or_print "Lambda函数: $fn" aws lambda delete-function --region "$region" --function-name "$fn"
    done

    # 8.1 Secrets Manager
    log_info "清理 Secrets Manager ($region)"
    local secrets
    secrets=$(aws secretsmanager list-secrets --region "$region" --output json 2>/dev/null \
        | jq -r '.SecretList[]?.ARN' 2>/dev/null || true)
    for secret_arn in $(filter_valid $secrets); do
        execute_or_print "Secrets Manager: $secret_arn" \
            aws secretsmanager delete-secret --region "$region" --secret-id "$secret_arn" --force-delete-without-recovery
    done

    # 9. SQS
    local queues
    queues=$(aws sqs list-queues --region "$region" --query "QueueUrls[]" --output text 2>/dev/null || true)
    for q in $(filter_valid $queues); do
        execute_or_print "SQS队列: $q" aws sqs delete-queue --region "$region" --queue-url "$q"
    done

    # 10. DynamoDB
    local tables
    tables=$(aws dynamodb list-tables --region "$region" --query "TableNames[]" --output text 2>/dev/null || true)
    for t in $(filter_valid $tables); do
        execute_or_print "DynamoDB表: $t" aws dynamodb delete-table --region "$region" --table-name "$t"
    done

    # 11. CloudWatch Logs
    local log_groups
    log_groups=$(aws logs describe-log-groups --region "$region" --query "logGroups[].logGroupName" --output text 2>/dev/null || true)
    for lg in $(filter_valid $log_groups); do
        execute_or_print "CloudWatch日志组: $lg" aws logs delete-log-group --region "$region" --log-group-name "$lg"
    done

    # 12. Launch Template
    local lts
    lts=$(aws ec2 describe-launch-templates --region "$region" --query "LaunchTemplates[].LaunchTemplateId" --output text 2>/dev/null || true)
    for lt in $(filter_valid $lts); do
        execute_or_print "启动模板: $lt" aws ec2 delete-launch-template --region "$region" --launch-template-id "$lt"
    done

    # 13. EC2
    local ec2_ids
    ec2_ids=$(aws ec2 describe-instances --region "$region" \
        --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text 2>/dev/null || true)
    ec2_ids=$(filter_valid $ec2_ids)
    if [[ -n "$ec2_ids" ]]; then
        execute_or_print "EC2实例: $ec2_ids" aws ec2 terminate-instances --region "$region" --instance-ids $ec2_ids
        if [[ "$MODE" == "delete" ]]; then
            aws ec2 wait instance-terminated --region "$region" --instance-ids $ec2_ids || true
            sleep 5
        fi
    fi

    # 14. EBS 可用卷
    local volumes
    volumes=$(aws ec2 describe-volumes --region "$region" --filters "Name=status,Values=available" --query "Volumes[].VolumeId" --output text 2>/dev/null || true)
    for vol in $(filter_valid $volumes); do
        execute_or_print "未挂载EBS卷: $vol" aws ec2 delete-volume --region "$region" --volume-id "$vol"
    done

    # 14.5 取消注册自有 AMI（否则底层快照删不掉）
    local own_amis
    own_amis=$(aws ec2 describe-images --region "$region" --owners self \
        --query "Images[].ImageId" --output text 2>/dev/null || true)
    for ami in $(filter_valid $own_amis); do
        execute_or_print "自有AMI: $ami" \
            aws ec2 deregister-image --region "$region" --image-id "$ami"
    done

    if [[ "$MODE" == "delete" && -n "$(filter_valid $own_amis)" ]]; then
        sleep 5
    fi

    # 15. EBS 快照
    local snaps
    snaps=$(aws ec2 describe-snapshots --region "$region" --owner-ids self --query "Snapshots[].SnapshotId" --output text 2>/dev/null || true)
    for snap in $(filter_valid $snaps); do
        execute_or_print "EBS快照: $snap" aws ec2 delete-snapshot --region "$region" --snapshot-id "$snap"
    done

    # 16. 所有 VPC Endpoint（Interface + Gateway + GWLB），并等待删除完成释放 ENI
    log_info "清理 VPC Endpoints ($region)"
    local vpce_ids
    vpce_ids=$(aws ec2 describe-vpc-endpoints --region "$region" \
        --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" --output text 2>/dev/null || true)
    for vpce in $(filter_valid $vpce_ids); do
        execute_or_print "VPC端点: $vpce" \
            aws ec2 delete-vpc-endpoints --region "$region" --vpc-endpoint-ids "$vpce"
    done

    if [[ "$MODE" == "delete" ]]; then
        log_info "等待 VPC Endpoints 删除完成..."
        local vpce_waiting=1
        for ((i=0; i<40; i=i+1)); do
            local remain_vpces
            remain_vpces=$(aws ec2 describe-vpc-endpoints --region "$region" \
                --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" --output text 2>/dev/null || true)
            if [[ -z "$(filter_valid $remain_vpces)" ]]; then
                vpce_waiting=0
                break
            fi
            sleep 5
        done
        if [[ "$vpce_waiting" -eq 1 ]]; then
            log_warn "VPC Endpoints 仍有未删除项，可能影响后续 ENI/SG/子网删除"
        fi
    fi

    # 17. NAT Gateway
    local nat_gws
    nat_gws=$(aws ec2 describe-nat-gateways --region "$region" \
        --filter "Name=state,Values=available,pending" --query "NatGateways[].NatGatewayId" --output text 2>/dev/null || true)
    for ngw in $(filter_valid $nat_gws); do
        execute_or_print "NAT网关: $ngw" aws ec2 delete-nat-gateway --region "$region" --nat-gateway-id "$ngw"
        if [[ "$MODE" == "delete" ]]; then
            wait_for_resource "NAT网关 $ngw" \
                "aws ec2 describe-nat-gateways --region $region --nat-gateway-ids $ngw --query 'NatGateways[].State' --output text" \
                "deleted" || true
        fi
    done

    # 18. EIP
    local eips
    eips=$(aws ec2 describe-addresses --region "$region" --query "Addresses[].AllocationId" --output text 2>/dev/null || true)
    for eip in $(filter_valid $eips); do
        execute_or_print "弹性EIP: $eip" aws ec2 release-address --region "$region" --allocation-id "$eip"
    done

    # 18.1 清理残留的 available ENI（Lambda/Endpoint 删除后可能延迟释放）
    local avail_enis
    avail_enis=$(aws ec2 describe-network-interfaces --region "$region" \
        --filters "Name=status,Values=available" \
        --query "NetworkInterfaces[].NetworkInterfaceId" --output text 2>/dev/null || true)
    for eni in $(filter_valid $avail_enis); do
        execute_or_print "可用ENI: $eni" \
            aws ec2 delete-network-interface --region "$region" --network-interface-id "$eni"
    done

    # 19. 安全组（多轮重试，处理 SG 相互引用和 ENI 延迟释放）
    if [[ "$MODE" == "delete" ]]; then
        log_info "清理安全组 ($region)..."
        for ((round=1; round<=6; round=round+1)); do
            local sgs_round
            sgs_round=$(aws ec2 describe-security-groups --region "$region" \
                --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null || true)
            if [[ -z "$(filter_valid $sgs_round)" ]]; then
                break
            fi
            for sg in $(filter_valid $sgs_round); do
                aws ec2 delete-security-group --region "$region" --group-id "$sg" >/dev/null 2>&1 || true
            done
            sleep 5
        done

        local sgs_remain
        sgs_remain=$(aws ec2 describe-security-groups --region "$region" \
            --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null || true)
        for sg in $(filter_valid $sgs_remain); do
            log_warn "安全组仍残留，可能被其他资源引用: $sg"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        done
    else
        local sgs
        sgs=$(aws ec2 describe-security-groups --region "$region" \
            --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null || true)
        for sg in $(filter_valid $sgs); do
            execute_or_print "安全组: $sg" aws ec2 delete-security-group --region "$region" --group-id "$sg"
        done
    fi

    # 20. 子网
    local subnets
    subnets=$(aws ec2 describe-subnets --region "$region" --query "Subnets[].SubnetId" --output text 2>/dev/null || true)
    for subnet in $(filter_valid $subnets); do
        execute_or_print "子网: $subnet" aws ec2 delete-subnet --region "$region" --subnet-id "$subnet"
    done

    # 21. 删除 VPC 前清自定义路由表 / IGW / 非默认 NACL
    local rts
    rts=$(aws ec2 describe-route-tables --region "$region" \
        --query "RouteTables[?length(Associations[?Main==\`true\`])==\`0\`].RouteTableId" --output text 2>/dev/null || true)
    for rt in $(filter_valid $rts); do
        execute_or_print "自定义路由表: $rt" aws ec2 delete-route-table --region "$region" --route-table-id "$rt"
    done

    local igws
    igws=$(aws ec2 describe-internet-gateways --region "$region" \
        --query "InternetGateways[].InternetGatewayId" --output text 2>/dev/null || true)
    for igw in $(filter_valid $igws); do
        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: Internet Gateway: $igw"
            echo "            -> 步骤: detach-internet-gateway -> delete-internet-gateway"
            continue
        fi

        local attached_vpcs
        attached_vpcs=$(aws ec2 describe-internet-gateways --region "$region" --internet-gateway-ids "$igw" \
            --query "InternetGateways[0].Attachments[].VpcId" --output text 2>/dev/null || true)

        for vpc_id in $(filter_valid $attached_vpcs); do
            aws ec2 detach-internet-gateway --region "$region" --internet-gateway-id "$igw" --vpc-id "$vpc_id" || true
        done

        execute_or_print "Internet Gateway: $igw" aws ec2 delete-internet-gateway --region "$region" --internet-gateway-id "$igw"
    done

    local nacls
    nacls=$(aws ec2 describe-network-acls --region "$region" \
        --query "NetworkAcls[?IsDefault==\`false\`].NetworkAclId" --output text 2>/dev/null || true)
    for nacl in $(filter_valid $nacls); do
        execute_or_print "网络ACL: $nacl" aws ec2 delete-network-acl --region "$region" --network-acl-id "$nacl"
    done

    # 22. 非默认 VPC
    local vpcs
    vpcs=$(aws ec2 describe-vpcs --region "$region" \
        --query 'Vpcs[?IsDefault==`false`].VpcId' --output text 2>/dev/null || true)
    for vpc in $(filter_valid $vpcs); do
        execute_or_print "VPC: $vpc" aws ec2 delete-vpc --region "$region" --vpc-id "$vpc"
    done

    # 23. KMS（区域末尾：先删自定义别名，再计划删除客户托管密钥）
    log_info "清理 KMS ($region)"

    local kms_aliases
    kms_aliases=$(aws kms list-aliases --region "$region" --output json 2>/dev/null \
        | jq -r '.Aliases[]? | select((.AliasName // "") | startswith("alias/aws/") | not) | .AliasName' 2>/dev/null || true)
    for alias in $(filter_valid $kms_aliases); do
        execute_or_print "KMS Alias: $alias" \
            aws kms delete-alias --region "$region" --alias-name "$alias"
    done

    local kms_keys
    kms_keys=$(aws kms list-keys --region "$region" --query "Keys[].KeyId" --output text 2>/dev/null || true)
    for key_id in $(filter_valid $kms_keys); do
        local key_manager key_state
        key_manager=$(aws kms describe-key --region "$region" --key-id "$key_id" \
            --query 'KeyMetadata.KeyManager' --output text 2>/dev/null || true)
        key_state=$(aws kms describe-key --region "$region" --key-id "$key_id" \
            --query 'KeyMetadata.KeyState' --output text 2>/dev/null || true)

        if [[ "$key_manager" != "CUSTOMER" ]]; then
            continue
        fi
        if [[ "$key_state" == "PendingDeletion" ]]; then
            continue
        fi

        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: KMS Key: $key_id"
            echo "            -> 命令: aws kms schedule-key-deletion --region $region --key-id $key_id --pending-window-in-days 7"
        else
            execute_or_print "KMS Key: $key_id" \
                aws kms schedule-key-deletion --region "$region" --key-id "$key_id" --pending-window-in-days 7
        fi
    done
}

pre_check
log_info "开始执行 AWS 资源清理，模式: $MODE"
log_info "扫描区域: $REGIONS"

# 全局服务
cleanup_cloudfront
cleanup_s3

for region in $REGIONS; do
    cleanup_region "$region"
done

# IAM 放在区域循环之后，避免角色仍被函数/实例引用
cleanup_iam

log_info "脚本执行完毕。"
if [[ "$MODE" == "dry-run" ]]; then
    echo -e "\n\033[1;33m【提示】当前是 DRY-RUN，没有任何资源被删除！\033[0m"
    echo -e "\033[1;33m确认无误后执行：$0 --force-delete -r <region1,region2>\033[0m"
else
    if [[ "$FAIL_COUNT" -gt 0 ]]; then
        log_warn "真实删除模式执行完成，但有 $FAIL_COUNT 个资源删除失败，建议登录 AWS 控制台核对残留资源！"
    else
        log_warn "真实删除模式执行完成，无删除失败记录，仍建议登录 AWS 控制台核对残留资源！"
    fi
fi