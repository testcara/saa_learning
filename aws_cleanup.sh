#!/usr/bin/env bash
# ==============================================================================
# AWS 收费资源检测与清理脚本（无交互确认版）
# 用法:
#   ./aws_cleanup.sh [--dry-run | --force-delete] [-r region1,region2]
# 默认: --dry-run，遍历所有区域

# 只预览 us-east-1
# ./aws_cleanup.sh --dry-run -r us-east-1

# 直接删除 us-east-1（不再询问确认）
# ./aws_cleanup.sh --force-delete -r us-east-1

# 同时清理多个区域
# ./aws_cleanup.sh --force-delete -r us-east-1,eu-north-1
# ==============================================================================
set -uo pipefail

MODE="dry-run"
TARGET_REGIONS=""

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
      echo "未知参数: $1"
      echo "用法: $0 [--dry-run|--force-delete] [-r region1,region2]"
      exit 1
      ;;
  esac
done

if [[ -n "$TARGET_REGIONS" ]]; then
  REGIONS=$(echo "$TARGET_REGIONS" | tr ',' ' ')
else
  REGIONS=$(aws ec2 describe-regions --query "Regions[].RegionName" --output text)
fi

log_info() { echo -e "\n\033[1;34m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }

filter_valid() {
  local item
  for item in "$@"; do
    [[ -z "$item" || "$item" == "None" || "$item" == "null" ]] && continue
    echo "$item"
  done
}

execute_or_print() {
  local description="$1"; shift
  if [[ "$MODE" == "dry-run" ]]; then
    echo "  [DRY-RUN] 发现资源: $description"
    echo "            -> 将执行: $*"
  else
    echo "  [DELETING] $description"
    "$@" || log_warn "删除失败: $description"
  fi
}

cleanup_s3_region() {
  local region="$1"
  log_info "检查 S3 存储桶 (区域: $region)"

  local buckets
  buckets=$(aws s3api list-buckets --region "$region" \
    --query "Buckets[?BucketRegion=='$region'].Name" --output text 2>/dev/null)
  buckets=$(filter_valid $buckets)

  if [[ -z "$buckets" ]]; then
    echo "  该区域未发现 S3 存储桶。"
    return
  fi

  for bucket in $buckets; do
    if [[ "$MODE" == "dry-run" ]]; then
      local obj_count
      obj_count=$(aws s3 ls "s3://$bucket" --recursive 2>/dev/null | wc -l | tr -d ' ')
      echo "  [DRY-RUN] 发现 S3 桶: '$bucket' (约 $obj_count 个对象)"
      echo "            -> 将执行: aws s3 rb s3://$bucket --force"
    else
      execute_or_print "S3 桶 '$bucket'" aws s3 rb "s3://$bucket" --force
    fi
  done
}

cleanup_region() {
  local region="$1"
  log_info "================ 区域: $region ================"

  cleanup_s3_region "$region"

  # Lambda
  local lambdas
  lambdas=$(aws lambda list-functions --region "$region" --query "Functions[].FunctionName" --output text 2>/dev/null)
  for fn in $(filter_valid $lambdas); do
    execute_or_print "Lambda 函数: $fn" aws lambda delete-function --region "$region" --function-name "$fn"
  done

  # SQS
  local queues
  queues=$(aws sqs list-queues --region "$region" --query "QueueUrls[]" --output text 2>/dev/null)
  for q in $(filter_valid $queues); do
    execute_or_print "SQS 队列: $q" aws sqs delete-queue --region "$region" --queue-url "$q"
  done

  # DynamoDB
  local tables
  tables=$(aws dynamodb list-tables --region "$region" --query "TableNames[]" --output text 2>/dev/null)
  for t in $(filter_valid $tables); do
    execute_or_print "DynamoDB 表: $t" aws dynamodb delete-table --region "$region" --table-name "$t"
  done

  # ALB / NLB
  local lbs
  lbs=$(aws elbv2 describe-load-balancers --region "$region" --query "LoadBalancers[].LoadBalancerArn" --output text 2>/dev/null)
  for lb in $(filter_valid $lbs); do
    execute_or_print "负载均衡器: $lb" aws elbv2 delete-load-balancer --region "$region" --load-balancer-arn "$lb"
  done

  # Target Group
  local tgs
  tgs=$(aws elbv2 describe-target-groups --region "$region" --query "TargetGroups[].TargetGroupArn" --output text 2>/dev/null)
  for tg in $(filter_valid $tgs); do
    execute_or_print "目标组: $tg" aws elbv2 delete-target-group --region "$region" --target-group-arn "$tg"
  done

  # Auto Scaling Group
  local asgs
  asgs=$(aws autoscaling describe-auto-scaling-groups --region "$region" --query "AutoScalingGroups[].AutoScalingGroupName" --output text 2>/dev/null)
  for asg in $(filter_valid $asgs); do
    execute_or_print "Auto Scaling 组: $asg" aws autoscaling delete-auto-scaling-group --region "$region" --auto-scaling-group-name "$asg" --force-delete
  done

  # EC2
  local ec2_ids
  ec2_ids=$(aws ec2 describe-instances --region "$region" \
    --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text 2>/dev/null)
  ec2_ids=$(filter_valid $ec2_ids)
  if [[ -n "$ec2_ids" ]]; then
    execute_or_print "EC2 实例: $ec2_ids" aws ec2 terminate-instances --region "$region" --instance-ids $ec2_ids
  fi

  # EBS 卷
  local volumes
  volumes=$(aws ec2 describe-volumes --region "$region" \
    --filters "Name=status,Values=available" \
    --query "Volumes[].VolumeId" --output text 2>/dev/null)
  for vol in $(filter_valid $volumes); do
    execute_or_print "未挂载 EBS 卷: $vol" aws ec2 delete-volume --region "$region" --volume-id "$vol"
  done

  # EBS 快照
  local snaps
  snaps=$(aws ec2 describe-snapshots --region "$region" \
    --owner-ids self --query "Snapshots[].SnapshotId" --output text 2>/dev/null)
  for snap in $(filter_valid $snaps); do
    execute_or_print "EBS 快照: $snap" aws ec2 delete-snapshot --region "$region" --snapshot-id "$snap"
  done

  # EIP
  local eips
  eips=$(aws ec2 describe-addresses --region "$region" \
    --query "Addresses[].AllocationId" --output text 2>/dev/null)
  for eip in $(filter_valid $eips); do
    execute_or_print "弹性 IP: $eip" aws ec2 release-address --region "$region" --allocation-id "$eip"
  done

  # Interface VPC Endpoint
  local vpce_interfaces
  vpce_interfaces=$(aws ec2 describe-vpc-endpoints --region "$region" \
    --filters "Name=vpc-endpoint-type,Values=Interface" \
    --query "VpcEndpoints[].VpcEndpointId" --output text 2>/dev/null)
  for vpce in $(filter_valid $vpce_interfaces); do
    execute_or_print "接口 VPC 端点: $vpce" aws ec2 delete-vpc-endpoints --region "$region" --vpc-endpoint-ids "$vpce"
  done

  # NAT Gateway
  local nat_gws
  nat_gws=$(aws ec2 describe-nat-gateways --region "$region" \
    --filter "Name=state,Values=available,pending" \
    --query "NatGateways[].NatGatewayId" --output text 2>/dev/null)
  for ngw in $(filter_valid $nat_gws); do
    execute_or_print "NAT Gateway: $ngw" aws ec2 delete-nat-gateway --region "$region" --nat-gateway-id "$ngw"
  done

  # RDS
  local rds_instances
  rds_instances=$(aws rds describe-db-instances --region "$region" \
    --query "DBInstances[].DBInstanceIdentifier" --output text 2>/dev/null)
  for db in $(filter_valid $rds_instances); do
    execute_or_print "RDS 实例: $db" aws rds delete-db-instance --region "$region" \
      --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups
  done

  # ElastiCache
  local cache_clusters
  cache_clusters=$(aws elasticache describe-cache-clusters --region "$region" \
    --query "CacheClusters[].CacheClusterId" --output text 2>/dev/null)
  for cluster in $(filter_valid $cache_clusters); do
    execute_or_print "ElastiCache 集群: $cluster" aws elasticache delete-cache-cluster --region "$region" --cache-cluster-id "$cluster"
  done

  # Launch Template
  local lts
  lts=$(aws ec2 describe-launch-templates --region "$region" \
    --query "LaunchTemplates[].LaunchTemplateId" --output text 2>/dev/null)
  for lt in $(filter_valid $lts); do
    execute_or_print "启动模板: $lt" aws ec2 delete-launch-template --region "$region" --launch-template-id "$lt"
  done

  # CloudWatch Logs
  local log_groups
  log_groups=$(aws logs describe-log-groups --region "$region" \
    --query "logGroups[].logGroupName" --output text 2>/dev/null)
  for lg in $(filter_valid $log_groups); do
    execute_or_print "CloudWatch 日志组: $lg" aws logs delete-log-group --region "$region" --log-group-name "$lg"
  done
}

log_info "开始执行 AWS 资源清理 (模式: $MODE)"
log_info "扫描区域: $REGIONS"

for region in $REGIONS; do
  cleanup_region "$region"
done

log_info "脚本执行完毕。"
if [[ "$MODE" == "dry-run" ]]; then
  echo -e "\n\033[1;33m这是 DRY-RUN 模式，没有资源被删除。要执行真实删除，请运行: $0 --force-delete -r <区域>\033[0m"
fi