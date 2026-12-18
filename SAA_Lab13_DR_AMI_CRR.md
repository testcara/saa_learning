# SAA Lab 13：EBS 快照 + AMI 跨区域复制 + S3 CRR 灾难恢复

## 实验目标

- 创建跨区域、开启版本控制的 S3 源桶/目标桶
- 创建 S3 复制角色并配置跨区域复制（CRR）
- 验证对象自动复制到目标区域
- 启动临时 EC2，创建自定义 AMI，并观察底层 EBS 快照
- 将 AMI 跨区域复制到 `us-west-2`，理解 AMI 与快照的关系
- 掌握 RPO/RTO、备份 vs 复制、AMI vs 快照、CRR vs SRR 的差异

## 架构与数据流

```text
Region A (us-east-1)                           Region B (us-west-2)
├─ S3 源桶 (Versioning)                         ├─ S3 目标桶 (Versioning)
│    └─ PutObject ──复制角色──> S3 CRR ────────>│    └─ 自动复制对象
│
├─ 临时 EC2
│    └─ create-image ─> 自定义 AMI
│                         └─ copy-image ──────>├─ DR AMI（自动复制快照）
│
└─ EBS 快照（增量存储）
```

| 环节 | 调用方 | 需要的权限/配置 | 关键点 |
| :--- | :--- | :--- | :--- |
| S3 → S3 复制 | S3 服务 | IAM Role 信任 `s3.amazonaws.com`；两端桶都开启版本控制 | 复制是异步的 |
| 创建 AMI | 管理员身份 | `ec2:CreateImage` | AMI 绑定底层 EBS 快照 |
| AMI 跨区域复制 | 管理员身份 | `ec2:CopyImage` | 目标区域自动生成新快照 |
| 加密跨区域复制 | KMS | 目标区域需有 KMS Key 并授权复制角色 | CRR + SSE-KMS 需显式指定 `ReplicaKmsKeyID` |

## 核心考点

| 概念 | 要点 |
| :--- | :--- |
| **RPO / RTO** | RPO=能容忍丢多少数据；RTO=恢复要多久 |
| **备份 vs 复制** | 备份是快照/历史版本；复制是持续同步 |
| **EBS 快照** | 增量存储，首次全量，后续只存变化块 |
| **AMI** | 启动模板 + 底层快照；删除 AMI 前要先 deregister |
| **S3 CRR** | 跨区域复制；要求**源和目标都开启版本控制** |
| **同区域复制 SRR** | 同区域不同桶之间复制，用于日志聚合/跨账号 |
| **删除标记** | 默认不复制删除标记，需显式配置 `DeleteMarkerReplication` |

### 业务场景

| 场景 | 方案 |
| :--- | :--- |
| 跨区域灾备 | S3 CRR + AMI 跨区域复制 + Route 53 故障转移 |
| 日志合规归档 | S3 生命周期 + CRR 到另一区域/账号 |
| 快速拉起同配置实例 | 自定义 AMI，跨区域复制到目标区域 |
| 勒索/误删防护 | 版本控制 + 对象锁 + 跨账号复制 |
| 镜像集中管理 | AMI 从构建区复制到多业务区域 |

### 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “跨区域对象自动复制” | S3 CRR，且两端都开版本控制 |
| “复制后对象加密用目标区域 KMS” | CRR 配置 `ReplicaKmsKeyID` + 授权角色 |
| “跨区域快速恢复 EC2” | AMI 复制到目标区域 |
| “快照存储成本低” | EBS 快照是增量的 |
| “删除 AMI 报快照被占用” | 先 `deregister-image`，再删快照 |
| “同区域跨账号复制日志” | S3 SRR + 目标桶策略 |

---

## 实验步骤

### 0. 前置检查与变量设置

```bash
# 进入实验目录并激活 Python 虚拟环境（如果之前用 venv 管理 CLI/脚本）
cd ~/ssa
source .venv/bin/activate

# 确认当前身份、默认区域，避免在错误账号/区域创建资源
aws sts get-caller-identity
aws configure get region

# 定义本实验使用的两个区域：源区域 A 与灾备区域 B
# CRR 与 AMI copy 都会跨这两个区域
export REGION_A=us-east-1
export REGION_B=us-west-2

# 获取当前账号 ID；后续拼 ARN、角色信任策略会用到
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "ACCOUNT_ID=$ACCOUNT_ID"
```

> **对应控制台 UI**：右上角账户下拉框可确认账号 ID；控制台顶部区域下拉框可切换 `us-east-1` / `us-west-2`。

---

### 1. 创建跨区域 S3 桶并开启版本控制

CRR 的硬性前提：**源桶和目标桶都必须开启版本控制（Versioning）**。  
另外，`us-east-1` 创建桶不需要 `LocationConstraint`；但 `us-west-2` 等非 `us-east-1` 区域必须显式指定 `LocationConstraint`，否则会报 `IllegalLocationConstraintException`。

```bash
# 用时间戳生成全局唯一的桶名，避免和他人冲突
TS=$(date +%s)
export SRC_BUCKET="saa-lab13-src-$TS"
export DST_BUCKET="saa-lab13-dst-$TS"

echo "SRC_BUCKET=$SRC_BUCKET"
echo "DST_BUCKET=$DST_BUCKET"

# 在源区域 us-east-1 创建源桶
# us-east-1 是默认区域，不需要 LocationConstraint
aws s3api create-bucket \
  --bucket "$SRC_BUCKET" \
  --region "$REGION_A"

# 在目标区域 us-west-2 创建目标桶
# 非 us-east-1 区域必须带 LocationConstraint，否则创建失败
aws s3api create-bucket \
  --bucket "$DST_BUCKET" \
  --region "$REGION_B" \
  --create-bucket-configuration LocationConstraint="$REGION_B"

# 给源桶开启版本控制（CRR 的必要条件之一）
aws s3api put-bucket-versioning \
  --bucket "$SRC_BUCKET" \
  --versioning-configuration Status=Enabled \
  --region "$REGION_A"

# 给目标桶开启版本控制（CRR 的必要条件之二）
aws s3api put-bucket-versioning \
  --bucket "$DST_BUCKET" \
  --versioning-configuration Status=Enabled \
  --region "$REGION_B"

# 验证两端版本控制状态，应该都返回 Enabled
aws s3api get-bucket-versioning --bucket "$SRC_BUCKET" --region "$REGION_A"
aws s3api get-bucket-versioning --bucket "$DST_BUCKET" --region "$REGION_B"
```

**对应控制台 UI：**

1. **创建源桶**：
   - 右上角区域切到 `美国东部 (弗吉尼亚北部) us-east-1`
   - S3 控制台 → **创建存储桶**
   - 填写桶名 `$SRC_BUCKET`，区域保持 `us-east-1`，其余默认 → 创建
2. **创建目标桶**：
   - 右上角区域切到 `美国西部 (俄勒冈) us-west-2`
   - S3 控制台 → **创建存储桶**
   - 填写桶名 `$DST_BUCKET`，区域自动为 `us-west-2`（对应 CLI 的 `LocationConstraint`）
3. **开启版本控制**：
   - 进入每个桶 → **属性（Properties）** → **存储桶版本控制（Bucket Versioning）** → **编辑** → 选择 **启用（Enable）** → 保存

---

### 2. 创建 S3 复制角色并配置 CRR

S3 服务本身没有权限直接读取源桶并写入目标桶，必须通过一个 **IAM Role** 委托给它。  
这个角色需要两部分：

- **信任策略（Trust Policy）**：允许 `s3.amazonaws.com` 来 `AssumeRole`
- **权限策略（Permission Policy）**：允许读取源桶对象版本、写入目标桶对象版本

```bash
# 生成复制角色的信任策略文件
# 关键：Principal 必须是 s3.amazonaws.com，代表由 S3 服务来承担这个角色
cat <<'EOF' > /tmp/saa-lab13-s3-trust.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "s3.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
EOF

# 创建复制角色，并记录返回的 Role ARN
# 后面配置 CRR 规则时，需要把这个 ARN 填进 replication configuration 的 Role 字段
export REPL_ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab13-s3-replication-role \
  --assume-role-policy-document file:///tmp/saa-lab13-s3-trust.json \
  --query 'Role.Arn' --output text)

echo "REPL_ROLE_ARN=$REPL_ROLE_ARN"

# 生成复制角色的权限策略文件
# 1) 读取源桶复制配置、列桶
# 2) 读取源桶对象版本及其 ACL/Tag（CRR 按版本复制）
# 3) 在目标桶写入复制对象、删除标记和 Tag
cat <<EOF > /tmp/saa-lab13-s3-repl-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetReplicationConfiguration",
        "s3:ListBucket"
      ],
      "Resource": "arn:aws:s3:::$SRC_BUCKET"
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObjectVersionForReplication",
        "s3:GetObjectVersionAcl",
        "s3:GetObjectVersionTagging"
      ],
      "Resource": "arn:aws:s3:::$SRC_BUCKET/*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:ReplicateObject",
        "s3:ReplicateDelete",
        "s3:ReplicateTags"
      ],
      "Resource": "arn:aws:s3:::$DST_BUCKET/*"
    }
  ]
}
EOF

# 把权限策略以内联策略方式挂到复制角色上
aws iam put-role-policy \
  --role-name saa-lab13-s3-replication-role \
  --policy-name s3-replication \
  --policy-document file:///tmp/saa-lab13-s3-repl-policy.json

# 生成 CRR 规则配置文件
# - Role: 上一步创建的复制角色 ARN
# - Rules: 一条复制规则，Filter 为空表示复制所有对象
# - Destination.Bucket: 目标桶 ARN
# - DeleteMarkerReplication.Disabled: 不复制删除标记（可按需改为 Enabled）
cat <<EOF > /tmp/saa-lab13-replication.json
{
  "Role": "$REPL_ROLE_ARN",
  "Rules": [
    {
      "ID": "lab13-crr-all",
      "Priority": 1,
      "Status": "Enabled",
      "Filter": {},
      "Destination": {
        "Bucket": "arn:aws:s3:::$DST_BUCKET",
        "StorageClass": "STANDARD"
      },
      "DeleteMarkerReplication": {"Status": "Disabled"}
    }
  ]
}
EOF

# 把复制规则应用到源桶
# 只有源桶上配置 replication，S3 才会自动把新对象复制到目标桶
aws s3api put-bucket-replication \
  --bucket "$SRC_BUCKET" \
  --replication-configuration file:///tmp/saa-lab13-replication.json \
  --region "$REGION_A"

# 查看源桶复制配置，确认规则已生效
aws s3api get-bucket-replication \
  --bucket "$SRC_BUCKET" \
  --region "$REGION_A"
```

**对应控制台 UI：**

1. **创建 IAM 角色**：
   - IAM 控制台 → **角色** → **创建角色**
   - 可信实体类型选 **AWS 服务** → 用例选 **S3**（或手动信任 `s3.amazonaws.com`）
   - 附加权限：可先创建内联策略，粘贴上面 `saa-lab13-s3-repl-policy.json` 内容
   - 角色名填 `saa-lab13-s3-replication-role`
2. **配置复制规则**：
   - S3 控制台切到 `us-east-1` → 进入源桶 `$SRC_BUCKET`
   - **管理（Management）** → **复制规则（Replication rules）** → **创建复制规则**
   - 规则范围选 **应用于此桶中的所有对象**
   - 目标桶选 `$DST_BUCKET`（需先切到 `us-west-2` 能看到该桶）
   - IAM 角色选择 `saa-lab13-s3-replication-role`
   - 保存

---

### 3. 验证 S3 CRR

CRR 是**异步复制**，上传对象后不会立即出现在目标桶，通常几秒到几十秒。

```bash
# 在本地创建一个测试文件
echo "saa lab13 crr test" > /tmp/saa-lab13.txt

# 上传到源桶；对象会产生一个版本
aws s3 cp /tmp/saa-lab13.txt "s3://$SRC_BUCKET/saa-lab13.txt" --region "$REGION_A"

# 等待几秒让 CRR 完成（也可以多查几次）
sleep 15

# 到目标区域查询对象元数据
# 重点看 ReplicationStatus 是否为 COMPLETED
aws s3api head-object \
  --bucket "$DST_BUCKET" \
  --key saa-lab13.txt \
  --region "$REGION_B" \
  --query '{Size:ContentLength,ReplicationStatus:ReplicationStatus,VersionId:VersionId}'

# 查看源桶对象版本列表，确认 Versioning 生效
aws s3api list-object-versions \
  --bucket "$SRC_BUCKET" \
  --prefix saa-lab13.txt \
  --region "$REGION_A" \
  --query 'Versions[].{Key:Key,VersionId:VersionId,IsLatest:IsLatest}'
```

预期结果：

- 目标桶 `head-object` 成功
- `ReplicationStatus` 为 `COMPLETED`（如果仍是 `PENDING`，再等几秒重试）

**对应控制台 UI：**

- 源桶（`us-east-1`）：对象列表能看到 `saa-lab13.txt`；点击对象 → **属性** 可看到版本 ID
- 目标桶（`us-west-2`）：对象列表也能看到 `saa-lab13.txt`；点击对象 → **属性** 可看到复制状态（Replication status）

---

### 4. 启动临时 EC2 并创建自定义 AMI

AMI 本质是“启动模板 + 一组 EBS 快照”。  
从 EC2 创建 AMI 时，AWS 会对实例的根卷/数据卷做快照，并把快照 ID 绑定到 AMI 元数据里。

```bash
# 查询 us-east-1 最新的 Amazon Linux 2023 AMI
# 用 sort_by(CreationDate) 取最新，避免镜像过期
export AMI_ID_BASE=$(aws ec2 describe-images \
  --region "$REGION_A" \
  --owners amazon \
  --filters "Name=name,Values=al2023-ami-2023.*-x86_64" \
  --query 'Images | sort_by(@, &CreationDate) | [-1].ImageId' --output text)

echo "AMI_ID_BASE=$AMI_ID_BASE"

# 启动一台最小规格临时实例
# t3.micro 成本低，用于制作 AMI 足够
export INSTANCE_ID=$(aws ec2 run-instances \
  --region "$REGION_A" \
  --image-id "$AMI_ID_BASE" \
  --instance-type t3.micro \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=saa-lab13-temp}]' \
  --query 'Instances[0].InstanceId' --output text)

echo "INSTANCE_ID=$INSTANCE_ID"

# 等待实例进入 running，否则 create-image 会失败
aws ec2 wait instance-running \
  --region "$REGION_A" \
  --instance-ids "$INSTANCE_ID"

# 从实例创建自定义 AMI
# --no-reboot 表示不重启实例直接制作镜像（实验可接受；生产建议允许重启保证一致性）
export CUSTOM_AMI_ID=$(aws ec2 create-image \
  --region "$REGION_A" \
  --instance-id "$INSTANCE_ID" \
  --name "saa-lab13-ami-$(date +%s)" \
  --no-reboot \
  --query 'ImageId' --output text)

echo "CUSTOM_AMI_ID=$CUSTOM_AMI_ID"

# 等待 AMI 状态变为 available；背后是在创建 EBS 快照
aws ec2 wait image-available \
  --region "$REGION_A" \
  --image-ids "$CUSTOM_AMI_ID"

# AMI 创建完成后立即终止临时 EC2，避免继续计费
aws ec2 terminate-instances \
  --region "$REGION_A" \
  --instance-ids "$INSTANCE_ID"

aws ec2 wait instance-terminated \
  --region "$REGION_A" \
  --instance-ids "$INSTANCE_ID"
```

查看 AMI 底层快照：

```bash
# 查询 AMI 的 BlockDeviceMappings，可以看到每个卷对应的 SnapshotId
# 这说明 AMI 与 EBS 快照是绑定关系
aws ec2 describe-images \
  --region "$REGION_A" \
  --image-ids "$CUSTOM_AMI_ID" \
  --query 'Images[0].{
    Name:Name,
    State:State,
    Snapshots:BlockDeviceMappings[].Ebs.SnapshotId
  }'
```

**对应控制台 UI：**

1. **启动临时实例**：
   - EC2 控制台切到 `us-east-1` → **实例** → **启动实例**
   - 名称 `saa-lab13-temp`
   - AMI 选 **Amazon Linux 2023**
   - 实例类型 `t3.micro`
   - 其余默认 → 启动
2. **创建 AMI**：
   - 选中该实例 → **操作（Actions）** → **映像和模板（Image and templates）** → **创建映像（Create image）**
   - 填写镜像名称；可选择“不重启实例”
   - 创建后到左侧 **AMI** 页面查看状态
3. **终止实例**：选中实例 → **实例状态** → **终止实例**

---

### 5. 跨区域复制 AMI 到 `us-west-2`

`copy-image` 会在目标区域生成一个新的 AMI，并自动在目标区域创建对应的 EBS 快照。  
源区域 AMI 和快照不受影响。

```bash
# 把源区域的 AMI 复制到 us-west-2
# 注意 --region 是目标区域，--source-region 是源区域
export DR_AMI_ID=$(aws ec2 copy-image \
  --region "$REGION_B" \
  --source-region "$REGION_A" \
  --source-image-id "$CUSTOM_AMI_ID" \
  --name "saa-lab13-ami-dr-$(date +%s)" \
  --query 'ImageId' --output text)

echo "DR_AMI_ID=$DR_AMI_ID"

# 等待目标区域 AMI 可用
aws ec2 wait image-available \
  --region "$REGION_B" \
  --image-ids "$DR_AMI_ID"

# 查看目标区域 AMI 的底层快照
# 这里的 SnapshotId 是新生成的，不是源区域的快照 ID
aws ec2 describe-images \
  --region "$REGION_B" \
  --image-ids "$DR_AMI_ID" \
  --query 'Images[0].{
    Name:Name,
    State:State,
    Snapshots:BlockDeviceMappings[].Ebs.SnapshotId
  }'
```

**对应控制台 UI：**

1. EC2 控制台切到源区域 `us-east-1` → **AMI** → 选中 `saa-lab13-ami-*`
2. **操作（Actions）** → **复制 AMI（Copy AMI）**
3. 目标区域选 `美国西部 (俄勒冈) us-west-2`
4. 填写目标 AMI 名称 → 复制
5. 切到 `us-west-2` 的 **AMI** 页面，能看到新 AMI；其 **快照** 页签可看到目标区域新生成的快照

---

## 清理

### 为什么清理顺序很重要

- **AMI 引用 EBS 快照**：如果直接删快照，会报 `InvalidSnapshot.InUse`。必须先 `deregister-image`，再删快照。
- **S3 CRR 桶是版本化桶**：普通 `aws s3 rm` 删不干净，必须连同所有版本和 DeleteMarker 一起删。
- **复制角色可最后删**：先删复制配置/桶，再删 IAM 角色，避免角色还被复制配置引用。

### 手动清理

```bash
# 1. 取消注册目标区域 AMI（先解绑其对快照的引用）
aws ec2 deregister-image \
  --region "$REGION_B" \
  --image-id "$DR_AMI_ID" || true
sleep 5

# 删除目标区域由该 AMI 产生的快照
# 注意：只适合实验账号，确保没有其他资源在用这些快照
for snap in $(aws ec2 describe-snapshots \
  --region "$REGION_B" \
  --owner-ids self \
  --query 'Snapshots[].SnapshotId' --output text); do
  aws ec2 delete-snapshot --region "$REGION_B" --snapshot-id "$snap" || true
done

# 2. 取消注册源区域 AMI
aws ec2 deregister-image \
  --region "$REGION_A" \
  --image-id "$CUSTOM_AMI_ID" || true
sleep 5

# 删除源区域快照
for snap in $(aws ec2 describe-snapshots \
  --region "$REGION_A" \
  --owner-ids self \
  --query 'Snapshots[].SnapshotId' --output text); do
  aws ec2 delete-snapshot --region "$REGION_A" --snapshot-id "$snap" || true
done

# 3. 删除源桶复制配置（可选，删桶前做更干净）
aws s3api delete-bucket-replication \
  --bucket "$SRC_BUCKET" \
  --region "$REGION_A" || true

# 4. 删除 IAM 复制角色及内联策略
aws iam delete-role-policy \
  --role-name saa-lab13-s3-replication-role \
  --policy-name s3-replication || true

aws iam delete-role \
  --role-name saa-lab13-s3-replication-role || true

# 5. 清空并删除版本化 S3 桶
# 这里交给 aws_cleanup.sh 处理最省事（它会删 Versions 和 DeleteMarkers）
./aws_cleanup.sh --force-delete -r us-east-1,us-west-2
```

**对应控制台 UI 清理：**

1. 分别切到 `us-east-1` / `us-west-2` 的 EC2 **AMI** 页面 → 选中 AMI → **取消注册（Deregister）**
2. 分别切到两个区域的 EC2 **快照** 页面 → 删除对应快照
3. IAM 控制台 → 角色 → 删除 `saa-lab13-s3-replication-role`
4. S3 控制台 → 两个桶 → **清空**（需删除所有版本）→ **删除存储桶**

### 给 `aws_cleanup.sh` 补 AMI 取消注册

当前脚本会直接删 EBS 快照，但如果快照被 AMI 引用，`delete-snapshot` 会报 `InvalidSnapshot.InUse`。在 `cleanup_region` 的 **15. EBS 快照之前**插入：

```bash
    # 14.5 取消注册自有 AMI（先解绑快照引用，避免后续 delete-snapshot 报 InUse）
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
```

然后运行：

```bash
./aws_cleanup.sh --dry-run -r us-east-1,us-west-2
./aws_cleanup.sh --force-delete -r us-east-1,us-west-2
```

这样会：

- 全局清理两个区域的 S3 桶（含版本和 DeleteMarker）
- 两个区域先 deregister 自有 AMI，再删快照
- 最后清理 IAM 复制角色与内联策略