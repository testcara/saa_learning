SAA Lab 6A：CloudFront + OAC + S3 私有内容分发

#### 实验目标
- 创建完全私有的 S3 桶并上传测试页面
- 创建 CloudFront Origin Access Control (OAC)
- 创建 CloudFront Distribution，Origin 指向私有 S3
- 更新 S3 Bucket Policy，仅允许指定 CloudFront Distribution 读取
- 验证：
  - 直接访问 S3 Object URL → `403 AccessDenied`
  - 通过 CloudFront 域名访问 → `200 OK`
- 理解 CloudFront 缓存、HTTPS 重定向、OAC 与旧版 OAI 的区别

#### 核心考点

| 特性 | OAC（推荐） | OAI（旧版） |
| :--- | :--- | :--- |
| 支持 S3 区域端点 | 是 | 部分场景受限 |
| 支持 SSE-KMS 加密对象 | 是 | 有限 |
| 签名协议 | SigV4 | 旧机制 |
| 推荐状态 | AWS 当前推荐 | 兼容旧配置 |

- S3 桶必须保持 **Block Public Access 开启**。
- Bucket Policy 通过 `AWS:SourceArn` 限制为指定 Distribution。
- CloudFront 是全局服务，但配置和 S3 桶建议统一在 `us-east-1` 操作。

#### 实验步骤
##### 1. 创建私有 S3 桶并上传 index.html

```bash
export LAB6_BUCKET="saa-lab6-cdn-origin-$(date +%s)"
echo "LAB6_BUCKET=$LAB6_BUCKET"

aws s3api create-bucket \
  --bucket "$LAB6_BUCKET" \
  --region us-east-1

aws s3api put-public-access-block \
  --bucket "$LAB6_BUCKET" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

cat <<'EOF' > /tmp/saa-lab6-index.html
<!doctype html>
<html>
  <head><title>SAA Lab6 CloudFront OAC</title></head>
  <body>
    <h1>Hello from private S3 through CloudFront OAC</h1>
  </body>
</html>
EOF

aws s3 cp /tmp/saa-lab6-index.html "s3://$LAB6_BUCKET/index.html"
```

##### 2. 创建 OAC

```bash
OAC_ID=$(aws cloudfront create-origin-access-control \
  --origin-access-control-config '{
    "Name": "saa-lab6-oac",
    "Description": "SAA Lab6 OAC for private S3 origin",
    "SigningProtocol": "sigv4",
    "SigningBehavior": "always",
    "OriginAccessControlOriginType": "s3"
  }' \
  --query 'OriginAccessControl.Id' --output text)

echo "OAC_ID=$OAC_ID"
```

##### 3. 创建 CloudFront Distribution

先确认桶的区域端点格式：

```bash
ORIGIN_DOMAIN="${LAB6_BUCKET}.s3.us-east-1.amazonaws.com"
echo "ORIGIN_DOMAIN=$ORIGIN_DOMAIN"
```

生成 Distribution 配置：

```bash
cat <<EOF > /tmp/saa-lab6-dist.json
{
  "CallerReference": "saa-lab6-$(date +%s)",
  "Comment": "SAA Lab6 CloudFront OAC private S3",
  "Enabled": true,
  "DefaultRootObject": "index.html",
  "PriceClass": "PriceClass_100",
  "Origins": {
    "Quantity": 1,
    "Items": [
      {
        "Id": "s3-origin",
        "DomainName": "$ORIGIN_DOMAIN",
        "OriginPath": "",
        "S3OriginConfig": {
          "OriginAccessIdentity": ""
        },
        "OriginAccessControlId": "$OAC_ID"
      }
    ]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "s3-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "TrustedSigners": {
      "Enabled": false,
      "Quantity": 0
    },
    "ForwardedValues": {
      "QueryString": false,
      "Cookies": { "Forward": "none" },
      "Headers": { "Quantity": 0 },
      "QueryStringCacheKeys": { "Quantity": 0 }
    },
    "MinTTL": 0
  }
}
EOF

DIST_ID=$(aws cloudfront create-distribution \
  --distribution-config file:///tmp/saa-lab6-dist.json \
  --query 'Distribution.Id' --output text)

DIST_DOMAIN=$(aws cloudfront get-distribution \
  --id "$DIST_ID" \
  --query 'Distribution.DomainName' --output text)

echo "DIST_ID=$DIST_ID"
echo "DIST_DOMAIN=$DIST_DOMAIN"
```

等待 CloudFront 部署完成：

```bash
aws cloudfront wait distribution-deployed --id "$DIST_ID"
```

##### 4. 更新 S3 Bucket Policy，允许 CloudFront OAC 读取

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

cat <<EOF > /tmp/saa-lab6-bucket-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowCloudFrontServicePrincipalReadOnly",
      "Effect": "Allow",
      "Principal": {
        "Service": "cloudfront.amazonaws.com"
      },
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::$LAB6_BUCKET/*",
      "Condition": {
        "StringEquals": {
          "AWS:SourceArn": "arn:aws:cloudfront::$ACCOUNT_ID:distribution/$DIST_ID"
        }
      }
    }
  ]
}
EOF

aws s3api put-bucket-policy \
  --bucket "$LAB6_BUCKET" \
  --policy file:///tmp/saa-lab6-bucket-policy.json
```

##### 5. 验证

通过 CloudFront 访问：

```bash
curl -I "https://${DIST_DOMAIN}/index.html"
```

预期：`HTTP/2 200`。

直接访问 S3 区域端点：

```bash
curl -I "https://${ORIGIN_DOMAIN}/index.html"
```

预期：`403 Forbidden` / `AccessDenied`。

可再验证 HTTP 自动跳转 HTTPS：

```bash
curl -I "http://${DIST_DOMAIN}/index.html"
```

预期：`301 Moved Permanently`，Location 指向 `https://...`。