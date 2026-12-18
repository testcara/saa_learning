# SAA Lab 14：Route 53 私有托管区域 + 加权/故障转移路由 + 健康检查

## 实验目标

- 创建一个开启 DNS 属性的 VPC，并关联 Route 53 私有托管区域
- 创建简单（Simple）、加权（Weighted）、故障转移（Failover）记录
- 创建并绑定健康检查，理解故障转移切换前提
- 在 VPC 内部验证私有托管区域的 DNS 解析（不使用仅支持公网区域的 `test-dns-answer`）
- 理解托管区域、私有/公网托管区域、Alias vs CNAME、TTL、健康检查、Resolver 与域名注册的区别

## 核心概念与组件角色

| 概念 | 说明 |
| :--- | :--- |
| **Route 53** | AWS 托管 DNS 服务，也提供域名注册 |
| **Hosted Zone（托管区域）** | DNS 记录容器；分公网和私有 |
| **Private Hosted Zone** | 仅关联 VPC 内可解析，无需真实公网域名，常用于内部服务发现 |
| **Public Hosted Zone** | 面向公网；需要注册域名或外部 NS 委托 |
| **Record Set** | DNS 记录，常见类型 A / AAAA / CNAME / TXT / MX / Alias |
| **Alias 记录** | Route 53 特有，指向 AWS 资源（ALB、CloudFront、S3 等），不收费、支持根域 apex |
| **CNAME** | 指向另一个域名；**不能用于根域 apex** |
| **TTL** | 缓存时间；TTL 越低切换越快，但查询更多 |
| **Routing Policy** | Simple、Weighted、Failover、Latency、Geolocation、Multi-Value Answer |
| **Health Check** | 探测端点健康状态；故障转移/加权路由可据此切换 |
| **Route 53 Resolver** | VPC 内置 DNS（VPC CIDR `.2`）；混合云还可加 Inbound/Outbound Endpoint |
| **域名注册 vs DNS 托管** | 域名可在别处注册，DNS 托管在 Route 53；也可都在 Route 53 |

> 私有托管区域要正常解析，VPC 必须同时开启 `enableDnsSupport` 和 `enableDnsHostnames`。

> **关键限制**：`aws route53 test-dns-answer` **只能查询公网托管区域（Public Hosted Zone）**。对私有托管区域，该 API 不经过你的 VPC Resolver，无法返回私有记录。本实验的验证步骤改为在 VPC 内运行 Lambda 或 EC2 执行 DNS 查询。

## 业务场景与考试题型对应

| 场景 | 方案 |
| :--- | :--- |
| 内部服务发现（db.internal / api.internal） | Route 53 Private Hosted Zone 关联 VPC |
| 金丝雀发布 / 蓝绿流量分配 | Weighted 路由（如 90/10） |
| 主备灾备切换 | Failover 路由 + 健康检查（PRIMARY/SECONDARY） |
| 全球低延迟 | Latency 路由 |
| 按用户地域路由 | Geolocation / Geoproximity |
| 客户端简单负载分摊 | Multi-Value Answer + 健康检查 |
| 根域指向 ALB/CloudFront | Alias 记录（CNAME 不能用根域） |
| 混合云 DNS 转发 | Route 53 Resolver Inbound/Outbound Endpoint + Rules |

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “不能买域名但要做内部 DNS” | Private Hosted Zone |
| “主站故障自动切到备用端点” | Failover 路由 + Health Check |
| “10% 流量到新版本” | Weighted 路由 |
| “根域 example.com 指向 ALB” | Alias 记录 |
| “CNAME 不能用在根域” | 改用 Alias 或做 www 子域 |
| “VPC 内解析不了私有区域” | 检查 VPC 是否关联托管区域、是否开启 DNS support/hostnames |
| “跨账号/跨 VPC 共享私有 DNS” | 关联多个 VPC 或用 Resolver Rules + RAM 共享 |

## 架构与数据流

```text
VPC (10.88.0.0/16, us-east-1)
  ├─ enableDnsSupport=true
  ├─ enableDnsHostnames=true
  ├─ 子网 10.88.1.0/24（用于 Lambda/EC2 在 VPC 内做 DNS 解析验证）
  └─ 关联 Private Hosted Zone: saa-lab14.internal
        ├─ app.saa-lab14.internal      A 10.88.0.10（Simple）
        ├─ api.saa-lab14.internal      Weighted 90% -> 10.88.0.11
        │                              Weighted 10% -> 10.88.0.12
        ├─ failover.saa-lab14.internal Failover PRIMARY   -> 10.88.0.21（绑定健康检查）
        │                              Failover SECONDARY -> 10.88.0.22
        └─ 验证：VPC 内 Lambda 执行 socket.gethostbyname，或 VPC 内 EC2 执行 dig
```

## 实验步骤

### 0. 前置检查与变量设置

```bash
# 进入实验目录并激活虚拟环境
cd ~/ssa
source .venv/bin/activate

# 确认当前身份和默认区域，避免在错误账号/区域创建资源
aws sts get-caller-identity
aws configure get region

# 定义本实验使用的区域和私有域名
export REGION_A=us-east-1
export ZONE_NAME="saa-lab14.internal"
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

---

### 1. 创建 VPC、开启 DNS 属性并创建子网

私有托管区域要解析，VPC 必须开启 DNS Support 和 DNS Hostnames。后面验证私有 DNS 需要在 VPC 内运行 Lambda，因此额外创建一个子网。

```bash
# 创建实验专用 VPC（CIDR 10.88.0.0/16）
export VPC_ID=$(aws ec2 create-vpc \
  --region "$REGION_A" \
  --cidr-block 10.88.0.0/16 \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=saa-lab14-vpc}]' \
  --query 'Vpc.VpcId' --output text)

echo "VPC_ID=$VPC_ID"

# 开启 DNS 支持：VPC 内置 Route 53 Resolver 才能解析
aws ec2 modify-vpc-attribute \
  --region "$REGION_A" \
  --vpc-id "$VPC_ID" \
  --enable-dns-support

# 开启 DNS 主机名
aws ec2 modify-vpc-attribute \
  --region "$REGION_A" \
  --vpc-id "$VPC_ID" \
  --enable-dns-hostnames

# 验证两个属性均为 true
aws ec2 describe-vpc-attribute --region "$REGION_A" --vpc-id "$VPC_ID" --attribute enableDnsSupport
aws ec2 describe-vpc-attribute --region "$REGION_A" --vpc-id "$VPC_ID" --attribute enableDnsHostnames

# 创建子网，用于后续把 Lambda 放入 VPC 内验证私有 DNS 解析
export SUBNET_ID=$(aws ec2 create-subnet \
  --region "$REGION_A" \
  --vpc-id "$VPC_ID" \
  --cidr-block 10.88.1.0/24 \
  --availability-zone "${REGION_A}a" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab14-subnet}]' \
  --query 'Subnet.SubnetId' --output text)

echo "SUBNET_ID=$SUBNET_ID"

# 获取 VPC 默认安全组，Lambda 放入 VPC 时需要指定安全组
export SG_ID=$(aws ec2 describe-security-groups \
  --region "$REGION_A" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=default" \
  --query 'SecurityGroups[0].GroupId' --output text)

echo "SG_ID=$SG_ID"
```

**对应控制台 UI**：

1. VPC 控制台切到 `us-east-1` → **创建 VPC** → 选择 **仅 VPC**，CIDR `10.88.0.0/16`，名称 `saa-lab14-vpc`
2. 选中该 VPC → **操作** → **编辑 VPC 设置** → 勾选 **启用 DNS 解析**、**启用 DNS 主机名** → 保存
3. 在 VPC 左侧 **子网** → **创建子网**：VPC 选 `saa-lab14-vpc`，CIDR `10.88.1.0/24`，可用区 `us-east-1a`，名称 `saa-lab14-subnet`
4. 在 VPC 左侧 **安全组** 中确认默认安全组存在，记录其 ID

---

### 2. 创建 Route 53 私有托管区域并关联 VPC

```bash
# 幂等令牌，避免重复创建同一个 change
CALLER_REF="saa-lab14-$(date +%s)"

# 创建私有托管区域并关联 VPC
# --hosted-zone-config PrivateZone=true 表示私有区域
# HostedZone.Id 返回形如 /hostedzone/ZXXXX，去掉前缀方便后续使用
export ZONE_ID=$(aws route53 create-hosted-zone \
  --name "$ZONE_NAME" \
  --vpc VPCRegion="$REGION_A",VPCId="$VPC_ID" \
  --caller-reference "$CALLER_REF" \
  --hosted-zone-config Comment="SAA Lab14 private zone",PrivateZone=true \
  --query 'HostedZone.Id' --output text | sed 's#^/hostedzone/##')

echo "ZONE_ID=$ZONE_ID"

# 确认 PrivateZone=true 且 VPCs 中已包含实验 VPC
aws route53 get-hosted-zone --id "$ZONE_ID" \
  --query 'HostedZone.{Id:Id,Name:Name,PrivateZone:Config.PrivateZone,VPCs:VPCs}' \
  --output json

# 查看自动生成的 NS 与 SOA 记录
aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
  --query 'ResourceRecordSets[].{Name:Name,Type:Type,TTL:TTL}' \
  --output table
```

**对应控制台 UI**：

1. Route 53 控制台 → **托管区域** → **创建托管区域**
2. 域名填 `saa-lab14.internal`
3. 类型选 **私有托管区域**
4. 关联 VPC 选 `saa-lab14-vpc`（区域 `us-east-1`）→ 创建
5. 进入托管区域，可以看到 NS 和 SOA 记录

---

### 3. 创建 Simple / Weighted / Failover 记录

```bash
# 说明：
# - Simple 记录：app -> 10.88.0.10
# - Weighted 记录：同名同类型 api 需要拆成两条，每条一个 Weight（整数）和唯一 SetIdentifier
# - Failover 记录：failover 拆成 PRIMARY / SECONDARY 两条，同样需要唯一 SetIdentifier
#   （CLI 允许 PRIMARY 暂不绑 HealthCheckId；第 4 步再 UPSERT 绑定）
cat <<EOF > /tmp/saa-lab14-records.json
{
  "Comment": "Create simple, weighted, failover records",
  "Changes": [
    {
      "Action": "CREATE",
      "ResourceRecordSet": {
        "Name": "app.saa-lab14.internal",
        "Type": "A",
        "TTL": 60,
        "ResourceRecords": [{"Value": "10.88.0.10"}]
      }
    },
    {
      "Action": "CREATE",
      "ResourceRecordSet": {
        "Name": "api.saa-lab14.internal",
        "Type": "A",
        "SetIdentifier": "w-primary-90",
        "Weight": 90,
        "TTL": 60,
        "ResourceRecords": [{"Value": "10.88.0.11"}]
      }
    },
    {
      "Action": "CREATE",
      "ResourceRecordSet": {
        "Name": "api.saa-lab14.internal",
        "Type": "A",
        "SetIdentifier": "w-secondary-10",
        "Weight": 10,
        "TTL": 60,
        "ResourceRecords": [{"Value": "10.88.0.12"}]
      }
    },
    {
      "Action": "CREATE",
      "ResourceRecordSet": {
        "Name": "failover.saa-lab14.internal",
        "Type": "A",
        "SetIdentifier": "failover-primary",
        "Failover": "PRIMARY",
        "TTL": 60,
        "ResourceRecords": [{"Value": "10.88.0.21"}]
      }
    },
    {
      "Action": "CREATE",
      "ResourceRecordSet": {
        "Name": "failover.saa-lab14.internal",
        "Type": "A",
        "SetIdentifier": "failover-secondary",
        "Failover": "SECONDARY",
        "TTL": 60,
        "ResourceRecords": [{"Value": "10.88.0.22"}]
      }
    }
  ]
}
EOF

# 提交变更并等待 INSYNC
CHANGE_ID=$(aws route53 change-resource-record-sets \
  --hosted-zone-id "$ZONE_ID" \
  --change-batch file:///tmp/saa-lab14-records.json \
  --query 'ChangeInfo.Id' --output text | sed 's#^/change/##')

aws route53 wait resource-record-sets-changed --id "$CHANGE_ID"

# 查看所有记录
aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
  --query 'ResourceRecordSets[].{
    Name:Name,
    Type:Type,
    SetId:SetIdentifier,
    Weight:Weight,
    Failover:Failover,
    TTL:TTL,
    Records:ResourceRecords[].Value
  }' \
  --output json
```

**对应控制台 UI（注意常见报错）**：

1. **Simple 记录**：
   - 记录名 `app`，类型 A，值 `10.88.0.10`，TTL `60`
2. **Weighted 记录（要创建两次）**：
   - 第一次：记录名 `api`，类型 A，Routing policy 选 **Weighted**，Value 填 `10.88.0.11`（**只能一个 IP**），Weight 填 `90`（**只能一个整数，不能填 90/10**），Record ID 填 `api-weighted-90`
   - 第二次：重新点 Create record，记录名 `api`，类型 A，Routing policy 选 Weighted，Value 填 `10.88.0.12`，Weight 填 `10`，Record ID 填 `api-weighted-10`
3. **Failover 记录**：
   - 同屏或分两次创建 Record 1 / Record 2：
     - PRIMARY：记录名 `failover`，类型 A，Value `10.88.0.21`，Failover type 选 `Primary`，Record ID `failover-primary`，**Health check ID 在 UI 必选**（见第 4 步先建健康检查再回来选）
     - SECONDARY：记录名 `failover`，类型 A，Value `10.88.0.22`，Failover type 选 `Secondary`，Record ID `failover-secondary`，Health check ID 可留空

---

### 4. 创建健康检查并绑定 PRIMARY

> 注意：`10.88.0.21` 是私网 IP，Route 53 **公网健康检查（Public endpoint）探测不到它**。轻量实验里我们创建一个公网可达的替代健康检查（如探测 `aws.amazon.com` HTTPS `/`），用来练习 Failover 绑定与切换。  
> 如果想真正探测私有端点，UI 里可以选择 **Private endpoint**（需要额外 VPC 权限/ENI 配置），或使用 **CloudWatch alarm** 健康检查。

```bash
# 创建一个 HTTPS 公网健康检查，探测 aws.amazon.com，用于演示绑定与切换
export HC_ID=$(aws route53 create-health-check \
  --caller-reference "saa-lab14-hc-$(date +%s)" \
  --health-check-config '{
    "Type": "HTTPS",
    "FullyQualifiedDomainName": "aws.amazon.com",
    "Port": 443,
    "ResourcePath": "/",
    "RequestInterval": 30,
    "FailureThreshold": 3
  }' \
  --query 'HealthCheck.Id' --output text)

echo "HC_ID=$HC_ID"

# 把健康检查绑定到 failover PRIMARY 记录（UPSERT 更新已有记录）
cat <<EOF > /tmp/saa-lab14-failover-hc.json
{
  "Comment": "Attach health check to primary failover record",
  "Changes": [
    {
      "Action": "UPSERT",
      "ResourceRecordSet": {
        "Name": "failover.saa-lab14.internal",
        "Type": "A",
        "SetIdentifier": "failover-primary",
        "Failover": "PRIMARY",
        "TTL": 60,
        "HealthCheckId": "$HC_ID",
        "ResourceRecords": [{"Value": "10.88.0.21"}]
      }
    }
  ]
}
EOF

aws route53 change-resource-record-sets \
  --hosted-zone-id "$ZONE_ID" \
  --change-batch file:///tmp/saa-lab14-failover-hc.json >/dev/null

# 查看健康检查状态（HEALTHY / UNHEALTHY），需要等几十秒探测
aws route53 get-health-check-status --health-check-id "$HC_ID" --output json
```

**对应控制台 UI**：

1. Route 53 控制台 → **运行状况检查** → **创建运行状况检查**
2. 按下面填写：
   - Name：`saa-lab14-hc`
   - Resource：**Public endpoint**
   - Specify endpoint by：**Domain name**
   - Domain name：`aws.amazon.com`
   - Protocol：`HTTPS`，Port：`443`，Path：`/`
   - 其余默认 → 创建
3. 回到托管区域 → 编辑 `failover` 的 PRIMARY 记录（Record ID `failover-primary`）→ 点刷新图标 → 关联该健康检查 → 保存
4. SECONDARY 记录不需要健康检查 ID

> **如何模拟故障转移**：把健康检查的 Path 改成 `/not-found`（返回 404 即 UNHEALTHY），或指向不可达端口，等 1–2 分钟后在 VPC 内再次查询 `failover.saa-lab14.internal`，应返回 SECONDARY 的 `10.88.0.22`。验证完改回 `/` 或删除健康检查。

---

### 5. 在 VPC 内验证私有 DNS（不能用 `test-dns-answer`）

`aws route53 test-dns-answer` 仅支持 Public Hosted Zone，不能用于私有托管区域。  
这里用 **VPC 内 Lambda** 调 `socket.gethostbyname` 验证；Lambda 不需要互联网出口，也能被控制面调用执行。

```bash
# 1) 创建 Lambda 执行角色
cat <<'EOF' > /tmp/saa-lab14-lambda-trust.json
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
  --role-name saa-lab14-lambda-role \
  --assume-role-policy-document file:///tmp/saa-lab14-lambda-trust.json \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab14-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

sleep 10

# 2) 创建解析函数代码
mkdir -p /tmp/saa-lab14-lambda
cat <<'EOF' > /tmp/saa-lab14-lambda/index.py
import socket

def handler(event, context):
    hostname = event.get("hostname", "app.saa-lab14.internal")
    try:
        return socket.gethostbyname_ex(hostname)
    except Exception as e:
        return {"error": str(e), "hostname": hostname}
EOF

cd /tmp/saa-lab14-lambda
zip -r function.zip index.py
cd ~/ssa

# 3) 创建 Lambda 并放入实验 VPC 子网
FUNCTION_NAME="saa-lab14-dns-fn"

aws lambda create-function \
  --function-name "$FUNCTION_NAME" \
  --runtime python3.12 \
  --role "$ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab14-lambda/function.zip \
  --vpc-config SubnetIds="$SUBNET_ID",SecurityGroupIds="$SG_ID"

# 等函数 Active，且 VPC ENI 就绪
aws lambda wait function-active --function-name "$FUNCTION_NAME"
sleep 10

# 4) 调用函数验证 Simple 记录
aws lambda invoke \
  --function-name "$FUNCTION_NAME" \
  --payload '{"hostname":"app.saa-lab14.internal"}' \
  /tmp/saa-lab14-out-app.json >/dev/null
cat /tmp/saa-lab14-out-app.json

# 5) 调用函数验证 Weighted 记录（多调用几次观察 90/10 分布）
for i in 1 2 3 4 5; do
  aws lambda invoke \
    --function-name "$FUNCTION_NAME" \
    --payload '{"hostname":"api.saa-lab14.internal"}' \
    /tmp/saa-lab14-out-api.json >/dev/null
  echo "Call $i: $(cat /tmp/saa-lab14-out-api.json)"
done

# 6) 调用函数验证 Failover 记录
aws lambda invoke \
  --function-name "$FUNCTION_NAME" \
  --payload '{"hostname":"failover.saa-lab14.internal"}' \
  /tmp/saa-lab14-out-failover.json >/dev/null
cat /tmp/saa-lab14-out-failover.json
```

预期：

- `app` 返回 `["app.saa-lab14.internal", [], ["10.88.0.10"]]`
- `api` 多次调用会看到 `10.88.0.11` 居多，偶尔 `10.88.0.12`
- `failover` 初始应返回 `10.88.0.21`（PRIMARY）

> **备选：在 VPC 内 EC2 用 dig 验证**  
> 需要给 VPC 加子网 + 路由到 IGW 或 SSM 等才能登录执行 `dig app.saa-lab14.internal`。如果只想验证结果，VPC 内 Lambda 更轻量。  
> 如果 UI 里已创建 EC2，可在实例内执行：  
> `dig +short app.saa-lab14.internal`  
> `dig +short api.saa-lab14.internal`  
> `dig +short failover.saa-lab14.internal`

---

## 清理

### 为什么清理顺序重要

- **私有托管区域关联了 VPC**：必须先删除托管区域内的非默认记录 → 删除托管区域（或解除 VPC 关联），否则 `delete-vpc` 会报依赖。
- **健康检查**：单独存在于 Route 53 全局，删除托管区域不会自动删除健康检查，需要 `delete-health-check`。
- **Lambda 在 VPC 内**：删除 Lambda 后 ENI 释放可能有延迟，再删子网/安全组/VPC。
- **Route 53 是全局服务**：不受 `-r region` 影响。

### 手动清理顺序

```bash
# 1. 删除 Lambda 函数
aws lambda delete-function --function-name saa-lab14-dns-fn || true

# 2. 删除托管区域中除 NS/SOA 外的所有记录
aws route53 list-resource-record-sets \
  --hosted-zone-id "$ZONE_ID" \
  --output json \
| jq '[.ResourceRecordSets[] | select(.Type != "NS" and .Type != "SOA") | {Action: "DELETE", ResourceRecordSet: .}] | {Changes: .}' \
> /tmp/saa-lab14-delete-records.json

if jq -e '.Changes | length > 0' /tmp/saa-lab14-delete-records.json >/dev/null; then
  aws route53 change-resource-record-sets \
    --hosted-zone-id "$ZONE_ID" \
    --change-batch file:///tmp/saa-lab14-delete-records.json
fi

# 3. 删除私有托管区域（关联 VPC 会随区域删除解除；也可先 disassociate-vpc-from-hosted-zone）
aws route53 delete-hosted-zone --id "$ZONE_ID" || true

# 4. 删除健康检查（如创建了）
[ -n "${HC_ID:-}" ] && aws route53 delete-health-check --health-check-id "$HC_ID" || true

# 5. 删除 Lambda IAM 角色
aws iam detach-role-policy \
  --role-name saa-lab14-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role --role-name saa-lab14-lambda-role || true

# 6. 等待 Lambda ENI 释放后删除子网与 VPC
sleep 20
aws ec2 delete-subnet --region "$REGION_A" --subnet-id "$SUBNET_ID" || true
aws ec2 delete-vpc --region "$REGION_A" --vpc-id "$VPC_ID" || true
```

**对应控制台 UI 清理**：

1. Lambda 控制台 → 删除 `saa-lab14-dns-fn`
2. Route 53 → 健康检查 → 删除 `saa-lab14-hc`
3. Route 53 → 托管区域 → 进入 `saa-lab14.internal` → 删除自建记录 → 删除托管区域
4. IAM → 角色 → 删除 `saa-lab14-lambda-role`
5. VPC → 子网 → 删除 `saa-lab14-subnet`；VPC → 删除 `saa-lab14-vpc`

### 给 `aws_cleanup.sh` 补 Route 53 清理

在全局清理部分新增函数并在主流程调用（放在 CloudFront、S3 之后）：

```bash
# ==============================================================================
# 全局 Route 53 清理（托管区域 + 健康检查）
# ==============================================================================
cleanup_route53() {
    log_info "=== 全局 Route 53 清理 ==="

    # 1. 删除健康检查
    local hc_ids
    hc_ids=$(aws route53 list-health-checks \
        --query "HealthChecks[].Id" --output text 2>/dev/null || true)
    for hc in $(filter_valid $hc_ids); do
        execute_or_print "Route53 Health Check: $hc" \
            aws route53 delete-health-check --health-check-id "$hc"
    done

    # 2. 删除托管区域（先删非 NS/SOA 记录）
    local zone_ids
    zone_ids=$(aws route53 list-hosted-zones \
        --query "HostedZones[].Id" --output text 2>/dev/null || true)

    for raw_id in $(filter_valid $zone_ids); do
        local zone_id
        zone_id=$(echo "$raw_id" | sed 's#^/hostedzone/##')

        if [[ "$MODE" == "dry-run" ]]; then
            echo "  [DRY-RUN] 发现资源: Route53 Hosted Zone: $zone_id"
            echo "            -> 步骤: 删除非 NS/SOA 记录 -> delete-hosted-zone"
            continue
        fi

        local del_json="/tmp/r53-${zone_id}-delete.json"
        aws route53 list-resource-record-sets \
            --hosted-zone-id "$zone_id" \
            --output json 2>/dev/null \
        | jq '[.ResourceRecordSets[] | select(.Type != "NS" and .Type != "SOA") | {Action: "DELETE", ResourceRecordSet: .}] | {Changes: .}' \
        > "$del_json" 2>/dev/null || true

        if [[ -s "$del_json" ]] && jq -e '.Changes | length > 0' "$del_json" >/dev/null 2>&1; then
            aws route53 change-resource-record-sets \
                --hosted-zone-id "$zone_id" \
                --change-batch "file://${del_json}" >/dev/null 2>&1 || true
        fi

        execute_or_print "Route53 Hosted Zone: $zone_id" \
            aws route53 delete-hosted-zone --id "$zone_id"

        rm -f "$del_json"
    done
}
```

主流程调用顺序：

```bash
cleanup_cloudfront
cleanup_s3
cleanup_route53
```

> 注意：`cleanup_route53` 会删除账号下所有托管区域与健康检查，如果账号里还有生产托管区域，请加名称前缀（例如只删 `saa-lab14`）或手动清理。