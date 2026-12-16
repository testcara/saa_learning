# SAA Lab 8：KMS CMK + S3 SSE-KMS + Secrets Manager

## 实验目标

- 创建对称 KMS Customer Managed Key（CMK），开启自动轮换
- S3 桶使用 SSE-KMS 加密，并强制上传对象必须使用指定 KMS Key
- Secrets Manager 存储数据库密码，并验证 KMS 解密链
- 验证 IAM 权限最小化：没有 KMS 权限时无法读取密文/对象
- 理解 KMS Key Policy、IAM Policy、Resource Policy 的协作关系

## 数据流与调用关系

```text
上传对象
  └─> S3 PutObject (x-amz-server-side-encryption=aws:kms)
        └─> KMS GenerateDataKey / Encrypt (使用 CMK)
              └─> S3 保存密文对象

下载对象
  └─> S3 GetObject
        └─> KMS Decrypt
              └─> 返回明文对象

读取 Secret
  └─> Secrets Manager GetSecretValue
        └─> KMS Decrypt (用 CMK 解密密文)
              └─> 返回 secret string
```

| 环节 | 调用方 | 接收方 | 需要的权限 | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| 创建 CMK | 你的 IAM 用户 | KMS | `kms:CreateKey`、`kms:CreateAlias` | CMK 由 Key Policy 控制 |
| 上传加密对象 | 你的 IAM 用户 | S3 → KMS | `s3:PutObject` + `kms:GenerateDataKey` | 桶策略可强制 SSE-KMS |
| 下载对象 | 你的 IAM 用户 | S3 → KMS | `s3:GetObject` + `kms:Decrypt` | 没有 `kms:Decrypt` 会 AccessDenied |
| 创建 Secret | 你的 IAM 用户 | Secrets Manager → KMS | `secretsmanager:CreateSecret` + KMS 权限 | Secret 默认用 KMS 加密 |
| 读取 Secret | 你的 IAM 用户 | Secrets Manager → KMS | `secretsmanager:GetSecretValue` + `kms:Decrypt` | 缺 KMS 权限无法读出明文 |

## 核心考点

| 考点 | 要点 |
| :--- | :--- |
| KMS Key Policy | 决定“谁能管理/使用这个 Key”；IAM 权限必须被 Key Policy 允许才生效 |
| 自动轮换 | 对称 CMK 支持自动轮换，周期默认 365 天 |
| SSE-KMS | S3 用 KMS 加密；需要 `kms:GenerateDataKey` / `kms:Decrypt` |
| Bucket Policy 强制加密 | 可用 `s3:x-amz-server-side-encryption` 条件拒绝未加密上传 |
| Secrets Manager vs Parameter Store | Secrets Manager 支持自动轮换、跨账号/资源策略；Parameter Store SecureString 也支持 KMS 但轮换需自建 |
| 删除 KMS Key | 不能立即删，必须 `schedule-key-deletion`，默认最短等待 7 天 |

## 实验步骤

### 1. 创建 KMS CMK 并开启自动轮换

```bash
KEY_ID=$(aws kms create-key \
  --description "SAA Lab8 CMK" \
  --query 'KeyMetadata.KeyId' --output text)

KEY_ARN=$(aws kms describe-key --key-id "$KEY_ID" \
  --query 'KeyMetadata.Arn' --output text)

aws kms create-alias \
  --alias-name alias/saa-lab8-cmk \
  --target-key-id "$KEY_ID"

aws kms enable-key-rotation --key-id "$KEY_ID"

echo "KEY_ID=$KEY_ID"
echo "KEY_ARN=$KEY_ARN"
```

查看轮换状态：

```bash
aws kms get-key-rotation-status --key-id "$KEY_ID"
```

### 2. 创建 S3 桶并强制 SSE-KMS

```bash
BUCKET="saa-lab8-kms-$(date +%s)"
echo "BUCKET=$BUCKET"

aws s3api create-bucket --bucket "$BUCKET" --region us-east-1

aws s3api put-public-access-block \
  --bucket "$BUCKET" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket "$BUCKET" \
  --server-side-encryption-configuration "{
    \"Rules\": [{
      \"ApplyServerSideEncryptionByDefault\": {
        \"SSEAlgorithm\": \"aws:kms\",
        \"KMSMasterKeyID\": \"$KEY_ARN\"
      },
      \"BucketKeyEnabled\": true
    }]
  }"

cat <<EOF > /tmp/saa-lab8-bucket-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyUnencryptedOrWrongKey",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::$BUCKET/*",
      "Condition": {
        "StringNotEquals": {
          "s3:x-amz-server-side-encryption": "aws:kms",
          "s3:x-amz-server-side-encryption-aws-kms-key-id": "$KEY_ARN"
        }
      }
    }
  ]
}
EOF

aws s3api put-bucket-policy \
  --bucket "$BUCKET" \
  --policy file:///tmp/saa-lab8-bucket-policy.json
```

上传并查看对象加密信息：

```bash
echo "hello saa lab8" > /tmp/saa-lab8.txt
aws s3 cp /tmp/saa-lab8.txt "s3://$BUCKET/saa-lab8.txt"

aws s3api head-object \
  --bucket "$BUCKET" \
  --key saa-lab8.txt \
  --query '{SSE:ServerSideEncryption,KMSKeyId:SSEKMSKeyId,BucketKey: BucketKeyEnabled}'
```

预期：`SSE=aws:kms`，`KMSKeyId` 是你的 CMK ARN，`BucketKey=true`。

### 3. 创建 Secrets Manager Secret

```bash
SECRET_NAME="saa-lab8/db-password"

SECRET_ARN=$(aws secretsmanager create-secret \
  --name "$SECRET_NAME" \
  --description "SAA Lab8 db password" \
  --kms-key-id "$KEY_ARN" \
  --secret-string '{"username":"admin","password":"SaaLab8Passw0rd!"}' \
  --query 'ARN' --output text)

echo "SECRET_ARN=$SECRET_ARN"
```

读取 Secret 元数据，确认使用 CMK 加密：

```bash
aws secretsmanager describe-secret \
  --secret-id "$SECRET_NAME" \
  --query '{Name:Name,KmsKeyId:KmsKeyId,VersionIdsToStages:VersionIdsToStages}'
```

读取明文：

```bash
aws secretsmanager get-secret-value \
  --secret-id "$SECRET_NAME" \
  --query 'SecretString' --output text
```

> 注意：Secrets Manager 的自动轮换通常需要 Lambda。本实验只验证 KMS 加密与 IAM 权限链；如需轮换，可在控制台配置 Rotation Lambda（会产生 Lambda 资源）。

### 4. 验证 IAM / KMS 权限链（可选但推荐）

创建一个只允许读 Secret、但**没有 `kms:Decrypt` 权限**的测试 IAM 用户/角色，验证会被拒绝。简化方式：用 `aws kms` 看 Key Policy 与 IAM 权限依赖。

查看 Key Policy：

```bash
aws kms get-key-policy --key-id "$KEY_ID" --policy-name default
```

关键点：
- KMS CMK 默认 Key Policy 允许当前账号的 root 管理；
- 普通 IAM 用户/角色要使用 CMK，必须有 Key Policy 或 IAM Policy 授权；
- 仅有 IAM Allow 但 Key Policy 不允许，仍然无法 Decrypt。

> 如果不想创建额外 IAM 用户，可以在笔记中记录：S3 GetObject 需要 `s3:GetObject` + `kms:Decrypt`；Secrets Manager 需要 `secretsmanager:GetSecretValue` + `kms:Decrypt`。

### 5. 验证强制加密策略

尝试不带 SSE-KMS 上传（使用 `--no-server-side-encryption` 或默认 SSE-S3）：

```bash
aws s3 cp /tmp/saa-lab8.txt "s3://$BUCKET/plain.txt" --no-server-side-encryption
```

预期：被 Bucket Policy 拒绝 `AccessDenied`，因为 `s3:x-amz-server-side-encryption` 不是 `aws:kms`。