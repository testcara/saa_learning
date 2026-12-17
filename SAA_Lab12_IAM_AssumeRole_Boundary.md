# SAA Lab 12：IAM AssumeRole + 权限边界 + STS 临时凭证

## 实验目标

- 理解 STS、AssumeRole、Trust Policy、Identity Policy、Permissions Boundary 的协作关系
- 创建自定义权限边界策略
- 创建带权限边界的 IAM 角色，并附加 AdministratorAccess
- 让调用者（如 `dev-alice`）通过 AssumeRole 获取临时凭证
- 验证：有效权限 = 身份策略 ∩ 权限边界
- 对比权限边界与 SCP，区分 Execution Role 与 AssumeRole

## 核心概念

### STS（Security Token Service）

STS 是颁发**临时安全凭证**的服务。任何 `sts:AssumeRole` 的底层结果都是拿到一组带有效期的凭证：

```text
AccessKeyId + SecretAccessKey + SessionToken
```

- 默认有效期 1 小时，可设 15 分钟–12 小时
- 到期自动失效，不需要手工轮换
- 跨账号、联合身份、服务角色都依赖 STS

### Trust Policy vs Identity Policy

| 策略 | 挂在哪里 | 回答什么问题 |
| :--- | :--- | :--- |
| **Trust Policy（信任策略）** | 角色本身 | 谁可以 AssumeRole 这个角色（资源策略） |
| **Identity Policy（身份策略）** | 用户/角色/组 | 这个身份能对哪些资源做什么操作 |
| **Permissions Boundary** | 用户或角色 | 这个身份的最大权限上限（Allow 白名单，不授予权限） |

要让调用者成功 AssumeRole，必须同时满足：

1. 调用者的 Identity Policy 允许 `sts:AssumeRole` 且 `Resource` 是**目标 Role ARN**
2. 目标 Role 的 Trust Policy 信任调用者或其所在账号
3. 调用者/角色没有被边界或 SCP 拦住

> 注意：`sts:AssumeRole` 的 Resource 必须是 `arn:aws:iam::<account>:role/<role-name>`，不能写 `user/...`。

### Permissions Boundary vs SCP

| 特性 | Permissions Boundary | SCP（Service Control Policy） |
| :--- | :--- | :--- |
| 作用对象 | 单个 IAM 用户或角色 | AWS Organizations 的整个账户或 OU |
| 机制 | 身份策略 ∩ 权限边界 | 账户级最大权限上限，覆盖账户内所有主体（含 root） |
| 是否授予权限 | 否，只限制上限 | 否，只限制上限 |
| 限制范围 | 只限制基于身份的策略；**资源策略直接授予的权限不受边界限制** | 限制账户内所有策略与操作 |
| 典型场景 | 防止开发者创建/附加角色时自我提权 | 组织级统一合规管控（如禁用某高风险服务） |

### Execution Role 与 AssumeRole

| 概念 | 含义 |
| :--- | :--- |
| **IAM Role** | 权限集合，包含信任策略 + 权限策略 |
| **AssumeRole** | 获取角色临时凭证的动作，由 STS 完成 |
| **Execution Role** | IAM Role 的一种用途：授予 AWS 服务（Lambda/EC2 等）运行时使用的角色 |
| **服务委托关系** | Lambda 的 Execution Role 在 Trust Policy 中信任 `lambda.amazonaws.com`，服务在运行时隐式帮你 AssumeRole |

## 数据流与调用关系

```text
调用者（dev-alice）
  └─ sts:AssumeRole（需 Identity Policy 允许 + Role Trust Policy 信任）
        └─> STS 返回临时凭证
              ├─ AccessKeyId / SecretAccessKey / SessionToken
              └─ 默认有效期 1 小时

使用临时凭证调用 AWS API
  └─> 鉴权：Role Identity Policy ∩ Permissions Boundary
        ├─ s3:ListAllMyBuckets → 允许
        ├─ s3:GetBucketLocation → 允许
        └─ s3:CreateBucket / iam:ListUsers → AccessDenied
```

| 环节 | 调用方 | 需要的配置/权限 | 关键点 |
| :--- | :--- | :--- | :--- |
| 创建边界策略 | 管理员 | `iam:CreatePolicy` | 只写 Allow 白名单 |
| 创建角色 | 管理员 | `iam:CreateRole` + `iam:PutRolePermissionsBoundary` | 同时设置 Trust Policy 和边界 |
| 给角色附加权限 | 管理员 | `iam:AttachRolePolicy` | 可附加 AdministratorAccess 测试边界压缩效果 |
| 调用者 AssumeRole | `dev-alice` | Identity Policy 允许 `sts:AssumeRole`；Trust Policy 信任她或本账号 | Resource 写 Role ARN |
| 使用临时凭证 | STS 会话 | Role Identity Policy ∩ Boundary | 任一未 Allow 即拒绝 |

## 业务场景

| 场景 | 用法 |
| :--- | :--- |
| 临时运维提权 | 平时只读，需要时 AssumeRole 获取限时权限 |
| 跨账号访问 | 账号 B 的 Role 信任账号 A，账号 A 用户 AssumeRole 访问 B 资源 |
| 第三方 SaaS 接入 | 信任第三方账号并用 ExternalId 防混淆代理攻击 |
| 权限边界防越权 | 允许开发者创建角色，但边界限制最大权限，防止自赋管理员 |
| 服务委托 | Lambda/EC2 用 Execution Role 访问其他 AWS 服务；用户创建资源时需 `iam:PassRole` |

## 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “即使附加 AdministratorAccess 仍要限制最大权限” | Permissions Boundary |
| “第三方跨账号临时访问，防混淆代理” | AssumeRole + ExternalId |
| “创建 Lambda 报 PassRole 权限不足” | 给用户 `iam:PassRole`，限制可传递的角色 ARN |
| “跨账号访问不想共享长期密钥” | Role + AssumeRole |
| “组织级统一禁止某服务” | SCP |
| “权限边界会不会授予权限” | 不会，只限制上限 |

## 实验步骤

### 0. 前置检查

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "ACCOUNT_ID=$ACCOUNT_ID"
```

> 本文档以账号 `248195881160`、调用者 `dev-alice` 为例。实际执行时以 `ACCOUNT_ID` 输出为准，注意不要写错账号 ID（例如误写成 `248195181260`）。

### 1. 创建权限边界策略

边界只允许两个 S3 只读操作：

```bash
cat <<'EOF' > /tmp/saa-lab12-boundary.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "BoundaryAllowListBuckets",
      "Effect": "Allow",
      "Action": [
        "s3:ListAllMyBuckets",
        "s3:GetBucketLocation"
      ],
      "Resource": "*"
    }
  ]
}
EOF

BOUNDARY_ARN=$(aws iam create-policy \
  --policy-name saa-lab12-boundary \
  --policy-document file:///tmp/saa-lab12-boundary.json \
  --query 'Policy.Arn' --output text)

echo "BOUNDARY_ARN=$BOUNDARY_ARN"
```

> 如果同名策略已存在，AWS 可能生成 `saa-lab12-boundary-1`。以返回的 ARN 为准。

### 2. 创建带边界的角色

Trust Policy 可以信任整个账号，也可以只信任 `dev-alice`。二选一：

#### 方式 A：信任当前账号（方便实验）

```bash
cat <<EOF > /tmp/saa-lab12-trust.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:aws:iam::${ACCOUNT_ID}:root"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF
```

#### 方式 B：最小权限，只信任 dev-alice

```bash
cat <<EOF > /tmp/saa-lab12-trust.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:aws:iam::${ACCOUNT_ID}:user/dev-alice"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF
```

创建角色并设置权限边界：

```bash
ROLE_NAME="saa-lab12-bounded-role"

ROLE_ARN=$(aws iam create-role \
  --role-name "$ROLE_NAME" \
  --assume-role-policy-document file:///tmp/saa-lab12-trust.json \
  --permissions-boundary "$BOUNDARY_ARN" \
  --query 'Role.Arn' --output text)

echo "ROLE_ARN=$ROLE_ARN"
```

如果角色已存在，更新信任策略：

```bash
aws iam update-assume-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-document file:///tmp/saa-lab12-trust.json
```

给角色附加 `AdministratorAccess`，用来验证边界压缩有效权限：

```bash
aws iam attach-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
```

确认角色与边界：

```bash
aws iam get-role --role-name "$ROLE_NAME" \
  --query 'Role.{
    Arn:Arn,
    Boundary:PermissionsBoundary.PermissionsBoundaryArn,
    Trust:AssumeRolePolicyDocument
  }' \
  --output json
```

### 3. 给调用者 dev-alice 授予 AssumeRole 权限

`dev-alice` 的 Identity Policy 需要允许 Assume 该角色。正确写法：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowAssumeLabRole",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "arn:aws:iam::248195881160:role/saa-lab12-bounded-role"
    }
  ]
}
```

> 错误写法：Resource 写成 `arn:aws:iam::...:user/win-admin`。`sts:AssumeRole` 只能指向 Role。

如果 `dev-alice` 当前没有这个权限，用管理员账号给她附加：

```bash
cat <<EOF > /tmp/saa-lab12-alice-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowAssumeLabRole",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "$ROLE_ARN"
    }
  ]
}
EOF

ALICE_POLICY_ARN=$(aws iam create-policy \
  --policy-name saa-lab12-alice-assume \
  --policy-document file:///tmp/saa-lab12-alice-policy.json \
  --query 'Policy.Arn' --output text)

aws iam attach-user-policy \
  --user-name dev-alice \
  --policy-arn "$ALICE_POLICY_ARN"
```

### 4. AssumeRole 并验证边界

#### 方式 A：CLI

```bash
CREDS_JSON=$(aws sts assume-role \
  --role-arn "$ROLE_ARN" \
  --role-session-name dev-alice-session \
  --duration-seconds 900 \
  --output json)

export AWS_ACCESS_KEY_ID=$(echo "$CREDS_JSON" | jq -r '.Credentials.AccessKeyId')
export AWS_SECRET_ACCESS_KEY=$(echo "$CREDS_JSON" | jq -r '.Credentials.SecretAccessKey')
export AWS_SESSION_TOKEN=$(echo "$CREDS_JSON" | jq -r '.Credentials.SessionToken')

aws sts get-caller-identity
```

预期身份形如：

```text
arn:aws:sts::248195881160:assumed-role/saa-lab12-bounded-role/dev-alice-session
```

#### 方式 B：控制台“切换角色”

| 字段 | 填写内容 |
| :--- | :--- |
| 账户 ID | `248195881160` |
| IAM 角色名称 | `saa-lab12-bounded-role` |
| 显示名称 | `test-assume`（可选） |
| 显示颜色 | 任意 |

> 常见错误：在“IAM 角色名称”里填了 `arn:aws:iam::...:policy/saa-lab12-boundary`。这里只能填**角色名**，不是策略 ARN。

### 5. 验证有效权限 = 身份策略 ∩ 边界

允许的动作：

```bash
aws s3api list-buckets --query 'Buckets[].Name' --output text
aws s3api get-bucket-location --bucket <任意存在的桶名>
```

拒绝的动作：

```bash
aws s3api create-bucket \
  --bucket "saa-lab12-should-fail-$(date +%s)" \
  --region us-east-1
# 预期 AccessDenied

aws iam list-users --max-items 1
# 预期 AccessDenied
```

虽然角色附加了 `AdministratorAccess`，但边界只允许两个 S3 只读动作，所以其余动作全部拒绝。

### 6. 退出临时凭证

```bash
unset AWS_ACCESS_KEY_ID
unset AWS_SECRET_ACCESS_KEY
unset AWS_SESSION_TOKEN

aws sts get-caller-identity
```

如果用的是控制台切换角色，直接点击右上角“退出角色”即可回到原用户。

### 7. 可选：ExternalId 与角色链

- 第三方跨账号 AssumeRole 建议在 Trust Policy 加 `Condition` 要求 `sts:ExternalId`，调用时加 `--external-id`，防混淆代理攻击。
- 角色链（A → B → C）每次跳转都受信任策略与会话时长限制。
- `aws:RoleSessionName` 可用于 CloudTrail 审计区分会话来源。