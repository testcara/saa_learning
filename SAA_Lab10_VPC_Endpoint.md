# SAA Lab 10：VPC Endpoint（Gateway + Interface）+ S3 私有访问

## 实验目标

- 创建独立 VPC + 私有子网（无 NAT/IGW）
- 创建 **S3 Gateway Endpoint**，通过路由表让私有子网访问 S3
- 创建 **Interface Endpoint（PrivateLink）**，例如 SQS 或 Secrets Manager
- 验证 Gateway Endpoint 如何改写路由表，Interface Endpoint 如何生成 ENI + 私有 DNS
- 用 **Endpoint Policy** 限制只能访问特定资源
- 对比 NAT Gateway 与 VPC Endpoint 的成本与适用场景

## 架构与数据流

```text
私有子网内 EC2
  ├─ 访问 S3
  │    └─> 路由表 prefix list (pl-xxxx) -> Gateway Endpoint -> S3
  │        不经过 NAT / IGW，Gateway Endpoint 不收费
  │
  ├─ 访问 SQS / Secrets Manager
  │    └─> 私有 DNS (vpce-xxxx.sqs.us-east-1.vpce.amazonaws.com)
  │          -> Interface Endpoint ENI -> 对应服务
  │        按小时计费 + 数据处理费
  │
  └─ 访问其他公网服务
       └─> 需要 NAT Gateway（本实验不创建）
```

| 环节 | 调用/触发方 | 关键机制 | 费用 |
| :--- | :--- | :--- | :--- |
| 私有子网 → S3 | EC2 / Lambda | 路由表通过 prefix list 指向 Gateway Endpoint | **免费** |
| 私有子网 → SQS | EC2 / Lambda | Interface Endpoint 生成 ENI，DNS 解析到私网 IP | 按小时 + 数据量 |
| 私有子网 → 公网 | EC2 | 需要 NAT Gateway 或 IGW | NAT 按小时 + 数据量 |
| Endpoint Policy | 账户内资源 | 限制通过该 Endpoint 能访问的 Resource | 免费 |

## 核心考点

| 对比项 | Gateway Endpoint | Interface Endpoint（PrivateLink） |
| :--- | :--- | :--- |
| 支持服务 | **S3、DynamoDB**（仅这两类） | 大多数 AWS 服务 + 第三方 SaaS |
| 实现方式 | 路由表条目 + prefix list | ENI + 私有 DNS |
| 费用 | **免费** | 按小时计费 + 数据处理费 |
| 跨 VPC/跨账号/本地访问 | 不支持（只能在关联 VPC 内） | 支持（PrivateLink 可暴露给其他 VPC/账号/本地） |
| 是否影响路由表 | 是（自动添加 prefix list 路由） | 否（靠 DNS 解析到 ENI） |
| Endpoint Policy | 支持 | 支持 |
| 是否需要安全组 | 否 | 是（ENI 关联安全组） |

> SAA 常考：**Gateway Endpoint 只支持 S3 和 DynamoDB，免费，不需要安全组；Interface Endpoint 支持更多服务，但按小时计费且有 ENI/安全组。**

## 实验步骤

### 0. 前置检查

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1
```

### 1. 创建 VPC 与私有子网

```bash
VPC_ID=$(aws ec2 create-vpc \
  --cidr-block 10.77.0.0/16 \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=saa-lab10-vpc}]' \
  --query 'Vpc.VpcId' --output text)

aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support

AZ=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[0].ZoneName' --output text)

SUBNET_ID=$(aws ec2 create-subnet \
  --vpc-id "$VPC_ID" \
  --cidr-block 10.77.1.0/24 \
  --availability-zone "$AZ" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab10-private}]' \
  --query 'Subnet.SubnetId' --output text)

echo "VPC_ID=$VPC_ID"
echo "SUBNET_ID=$SUBNET_ID"
```

> 这个 VPC 不创建 IGW/NAT，私有子网没有公网出口，正好用来验证 Endpoint 是“唯一通道”。

### 2. 创建 S3 桶和一个测试对象

```bash
BUCKET="saa-lab10-endpoint-$(date +%s)"
echo "BUCKET=$BUCKET"

aws s3api create-bucket --bucket "$BUCKET" --region us-east-1

aws s3api put-public-access-block \
  --bucket "$BUCKET" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "lab10 endpoint test" > /tmp/saa-lab10.txt
aws s3 cp /tmp/saa-lab10.txt "s3://$BUCKET/saa-lab10.txt"
```

### 3. 创建 S3 Gateway Endpoint

先获取 S3 在 us-east-1 的 prefix list（或用 `com.amazonaws.us-east-1.s3` 自动选择）：

```bash
PL_ID=$(aws ec2 describe-prefix-lists \
  --filters Name=prefix-list-name,Values=com.amazonaws.us-east-1.s3 \
  --query 'PrefixLists[0].PrefixListId' --output text)

echo "PL_ID=$PL_ID"
```

创建 Gateway Endpoint，并关联到私有子网的路由表：

```bash
GW_VPCE_ID=$(aws ec2 create-vpc-endpoint \
  --vpc-id "$VPC_ID" \
  --service-name "com.amazonaws.us-east-1.s3" \
  --vpc-endpoint-type Gateway \
  --route-table-ids "$(aws ec2 describe-route-tables \
      --filters Name=vpc-id,Values=$VPC_ID \
      --query 'RouteTables[?Associations[?SubnetId==`'$SUBNET_ID'`]].RouteTableId | [0]' \
      --output text)" \
  --query 'VpcEndpoint.VpcEndpointId' --output text)

echo "GW_VPCE_ID=$GW_VPCE_ID"
```

验证路由表自动新增的 prefix list 路由：

```bash
aws ec2 describe-route-tables \
  --filters Name=vpc-id,Values=$VPC_ID \
  --query 'RouteTables[].Routes[].{
    Dest:DestinationPrefixListId,
    Gateway:GatewayId,
    State:State,
    Origin:Origin
  }' \
  --output table
```

预期看到一条 `DestinationPrefixListId=pl-xxxx`（S3 prefix list），`GatewayId` 为 `vpce-xxxx`（Gateway Endpoint），不是 `igw-` 也不是 `nat-`。

### 4. 给 Gateway Endpoint 加 Endpoint Policy（限制只访问自己的桶）

```bash
cat <<EOF > /tmp/saa-lab10-gw-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowOnlyLab10Bucket",
      "Effect": "Allow",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::$BUCKET",
        "arn:aws:s3:::$BUCKET/*"
      ]
    }
  ]
}
EOF

aws ec2 modify-vpc-endpoint \
  --vpc-endpoint-id "$GW_VPCE_ID" \
  --policy-document file:///tmp/saa-lab10-gw-policy.json
```

验证：

```bash
aws ec2 describe-vpc-endpoints \
  --vpc-endpoint-ids "$GW_VPCE_ID" \
  --query 'VpcEndpoints[0].{Type:VpcEndpointType,Service:ServiceName,State:State,Policy:PolicyDocument}' \
  --output json
```

> 这个策略意味着：通过这个 Gateway Endpoint 只能访问 `$BUCKET`，访问其他桶会被拒绝（即使 IAM 有权限）。这是 SAA 里 Endpoint Policy 的典型用法。

### 5. 创建 Interface Endpoint（以 SQS 为例）

先创建一个测试 SQS 队列：

```bash
QUEUE_URL=$(aws sqs create-queue \
  --queue-name saa-lab10-queue \
  --query 'QueueUrl' --output text)

echo "QUEUE_URL=$QUEUE_URL"
```

创建 Interface Endpoint 到 SQS：

```bash
SQ_ARN=$(aws sqs get-queue-attributes \
  --queue-url "$QUEUE_URL" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)

# Interface Endpoint 需要一个安全组
EP_SG=$(aws ec2 create-security-group \
  --group-name saa-lab10-vpce-sg \
  --description "SAA Lab10 Interface Endpoint SG" \
  --vpc-id "$VPC_ID" \
  --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress \
  --group-id "$EP_SG" \
  --protocol tcp --port 443 --cidr 10.77.0.0/16

IF_VPCE_ID=$(aws ec2 create-vpc-endpoint \
  --vpc-id "$VPC_ID" \
  --service-name "com.amazonaws.us-east-1.sqs" \
  --vpc-endpoint-type Interface \
  --subnet-ids "$SUBNET_ID" \
  --security-group-ids "$EP_SG" \
  --private-dns-enabled \
  --query 'VpcEndpoint.VpcEndpointId' --output text)

echo "IF_VPCE_ID=$IF_VPCE_ID"
```

等待 Endpoint 可用：

```bash
aws ec2 wait vpc-endpoint-available --vpc-endpoint-ids "$IF_VPCE_ID"
```

查看 ENI 和 DNS：

```bash
aws ec2 describe-vpc-endpoints \
  --vpc-endpoint-ids "$IF_VPCE_ID" \
  --query 'VpcEndpoints[0].{
    Type:VpcEndpointType,
    State:State,
    DnsEntries:DnsEntries,
    Enis:NetworkInterfaceIds
  }' \
  --output json
```

预期：
- `Type=Interface`
- `DnsEntries` 里有多个域名，类似 `vpce-xxxx.sqs.us-east-1.vpce.amazonaws.com`
- `Enis` 里有 ENI ID
- 因为 `--private-dns-enabled`，区域级 DNS 名 `sqs.us-east-1.amazonaws.com` 在 VPC 内会解析到这个 ENI 的私网 IP

### 6. 可选：在私有子网启动 EC2 验证访问

如果希望实际验证流量走向，可以启动一台私有子网 EC2，绑定一个允许 SSM 的 IAM 角色，或直接用 Session Manager 连接（无需公网）。

```bash
# 获取最新 AL2023 AMI
AMI_ID=$(aws ec2 describe-images \
  --owners amazon \
  --filters "Name=name,Values=al2023-ami-2023.*-x86_64" \
  --query 'Images | sort_by(@, &CreationDate) | [-1].ImageId' --output text)

# 创建 EC2（私有子网，无公网 IP）
aws ec2 run-instances \
  --image-id "$AMI_ID" \
  --instance-type t4g.micro \
  --subnet-id "$SUBNET_ID" \
  --no-associate-public-ip-address \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=saa-lab10-instance}]'
```

> 不启动 EC2 也可以完成本实验的核心验证（路由表、Endpoint 状态、ENI、DNS 配置）。启动 EC2 只是更直观地验证“私有子网通过 Endpoint 访问 S3/SQS，不走公网”。如果启动，记得实验后终止实例，避免计费。

在实例内验证（如果启动了）：

```bash
# 访问 S3 应通过 Gateway Endpoint
aws s3 ls s3://$BUCKET

# 解析 SQS 域名应指向 Endpoint ENI 的私网 IP
dig +short sqs.us-east-1.amazonaws.com

# 发送 SQS 消息应走 Interface Endpoint
aws sqs send-message --queue-url "$QUEUE_URL" --message-body "hello endpoint"
```

### 7. 对比 NAT Gateway 的成本

本实验没有创建 NAT Gateway。SAA 常考：

| 场景 | 方案 | 费用 |
| :--- | :--- | :--- |
| 私有子网访问 S3/DynamoDB | Gateway Endpoint | 免费 |
| 私有子网访问 SQS/Secrets Manager 等 | Interface Endpoint | 按小时 + 数据量 |
| 私有子网访问公网 | NAT Gateway | 按小时 + 数据处理费，通常最贵 |

> 考试里如果题干说“私有子网需要访问 S3，希望不经过公网且降低成本”，答案就是 **S3 Gateway Endpoint**。

## 清理

优先使用 `aws_cleanup.sh`：

```bash
./aws_cleanup.sh --dry-run -r us-east-1
./aws_cleanup.sh --force-delete -r us-east-1
```

脚本已覆盖 Interface VPC Endpoint、SQS、S3、安全组、子网、VPC。如果手动清理，顺序是：

```bash
# 1. 删除 Interface Endpoint
aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$IF_VPCE_ID"

# 2. 删除 Gateway Endpoint
aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$GW_VPCE_ID"

# 3. 删除 SQS 队列
aws sqs delete-queue --queue-url "$QUEUE_URL"

# 4. 清空并删除 S3 桶
aws s3 rm "s3://$BUCKET" --recursive
aws s3api delete-bucket --bucket "$BUCKET"

# 5. 删除安全组（先解除对 ENI 的关联，Endpoint 删除后 ENI 会自动消失）
aws ec2 delete-security-group --group-id "$EP_SG"

# 6. 删除子网与 VPC（Gateway Endpoint 删除后路由表 prefix list 条目自动消失）
aws ec2 delete-subnet --subnet-id "$SUBNET_ID"
aws ec2 delete-vpc --vpc-id "$VPC_ID"
```

> 注意：Gateway Endpoint 删除后，路由表里的 prefix list 路由会自动移除，不需要手工删路由。