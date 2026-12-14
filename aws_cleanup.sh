#!/usr/bin/env bash
# ==============================================================================
# AWS 收费资源检测与清理脚本
# 用法:
#   ./aws_cleanup.sh --dry-run       # (默认) 只检测并列出资源，不删除
#   ./aws_cleanup.sh --force-delete  # 执行真实删除 (危险，需二次确认)
# ==============================================================================
set -uo pipefail

MODE="dry-run"
if [[ "${1:-}" == "--force-delete" ]]; then
  MODE="delete"
  echo -e "\n\033[1;31m⚠️  警告: 你正在使用 --force-delete 模式。这将真实删除资源！\033[0m"
  read -p "如果你确定，请输入 'DELETE' 以继续: " confirmation
  if [[ "$confirmation" != "DELETE" ]]; then
    echo "操作已取消。"
    exit 1
  fi
fi

REGIONS=$(aws ec2 describe-regions --query "Regions[].RegionName" --output text)
GLOBAL_REGION="us-east-1" # 用于查询全局服务，如 S3

# ---------- 通用函数 ----------
log_info() { echo -e "\n\033[1;34m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }

# 统一执行函数: 根据模式决定是打印还是删除
# 参数1: 资源描述
# 参数2: 删除命令 (如果是 dry-run 模式，则直接打印)
execute_or_print() {
  local description="$1"
  shift
  if [[ "$MODE" == "dry-run" ]]; then
    echo "  [DRY-RUN] 发现资源: $description"
    # 打印出即将执行的命令，方便用户核对
    echo "            -> 将执行: $*"
  else
    echo "  [DELETING] $description"
    "$@"
    if [[ $? -ne 0 ]]; then
      log_warn "删除失败: $description"
    fi
  fi
}

# ---------- 1. 全局服务: S3 ----------
cleanup_s3() {
  log_info "检查 S3 存储桶 (全局)"
  local buckets
  buckets=$(aws s3api list-buckets --query "Buckets[].Name" --output text 2>/dev/null)
  if [[ -z "$buckets" ]]; then
    echo "  未发现 S3 存储桶。"
    return
  fi

  for bucket in $buckets; do
    # S3 删除必须强制清空
    local delete_cmd="aws s3 rb s3://$bucket --force"
    if [[ "$MODE" == "dry-run" ]]; then
      # 检查桶是否为空 (简单检查，不包含版本控制)
      local obj_count
      obj_count=$(aws s3 ls "s3://$bucket" --recursive 2>/dev/null | wc -l)
      echo "  [DRY-RUN] 发现 S3 桶: '$bucket' (约 $obj_count 个对象)"
      echo "            -> 将执行: $delete_cmd"
    else
      execute_or_print "S3 桶 '$bucket'" $delete_cmd
    fi
  done
}

# ---------- 2. 区域级服务 ----------
cleanup_region() {
  local region="$1"
  log_info "================ 区域: $region ================"

  # 2.1 NAT Gateway
  local nat_gws
  nat_gws=$(aws ec2 describe-nat-gateways --region "$region" --filter "Name=state,Values=available,pending" --query "NatGateways[].NatGatewayId" --output text 2>/dev/null)
  for ngw in $nat_gws; do
    execute_or_print "NAT Gateway: $ngw" aws ec2 delete-nat-gateway --region "$region" --nat-gateway-id "$ngw"
  done

  # 2.2 未关联的弹性 IP (EIP)
  local eips
  eips=$(aws ec2 describe-addresses --region "$region" --query "Addresses[?AssociationId==null].AllocationId" --output text 2>/dev/null)
  for eip in $eips; do
    execute_or_print "未关联的 EIP: $eip" aws ec2 release-address --region "$region" --allocation-id "$eip"
  done

  # 2.3 未挂载的 EBS 卷
  local volumes
  volumes=$(aws ec2 describe-volumes --region "$region" --filters "Name=status,Values=available" --query "Volumes[].VolumeId" --output text 2>/dev/null)
  for vol in $volumes; do
    execute_or_print "未挂载的 EBS 卷: $vol" aws ec2 delete-volume --region "$region" --volume-id "$vol"
  done

  # 2.4 接口 VPC 端点 (Interface Endpoints)
  local vpce_interfaces
  vpce_interfaces=$(aws ec2 describe-vpc-endpoints --region "$region" --filters "Name=vpc-endpoint-type,Values=Interface" --query "VpcEndpoints[].VpcEndpointId" --output text 2>/dev/null)
  for vpce in $vpce_interfaces; do
    execute_or_print "接口 VPC 端点: $vpce" aws ec2 delete-vpc-endpoints --region "$region" --vpc-endpoint-ids "$vpce"
  done

  # 2.5 负载均衡器 (ALB/NLB) - 先于 Target Group 清理
  local lbs
  lbs=$(aws elbv2 describe-load-balancers --region "$region" --query "LoadBalancers[].LoadBalancerArn" --output text 2>/dev/null)
  for lb in $lbs; do
    execute_or_print "负载均衡器: $lb" aws elbv2 delete-load-balancer --region "$region" --load-balancer-arn "$lb"
  done

  # 2.6 目标组 (Target Groups) - 在负载均衡器之后清理
  local tgs
  tgs=$(aws elbv2 describe-target-groups --region "$region" --query "TargetGroups[].TargetGroupArn" --output text 2>/dev/null)
  for tg in $tgs; do
    execute_or_print "目标组: $tg" aws elbv2 delete-target-group --region "$region" --target-group-arn "$tg"
  done

  # 2.7 RDS 实例
  local rds_instances
  rds_instances=$(aws rds describe-db-instances --region "$region" --query "DBInstances[].DBInstanceIdentifier" --output text 2>/dev/null)
  for db in $rds_instances; do
    # 注意: --skip-final-snapshot 会永久删除数据。如果需保留快照，请移除该参数。
    execute_or_print "RDS 实例: $db" aws rds delete-db-instance --region "$region" --db-instance-identifier "$db" --skip-final-snapshot
  done

  # 2.8 ElastiCache 集群
  local cache_clusters
  cache_clusters=$(aws elasticache describe-cache-clusters --region "$region" --query "CacheClusters[].CacheClusterId" --output text 2>/dev/null)
  for cluster in $cache_clusters; do
    execute_or_print "ElastiCache 集群: $cluster" aws elasticache delete-cache-cluster --region "$region" --cache-cluster-id "$cluster"
  done

  # 2.9 EC2 实例
  local ec2_ids
  ec2_ids=$(aws ec2 describe-instances --region "$region" --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text 2>/dev/null)
  if [[ -n "$ec2_ids" ]]; then
    # 将所有实例 ID 合并为一个空格分隔的字符串
    local all_ids=$(echo $ec2_ids | tr '\n' ' ')
    execute_or_print "EC2 实例 (批量终止): $all_ids" aws ec2 terminate-instances --region "$region" --instance-ids $all_ids
  fi
}

# ---------- 主流程 ----------
log_info "开始执行 AWS 资源清理 (模式: $MODE)"

# 执行全局服务清理
cleanup_s3

# 遍历所有区域
for region in $REGIONS; do
  cleanup_region "$region"
done

log_info "脚本执行完毕。"
if [[ "$MODE" == "dry-run" ]]; then
  echo -e "\n\033[1;33m这是 DRY-RUN 模式，没有资源被删除。要执行真实删除，请运行: $0 --force-delete\033[0m"
fi
