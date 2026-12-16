# SAA Lab 6B：VPC 分层安全（NACL + 安全组 + 子网隔离）

## 实验目标
- 创建独立 VPC、公有子网、私有子网
- 创建 IGW、公有路由表并关联公有子网
- 私有子网关联自定义 NACL，配置入站/出站规则，验证无状态
- 创建 Web SG / App SG，实现安全组引用
- 对比安全组与网络 ACL 的差异

## 核心考点

| 特性 | 安全组 Security Group | 网络 ACL |
| :--- | :--- | :--- |
| 作用层级 | 实例/ENI 级 | 子网级 |
| 状态 | 有状态，返回流量自动放行 | 无状态，返回流量必须显式允许 |
| 规则类型 | 仅 Allow | Allow + Deny |
| 规则评估 | 全部评估 | 按编号从小到大，命中即停 |
| 默认入站 | 拒绝 | 默认 NACL 全放行；自定义 NACL 默认全拒绝 |
| 典型考点 | SG 引用 SG 做分层访问 | 临时端口 1024-65535 返回流量 |

---

## Web / App / DB 分层角色与业务场景

本实验里的 `Web SG` 和 `App SG` **不是 AWS 特殊资源**，只是给安全组起的角色名，用来演示经典三层架构的分层访问控制。

### 典型三层架构

```text
公网用户
  │
  ▼
Web 层（公有子网，对外暴露）
  ALB / Nginx / Web 服务器
  安全组：Web SG
  入站：80/443 来自 0.0.0.0/0
  │
  ▼ 只允许 Web SG 来源访问
App 层（私有子网，仅内网）
  业务 API / Java / Python 应用服务
  安全组：App SG
  入站：8080/3306 仅来自 Web SG
  │
  ▼ 只允许 App SG 来源访问
数据层（私有子网，仅内网）
  RDS / ElastiCache 等
  安全组：DB SG
  入站：3306 仅来自 App SG
```

### 角色对照表

| 角色 | 位置 | 典型组件 | 是否暴露公网 | 安全组规则 |
| :--- | :--- | :--- | :--- | :--- |
| **Web 层** | 公有子网 | ALB、Nginx、Web EC2 | 是 | 入站 80/443 来自 `0.0.0.0/0` |
| **App 层** | 私有子网 | API 服务、应用服务器 | 否 | 入站 8080/3306 **仅来自 Web SG** |
| **数据层** | 私有子网 | RDS、ElastiCache | 否 | 入站 3306 **仅来自 App SG** |

> Lab 6B 只创建 `WEB_SG` 和 `APP_SG` 两个安全组对象，不实际启动 EC2，目的是验证规则引用关系。

### 业务场景示例

| 场景 | 需求 | 安全组配置 |
| :--- | :--- | :--- |
| 电商网站 | 公网只能访问负载均衡；应用服务器不能直连；数据库只能应用访问 | Web SG 放 80/443；App SG 源写 Web SG；DB SG 源写 App SG |
| 内部 API | 只有 API Gateway/ALB 能调内部服务 | App SG 入站源写 LB 的 SG |
| 微服务 | 只有订单服务能调支付服务 | 支付 SG 入站源写订单 SG |
| 运维跳板 | 只有跳板机能 SSH 内网实例 | 内网 SG 的 22 端口源写 Bastion SG |

### 为什么 App SG 写 `--source-group $WEB_SG` 而不是 CIDR

```bash
aws ec2 authorize-security-group-ingress \
  --group-id "$APP_SG" \
  --protocol tcp --port 8080 \
  --source-group "$WEB_SG"
```

含义：**只有绑定了 Web SG 的实例/ENI，才能访问绑定 App SG 的实例的 8080 端口。**

| 好处 | 说明 |
| :--- | :--- |
| 最小权限 | 不把整个子网网段放进来，只放行 Web 层角色 |
| IP 变化免改规则 | Web 层 Auto Scaling 扩容/换 IP，只要 SG 不变，自动获得权限 |
| 天然分层 | 公网只能打到 Web 层，不能直连 App/DB |
| 可审计 | 安全组之间引用关系清晰，方便排查 |

### 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “只有负载均衡器可以访问应用服务器” | App SG 入站源写 ALB 的 SG |
| “应用服务器不能从公网直接访问” | App 放私有子网，SG 不写 `0.0.0.0/0` |
| “数据库只能被应用层访问” | DB SG 入站源写 App SG |
| “NACL 返回流量不通” | 无状态，出站放行临时端口 1024-65535 |
| “子网级拒绝某 IP” | 用 NACL Deny 规则，SG 不能写 Deny |

---

## 数据流与路由关系

```text
公网客户端
  └─> IGW
        └─> 公有子网 (0.0.0.0/0 -> IGW)
              └─> Web 层 / Web SG
                    └─ 仅允许来自 Web SG -> App SG 的 8080/3306
                          └─> 私有子网
                                └─ 自定义 NACL：入站允许 80/443/3306，
                                   出站允许 1024-65535 返回流量
```

| 资源 | 作用 | 关键配置 |
| :--- | :--- | :--- |
| 公有子网 | 可访问公网 | 路由表 `0.0.0.0/0 -> IGW` |
| 私有子网 | 无公网出口 | 使用 VPC 默认主路由表，仅 `local` |
| 自定义 NACL | 子网级防火墙 | 入站 80/443/3306，出站临时端口 |
| Web SG | 实例级防火墙 | 入站 80/443 来自 0.0.0.0/0 |
| App SG | 实例级防火墙 | 入站 3306/8080 仅来自 Web SG |

---

## 实验步骤

### 0. 前置检查

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1
```

### 1. 创建 VPC 和两个子网

```bash
VPC_ID=$(aws ec2 create-vpc \
  --cidr-block 10.66.0.0/16 \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=saa-lab6b-vpc}]' \
  --query 'Vpc.VpcId' --output text)

aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames

AZ=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[0].ZoneName' --output text)

PUB_SUBNET=$(aws ec2 create-subnet \
  --vpc-id "$VPC_ID" \
  --cidr-block 10.66.1.0/24 \
  --availability-zone "$AZ" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab6b-public}]' \
  --query 'Subnet.SubnetId' --output text)

PRIV_SUBNET=$(aws ec2 create-subnet \
  --vpc-id "$VPC_ID" \
  --cidr-block 10.66.2.0/24 \
  --availability-zone "$AZ" \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab6b-private}]' \
  --query 'Subnet.SubnetId' --output text)

echo "VPC_ID=$VPC_ID"
echo "PUB_SUBNET=$PUB_SUBNET"
echo "PRIV_SUBNET=$PRIV_SUBNET"
```

### 2. 创建 IGW 和公有路由表

```bash
IGW_ID=$(aws ec2 create-internet-gateway \
  --tag-specifications 'ResourceType=internet-gateway,Tags=[{Key=Name,Value=saa-lab6b-igw}]' \
  --query 'InternetGateway.InternetGatewayId' --output text)

aws ec2 attach-internet-gateway --vpc-id "$VPC_ID" --internet-gateway-id "$IGW_ID"

PUB_RT=$(aws ec2 create-route-table \
  --vpc-id "$VPC_ID" \
  --tag-specifications 'ResourceType=route-table,Tags=[{Key=Name,Value=saa-lab6b-public-rt}]' \
  --query 'RouteTable.RouteTableId' --output text)

aws ec2 create-route \
  --route-table-id "$PUB_RT" \
  --destination-cidr-block 0.0.0.0/0 \
  --gateway-id "$IGW_ID"

aws ec2 associate-route-table \
  --route-table-id "$PUB_RT" \
  --subnet-id "$PUB_SUBNET"

echo "IGW_ID=$IGW_ID"
echo "PUB_RT=$PUB_RT"
```

> 私有子网不关联这张公有 RTB，继续使用 VPC 默认主路由表，只有 `local` 路由。

### 3. 创建自定义 NACL 并关联私有子网

```bash
NACL_ID=$(aws ec2 create-network-acl \
  --vpc-id "$VPC_ID" \
  --tag-specifications 'ResourceType=network-acl,Tags=[{Key=Name,Value=saa-lab6b-private-nacl}]' \
  --query 'NetworkAcl.NetworkAclId' --output text)

ASSOC_ID=$(aws ec2 describe-network-acls \
  --filters "Name=association.subnet-id,Values=$PRIV_SUBNET" \
  --query 'NetworkAcls[0].Associations[0].NetworkAclAssociationId' \
  --output text)

echo "ASSOC_ID=$ASSOC_ID"

aws ec2 replace-network-acl-association \
  --association-id "$ASSOC_ID" \
  --network-acl-id "$NACL_ID"

echo "NACL_ID=$NACL_ID"
```

### 4. 配置 NACL 规则（无状态）

允许来自公有子网的 80/443/3306 入站：

```bash
for PORT in 80 443 3306; do
  aws ec2 create-network-acl-entry \
    --network-acl-id "$NACL_ID" \
    --rule-number "$PORT" \
    --protocol tcp \
    --rule-action allow \
    --ingress \
    --cidr-block 10.66.1.0/24 \
    --port-range From=$PORT,To=$PORT
done
```

允许返回流量到公有子网的临时端口：

```bash
aws ec2 create-network-acl-entry \
  --network-acl-id "$NACL_ID" \
  --rule-number 100 \
  --protocol tcp \
  --rule-action allow \
  --egress \
  --cidr-block 10.66.1.0/24 \
  --port-range From=1024,To=65535
```

查看 NACL 规则：

```bash
aws ec2 describe-network-acls \
  --network-acl-ids "$NACL_ID" \
  --query 'NetworkAcls[0].Entries[]' \
  --output table
```

> 自定义 NACL 默认拒绝所有；未放行的流量会被子网级拒绝，即使安全组允许也不行。

### 5. 创建分层安全组

```bash
WEB_SG=$(aws ec2 create-security-group \
  --group-name saa-lab6b-web-sg \
  --description "SAA Lab6B Web SG" \
  --vpc-id "$VPC_ID" \
  --query 'GroupId' --output text)

echo "WEB_SG=$WEB_SG"

APP_SG=$(aws ec2 create-security-group \
  --group-name saa-lab6b-app-sg \
  --description "SAA Lab6B App SG" \
  --vpc-id "$VPC_ID" \
  --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress \
  --group-id "$WEB_SG" \
  --protocol tcp --port 80 --cidr 0.0.0.0/0

aws ec2 authorize-security-group-ingress \
  --group-id "$WEB_SG" \
  --protocol tcp --port 443 --cidr 0.0.0.0/0

for PORT in 3306 8080; do
  aws ec2 authorize-security-group-ingress \
    --group-id "$APP_SG" \
    --protocol tcp --port "$PORT" --source-group "$WEB_SG"
done

echo "WEB_SG=$WEB_SG"
echo "APP_SG=$APP_SG"
```

### 6. 验证配置

查看公有/私有路由：

```bash
aws ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'RouteTables[].{
    Id:RouteTableId,
    Assoc:Associations[].SubnetId,
    Main:Associations[].Main,
    Routes:Routes[].{
      Dest:DestinationCidrBlock,
      Gateway:GatewayId,
      State:State
    }
  }' \
  --output json
```

预期：
- 公有子网关联 `PUB_RT`，有 `0.0.0.0/0 -> igw-...`
- 私有子网关联默认主 RTB，只有 `10.66.0.0/16 -> local`

查看安全组规则：

```bash
aws ec2 describe-security-groups \
  --group-ids "$WEB_SG" "$APP_SG" \
  --query 'SecurityGroups[].{
    Name:GroupName,
    Id:GroupId,
    Ingress:IpPermissions
  }' \
  --output json
```

预期：
- `saa-lab6b-web-sg` 入站 80/443 来自 `0.0.0.0/0`
- `saa-lab6b-app-sg` 入站 3306/8080 的 `UserIdGroupPairs` 指向 `$WEB_SG`

## 清理

优先用更新后的 `aws_cleanup.sh`，它会按正确顺序处理 VPC Endpoint、ENI、安全组多轮重试、子网、自定义路由表、IGW、NACL、VPC：

```bash
./aws_cleanup.sh --dry-run -r us-east-1
./aws_cleanup.sh --force-delete -r us-east-1
```

如果手动清理，注意顺序：

```bash
# 1. 先删被引用的 APP_SG，再删 WEB_SG
aws ec2 delete-security-group --group-id "$APP_SG" || true
aws ec2 delete-security-group --group-id "$WEB_SG" || true

# 2. 先删子网，解除 NACL/RTB 关联
aws ec2 delete-subnet --subnet-id "$PRIV_SUBNET" || true
aws ec2 delete-subnet --subnet-id "$PUB_SUBNET" || true

# 3. 删除自定义路由表
aws ec2 delete-route-table --route-table-id "$PUB_RT" || true

# 4. 解绑并删除 IGW
aws ec2 detach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID" || true
aws ec2 delete-internet-gateway --internet-gateway-id "$IGW_ID" || true

# 5. 删除自定义 NACL
aws ec2 delete-network-acl --network-acl-id "$NACL_ID" || true

# 6. 删除 VPC
aws ec2 delete-vpc --vpc-id "$VPC_ID" || true
```