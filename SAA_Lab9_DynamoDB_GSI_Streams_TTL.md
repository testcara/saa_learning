# SAA Lab 9：DynamoDB GSI + Streams + Lambda + TTL

## 实验目标

- 创建带复合主键（Partition Key + Sort Key）的 DynamoDB 表
- 创建 Global Secondary Index（GSI），验证多访问模式
- 开启 DynamoDB Streams，并用 Lambda 消费变更记录
- 配置 TTL 属性，理解过期删除机制
- 对比 Query vs Scan、GSI vs LSI、预置容量 vs 按需容量

## 数据流与调用关系

```text
写/更新/删除订单
 └─> DynamoDB 表 saa-lab9-orders
       ├─ 主表写入：消耗 WCU，返回 ConsumedCapacity
       ├─ GSI StatusIndex：异步维护，单独消耗 GSI 读写容量
       └─ DynamoDB Streams (NEW_AND_OLD_IMAGES)
             └─ Lambda Event Source Mapping 拉取
                   └─ CloudWatch Logs 输出变更记录

查询
 ├─ Query 主表：按 CustomerId + OrderId 前缀
 ├─ Query GSI：按 Status + CreatedAt 排序
 └─ Scan 全表：低效对照

TTL
 └─ 属性 Ttl 为过期 epoch 秒 -> 后台异步删除，不消耗 WCU（不保证立即）
```

| 环节 | 调用/触发方 | 需要的权限 | 关键点 |
| :--- | :--- | :--- | :--- |
| PutItem/UpdateItem | CLI / 应用 | `dynamodb:PutItem`、`UpdateItem` | `--return-consumed-capacity TOTAL` |
| Query 主表 | CLI / 应用 | `dynamodb:Query` | 必须指定分区键 |
| Query GSI | CLI / 应用 | `dynamodb:Query` | 投影属性决定是否回表 |
| Streams → Lambda | DynamoDB Streams 事件源映射 | 角色 `AWSLambdaDynamoDBExecutionRole` | 事件包含新旧镜像 |
| TTL 删除 | DynamoDB 后台 | 无额外调用 | 异步，最多延迟 48 小时，不计 WCU |

## 核心考点

| 对比项 | LSI（本地二级索引） | GSI（全局二级索引） |
| :--- | :--- | :--- |
| 分区键 | 必须与主表相同 | 可不同 |
| 一致性 | 支持强一致/最终一致 | 仅最终一致 |
| 创建时机 | 仅建表时创建，不能后加 | 可随时创建/删除 |
| 容量 | 共享主表容量 | 单独容量/按需计费 |

| 对比项 | Query | Scan |
| :--- | :--- | :--- |
| 读取方式 | 按主键/索引键定向读 | 全表遍历，可过滤 |
| 效率 | 高 | 低，消耗大量 RCU |
| SAA 原则 | 优先设计 Key/GSI 支持 Query | 避免在大表上 Scan |

| 对比项 | 预置容量 PROVISIONED | 按需 PAY_PER_REQUEST |
| :--- | :--- | :--- |
| 计费 | 预留 RCU/WCU | 按实际请求 |
| 扩容 | 需 Auto Scaling/手动 | 自动 |
| 适用 | 流量稳定可预测 | 突发/不可预测 |

> TTL 删除不消耗 WCU；Streams 保留 24 小时；Streams 事件源映射默认会重试。

## 实验步骤

### 0. 前置检查

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1
```

### 1. 创建表 + GSI + Streams

```bash
TABLE="saa-lab9-orders"

aws dynamodb create-table \
  --table-name "$TABLE" \
  --attribute-definitions \
    AttributeName=CustomerId,AttributeType=S \
    AttributeName=OrderId,AttributeType=S \
    AttributeName=Status,AttributeType=S \
    AttributeName=CreatedAt,AttributeType=S \
  --key-schema \
    AttributeName=CustomerId,KeyType=HASH \
    AttributeName=OrderId,KeyType=RANGE \
  --global-secondary-indexes '[{
    "IndexName": "StatusIndex",
    "KeySchema": [
      {"AttributeName": "Status", "KeyType": "HASH"},
      {"AttributeName": "CreatedAt", "KeyType": "RANGE"}
    ],
    "Projection": {"ProjectionType": "ALL"},
    "ProvisionedThroughput": {"ReadCapacityUnits": 5, "WriteCapacityUnits": 5}
  }]' \
  --provisioned-throughput ReadCapacityUnits=5,WriteCapacityUnits=5 \
  --stream-specification StreamEnabled=true,StreamViewType=NEW_AND_OLD_IMAGES

aws dynamodb wait table-exists --table-name "$TABLE"

STREAM_ARN=$(aws dynamodb describe-table \
  --table-name "$TABLE" \
  --query 'Table.LatestStreamArn' --output text)

echo "STREAM_ARN=$STREAM_ARN"
```

### 2. 写入测试数据

```bash
aws dynamodb put-item \
  --table-name "$TABLE" \
  --item '{
    "CustomerId": {"S": "C1"},
    "OrderId": {"S": "O1001"},
    "Status": {"S": "OPEN"},
    "CreatedAt": {"S": "2026-12-16T10:00:00Z"},
    "Amount": {"N": "150"}
  }' \
  --return-consumed-capacity TOTAL

aws dynamodb put-item \
  --table-name "$TABLE" \
  --item '{
    "CustomerId": {"S": "C1"},
    "OrderId": {"S": "O1002"},
    "Status": {"S": "OPEN"},
    "CreatedAt": {"S": "2026-12-16T10:05:00Z"},
    "Amount": {"N": "80"}
  }' \
  --return-consumed-capacity TOTAL

aws dynamodb put-item \
  --table-name "$TABLE" \
  --item '{
    "CustomerId": {"S": "C2"},
    "OrderId": {"S": "O2001"},
    "Status": {"S": "CLOSED"},
    "CreatedAt": {"S": "2026-12-16T11:00:00Z"},
    "Amount": {"N": "300"}
  }' \
  --return-consumed-capacity TOTAL
```

### 3. 验证 Query 主表与 GSI Query

主表 Query（按 CustomerId）：

```bash
aws dynamodb query \
  --table-name "$TABLE" \
  --key-condition-expression "CustomerId = :c" \
  --expression-attribute-values '{":c":{"S":"C1"}}' \
  --return-consumed-capacity TOTAL
```

GSI Query（按 Status 查 OPEN，并按 CreatedAt 排序）：

```bash
aws dynamodb query \
  --table-name "$TABLE" \
  --index-name StatusIndex \
  --key-condition-expression "#s = :s" \
  --expression-attribute-names '{"#s":"Status"}' \
  --expression-attribute-values '{":s":{"S":"OPEN"}}' \
  --return-consumed-capacity TOTAL
```

可选：Scan 对照（注意消耗更多容量）：

```bash
aws dynamodb scan \
  --table-name "$TABLE" \
  --filter-expression "#s = :s" \
  --expression-attribute-names '{"#s":"Status"}' \
  --expression-attribute-values '{":s":{"S":"OPEN"}}' \
  --return-consumed-capacity TOTAL
```

### 4. 创建 Lambda 消费 DynamoDB Streams

创建 IAM 角色：

```bash
TRUST_POLICY='{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}'

ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab9-stream-role \
  --assume-role-policy-document "$TRUST_POLICY" \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab9-stream-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaDynamoDBExecutionRole

aws iam attach-role-policy \
  --role-name saa-lab9-stream-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

sleep 10
```

创建函数：

```bash
mkdir -p /tmp/saa-lab9-lambda
cat <<'EOF' > /tmp/saa-lab9-lambda/index.py
import json

def handler(event, context):
    for record in event.get("Records", []):
        print(json.dumps({
            "eventName": record.get("eventName"),
            "keys": record.get("dynamodb", {}).get("Keys"),
            "old": record.get("dynamodb", {}).get("OldImage"),
            "new": record.get("dynamodb", {}).get("NewImage")
        }))
    return {"statusCode": 200}
EOF

cd /tmp/saa-lab9-lambda
zip -r function.zip index.py
cd ~/ssa

FUNCTION_NAME="saa-lab9-stream-consumer"
aws lambda create-function \
  --function-name "$FUNCTION_NAME" \
  --runtime python3.12 \
  --role "$ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab9-lambda/function.zip

aws lambda create-event-source-mapping \
  --function-name "$FUNCTION_NAME" \
  --event-source-arn "$STREAM_ARN" \
  --starting-position LATEST \
  --batch-size 1
```

### 5. 触发 Streams 并查看日志

更新一条记录：

```bash
aws dynamodb update-item \
  --table-name "$TABLE" \
  --key '{"CustomerId":{"S":"C1"},"OrderId":{"S":"O1001"}}' \
  --update-expression "SET #s = :s" \
  --expression-attribute-names '{"#s":"Status"}' \
  --expression-attribute-values '{":s":{"S":"CLOSED"}}' \
  --return-values ALL_NEW
```

等几秒后查日志：

```bash
LOG_GROUP="/aws/lambda/$FUNCTION_NAME"
aws logs describe-log-streams \
  --log-group-name "$LOG_GROUP" \
  --order-by LastEventTime --descending \
  --max-items 1

aws logs get-log-events \
  --log-group-name "$LOG_GROUP" \
  --log-stream-name "$(aws logs describe-log-streams --log-group-name "$LOG_GROUP" --order-by LastEventTime --descending --query 'logStreams[0].logStreamName' --output text)" \
  --limit 20
```

预期：能看到 `eventName: MODIFY` 以及 `old` / `new` 镜像。

### 6. 配置 TTL

启用 TTL：

```bash
aws dynamodb update-time-to-live \
  --table-name "$TABLE" \
  --time-to-live-specification "Enabled=true,AttributeName=Ttl"
```

写入一条已过期项目（epoch 秒，例如过去时间）：

```bash
EXPIRED_AT=$(($(date +%s) - 60))

aws dynamodb put-item \
  --table-name "$TABLE" \
  --item "{
    \"CustomerId\": {\"S\": \"C3\"},
    \"OrderId\": {\"S\": \"O3001\"},
    \"Status\": {\"S\": \"OPEN\"},
    \"CreatedAt\": {\"S\": \"2026-12-16T12:00:00Z\"},
    \"Ttl\": {\"N\": \"$EXPIRED_AT\"}
  }" \
  --return-consumed-capacity TOTAL
```

> 注意：TTL 删除是后台异步执行的，通常几十分钟到 48 小时内生效，不保证立刻从 Query 结果消失，也不消耗 WCU。