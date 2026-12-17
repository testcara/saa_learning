# SAA Lab 11：API Gateway HTTP API + Lambda + DynamoDB CRUD

## 实验目标

- 创建按需 DynamoDB 表
- Lambda 实现 POST / GET / DELETE 笔记接口
- API Gateway HTTP API 通过 Lambda Proxy 集成暴露接口
- 验证 IAM、Lambda 资源策略、API 路由、CloudWatch Logs
- 理解 HTTP API 与 REST API、ALB、鉴权方案的选型差异

## 架构与数据流

```text
curl / 浏览器
  └─> API Gateway HTTP API (saa-lab11-api, $default stage)
        └─> Lambda Proxy 集成 (saa-lab11-function)
              ├─> DynamoDB saa-lab11-notes (PutItem / GetItem / DeleteItem)
              └─> CloudWatch Logs /aws/lambda/saa-lab11-function
```

| 环节 | 调用方 | 需要权限 | 关键点 |
| :--- | :--- | :--- | :--- |
| 客户端 → API Gateway | curl | 默认无鉴权 | HTTP API 比 REST API 更便宜 |
| API Gateway → Lambda | 服务调用 | Lambda 资源策略 `lambda:InvokeFunction` 允许 `apigateway.amazonaws.com` | 必须 `add-permission` |
| Lambda → DynamoDB | 执行角色 | `dynamodb:PutItem/GetItem/DeleteItem` | 最小权限内联策略 |
| Lambda → Logs | 执行角色 | `AWSLambdaBasicExecutionRole` | 日志组自动创建 |

## 组件角色与业务场景

### 三个组件分别扮演什么

| 组件 | 角色 | 不负责什么 |
| :--- | :--- | :--- |
| **API Gateway** | 入口网关：接收 HTTP 请求、路由、鉴权、节流、CORS | 不运行业务代码，不存数据 |
| **Lambda** | 无服务器计算：执行业务逻辑、读写数据库 | 不持久保存状态，冷启动有延迟 |
| **DynamoDB** | 无服务器数据库：持久化数据，按 Key 读写 | 不做复杂 JOIN，查询方式受 Key 限制 |

一句话：**API Gateway 管“门”，Lambda 管“脑子”，DynamoDB 管“账本”。**

### 典型业务场景

| 场景 | 请求流 | 为什么适合这套组合 |
| :--- | :--- | :--- |
| **移动 App / 小程序后端** | App → API Gateway → Lambda → DynamoDB | 流量波动大，按请求计费，无需管服务器 |
| **无服务器笔记/待办 API** | 浏览器/curl → POST/GET/DELETE `/notes` | 小团队快速上线，免运维 |
| **Webhook 接收器** | 第三方回调 → API Gateway → Lambda 校验并写库 | 入口固定、突发流量、需鉴权/节流 |
| **内部工具 API** | 运维脚本 → API Gateway → Lambda | 访问频率低，不想维护 EC2 |
| **IoT / 事件轻量接入** | 设备 → API Gateway → Lambda → DynamoDB | 设备量不确定，按需扩容 |
| **BFF（Backend for Frontend）** | 前端 → API Gateway → Lambda 聚合多个服务 | 无状态、易横向扩展 |

### 请求生命周期（以 POST /notes 为例）

```text
1. 客户端 curl POST /notes
   └─> API Gateway 接收
         ├─ 路由匹配：POST /notes
         ├─ 鉴权（本实验无鉴权；生产可加 JWT/Cognito/IAM）
         ├─ 节流检查
         └─ Lambda Proxy 调用

2. Lambda 执行
   ├─ 解析 event.body
   ├─ 调用 DynamoDB PutItem
   └─ 返回 {statusCode:201, body:...}

3. API Gateway 把 Lambda 返回值原样返回客户端
   └─ 响应 201
```

### 为什么用 API Gateway，而不是 ALB

| 需求 | 更适合 |
| :--- | :--- |
| 纯无服务器、按请求计费、无 VPC 需求 | **API Gateway + Lambda** |
| 已有 EC2/容器、需要长期连接、WebSocket 长连接 | **ALB / NLB** |
| 需要 API Key、Usage Plan、请求缓存、WAF 深度集成 | **REST API** |
| 只需要简单 HTTP 路由、成本敏感 | **HTTP API** |

### HTTP API vs REST API 选型

| 维度 | HTTP API | REST API |
| :--- | :--- | :--- |
| 成本 | 更低 | 更高 |
| 功能 | JWT/CORS/Lambda/HTTP 集成 | 全功能：API Key、Usage Plan、缓存、请求校验、WAF 深度集成 |
| 典型场景 | 简单无服务器 API | 需要缓存/Usage Plan/复杂授权 |

### 鉴权场景

| 需求 | 方案 |
| :--- | :--- |
| 公网开放接口（本实验） | 无鉴权，仅实验用 |
| AWS 内部服务调用 | **IAM Auth** |
| 移动/Web 用户登录 | **Cognito Authorizer** 或 **JWT Authorizer** |
| 自定义 Token 校验 | **Lambda Authorizer** |

## 核心考点

| 考点 | 要点 |
| :--- | :--- |
| Lambda Proxy 集成 | 请求原样进 Lambda，响应需返回 `statusCode`、`body`、`headers` |
| API Gateway 调 Lambda 权限 | 需要 Lambda Resource Policy，不只是 IAM |
| 节流 | API Gateway 阶段/账户级 throttle；Lambda 还有并发限制 |
| 错误码 | 业务错误返回 404/400，不是 500 |

### 考试题型对应

| 题干关键词 | 正确做法 |
| :--- | :--- |
| “无服务器 API，按请求计费” | API Gateway + Lambda + DynamoDB |
| “Lambda 调 DynamoDB 权限不足” | 检查 Lambda 执行角色 IAM 策略 |
| “API Gateway 调 Lambda 报 403/500” | 检查 `lambda:AddPermission` 资源策略 |
| “需要缓存/API Key/Usage Plan” | 选 REST API，不是 HTTP API |
| “流量突发导致 Lambda 限流” | 配置 Lambda 预留并发 / API Gateway 节流 |
| “跨域访问失败” | HTTP API 配置 CORS |

## 实验步骤

### 0. 前置检查

```bash
cd ~/ssa
source .venv/bin/activate
aws sts get-caller-identity
aws configure get region   # 建议 us-east-1
```

### 1. 创建 DynamoDB 表

```bash
TABLE="saa-lab11-notes"

aws dynamodb create-table \
  --table-name "$TABLE" \
  --attribute-definitions AttributeName=id,AttributeType=S \
  --key-schema AttributeName=id,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST

aws dynamodb wait table-exists --table-name "$TABLE"
```

### 2. 创建 Lambda 执行角色与最小权限

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGION=$(aws configure get region)

TRUST_POLICY='{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "lambda.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}'

ROLE_ARN=$(aws iam create-role \
  --role-name saa-lab11-lambda-role \
  --assume-role-policy-document "$TRUST_POLICY" \
  --query 'Role.Arn' --output text)

aws iam attach-role-policy \
  --role-name saa-lab11-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

cat <<EOF > /tmp/saa-lab11-ddb-policy.json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "dynamodb:PutItem",
      "dynamodb:GetItem",
      "dynamodb:DeleteItem"
    ],
    "Resource": "arn:aws:dynamodb:$REGION:$ACCOUNT_ID:table/$TABLE"
  }]
}
EOF

aws iam put-role-policy \
  --role-name saa-lab11-lambda-role \
  --policy-name ddb-crud \
  --policy-document file:///tmp/saa-lab11-ddb-policy.json

sleep 10
```

### 3. 创建 Lambda 函数

```bash
mkdir -p /tmp/saa-lab11-lambda

cat <<'EOF' > /tmp/saa-lab11-lambda/index.py
import json
import os
import boto3

ddb = boto3.resource("dynamodb")
table = ddb.Table(os.environ["TABLE_NAME"])

def handler(event, context):
    method = event.get("requestContext", {}).get("http", {}).get("method", "")
    path = event.get("rawPath", "")
    path_params = event.get("pathParameters") or {}
    note_id = path_params.get("id")

    if method == "POST" and path == "/notes":
        body = json.loads(event.get("body") or "{}")
        item = {"id": body["id"], "content": body.get("content", "")}
        table.put_item(Item=item)
        return {"statusCode": 201, "body": json.dumps(item)}

    if method == "GET" and note_id:
        resp = table.get_item(Key={"id": note_id})
        if "Item" not in resp:
            return {"statusCode": 404, "body": json.dumps({"error": "not found"})}
        return {"statusCode": 200, "body": json.dumps(resp["Item"])}

    if method == "DELETE" and note_id:
        table.delete_item(Key={"id": note_id})
        return {"statusCode": 204, "body": ""}

    return {"statusCode": 400, "body": json.dumps({"error": "unsupported"})}
EOF

cd /tmp/saa-lab11-lambda
zip -r function.zip index.py
cd ~/ssa

FUNCTION_NAME="saa-lab11-function"

FUNC_ARN=$(aws lambda create-function \
  --function-name "$FUNCTION_NAME" \
  --runtime python3.12 \
  --role "$ROLE_ARN" \
  --handler index.handler \
  --zip-file fileb:///tmp/saa-lab11-lambda/function.zip \
  --environment "Variables={TABLE_NAME=$TABLE}" \
  --query 'FunctionArn' --output text)

echo "FUNC_ARN=$FUNC_ARN"
```

### 4. 创建 API Gateway HTTP API 并集成 Lambda

```bash
API_ID=$(aws apigatewayv2 create-api \
  --name saa-lab11-api \
  --protocol-type HTTP \
  --query 'ApiId' --output text)

INTEGRATION_ID=$(aws apigatewayv2 create-integration \
  --api-id "$API_ID" \
  --integration-type AWS_PROXY \
  --integration-uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$FUNC_ARN/invocations" \
  --payload-format-version 2.0 \
  --query 'IntegrationId' --output text)

for ROUTE_KEY in "POST /notes" "GET /notes/{id}" "DELETE /notes/{id}"; do
  aws apigatewayv2 create-route \
    --api-id "$API_ID" \
    --route-key "$ROUTE_KEY" \
    --target "integrations/$INTEGRATION_ID" >/dev/null
done

aws apigatewayv2 create-stage \
  --api-id "$API_ID" \
  --stage-name '$default' \
  --auto-deploy 2>/dev/null || true

aws lambda add-permission \
  --function-name "$FUNCTION_NAME" \
  --statement-id apigateway-invoke \
  --action lambda:InvokeFunction \
  --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*/*"
```

查看 API 端点：

```bash
API_ENDPOINT=$(aws apigatewayv2 get-apis \
  --api-ids "$API_ID" \
  --query 'Items[0].ApiEndpoint' --output text)

echo "API_ENDPOINT=$API_ENDPOINT"
```

> 如果 `create-stage` 报 stage 已存在，忽略即可；HTTP API 创建时通常已自动创建 `$default` 且 auto-deploy。

### 5. 测试 CRUD

```bash
# 创建
curl -s -X POST "$API_ENDPOINT/notes" \
  -H 'Content-Type: application/json' \
  -d '{"id":"n1","content":"hello saa lab11"}'

# 查询
curl -s "$API_ENDPOINT/notes/n1"

# 删除
curl -s -X DELETE -o /dev/null -w "%{http_code}\n" "$API_ENDPOINT/notes/n1"

# 再查应为 404
curl -s -o /dev/null -w "%{http_code}\n" "$API_ENDPOINT/notes/n1"
```

预期：

- POST 返回 `201` 和 JSON
- GET 返回 `200` 和 item
- DELETE 返回 `204`
- 删除后再 GET 返回 `404`

### 6. 查看日志

```bash
aws logs describe-log-streams \
  --log-group-name "/aws/lambda/$FUNCTION_NAME" \
  --order-by LastEventTime --descending \
  --max-items 1

STREAM=$(aws logs describe-log-streams \
  --log-group-name "/aws/lambda/$FUNCTION_NAME" \
  --order-by LastEventTime --descending \
  --query 'logStreams[0].logStreamName' --output text)

aws logs get-log-events \
  --log-group-name "/aws/lambda/$FUNCTION_NAME" \
  --log-stream-name "$STREAM" \
  --limit 20
```

### 7. 可选：API Gateway 访问日志

```bash
aws logs create-log-group --log-group-name /aws/apigateway/saa-lab11 || true

aws apigatewayv2 update-stage \
  --api-id "$API_ID" \
  --stage-name '$default' \
  --access-log-settings '{"DestinationArn":"arn:aws:logs:'$REGION':'$ACCOUNT_ID':log-group:/aws/apigateway/saa-lab11","Format":"$context.requestId $context.status $context.httpMethod $context.path"}' \
  || true
```

## 清理

手动清理顺序：

```bash
# 1. 删除 API Gateway HTTP API（同时删除路由、集成、stage）
aws apigatewayv2 delete-api --api-id "$API_ID" || true

# 2. 删除 Lambda
aws lambda delete-function --function-name "$FUNCTION_NAME" || true

# 3. 删除 DynamoDB 表
aws dynamodb delete-table --table-name "$TABLE" || true

# 4. 删除 IAM 角色
aws iam detach-role-policy \
  --role-name saa-lab11-lambda-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role-policy \
  --role-name saa-lab11-lambda-role \
  --policy-name ddb-crud || true
aws iam delete-role --role-name saa-lab11-lambda-role || true
```

### 给 `aws_cleanup.sh` 补 API Gateway 删除段

在 `cleanup_region` 的 **8. Lambda 之前**插入：

```bash
    # 7.1 API Gateway (v2 HTTP/WebSocket + v1 REST)
    log_info "清理 API Gateway ($region)"

    local apis_v2
    apis_v2=$(aws apigatewayv2 get-apis --region "$region" \
        --query "Items[].ApiId" --output text 2>/dev/null || true)
    for api in $(filter_valid $apis_v2); do
        execute_or_print "API Gateway v2: $api" \
            aws apigatewayv2 delete-api --region "$region" --api-id "$api"
    done

    local rest_apis
    rest_apis=$(aws apigateway get-rest-apis --region "$region" \
        --query "items[].id" --output text 2>/dev/null || true)
    for api in $(filter_valid $rest_apis); do
        execute_or_print "API Gateway REST: $api" \
            aws apigateway delete-rest-api --region "$region" --rest-api-id "$api"
    done
```

实验结束直接：

```bash
./aws_cleanup.sh --dry-run -r us-east-1
./aws_cleanup.sh --force-delete -r us-east-1
```

即可一并清掉 API Gateway、Lambda、DynamoDB、CloudWatch Logs 和 IAM 角色。