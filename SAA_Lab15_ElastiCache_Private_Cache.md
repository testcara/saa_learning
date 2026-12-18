# SAA Lab 15：ElastiCache（Valkey/Redis）+ 私有子网 + 缓存模式

## 实验目标

- 在私有 VPC 双 AZ 子网中创建 ElastiCache
- 配置 ElastiCache 子网组与安全组（仅允许 VPC 内访问 6379）
- 创建单节点缓存集群并获取私有端点
- 用 VPC 内 Lambda 验证 TCP 6379 可达
- 理解 Valkey/Redis vs Memcached、Lazy Loading vs Write-Through、TTL/淘汰、Multi-AZ/复制

## 架构与数据流

```text
VPC 10.99.0.0/16 (us-east-1)
├─ 私有子网 A 10.99.1.0/24 (us-east-1a)
├─ 私有子网 B 10.99.2.0/24 (us-east-1b)
├─ ElastiCache 子网组: saa-lab15-subnet-group
├─ 安全组: saa-lab15-cache-sg，入站 6379 来自 10.99.0.0/16
└─ ElastiCache 缓存: saa-lab15-redis（Valkey 或 Redis OSS，cache.t4g.micro，1 节点）
     └─ 私有端点 <id>.xxx.0001.use1.cache.amazonaws.com:6379

VPC 内 Lambda（验证）
  └─ TCP connect 缓存端点:6379 → connected=true
```

## 核心考点

| 对比项 | Valkey / Redis OSS | Memcached |
| :--- | :--- | :--- |
| 数据结构 | 字符串/哈希/列表/集合/有序集合/Stream | 仅 key-value |
| 持久化 | 支持 AOF/RDB | 不支持 |
| 复制 / Multi-AZ | 支持主从、Multi-AZ、自动故障转移 | 不支持 |
| 分片 | Redis Cluster 模式 | 客户端分片 |
| 典型场景 | 会话、排行榜、分布式锁 | 简单对象缓存 |

| 缓存模式 | 逻辑 | 注意点 |
| :--- | :--- | :--- |
| Lazy Loading | 读 miss → 查 DB → 写回缓存 | 首次慢；可能脏数据 |
| Write-Through | 写 DB 同时写缓存 | 缓存新；写放大 |
| TTL | key 自动过期 | 防止无限增长 |
| Eviction | `allkeys-lru` / `volatile-lru` | 内存满时淘汰 |

| 考试关键词 | 正确做法 |
| :--- | :--- |
| 缓存需要持久化/高可用 | Valkey/Redis |
| 简单缓存、横向扩展 | Memcached |
| 缓存只允许应用访问 | 私有子网 + SG 源引用 App SG |
| 节点故障自动切换 | Replication Group + Multi-AZ + Auto Failover |

---

## 路径选择（只选一种）

- **路径 A：控制台 UI**（你当前已完成到缓存创建）
- **路径 B：CLI**（适合重做/自动化）

不要两条路径都执行，否则会重复创建资源。

---

## 路径 A：控制台 UI

### A1. VPC 与子网

1. VPC 控制台 → 创建 VPC：`10.99.0.0/16`，名称 `saa-lab15-vpc`
2. 编辑 VPC 设置：开启 **DNS 解析**、**DNS 主机名**
3. 创建两个子网：
   - `10.99.1.0/24`，`us-east-1a`，名称 `saa-lab15-private-a`
   - `10.99.2.0/24`，`us-east-1b`，名称 `saa-lab15-private-b`

### A2. 安全组

EC2 → 安全组 → 创建 `saa-lab15-cache-sg`，VPC 选 `saa-lab15-vpc`。
入站规则：TCP `6379`，来源 `10.99.0.0/16`。

### A3. 创建缓存

ElastiCache → **Create cache**：

| 字段 | 选择 |
| :--- | :--- |
| Engine | Valkey - recommended（或 Redis OSS） |
| Deployment option | **Node-based cluster** |
| Creation method | New cache |
| Name | `saa-lab15-redis` |
| Network type | IPv4 |
| Subnet groups | 新建或选择 `saa-lab15-subnet-group`，勾选两个私有子网 |
| VPC | `saa-lab15-vpc` |
| Node type | `cache.t4g.micro` |
| Replicas | `0`（单节点实验） |
| Security group | `saa-lab15-cache-sg` |
| Public access | 关闭 |

创建后等待状态 **Available**，在详情页复制 **Primary endpoint**（形如 `saa-lab15-redis.xxxx.0001.use1.cache.amazonaws.com:6379`）。

### A4. 验证（通用）

无论是 UI 还是 CLI 创建，验证方式一样：VPC 内 Lambda 连 6379。  
如果你已经有 Lambda，直接用；没有就按下面 CLI 创建一个最小验证函数，只需把 `CACHE_ENDPOINT` / `CACHE_PORT` 换成你 UI 里的实际端点。

```bash
export REGION_A=us-east-1
export CACHE_ENDPOINT="<从UI复制的主端点域名，不带端口>"
export CACHE_PORT=6379
export SUBNET1="<UI里的私有子网A>"
export CACHE_SG="<UI里的 saa-lab15-cache-sg>"

# 角色
cat <<'EOF' > /tmp/saa-lab15-lambda-trust.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
EOF

ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab15-lambda-role \
  --assume-role-policy-document file:///tmp/saa-lab15-lambda-trust.json \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab15-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
sleep 10

# 函数
mkdir -p /tmp/saa-lab15-lambda
cat <<'EOF' > /tmp/saa-lab15-lambda/index.py
import socket

def handler(event, context):
    host = event["host"]
    port = int(event.get("port", 6379))
    try:
        with socket.create_connection((host, port), timeout=5):
            return {"connected": True, "host": host, "port": port}
    except Exception as e:
        return {"connected": False, "error": str(e)}
EOF

cd /tmp/saa-lab15-lambda
zip -r function.zip index.py
cd ~/ssa

aws lambda create-function \
  --region "$REGION_A" \
  --function-name saa-lab15-cache-test \
  --runtime python3.12 \
  --role "$ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab15-lambda/function.zip \
  --vpc-config SubnetIds="$SUBNET1",SecurityGroupIds="$CACHE_SG"

aws lambda wait function-active --region "$REGION_A" --function-name saa-lab15-cache-test
sleep 10

aws lambda invoke \
  --region "$REGION_A" \
  --function-name saa-lab15-cache-test \
  --payload "{\"host\":\"$CACHE_ENDPOINT\",\"port\":$CACHE_PORT}" \
  /tmp/saa-lab15-out.json >/dev/null

cat /tmp/saa-lab15-out.json
```

预期：`{"connected": true, ...}`。

---

## 路径 B：CLI（仅当你不走 UI 时使用）

```bash
cd ~/ssa
source .venv/bin/activate
export REGION_A=us-east-1

# 1. VPC + 子网
export VPC_ID=$(aws ec2 create-vpc \
  --region "$REGION_A" \
  --cidr-block 10.99.0.0/16 \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=saa-lab15-vpc}]' \
  --query 'Vpc.VpcId' --output text)

aws ec2 modify-vpc-attribute --region "$REGION_A" --vpc-id "$VPC_ID" --enable-dns-support
aws ec2 modify-vpc-attribute --region "$REGION_A" --vpc-id "$VPC_ID" --enable-dns-hostnames

AZS=($(aws ec2 describe-availability-zones --region "$REGION_A" \
  --query 'AvailabilityZones[0:2].ZoneName' --output text))

export SUBNET1=$(aws ec2 create-subnet --region "$REGION_A" --vpc-id "$VPC_ID" \
  --cidr-block 10.99.1.0/24 --availability-zone "${AZS[0]}" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab15-private-a}]' \
  --query 'Subnet.SubnetId' --output text)

export SUBNET2=$(aws ec2 create-subnet --region "$REGION_A" --vpc-id "$VPC_ID" \
  --cidr-block 10.99.2.0/24 --availability-zone "${AZS[1]}" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab15-private-b}]' \
  --query 'Subnet.SubnetId' --output text)

# 2. 子网组 + 安全组
aws elasticache create-cache-subnet-group \
  --region "$REGION_A" \
  --cache-subnet-group-name saa-lab15-subnet-group \
  --cache-subnet-group-description "SAA Lab15 private cache subnets" \
  --subnet-ids "$SUBNET1" "$SUBNET2"

export CACHE_SG=$(aws ec2 create-security-group \
  --region "$REGION_A" \
  --group-name saa-lab15-cache-sg \
  --description "SAA Lab15 cache SG" \
  --vpc-id "$VPC_ID" \
  --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress \
  --region "$REGION_A" \
  --group-id "$CACHE_SG" \
  --protocol tcp --port 6379 --cidr 10.99.0.0/16

# 3. 创建单节点缓存（Valkey）
aws elasticache create-cache-cluster \
  --region "$REGION_A" \
  --cache-cluster-id saa-lab15-redis \
  --engine valkey \
  --cache-node-type cache.t4g.micro \
  --num-cache-nodes 1 \
  --cache-subnet-group-name saa-lab15-subnet-group \
  --security-group-ids "$CACHE_SG"

aws elasticache wait cache-cluster-available \
  --region "$REGION_A" --cache-cluster-id saa-lab15-redis

export CACHE_ENDPOINT=$(aws elasticache describe-cache-clusters \
  --region "$REGION_A" --cache-cluster-id saa-lab15-redis --show-cache-node-info \
  --query 'CacheClusters[0].CacheNodes[0].Endpoint.Address' --output text)
```

之后执行上面 A4 的 Lambda 验证。

---

## 清理

### 通用顺序

1. 删除 Lambda（释放 ENI）
2. 删除 ElastiCache 缓存（等待删除完成）
3. 删除 ElastiCache 子网组
4. 删除安全组、子网、VPC
5. 删除 IAM 角色

### UI 清理

- Lambda → 删除 `saa-lab15-cache-test`
- ElastiCache → Caches → 删除 `saa-lab15-redis`
- ElastiCache → Subnet groups → 删除 `saa-lab15-subnet-group`
- EC2 → 安全组 → 删除 `saa-lab15-cache-sg`
- VPC → 删除两个子网 → 删除 VPC
- IAM → 删除 `saa-lab15-lambda-role`

### CLI 清理

```bash
export REGION_A=us-east-1

aws lambda delete-function --region "$REGION_A" --function-name saa-lab15-cache-test || true

aws elasticache delete-cache-cluster \
  --region "$REGION_A" --cache-cluster-id saa-lab15-redis || true

aws elasticache wait cache-cluster-deleted \
  --region "$REGION_A" --cache-cluster-id saa-lab15-redis || true

aws elasticache delete-cache-subnet-group \
  --region "$REGION_A" --cache-subnet-group-name saa-lab15-subnet-group || true

# 用实际 ID 替换
# aws ec2 delete-security-group --region "$REGION_A" --group-id "$CACHE_SG"
# aws ec2 delete-subnet --region "$REGION_A" --subnet-id "$SUBNET1"
# aws ec2 delete-subnet --region "$REGION_A" --subnet-id "$SUBNET2"
# aws ec2 delete-vpc --region "$REGION_A" --vpc-id "$VPC_ID"

aws iam detach-role-policy \
  --role-name saa-lab15-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role --role-name saa-lab15-lambda-role || true
```

### 清理脚本补充（同前）

`aws_cleanup.sh` 需要补 `delete-replication-group`、`wait cache-cluster-deleted` 和 `delete-cache-subnet-group`，前面已经给过，不再重复粘贴。