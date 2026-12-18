# SAA Lab 17：Kinesis Data Streams + Lambda 消费 + Firehose 归档 S3

## 实验目标

- 创建 Kinesis Data Stream（按需或预置分片）
- 用 CLI 写入记录，理解 Partition Key、Shard、保留期
- 用 Lambda 消费 Kinesis Data Stream（Event Source Mapping）
- 创建 Kinesis Data Firehose 把流数据归档到 S3
- 对比 Kinesis Data Streams、Firehose、SQS、EventBridge 的适用场景

## 架构与数据流

```text
生产者（aws kinesis put-record）
  └─> Kinesis Data Stream: saa-lab17-stream
        ├─ Lambda Event Source Mapping（实时消费）
        │     └─ 打印 Records / sequenceNumber / data
        └─ Kinesis Data Firehose: saa-lab17-firehose
              └─ 缓冲后写入 S3 桶 saa-lab17-archive-...
                    └─ 可再用 Athena / Glue 查询（本实验不建）
```

| 组件 | 角色 | 关键点 |
| :--- | :--- | :--- |
| **Kinesis Data Stream** | 实时流数据管道 | 分片决定吞吐；记录保留 24h（可延长到 365h）；支持多个消费者 |
| **Kinesis Data Firehose** | 流式投递/归档服务 | 托管缓冲、压缩、转换；必须投递到目标（S3/Redshift/OpenSearch 等） |
| **Lambda Event Source Mapping** | 消费 Kinesis 流 | 从流拉取；可配置 batch size、starting position、bisect |
| **Partition Key** | 决定写入哪个分片 | 同 key 保序；不同 key 分散 |

## 核心考点

| 对比项 | Kinesis Data Streams | Kinesis Data Firehose | SQS | EventBridge |
| :--- | :--- | :--- | :--- | :--- |
| 定位 | 实时流存储与消费 | 流数据投递到目标 | 消息队列解耦 | 事件总线路由 |
| 持久化 | 保留 24h–365h | 无长期存储，缓冲后投递 | 最多 14 天 | 事件不长期保存 |
| 消费模式 | 多个消费者可重复读 | 托管投递，不需自己消费 | 点对点，消息消费后删除 | 多目标规则 |
| 顺序 | 按 Shard 有序 | 不保证全局有序 | FIFO 队列可保序 | 不保证 |
| 典型场景 | 实时分析、日志流、点击流 | 归档 S3/Redshift/OpenSearch | 异步解耦、削峰、DLQ | 事件驱动、SaaS 集成 |

| 考点 | 要点 |
| :--- | :--- |
| Shard 与吞吐 | 1 Shard ≈ 1 MB/s 写入、2 MB/s 读取（经典模式） |
| On-Demand 模式 | 自动扩容，按吞吐计费，适合突发 |
| 保留期 | Data Stream 默认 24h，可延长到 365h |
| 多个消费者 | Kinesis 支持多个应用独立消费（增强 Fan-out / 注册消费者） |
| Firehose 缓冲 | 按大小或时间触发投递（如 5MB 或 300s） |

### 业务场景

| 场景 | 方案 |
| :--- | :--- |
| 网站点击流实时写入 | Kinesis Data Streams |
| 日志近实时归档到 S3 | Kinesis Data Firehose |
| 实时告警/异常检测 | Kinesis + Lambda / Flink |
| 业务事件解耦 | SQS / SNS / EventBridge |
| 流数据进数据湖 | Firehose → S3 → Glue/Athena |

### 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “实时流数据，多消费者可重复读” | Kinesis Data Streams |
| “持续把流数据写入 S3/Redshift，不想自己管消费者” | Kinesis Data Firehose |
| “消息队列，单消费者，失败进 DLQ” | SQS |
| “事件总线，按规则扇出到多个目标” | EventBridge |
| “需要保留流数据 7 天” | Kinesis Data Streams 延长 retention |
| “按 key 保证顺序” | 同 Partition Key / SQS FIFO |

## 实验步骤

### 0. 前置检查与变量

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1

export REGION_A=us-east-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export STREAM_NAME="saa-lab17-stream"
```

### 1. 创建 Kinesis Data Stream

```bash
# 创建按需数据流（ON_DEMAND 自动扩缩；也可用 PROVISIONED + --shard-count 1）
export STREAM_ARN=$(aws kinesis create-stream \
  --region "$REGION_A" \
  --stream-name "$STREAM_NAME" \
  --stream-mode-details StreamMode=ON_DEMAND \
  --query 'StreamARN' --output text)

echo "STREAM_ARN=$STREAM_ARN"

# 等待流 Active
aws kinesis wait stream-exists --region "$REGION_A" --stream-name "$STREAM_NAME"

aws kinesis describe-stream-summary \
  --region "$REGION_A" \
  --stream-name "$STREAM_NAME" \
  --query 'StreamDescriptionSummary.{Name:StreamName,Status:StreamStatus,Mode:StreamModeDetails.StreamMode,Retention:RetentionPeriodHours}' \
  --output json
```

**对应控制台 UI**：

1. Kinesis 控制台 → **数据流（Data streams）** → **创建数据流**
2. 名称 `saa-lab17-stream`，容量模式选 **按需（On-demand）**
3. 创建并等待状态 `Active`

---

### 2. 写入测试记录

```bash
# 写入 3 条记录；PartitionKey 决定分片和同 key 顺序
for i in 1 2 3; do
  DATA=$(echo "saa-lab17 event-$i" | base64)
  aws kinesis put-record \
    --region "$REGION_A" \
    --stream-name "$STREAM_NAME" \
    --partition-key "user-$i" \
    --data "$DATA" \
    --query 'ShardId' --output text
done
```

**对应控制台 UI**：

1. 进入数据流 → **数据查看器 / 发送数据**（部分控制台版本提供）
2. 或继续用 CLI 写入；控制台可在 **监控** 查看 IncomingRecords 指标

---

### 3. 创建 S3 归档桶与 Firehose

```bash
export ARCHIVE_BUCKET="saa-lab17-archive-$(date +%s)-$ACCOUNT_ID"

# 1) 创建归档 S3 桶
aws s3api create-bucket --bucket "$ARCHIVE_BUCKET" --region "$REGION_A"

# 2) Firehose 投递角色
cat <<'EOF' > /tmp/saa-lab17-firehose-trust.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "firehose.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
EOF

FH_ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab17-firehose-role \
  --assume-role-policy-document file:///tmp/saa-lab17-firehose-trust.json \
  --query 'Role.Arn' --output text)

cat <<EOF > /tmp/saa-lab17-firehose-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:AbortMultipartUpload",
        "s3:GetBucketLocation",
        "s3:GetObject",
        "s3:ListBucket",
        "s3:ListBucketMultipartUploads",
        "s3:PutObject"
      ],
      "Resource": [
        "arn:aws:s3:::$ARCHIVE_BUCKET",
        "arn:aws:s3:::$ARCHIVE_BUCKET/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "kinesis:DescribeStream",
        "kinesis:GetShardIterator",
        "kinesis:GetRecords",
        "kinesis:ListShards"
      ],
      "Resource": "$STREAM_ARN"
    }
  ]
}
EOF

aws iam put-role-policy \
  --role-name saa-lab17-firehose-role \
  --policy-name firehose-s3-kinesis \
  --policy-document file:///tmp/saa-lab17-firehose-policy.json

# 3) 创建 Firehose（KinesisStreamAsSource -> S3）
aws firehose create-delivery-stream \
  --region "$REGION_A" \
  --delivery-stream-name saa-lab17-firehose \
  --delivery-stream-type KinesisStreamAsSource \
  --kinesis-stream-source-configuration "KinesisStreamARN=$STREAM_ARN,RoleARN=$FH_ROLE_ARN" \
  --extended-s3-destination-configuration "RoleARN=$FH_ROLE_ARN,BucketARN=arn:aws:s3:::$ARCHIVE_BUCKET,Prefix=saa-lab17/,BufferingHints={SizeInMBs=1,IntervalInSeconds=60},CompressionFormat=UNCOMPRESSED"

# 等待 Firehose Active
aws firehose wait delivery-stream-active --region "$REGION_A" --delivery-stream-name saa-lab17-firehose || sleep 30
```

**对应控制台 UI**：

1. S3 → 创建桶 `saa-lab17-archive-...`
2. IAM → 创建角色 `saa-lab17-firehose-role`，信任实体选 **Kinesis / Firehose**，附加 S3 和目标流权限
3. Kinesis → **Delivery streams（Firehose）** → **创建 Firehose 流**
4. 来源选 **Direct PUT 或 Kinesis Data Stream**（选 `saa-lab17-stream`）
5. 目标选 **Amazon S3**，选归档桶，前缀 `saa-lab17/`
6. 缓冲提示：1 MB / 60 秒；IAM 角色选 `saa-lab17-firehose-role` → 创建

---

### 4. 创建 Lambda 消费 Kinesis 流

```bash
# 1) Lambda 执行角色
cat <<'EOF' > /tmp/saa-lab17-lambda-trust.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
EOF

LAMBDA_ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab17-lambda-role \
  --assume-role-policy-document file:///tmp/saa-lab17-lambda-trust.json \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab17-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

# Kinesis 读权限
cat <<EOF > /tmp/saa-lab17-lambda-kinesis-policy.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "kinesis:GetRecords",
      "kinesis:GetShardIterator",
      "kinesis:DescribeStream",
      "kinesis:DescribeStreamSummary",
      "kinesis:ListShards",
      "kinesis:ListStreams",
      "kinesis:SubscribeToShard"
    ],
    "Resource": "$STREAM_ARN"
  }]
}
EOF

aws iam put-role-policy \
  --role-name saa-lab17-lambda-role \
  --policy-name kinesis-read \
  --policy-document file:///tmp/saa-lab17-lambda-kinesis-policy.json

sleep 10

# 2) 函数代码：解析并打印 Kinesis 记录
mkdir -p /tmp/saa-lab17-lambda
cat <<'EOF' > /tmp/saa-lab17-lambda/index.py
import base64
import json

def handler(event, context):
    out = []
    for record in event.get("Records", []):
        payload = base64.b64decode(record["kinesis"]["data"]).decode("utf-8", errors="ignore")
        out.append({
            "eventID": record.get("eventID"),
            "eventName": record.get("eventName"),
            "partitionKey": record["kinesis"].get("partitionKey"),
            "sequenceNumber": record["kinesis"].get("sequenceNumber"),
            "data": payload
        })
    print(json.dumps(out))
    return {"count": len(out)}
EOF

cd /tmp/saa-lab17-lambda
zip -r function.zip index.py
cd ~/ssa

FUNCTION_NAME="saa-lab17-consumer"

aws lambda create-function \
  --region "$REGION_A" \
  --function-name "$FUNCTION_NAME" \
  --runtime python3.12 \
  --role "$LAMBDA_ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab17-lambda/function.zip

# 3) 绑定 Kinesis Event Source Mapping
aws lambda create-event-source-mapping \
  --region "$REGION_A" \
  --function-name "$FUNCTION_NAME" \
  --event-source-arn "$STREAM_ARN" \
  --starting-position LATEST \
  --batch-size 10
```

**对应控制台 UI**：

1. Lambda → 创建函数 `saa-lab17-consumer`
2. 执行角色选/建 `saa-lab17-lambda-role`（含 Kinesis 读权限）
3. 添加触发器 → 选 **Kinesis** → 选择 `saa-lab17-stream`，起始位置 `Latest`，批大小 10

---

### 5. 写入新记录并验证 Lambda 与 Firehose

```bash
# 写入新记录，触发 Lambda（LATEST）与 Firehose
for i in 1 2 3; do
  DATA=$(echo "saa-lab17 live-$i" | base64)
  aws kinesis put-record \
    --region "$REGION_A" \
    --stream-name "$STREAM_NAME" \
    --partition-key "live-$i" \
    --data "$DATA" >/dev/null
done

sleep 20

# 查看 Lambda 日志
LOG_GROUP="/aws/lambda/$FUNCTION_NAME"
STREAM=$(aws logs describe-log-streams \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --order-by LastEventTime --descending \
  --query 'logStreams[0].logStreamName' --output text 2>/dev/null || true)

[ -n "$STREAM" ] && [ "$STREAM" != "None" ] && \
aws logs get-log-events \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --log-stream-name "$STREAM" \
  --limit 20

# 等待 Firehose 缓冲（60s）并检查 S3 是否出现归档对象
sleep 70
aws s3 ls "s3://$ARCHIVE_BUCKET/saa-lab17/" --recursive --region "$REGION_A"
```

预期：

- Lambda 日志中能看到 `live-1/2/3` 的解析结果。
- S3 `saa-lab17/` 前缀下出现 Firehose 写入的文件（可能按时间戳分路径）。

---

## 清理

### 手动清理顺序

1. 先删 Lambda 事件源映射与函数
2. 删 Firehose
3. 删 Kinesis Data Stream
4. 清空并删 S3 归档桶
5. 删 IAM 角色

```bash
# 1. 删除 Lambda Event Source Mapping 和函数
ESM_UUID=$(aws lambda list-event-source-mappings \
  --region "$REGION_A" \
  --function-name saa-lab17-consumer \
  --query 'EventSourceMappings[0].UUID' --output text 2>/dev/null || true)
[[ -n "$ESM_UUID" && "$ESM_UUID" != "None" ]] && \
  aws lambda delete-event-source-mapping --region "$REGION_A" --uuid "$ESM_UUID" || true

aws lambda delete-function --region "$REGION_A" --function-name saa-lab17-consumer || true

# 2. 删除 Firehose
aws firehose delete-delivery-stream \
  --region "$REGION_A" \
  --delivery-stream-name saa-lab17-firehose || true

# 3. 删除 Kinesis Data Stream
aws kinesis delete-stream \
  --region "$REGION_A" \
  --stream-name "$STREAM_NAME" || true

# 4. 清空并删除 S3 归档桶
aws s3 rm "s3://$ARCHIVE_BUCKET" --recursive || true
aws s3api delete-bucket --bucket "$ARCHIVE_BUCKET" --region "$REGION_A" || true

# 5. 删除 IAM 角色
aws iam detach-role-policy \
  --role-name saa-lab17-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role-policy --role-name saa-lab17-lambda-role --policy-name kinesis-read || true
aws iam delete-role --role-name saa-lab17-lambda-role || true

aws iam delete-role-policy --role-name saa-lab17-firehose-role --policy-name firehose-s3-kinesis || true
aws iam delete-role --role-name saa-lab17-firehose-role || true
```

**控制台 UI 清理**：Lambda 删除触发器/函数；Firehose 删除流；Kinesis 删除数据流；S3 清空删桶；IAM 删角色。

### 给 `aws_cleanup.sh` 补 Kinesis / Firehose 清理

当前脚本未覆盖 Kinesis 和 Firehose。在 `cleanup_region` 的 **9. SQS 之前**插入：

```bash
    # 8.2 Kinesis Data Firehose
    local delivery_streams
    delivery_streams=$(aws firehose list-delivery-streams --region "$region" \
        --query "DeliveryStreamNames[]" --output text 2>/dev/null || true)
    for ds in $(filter_valid $delivery_streams); do
        execute_or_print "Firehose Delivery Stream: $ds" \
            aws firehose delete-delivery-stream --region "$region" --delivery-stream-name "$ds"
    done

    # 8.3 Kinesis Data Streams（需先删 Lambda ESM，已在上方处理）
    local kinesis_streams
    kinesis_streams=$(aws kinesis list-streams --region "$region" \
        --query "StreamNames[]" --output text 2>/dev/null || true)
    for ks in $(filter_valid $kinesis_streams); do
        execute_or_print "Kinesis Data Stream: $ks" \
            aws kinesis delete-stream --region "$region" --stream-name "$ks"
    done
```

主流程里已有的 Lambda ESM 删除在步骤 8，所以 Kinesis 删流前 ESM 已经解绑；S3 全局清理会处理归档桶；IAM 清理会处理两个角色。