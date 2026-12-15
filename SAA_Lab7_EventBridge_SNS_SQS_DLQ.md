# SAA Lab 7：EventBridge + SNS + SQS DLQ + Lambda

## 实验目标

- EventBridge 规则按事件模式过滤，并路由到 SNS
- SNS 扇出到 SQS，SQS 触发 Lambda，失败消息进入 DLQ
- 验证：正常消费、失败进 DLQ、不匹配事件被过滤
- 考点：事件模式过滤、SNS/SQS 解耦、VisibilityTimeout、RedrivePolicy、服务间资源策略

## 数据流与调用关系

```text
put-events
 └─> EventBridge 总线 (saa-lab7-bus)
      └─ 规则匹配 (source=saa.lab7, detail-type=OrderCreated, amount>=100)
          ├─ 不匹配：丢弃
          └─ 匹配 ─> SNS Topic (saa-lab7-topic)
                      └─ 订阅 ─> SQS 主队列 (saa-lab7-main)
                                  └─ 轮询 ─> Lambda
                                      ├─ 成功：删除消息
                                      └─ 失败：不删除，重试至 maxReceiveCount=2
                                                └─> SQS DLQ (saa-lab7-dlq)
```

| 环节 | 调用/触发 | 所需权限/配置 | 关键点 |
| :--- | :--- | :--- | :--- |
| put-events | CLI → EventBridge | `events:PutEvents` | 发到自定义总线 |
| EventBridge → SNS | 规则目标投递 | SNS Topic Policy 允许 `events.amazonaws.com` 执行 `sns:Publish`，`SourceArn`=Rule ARN | 模式不匹配则不投递 |
| SNS → SQS | 订阅投递 | SQS Queue Policy 允许 `sns.amazonaws.com` 执行 `sqs:SendMessage`，`SourceArn`=Topic ARN | `RawMessageDelivery=true` |
| SQS → Lambda | 事件源映射轮询 | Lambda 角色：`ReceiveMessage/DeleteMessage/GetQueueAttributes` | 失败不删消息 |
| SQS → DLQ | RedrivePolicy | 主队列指向 DLQ ARN | 接收次数 ≥ 2 自动转移 |

> 本实验 Lambda 由 **SQS 轮询触发**，重试/DLQ 由 SQS 控制；若 SNS 直接异步调用 Lambda，则由 Lambda 自身重试机制控制（默认 2 次）。

## 核心对比与验证路径

| 机制 | 关键特点 |
| :--- | :--- |
| SNS | Pub/Sub 扇出，多订阅者同时收 |
| SQS | 消息持久化、点对点消费、削峰、DLQ |
| EventBridge | 事件总线路由、事件模式过滤、多目标 |
| Lambda + SQS | 轮询触发；`VisibilityTimeout + RedrivePolicy` 控制重试与 DLQ |

| 验证路径 | 输入 | 预期结果 |
| :--- | :--- | :--- |
| 正常成功 | `amount=150`，`FAIL_MODE=false` | 主队列清空，DLQ=0 |
| 失败进 DLQ | `amount=200`，`FAIL_MODE=true` | 重试后消息进入 DLQ |
| 规则过滤 | `amount=50` | 不匹配，不进入 SNS/SQS |

## 实验步骤

### 1. 创建 SQS 主队列与 DLQ

```bash
DLQ_URL=$(aws sqs create-queue \
  --queue-name saa-lab7-dlq \
  --attributes '{
    "MessageRetentionPeriod":"1209600"
  }' \
  --query 'QueueUrl' --output text)

DLQ_ARN=$(aws sqs get-queue-attributes \
  --queue-url "$DLQ_URL" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)

MAIN_URL=$(aws sqs create-queue \
  --queue-name saa-lab7-main \
  --attributes "{
    \"VisibilityTimeout\":\"30\",
    \"ReceiveMessageWaitTimeSeconds\":\"10\",
    \"RedrivePolicy\":\"{\\\"deadLetterTargetArn\\\":\\\"$DLQ_ARN\\\",\\\"maxReceiveCount\\\":\\\"2\\\"}\"
  }" \
  --query 'QueueUrl' --output text)

MAIN_ARN=$(aws sqs get-queue-attributes \
  --queue-url "$MAIN_URL" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)

echo "DLQ_URL=$DLQ_URL"
echo "MAIN_URL=$MAIN_URL"
echo "MAIN_ARN=$MAIN_ARN"
```

### 2. 创建 SNS Topic 并订阅 SQS

```bash
TOPIC_ARN=$(aws sns create-topic \
  --name saa-lab7-topic \
  --query 'TopicArn' --output text)

aws sns subscribe \
  --topic-arn "$TOPIC_ARN" \
  --protocol sqs \
  --notification-endpoint "$MAIN_ARN" \
  --attributes '{"RawMessageDelivery":"true"}'
```

允许 SNS 向 SQS 主队列投递：

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

cat <<EOF > /tmp/saa-lab7-sqs-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowSNS",
      "Effect": "Allow",
      "Principal": { "Service": "sns.amazonaws.com" },
      "Action": "sqs:SendMessage",
      "Resource": "$MAIN_ARN",
      "Condition": {
        "ArnEquals": { "aws:SourceArn": "$TOPIC_ARN" }
      }
    }
  ]
}
EOF

aws sqs set-queue-attributes \
  --queue-url "$MAIN_URL" \
  --attributes "$(jq -n --rawfile p /tmp/saa-lab7-sqs-policy.json '{Policy: ($p | fromjson | tojson)}' -c)"
```

### 3. 创建 EventBridge 自定义总线与规则

```bash
BUS_NAME="saa-lab7-bus"
BUS_ARN=$(aws events create-event-bus \
  --name "$BUS_NAME" \
  --query 'EventBusArn' --output text)

cat <<EOF > /tmp/saa-lab7-pattern.json
{
  "source": ["saa.lab7"],
  "detail-type": ["OrderCreated"],
  "detail": {
    "amount": [{ "numeric": [">=", 100] }]
  }
}
EOF

aws events put-rule \
  --name saa-lab7-rule \
  --event-bus-name "$BUS_NAME" \
  --event-pattern file:///tmp/saa-lab7-pattern.json \
  --state ENABLED

RULE_ARN=$(aws events describe-rule \
  --name saa-lab7-rule \
  --event-bus-name "$BUS_NAME" \
  --query 'Arn' --output text)
```

### 4. 授权 EventBridge 向 SNS 发布

```bash
cat <<EOF > /tmp/saa-lab7-sns-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowEventBridgePublish",
      "Effect": "Allow",
      "Principal": { "Service": "events.amazonaws.com" },
      "Action": "sns:Publish",
      "Resource": "$TOPIC_ARN",
      "Condition": {
        "ArnEquals": { "aws:SourceArn": "$RULE_ARN" }
      }
    }
  ]
}
EOF

aws sns set-topic-attributes \
  --topic-arn "$TOPIC_ARN" \
  --attribute-name Policy \
  --attribute-value "$(cat /tmp/saa-lab7-sns-policy.json)"
```

把 SNS 设置为规则目标：

```bash
aws events put-targets \
  --rule saa-lab7-rule \
  --event-bus-name "$BUS_NAME" \
  --targets "Id"="sns-target","Arn"="$TOPIC_ARN"
```

### 5. 创建 Lambda 作为 SQS 消费者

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
  --role-name saa-lab7-lambda-role \
  --assume-role-policy-document "$TRUST_POLICY" \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab7-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaSQSQueueExecutionRole

aws iam attach-role-policy \
  --role-name saa-lab7-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

sleep 10
```

创建函数代码：

```bash
mkdir -p /tmp/saa-lab7-lambda
cat <<'EOF' > /tmp/saa-lab7-lambda/index.py
import os
import json

def handler(event, context):
    print("Received event:", json.dumps(event))
    if os.environ.get("FAIL_MODE") == "true":
        raise Exception("Simulated failure to trigger DLQ")
    return {"statusCode": 200, "body": "ok"}
EOF

cd /tmp/saa-lab7-lambda
zip -r function.zip index.py
cd ~/ssa

FUNCTION_NAME="saa-lab7-consumer"
aws lambda create-function \
  --function-name "$FUNCTION_NAME" \
  --runtime python3.12 \
  --role "$ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab7-lambda/function.zip \
  --environment "Variables={FAIL_MODE=false}"
```

把 SQS 主队列配置为 Lambda 触发器：

```bash
aws lambda create-event-source-mapping \
  --function-name "$FUNCTION_NAME" \
  --event-source-arn "$MAIN_ARN" \
  --batch-size 1
```

### 6. 验证

#### 6.1 正常成功路径

```bash
aws events put-events \
  --entries "[{
    \"Source\": \"saa.lab7\",
    \"DetailType\": \"OrderCreated\",
    \"Detail\": \"{\\\"orderId\\\":\\\"1001\\\",\\\"amount\\\":150}\",
    \"EventBusName\": \"$BUS_NAME\"
  }]"
```

检查队列：

```bash
aws sqs get-queue-attributes \             
  --queue-url "$MAIN_URL" \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible

aws sqs get-queue-attributes \
  --queue-url "$DLQ_URL" \
  --attribute-names ApproximateNumberOfMessages
```

预期：Lambda 正常消费，主队列最终清空，DLQ 为 0。

#### 6.2 失败进 DLQ 路径

把 Lambda 改为失败模式：

```bash
aws lambda update-function-configuration \
  --function-name "$FUNCTION_NAME" \
  --environment "Variables={FAIL_MODE=true}"
```

发送事件：

```bash
aws events put-events \
  --entries "[{
    \"Source\": \"saa.lab7\",
    \"DetailType\": \"OrderCreated\",
    \"Detail\": \"{\\\"orderId\\\":\\\"1002\\\",\\\"amount\\\":200}\",
    \"EventBusName\": \"$BUS_NAME\"
  }]"
```

等待约 1–2 分钟后检查 DLQ：

```bash
aws sqs get-queue-attributes \
  --queue-url "$DLQ_URL" \
  --attribute-names ApproximateNumberOfMessages
```

预期：DLQ 中出现消息，证明失败重试和 RedrivePolicy 生效。

#### 6.3 事件模式过滤路径

发送 `amount < 100` 的事件：

```bash
aws events put-events \
  --entries "[{
    \"Source\": \"saa.lab7\",
    \"DetailType\": \"OrderCreated\",
    \"Detail\": \"{\\\"orderId\\\":\\\"1003\\\",\\\"amount\\\":50}\",
    \"EventBusName\": \"$BUS_NAME\"
  }]"
```

预期：EventBridge 规则不匹配，事件不会进入 SNS/SQS。