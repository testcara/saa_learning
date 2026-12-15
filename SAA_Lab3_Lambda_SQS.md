🧪 实验三：解耦与事件驱动架构（SQS + Lambda + DynamoDB + DLQ）

SAA-C03 考试关联：

    弹性架构（26%）：松耦合、异步解耦、队列缓冲、死信队列 (DLQ)
    高性能架构（24%）：无服务器计算、按需扩展、DynamoDB 按需容量
    安全架构（30%）：IAM 角色最小权限、服务间调用
    成本优化（20%）：无服务器按需付费、无闲置按小时资源

    💰 成本提示：本实验不使用 EC2、ALB、NAT、RDS 等按小时常驻收费资源。SQS、Lambda、DynamoDB（按需模式）只按请求量计费，测试几条消息的成本几乎为 0，但做完仍建议清理资源并删除 DynamoDB 表。

🧩 实验场景与核心数据流

场景：订单系统收到订单消息后，先写入 SQS 队列缓冲，再由 Lambda 异步消费并写入 DynamoDB。若某条消息处理连续失败（如格式错误），不要无限重试，要进入死信队列（DLQ）便于排查。

完整数据流：
生产者 -> SQS 主队列 -> Lambda 轮询消费 -> DynamoDB 表
异常路径：
SQS 主队列 -> 重试超过 maxReceiveCount -> SQS 死信队列 DLQ

为什么这样设计（考点）：

    解耦：生产者和消费者互不等待，流量高峰由 SQS 缓冲。
    弹性：Lambda 根据队列消息数自动并发扩展，无需管理服务器。
    容错：坏消息不会卡死整个系统，重试失败后进入 DLQ。
    成本：没有常驻 EC2/ALB，按请求计费。

🛠️ 阶段一：创建 DynamoDB 表

    进入 DynamoDB 控制台（确认右上角区域，例如 us-east-1，全程同一区域）。
    点击 “创建表”。
    表名：SAA-Orders。
    分区键：order_id，类型选 字符串 (String)。
    排序键：不填。
    表设置：选择 自定义设置。
    容量模式：选择 按需 (On-Demand)（避免预置容量闲置费用）。
    点击 “创建表”，等待状态变为“活跃 (Active)”。

    考点：DynamoDB 按需模式适合不可预测流量；预置模式适合稳定流量，可配合 Auto Scaling。

🛠️ 阶段二：创建 SQS 死信队列和主队列

先建 DLQ，再建主队列并关联 DLQ。

    进入 Amazon SQS 控制台 -> 点击 “创建队列”。
    类型：选择 标准 (Standard)。
    名称：SAA-Orders-DLQ。
    其他保持默认，滑到底部点击 “创建队列”。
    返回 SQS 列表，再次点击 “创建队列”，创建主队列：
    类型：标准 (Standard)
    名称：SAA-Orders-Queue
    向下找到 死信队列 (Dead-letter queue)：
    选择 启用
    选择现有队列：SAA-Orders-DLQ
    最大接收数 (Maximum receives)：填 3
    其他保持默认（可见性超时默认 30 秒即可），点击 “创建队列”。

    考点：maxReceiveCount=3 表示一条消息被消费者取走 3 次仍未成功删除，就自动转入 DLQ。

🛠️ 阶段三：创建 Lambda 的 IAM 角色

    进入 IAM 控制台 -> 左侧 “角色” -> “创建角色”。
    可信实体类型：AWS 服务 -> 服务或使用案例选择 Lambda。
    附加权限策略（先附加两个 AWS 托管策略，实验够用；考试中可进一步收紧到最小权限）：
        AWSLambdaBasicExecutionRole（写 CloudWatch Logs）
        AmazonSQSFullAccess
        AmazonDynamoDBFullAccess

    角色名称：SAA-OrderProcessor-LambdaRole。
    点击 “创建角色”。
    考点：Lambda 执行角色是临时凭证，不要把 Access Key 写进代码。

🛠️ 阶段四：创建 Lambda 函数并绑定 SQS 触发器

    进入 Lambda 控制台 -> 点击 “创建函数”。
    选择 从头开始创作。
    函数名称：SAA-OrderProcessor。
    运行时：选择 Python 3.12（或当前可用版本）。
    架构：x86_64。
    权限：展开“更改默认执行角色”，选择 使用现有角色，选中刚才的 SAA-OrderProcessor-LambdaRole。
    点击 “创建函数”。
    在函数代码区域，替换为以下代码并点击 Deploy（部署）：
```python
import json
import os
from decimal import Decimal
import boto3

TABLE_NAME = os.environ.get("TABLE_NAME", "SAA-Orders")
REGION = os.environ.get("AWS_REGION", "us-east-1")

dynamodb = boto3.resource("dynamodb", region_name=REGION)
table = dynamodb.Table(TABLE_NAME)


def convert_floats_to_decimal(obj):
    if isinstance(obj, dict):
        return {k: convert_floats_to_decimal(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [convert_floats_to_decimal(item) for item in obj]
    if isinstance(obj, float):
        return Decimal(str(obj))
    return obj


def lambda_handler(event, context):
    print("Received event:", json.dumps(event, default=str))

    for record in event.get("Records", []):
        body = record.get("body", "")
        message_id = record.get("messageId", "unknown")
        print(f"Processing message {message_id}: {body}")

        try:
            if body.strip().lower() == "bad":
                raise ValueError("Simulated processing failure for bad message")

            try:
                data = json.loads(body)
            except json.JSONDecodeError as e:
                raise ValueError(f"Invalid JSON: {e}")

            order_id = data.get("order_id")
            if not order_id:
                raise ValueError("Missing order_id")

            amount = data.get("amount", 0)

            item = convert_floats_to_decimal({
                "order_id": str(order_id),
                "amount": amount
            })

            table.put_item(Item=item)
            print(f"Saved order {order_id} with amount {amount}")

        except Exception as e:
            print(f"Error processing message {message_id}: {e}")
            raise

    return {
        "statusCode": 200,
        "body": json.dumps({"status": "success"})
    }
```
    向下滚动到 “触发器” -> 点击 “添加触发器”：
        触发器类型：SQS
        SQS 队列：选择 SAA-Orders-Queue
        批处理大小：1（方便观察单条失败）
        勾选 启用触发器
        点击 “添加”。
    如果提示 Lambda 角色缺少 SQS 轮询权限，可在 IAM 给角色补充 AWSLambdaSQSQueueExecutionRole 托管策略。

🧪 阶段五：发送测试消息与验证异步消费

    进入 SQS 控制台 -> 点击主队列 SAA-Orders-Queue。
    点击右上角 “发送和接收消息” -> “发送消息”。
    消息正文粘贴一条正常 JSON：
    json
```json
    {"order_id": "1001", "amount": 99.5}
```
    点击 “发送消息”。
    等几秒后，进入 DynamoDB -> 表 -> SAA-Orders -> 探索表项目，刷新，应看到 order_id=1001 的记录。
    去 Lambda 控制台 -> 监控 -> 查看 CloudWatch 日志，能看到处理日志。

🧨 阶段六：模拟失败消息，观察 DLQ 容错

    回到 SQS 主队列 -> 发送和接收消息 -> 发送一条坏消息，正文填：
    text
    bad
    这条消息会被 Lambda 消费，抛出异常，不会从主队列删除。
    等待并刷新（可见性超时 30 秒，重试 3 次，约 1~2 分钟）。
    进入死信队列 SAA-Orders-DLQ -> 点击 “发送和接收消息” -> “轮询消息”，应能看到那条 bad 消息。
    同时主队列中，这条坏消息已被移走；正常消息仍正常入库。
    这就是 SAA 常考的：队列解耦 + 重试 + DLQ 隔离毒丸消息，避免阻塞消费者。

💡 实验复盘与考试要点

    SQS 标准队列：高吞吐、至少一次投递；FIFO 队列保证顺序和去重，但吞吐有限。
    可见性超时：消息被消费期间隐藏，防止重复处理；若处理失败不删除，超时后会重新可见。
    Lambda 触发 SQS：Lambda 会轮询队列并批量拉取；批处理失败时可配置部分批处理响应 (ReportBatchItemFailures)。
    DLQ：消费者失败超过 maxReceiveCount 后隔离，便于人工分析。
    幂等性：SQS 标准队列可能重复投递，DynamoDB 写入用相同主键是幂等的，天然适合。
    解耦 vs 紧耦合：同步调用失败会级联，异步队列能缓冲高峰、隔离故障。
    成本：无服务器架构按请求计费，闲置接近 0；不需要常驻服务器。

🧹 阶段七：资源清理

实验结束后按顺序清理：
    Lambda：进入 Lambda 控制台 -> 删除 SAA-OrderProcessor（触发器随之删除）。
    SQS：进入 SQS 控制台 -> 删除 SAA-Orders-Queue 和 SAA-Orders-DLQ。
    DynamoDB：进入 DynamoDB -> 表 -> 选中 SAA-Orders -> 删除表。
    IAM 角色：进入 IAM -> 角色 -> 删除 SAA-OrderProcessor-LambdaRole（角色免费，但保持干净；若仍被策略或资源引用需先解绑）。
    CloudWatch 日志组：进入 CloudWatch -> 日志组 -> 删除 /aws/lambda/SAA-OrderProcessor（日志存储可能产生极小费用）。
