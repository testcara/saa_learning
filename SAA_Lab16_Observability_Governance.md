# SAA Lab 16：可观测性与治理（CloudWatch Alarm + Metric Filter + CloudTrail + Budgets）

## 实验目标

- 创建 SNS Topic，让 SQS 队列订阅它（消息流向：SNS → SQS）
- 创建 CloudWatch Logs 日志组并写入包含 ERROR 的日志
- 创建 Metric Filter，将 `ERROR` 提取为自定义指标
- 创建 CloudWatch Alarm，触发时向 SNS 发布告警，并从 SQS 验证收到消息
- 创建 CloudTrail Trail，将管理事件投递到 S3
- 创建 AWS Budgets 月度成本预算，并配置超阈值通知到 SNS
- 区分 CloudWatch、CloudTrail、AWS Config、Budgets 的职责与考点

## 架构与数据流

```text
1) 日志 → 指标 → 告警 → 通知
应用日志
  └─> CloudWatch Logs: /saa/lab16/app
        └─ Metric Filter 匹配 "ERROR"
              └─> 自定义指标 SAA/Lab16 ErrorCount
                    └─> CloudWatch Alarm (Sum >= 1, 60s)
                          └─ sns:Publish ─> SNS Topic saa-lab16-alerts
                                              └─ 订阅(推送) ─> SQS 队列 saa-lab16-alert-q
                                                                └─ 我们 receive-message 验证

2) API 审计
AWS API 调用 / 管理事件
  └─> CloudTrail Trail saa-lab16-trail
        └─> S3 桶 saa-lab16-cloudtrail-.../AWSLogs/<account>/

3) 成本预算
每月成本
  └─> AWS Budgets ($5, ACTUAL > 80%)
        └─ sns:Publish ─> SNS Topic saa-lab16-alerts
```

> 说明：SQS 订阅 SNS 是原生支持。SNS 是发布者（Push），SQS 是订阅者；`aws sns subscribe --protocol sqs` 是在 SNS Topic 上创建“SQS 订阅者”。

| 服务 | 回答什么问题 | 关键点 |
| :--- | :--- | :--- |
| **CloudWatch Metrics** | 指标数值、趋势 | 内置指标 + 自定义指标 |
| **CloudWatch Logs** | 日志内容 | Metric Filter 可从日志生成指标 |
| **CloudWatch Alarms** | 何时告警 | 状态 OK / ALARM / INSUFFICIENT_DATA；动作到 SNS |
| **CloudTrail** | 谁在何时调用了什么 API | 审计/合规；Trail 可存 S3；管理事件有免费 Event History |
| **AWS Config** | 资源配置是否合规 | 配置项与规则评估（本实验不启用，避免额外费用） |
| **AWS Budgets** | 成本/用量是否超预算 | 超阈值可通知 SNS |

## 核心考点

| 对比项 | CloudWatch | CloudTrail | AWS Config |
| :--- | :--- | :--- | :--- |
| 关注点 | 指标/日志/告警 | API 调用审计 | 资源配置合规 |
| 典型问题 | CPU 高不高？错误多不多？ | 谁删了桶？ | 安全组是否违规开放？ |
| 数据形态 | 指标、日志、追踪 | 事件记录 | 配置项与规则状态 |

| 考点 | 要点 |
| :--- | :--- |
| Metric Filter | 日志模式匹配生成自定义指标；指标有延迟 |
| Alarm 状态 | OK / ALARM / INSUFFICIENT_DATA；缺数据取决于 `treat-missing-data` |
| CloudTrail 管理事件 | 默认保留 90 天 Event History；Trail 可长期存 S3 |
| CloudTrail 数据事件 | S3 对象级/Lambda 调用等默认不记录，需显式开启（额外费用） |
| Budgets vs Cost Explorer | Budgets 做预算告警；Cost Explorer 做成本分析 |
| SNS → SQS | 需要 SQS Queue Policy 允许 `sns.amazonaws.com` 执行 `sqs:SendMessage` |
| CloudWatch/Budgets → SNS | 需要 SNS Topic Policy 允许 `cloudwatch.amazonaws.com` / `budgets.amazonaws.com` 执行 `sns:Publish` |

### 业务场景

| 场景 | 方案 |
| :--- | :--- |
| 应用 ERROR 激增告警 | Logs Metric Filter → 自定义指标 → Alarm → SNS → SQS/Email/Lambda |
| EC2 CPU 高告警 | 内置指标 CPUUtilization → Alarm → SNS/ASG |
| 谁修改了安全组/RDS | CloudTrail Event History / Trail → S3 |
| 成本超支提醒 | AWS Budgets + SNS |
| 配置合规检查 | AWS Config Rules |
| 集中运维看板 | CloudWatch Dashboard |

### 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “日志中出现 ERROR 时告警” | CloudWatch Logs Metric Filter + Alarm + SNS |
| “谁删除了 RDS” | CloudTrail |
| “记录 S3 对象级访问” | CloudTrail Data Events（有费用） |
| “每月花费超过阈值通知” | AWS Budgets |
| “检查安全组是否违规开放” | AWS Config Rules |
| “Alarm 一直 INSUFFICIENT_DATA” | 指标无数据/周期或维度不匹配 |

---

## 实验步骤

### 0. 前置检查与变量

```bash
# 进入实验目录并激活环境
cd ~/ssa
source .venv/bin/activate

# 确认身份与默认区域（建议 us-east-1）
aws sts get-caller-identity
aws configure get region

export REGION_A=us-east-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

### 1. 创建 SNS Topic，让 SQS 订阅它（SNS → SQS）

```bash
# 1) 创建 SNS Topic（告警发布者）
export TOPIC_NAME="saa-lab16-alerts"
export TOPIC_ARN=$(aws sns create-topic \
  --region "$REGION_A" \
  --name "$TOPIC_NAME" \
  --query 'TopicArn' --output text)
echo "TOPIC_ARN=$TOPIC_ARN"

# 2) 创建 SQS 队列（订阅者，用于实验验证告警消息）
export ALERT_Q_NAME="saa-lab16-alert-q"
export ALERT_Q_URL=$(aws sqs create-queue \
  --region "$REGION_A" \
  --queue-name "$ALERT_Q_NAME" \
  --query 'QueueUrl' --output text)

export ALERT_Q_ARN=$(aws sqs get-queue-attributes \
  --region "$REGION_A" \
  --queue-url "$ALERT_Q_URL" \
  --attribute-names QueueArn \
  --query 'Attributes.QueueArn' --output text)

echo "ALERT_Q_URL=$ALERT_Q_URL"
echo "ALERT_Q_ARN=$ALERT_Q_ARN"

# 3) 设置 SQS 队列策略：允许 SNS 向此队列发送消息
#    条件限制 aws:SourceArn 为该 SNS Topic，避免其他 Topic 投递
cat <<EOF > /tmp/saa-lab16-sqs-policy.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "sns.amazonaws.com"},
    "Action": "sqs:SendMessage",
    "Resource": "$ALERT_Q_ARN",
    "Condition": {
      "ArnEquals": {"aws:SourceArn": "$TOPIC_ARN"}
    }
  }]
}
EOF

aws sqs set-queue-attributes \
  --region "$REGION_A" \
  --queue-url "$ALERT_Q_URL" \
  --attributes "Policy=$(cat /tmp/saa-lab16-sqs-policy.json)"

# 4) 在 SNS Topic 上创建 SQS 订阅（SQS 订阅 SNS，消息流向 SNS → SQS）
#    RawMessageDelivery=true 表示 SQS 收到原始消息体，不包 SNS 信封
aws sns subscribe \
  --region "$REGION_A" \
  --topic-arn "$TOPIC_ARN" \
  --protocol sqs \
  --notification-endpoint "$ALERT_Q_ARN" \
  --attributes '{"RawMessageDelivery":"true"}'

# 5) 设置 SNS Topic Policy：允许 CloudWatch Alarm 和 Budgets 向该 Topic 发布
#    如果省略这步，CloudWatch/Budgets 发布时可能 AccessDenied/静默失败
cat <<EOF > /tmp/saa-lab16-sns-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowAccountOwner",
      "Effect": "Allow",
      "Principal": {"AWS": "arn:aws:iam::$ACCOUNT_ID:root"},
      "Action": "sns:*",
      "Resource": "$TOPIC_ARN"
    },
    {
      "Sid": "AllowCloudWatchPublish",
      "Effect": "Allow",
      "Principal": {"Service": "cloudwatch.amazonaws.com"},
      "Action": "sns:Publish",
      "Resource": "$TOPIC_ARN"
    },
    {
      "Sid": "AllowBudgetsPublish",
      "Effect": "Allow",
      "Principal": {"Service": "budgets.amazonaws.com"},
      "Action": "sns:Publish",
      "Resource": "$TOPIC_ARN"
    }
  ]
}
EOF

aws sns set-topic-attributes \
  --region "$REGION_A" \
  --topic-arn "$TOPIC_ARN" \
  --attribute-name Policy \
  --attribute-value "$(cat /tmp/saa-lab16-sns-policy.json)"
```

**控制台 UI 等价操作**：

1. SNS 控制台 → **主题** → 创建 `saa-lab16-alerts`
2. SQS 控制台 → **创建队列** `saa-lab16-alert-q`
3. SNS 主题 `saa-lab16-alerts` → **创建订阅** → 协议选 **SQS** → 选择 `saa-lab16-alert-q` → 勾选 **原始消息投递**
4. 在 SQS 队列的 **访问策略** 中允许 `sns.amazonaws.com` 的 `sqs:SendMessage`（控制台创建订阅时通常会提示自动更新）
5. 在 SNS 主题的 **编辑 → 访问策略** 中允许 `cloudwatch.amazonaws.com` 和 `budgets.amazonaws.com` 的 `sns:Publish`

---

### 2. 创建 CloudWatch 日志组、日志流并写入 ERROR 日志

```bash
export LOG_GROUP="/saa/lab16/app"
export LOG_STREAM="app-stream-1"

aws logs create-log-group --region "$REGION_A" --log-group-name "$LOG_GROUP" || true
aws logs create-log-stream \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --log-stream-name "$LOG_STREAM" || true

# 写入一条包含 ERROR 的日志
NOW_MS=$(( $(date +%s) * 1000 ))
aws logs put-log-events \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --log-stream-name "$LOG_STREAM" \
  --log-events "[{\"timestamp\":$NOW_MS,\"message\":\"ERROR order failed orderId=1001\"}]"
```

**控制台 UI**：CloudWatch → 日志组 → 创建 `/saa/lab16/app` → 创建日志流 `app-stream-1`。

---

### 3. 创建 Metric Filter，把 ERROR 转成自定义指标

```bash
aws logs put-metric-filter \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --filter-name saa-lab16-error-filter \
  --filter-pattern '"ERROR"' \
  --metric-transformations '[{
    "metricName": "ErrorCount",
    "metricNamespace": "SAA/Lab16",
    "metricValue": "1",
    "defaultValue": 0
  }]'

# 再写 3 条 ERROR，保证当前周期内有指标数据
for i in 1 2 3; do
  T=$(( $(date +%s) * 1000 ))
  aws logs put-log-events \
    --region "$REGION_A" \
    --log-group-name "$LOG_GROUP" \
    --log-stream-name "$LOG_STREAM" \
    --log-events "[{\"timestamp\":$T,\"message\":\"ERROR error-$i\"}]"
done

# 指标转换有 1–2 分钟延迟，稍后确认指标出现
sleep 60
aws cloudwatch list-metrics \
  --region "$REGION_A" \
  --namespace "SAA/Lab16" \
  --metric-name ErrorCount \
  --output json
```

**控制台 UI**：日志组 → **指标筛选器** → 创建，筛选模式 `"ERROR"`，命名空间 `SAA/Lab16`，指标名 `ErrorCount`，值 `1`。

---

### 4. 创建 CloudWatch Alarm，并通过 SNS → SQS 验证通知

```bash
export ALARM_NAME="saa-lab16-error-alarm"

aws cloudwatch put-metric-alarm \
  --region "$REGION_A" \
  --alarm-name "$ALARM_NAME" \
  --alarm-description "Trigger when ERROR count >= 1 in 60s" \
  --namespace "SAA/Lab16" \
  --metric-name ErrorCount \
  --statistic Sum \
  --period 60 \
  --evaluation-periods 1 \
  --threshold 1 \
  --comparison-operator GreaterThanOrEqualToThreshold \
  --treat-missing-data notBreaching \
  --alarm-actions "$TOPIC_ARN"

# 等待告警评估（1–3 分钟）
sleep 90

aws cloudwatch describe-alarms \
  --region "$REGION_A" \
  --alarm-names "$ALARM_NAME" \
  --query 'MetricAlarms[0].{State:StateValue,Reason:StateReason,Updated:StateUpdatedTimestamp}' \
  --output json

# 验证 SNS → SQS：查看队列是否收到告警消息
aws sqs get-queue-attributes \
  --region "$REGION_A" \
  --queue-url "$ALERT_Q_URL" \
  --attribute-names ApproximateNumberOfMessages

aws sqs receive-message \
  --region "$REGION_A" \
  --queue-url "$ALERT_Q_URL" \
  --max-number-of-messages 1 \
  --visibility-timeout 0
```

预期：Alarm 状态变为 `ALARM`，SQS 收到包含 `ALARM` 的消息。

**控制台 UI**：CloudWatch → **告警** → 创建告警，选指标 `SAA/Lab16/ErrorCount`，条件 Sum >= 1，周期 1 分钟，操作发送到 SNS Topic `saa-lab16-alerts`。

---

### 5. 创建 CloudTrail Trail 到 S3

```bash
export TRAIL_NAME="saa-lab16-trail"
export CT_BUCKET="saa-lab16-cloudtrail-$(date +%s)-$ACCOUNT_ID"

# 1) 创建 S3 归档桶
aws s3api create-bucket --bucket "$CT_BUCKET" --region "$REGION_A"

# 2) 桶策略允许 CloudTrail 检查 ACL 并写入日志
cat <<EOF > /tmp/saa-lab16-ct-bucket-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AWSCloudTrailAclCheck",
      "Effect": "Allow",
      "Principal": {"Service": "cloudtrail.amazonaws.com"},
      "Action": "s3:GetBucketAcl",
      "Resource": "arn:aws:s3:::$CT_BUCKET"
    },
    {
      "Sid": "AWSCloudTrailWrite",
      "Effect": "Allow",
      "Principal": {"Service": "cloudtrail.amazonaws.com"},
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::$CT_BUCKET/AWSLogs/$ACCOUNT_ID/*",
      "Condition": {
        "StringEquals": {"s3:x-amz-acl": "bucket-owner-full-control"}
      }
    }
  ]
}
EOF

aws s3api put-bucket-policy \
  --bucket "$CT_BUCKET" \
  --policy file:///tmp/saa-lab16-ct-bucket-policy.json

# 3) 创建多区域 Trail 并启动日志
aws cloudtrail create-trail \
  --region "$REGION_A" \
  --name "$TRAIL_NAME" \
  --s3-bucket-name "$CT_BUCKET" \
  --is-multi-region-trail

aws cloudtrail start-logging --region "$REGION_A" --name "$TRAIL_NAME"

# 4) 验证状态
aws cloudtrail get-trail-status \
  --region "$REGION_A" \
  --name "$TRAIL_NAME" \
  --query '{IsLogging:IsLogging,LatestDeliveryTime:LatestDeliveryTime}' \
  --output json

# 5) 查询最近管理事件（Event History）
aws cloudtrail lookup-events \
  --region "$REGION_A" \
  --max-items 5 \
  --query 'Events[].{Time:EventTime,Name:EventName,User:Username}' \
  --output table
```

**控制台 UI**：CloudTrail → Trails → Create trail，名称 `saa-lab16-trail`，创建/选择 S3 桶，开启多区域，创建后确认 Logging 为 On。

---

### 6. 创建 AWS Budgets 月度预算

```bash
cat <<EOF > /tmp/saa-lab16-budget.json
{
  "BudgetName": "saa-lab16-monthly-budget",
  "BudgetLimit": {"Amount": "5", "Unit": "USD"},
  "TimeUnit": "MONTHLY",
  "BudgetType": "COST"
}
EOF

cat <<EOF > /tmp/saa-lab16-budget-notifications.json
[
  {
    "Notification": {
      "NotificationType": "ACTUAL",
      "ComparisonOperator": "GREATER_THAN",
      "Threshold": 80,
      "ThresholdType": "PERCENTAGE"
    },
    "Subscribers": [
      {
        "SubscriptionType": "SNS",
        "Address": "$TOPIC_ARN"
      }
    ]
  }
]
EOF

aws budgets create-budget \
  --account-id "$ACCOUNT_ID" \
  --budget file:///tmp/saa-lab16-budget.json \
  --notifications-with-subscribers file:///tmp/saa-lab16-budget-notifications.json

aws budgets describe-budgets \
  --account-id "$ACCOUNT_ID" \
  --query 'Budgets[].{Name:BudgetName,Limit:BudgetLimit.Amount}' \
  --output table
```

**控制台 UI**：Billing and Cost Management → Budgets → Create budget，选择成本预算，金额 5 USD，通知到 SNS `saa-lab16-alerts`。

---

## 清理

### 手动清理顺序

```bash
# 1. 删除 Budget
aws budgets delete-budget \
  --account-id "$ACCOUNT_ID" \
  --budget-name saa-lab16-monthly-budget || true

# 2. 停止并删除 Trail
aws cloudtrail stop-logging --region "$REGION_A" --name saa-lab16-trail || true
aws cloudtrail delete-trail --region "$REGION_A" --name saa-lab16-trail || true

# 3. 删除 S3 桶（清空后删）
aws s3 rm "s3://$CT_BUCKET" --recursive || true
aws s3api delete-bucket --bucket "$CT_BUCKET" --region "$REGION_A" || true

# 4. 删除 Alarm 和 Metric Filter
aws cloudwatch delete-alarms --region "$REGION_A" --alarm-names saa-lab16-error-alarm || true
aws logs delete-metric-filter \
  --region "$REGION_A" \
  --log-group-name "$LOG_GROUP" \
  --filter-name saa-lab16-error-filter || true

# 5. 删除日志组
aws logs delete-log-group --region "$REGION_A" --log-group-name "$LOG_GROUP" || true

# 6. 取消订阅并删除 SNS、删除 SQS
SUBS=$(aws sns list-subscriptions-by-topic \
  --region "$REGION_A" \
  --topic-arn "$TOPIC_ARN" \
  --query 'Subscriptions[].SubscriptionArn' --output text 2>/dev/null || true)

for s in $SUBS; do
  [[ -n "$s" && "$s" != "None" ]] && aws sns unsubscribe --region "$REGION_A" --subscription-arn "$s" || true
done

aws sns delete-topic --region "$REGION_A" --topic-arn "$TOPIC_ARN" || true
aws sqs delete-queue --region "$REGION_A" --queue-url "$ALERT_Q_URL" || true
```

### 给 `aws_cleanup.sh` 的补充

在 `cleanup_region` 的 CloudWatch Logs 之前加入 Alarm 与 Trail：

```bash
    # CloudWatch Alarms
    local alarms
    alarms=$(aws cloudwatch describe-alarms --region "$region" \
        --query "MetricAlarms[].AlarmName" --output text 2>/dev/null || true)
    for alarm in $(filter_valid $alarms); do
        execute_or_print "CloudWatch Alarm: $alarm" \
            aws cloudwatch delete-alarms --region "$region" --alarm-names "$alarm"
    done

    # CloudTrail Trails
    local trails
    trails=$(aws cloudtrail describe-trails --region "$region" \
        --query "trailList[].Name" --output text 2>/dev/null || true)
    for trail in $(filter_valid $trails); do
        aws cloudtrail stop-logging --region "$region" --name "$trail" >/dev/null 2>&1 || true
        execute_or_print "CloudTrail Trail: $trail" \
            aws cloudtrail delete-trail --region "$region" --name "$trail"
    done
```

全局预算清理函数：

```bash
cleanup_budgets() {
    log_info "=== 全局 Budgets 清理 ==="
    local account_id
    account_id=$(aws sts get-caller-identity --query Account --output text)
    local budget_names
    budget_names=$(aws budgets describe-budgets --account-id "$account_id" \
        --query "Budgets[].BudgetName" --output text 2>/dev/null || true)
    for name in $(filter_valid $budget_names); do
        execute_or_print "AWS Budget: $name" \
            aws budgets delete-budget --account-id "$account_id" --budget-name "$name"
    done
}
```