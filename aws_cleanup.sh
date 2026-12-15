#!/usr/bin/env bash
# ==============================================================================
# AWS 收费资源批量清理脚本（修复增强版）
# 支持 dry-run / force-delete，多区域，调整合理删除顺序
# 依赖：aws cli v2, jq
# 用法:
# ./aws_cleanup.sh [--dry-run | --force-delete] [-r region1,region2]
# 默认 dry-run，不指定region则扫描所有可用区域
# ==============================================================================
set -euo pipefail

MODE="dry-run"
TARGET_REGIONS=""
FAIL_COUNT=0

# 彩色日志
log_info() { echo -e "\n\033[1;34m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
log_err()  { echo -e "\033[1;31m[ERROR]\033[0m $*"; }

# 安全过滤：去掉空、None、null
filter_valid() {
    local item
    for item in "$@"; do
        [[ -z "$item" || "$item" == "None" || "$item" == "null" ]] && continue
        echo "$item"
    done
}

# 执行或者只打印（dry-run）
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

# 等待工具：等待资源状态变成目标状态（异步资源用）
wait_for_resource() {
    local desc="$1"
    local cmd="$2"
    local expect_status="$3"
    local max_retry=20
    local sleep_sec=3
    local status=""
    log_info "等待 $desc 状态=$expect_status，最多等待 $((max_retry*sleep_sec))s"
    for ((i=0; i<max_retry; i=$((i+1))));do
        status=$(eval "$cmd" 2>/dev/null || true)
        if [[ "$status" == "$expect_status" ]];then
            log_info "$desc 已到达目标状态 $expect_status"
            return 0
        fi
        sleep "$sleep_sec"
    done
    log_err "$desc 等待超时，当前状态: $status"
    return 1
}

# 校验前置条件
pre_check() {
    log_info "前置校验：AWS 身份鉴权"
    if ! aws sts get-caller-identity >/dev/null 2>&1;then
        log_err "AWS 鉴权失败！请检查 ~/.aws/credentials / 环境变量 AWS_ACCESS_KEY_ID"
        exit 1
    fi
    if ! command -v jq >/dev/null 2>&1;then
        log_err "缺少依赖 jq，请先安装 jq"
        exit 1
    fi
    log_info "账号身份校验通过"
}

# 解析参数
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

# 生成区域列表
if [[ -n "$TARGET_REGIONS" ]]; then
    REGIONS=$(echo "$TARGET_REGIONS" | tr ',' ' ')
else
    REGIONS=$(aws ec2 describe-regions --query "Regions[].RegionName" --output text 2>/dev/null || true)
fi

# S3 单独清理（全局服务，兼容版本控制桶）
cleanup_s3() {
    log_info "=== 全局 S3 存储桶清理 ==="
    local all_buckets
    all_buckets=$(aws s3api list-buckets --query "Buckets[].Name" --output text 2>/dev/null || true)
    for bucket in $(filter_valid $all_buckets);do
        # 获取桶区域，处理 us-east-1 返回 None
        local bucket_region
        bucket_region=$(aws s3api get-bucket-location --bucket "$bucket" --output text 2>/dev/null || true)
        if [[ -z "$bucket_region" || "$bucket_region" == "None" ]];then
            bucket_region="us-east-1"
        fi

        if [[ "$MODE" == "dry-run" ]];then
            execute_or_print "S3桶[$bucket]，区域:$bucket_region" aws s3 rb "s3://$bucket" --force
            continue
        fi

        log_info "清空版本化桶 $bucket"
        local ver_json
        ver_json=$(aws s3api list-object-versions --bucket "$bucket" --output json 2>/dev/null || true)
        if [[ -n "$ver_json" ]];then
            # 提取 Versions
            local versions_arr
            versions_arr=$(echo "$ver_json" | jq -c '.Versions[]? | {Key:.Key,VersionId:.VersionId}' | jq -s '.' 2>/dev/null || echo '[]')
            if [[ "$versions_arr" != "[]" && -n "$versions_arr" ]];then
                aws s3api delete-objects --bucket "$bucket" --delete "{\"Objects\": $versions_arr}" >/dev/null 2>&1 \
                    || log_warn "删除 S3[$bucket] Versions 失败"
            fi

            # 提取 DeleteMarkers
            local markers_arr
            markers_arr=$(echo "$ver_json" | jq -c '.DeleteMarkers[]? | {Key:.Key,VersionId:.VersionId}' | jq -s '.' 2>/dev/null || echo '[]')
            if [[ "$markers_arr" != "[]" && -n "$markers_arr" ]];then
                aws s3api delete-objects --bucket "$bucket" --delete "{\"Objects\": $markers_arr}" >/dev/null 2>&1 \
                    || log_warn "删除 S3[$bucket] DeleteMarkers 失败"
            fi
        fi

        # 删除桶（--force 保证非版本化对象也清掉）
        execute_or_print "S3桶[$bucket]，区域:$bucket_region" aws s3 rb "s3://$bucket" --force
    done
}

# 单区域资源清理（顺序：编排资源 → 应用资源 → 网络资源）
cleanup_region() {
    local region="$1"
    log_info "==================== 区域: $region ===================="

    # 1. Auto Scaling Group（优先删，管理EC2）
    local asgs
    asgs=$(aws autoscaling describe-auto-scaling-groups --region "$region" --query "AutoScalingGroups[].AutoScalingGroupName" --output text 2>/dev/null || true)
    for asg in $(filter_valid $asgs);do
        execute_or_print "ASG: $asg" aws autoscaling delete-auto-scaling-group --region "$region" --auto-scaling-group-name "$asg" --force-delete
    done

    # 2. ALB / NLB（先删LB，再删TargetGroup）
    local lbs
    lbs=$(aws elbv2 describe-load-balancers --region "$region" --query "LoadBalancers[].LoadBalancerArn" --output text 2>/dev/null || true)
    for lb in $(filter_valid $lbs);do
        execute_or_print "负载均衡器: $lb" aws elbv2 delete-load-balancer --region "$region" --load-balancer-arn "$lb"
    done

    # 3. Target Group
    local tgs
    tgs=$(aws elbv2 describe-target-groups --region "$region" --query "TargetGroups[].TargetGroupArn" --output text 2>/dev/null || true)
    for tg in $(filter_valid $tgs);do
        execute_or_print "TargetGroup: $tg" aws elbv2 delete-target-group --region "$region" --target-group-arn "$tg"
    done

    # 4. RDS
    local rds_instances
    rds_instances=$(aws rds describe-db-instances --region "$region" --query "DBInstances[].DBInstanceIdentifier" --output text 2>/dev/null || true)
    for db in $(filter_valid $rds_instances);do
        execute_or_print "RDS实例: $db" aws rds delete-db-instance --region "$region" --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups
    done

    # 5. ElastiCache
    local cache_clusters
    cache_clusters=$(aws elasticache describe-cache-clusters --region "$region" --query "CacheClusters[].CacheClusterId" --output text 2>/dev/null || true)
    for cluster in $(filter_valid $cache_clusters);do
        execute_or_print "ElastiCache集群: $cluster" aws elasticache delete-cache-cluster --region "$region" --cache-cluster-id "$cluster"
    done

    # 6. Lambda
    local lambdas
    lambdas=$(aws lambda list-functions --region "$region" --query "Functions[].FunctionName" --output text 2>/dev/null || true)
    for fn in $(filter_valid $lambdas);do
        execute_or_print "Lambda函数: $fn" aws lambda delete-function --region "$region" --function-name "$fn"
    done

    # 7. SQS
    local queues
    queues=$(aws sqs list-queues --region "$region" --query "QueueUrls[]" --output text 2>/dev/null || true)
    for q in $(filter_valid $queues);do
        execute_or_print "SQS队列: $q" aws sqs delete-queue --region "$region" --queue-url "$q"
    done

    # 8. DynamoDB
    local tables
    tables=$(aws dynamodb list-tables --region "$region" --query "TableNames[]" --output text 2>/dev/null || true)
    for t in $(filter_valid $tables);do
        execute_or_print "DynamoDB表: $t" aws dynamodb delete-table --region "$region" --table-name "$t"
    done

    # 9. CloudWatch Logs
    local log_groups
    log_groups=$(aws logs describe-log-groups --region "$region" --query "logGroups[].logGroupName" --output text 2>/dev/null || true)
    for lg in $(filter_valid $log_groups);do
        execute_or_print "CloudWatch日志组: $lg" aws logs delete-log-group --region "$region" --log-group-name "$lg"
    done

    # 10. Launch Template
    local lts
    lts=$(aws ec2 describe-launch-templates --region "$region" --query "LaunchTemplates[].LaunchTemplateId" --output text 2>/dev/null || true)
    for lt in $(filter_valid $lts);do
        execute_or_print "启动模板: $lt" aws ec2 delete-launch-template --region "$region" --launch-template-id "$lt"
    done

    # 11. EC2 实例
    local ec2_ids
    ec2_ids=$(aws ec2 describe-instances --region "$region" --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text 2>/dev/null || true)
    ec2_ids=$(filter_valid $ec2_ids)
    if [[ -n "$ec2_ids" ]];then
        execute_or_print "EC2实例: $ec2_ids" aws ec2 terminate-instances --region "$region" --instance-ids $ec2_ids
    fi

    # 12. 可用EBS卷
    local volumes
    volumes=$(aws ec2 describe-volumes --region "$region" --filters "Name=status,Values=available" --query "Volumes[].VolumeId" --output text 2>/dev/null || true)
    for vol in $(filter_valid $volumes);do
        execute_or_print "未挂载EBS卷: $vol" aws ec2 delete-volume --region "$region" --volume-id "$vol"
    done

    # 13. EBS 快照（自己账号拥有）
    local snaps
    snaps=$(aws ec2 describe-snapshots --region "$region" --owner-ids self --query "Snapshots[].SnapshotId" --output text 2>/dev/null || true)
    for snap in $(filter_valid $snaps);do
        execute_or_print "EBS快照: $snap" aws ec2 delete-snapshot --region "$region" --snapshot-id "$snap"
    done

    # 14. Interface VPC Endpoint
    local vpce_interfaces
    vpce_interfaces=$(aws ec2 describe-vpc-endpoints --region "$region" --filters "Name=vpc-endpoint-type,Values=Interface" --query "VpcEndpoints[].VpcEndpointId" --output text 2>/dev/null || true)
    for vpce in $(filter_valid $vpce_interfaces);do
        execute_or_print "接口型VPC端点: $vpce" aws ec2 delete-vpc-endpoints --region "$region" --vpc-endpoint-ids "$vpce"
    done

    # 15. NAT Gateway
    local nat_gws
    nat_gws=$(aws ec2 describe-nat-gateways --region "$region" --filter "Name=state,Values=available,pending" --query "NatGateways[].NatGatewayId" --output text 2>/dev/null || true)
    for ngw in $(filter_valid $nat_gws);do
        execute_or_print "NAT网关: $ngw" aws ec2 delete-nat-gateway --region "$region" --nat-gateway-id "$ngw"
        # 删除后等待状态
        if [[ "$MODE" == "delete" ]];then
            wait_for_resource "NAT网关 $ngw" "aws ec2 describe-nat-gateways --region $region --nat-gateway-ids $ngw --query 'NatGateways[].State' --output text" "deleted" || true
        fi
    done

    # 16. EIP
    local eips
    eips=$(aws ec2 describe-addresses --region "$region" --query "Addresses[].AllocationId" --output text 2>/dev/null || true)
    for eip in $(filter_valid $eips);do
        execute_or_print "弹性EIP: $eip" aws ec2 release-address --region "$region" --allocation-id "$eip"
    done

    # 17. 安全组（排除默认安全组）
    local sgs
    sgs=$(aws ec2 describe-security-groups --region "$region" --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null || true)
    for sg in $(filter_valid $sgs);do
        execute_or_print "安全组: $sg" aws ec2 delete-security-group --region "$region" --group-id "$sg"
    done

    # 18. 子网
    local subnets
    subnets=$(aws ec2 describe-subnets --region "$region" --query "Subnets[].SubnetId" --output text 2>/dev/null || true)
    for subnet in $(filter_valid $subnets);do
        execute_or_print "子网: $subnet" aws ec2 delete-subnet --region "$region" --subnet-id "$subnet"
    done

    # 19. VPC（排除默认 VPC）—— 关键修复：单引号，避免反引号命令替换
    local vpcs
    vpcs=$(aws ec2 describe-vpcs --region "$region" --query 'Vpcs[?IsDefault==`false`].VpcId' --output text 2>/dev/null || true)
    for vpc in $(filter_valid $vpcs);do
        execute_or_print "VPC: $vpc" aws ec2 delete-vpc --region "$region" --vpc-id "$vpc"
    done
}

# 主流程
pre_check
log_info "开始执行 AWS 资源清理，模式: $MODE"
log_info "扫描区域: $REGIONS"

# 先清理S3（全局）
cleanup_s3

# 遍历各个区域
for region in $REGIONS;do
    cleanup_region "$region"
done

log_info "脚本执行完毕。"
if [[ "$MODE" == "dry-run" ]];then
    echo -e "\n\033[1;33m【提示】当前是 DRY-RUN，没有任何资源被删除！\033[0m"
    echo -e "\033[1;33m确认无误后执行：$0 --force-delete -r <region1,region2>\033[0m"
else
    if [[ "$FAIL_COUNT" -gt 0 ]];then
        log_warn "真实删除模式执行完成，但有 $FAIL_COUNT 个资源删除失败，建议登录AWS控制台核对残留资源！"
    else
        log_warn "真实删除模式执行完成，无删除失败记录，仍建议登录AWS控制台核对残留资源！"
    fi
fi