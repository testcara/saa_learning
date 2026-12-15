🧪 实验四：S3 安全访问、版本控制与生命周期成本优化

SAA 关联考点
    安全：Block Public Access、桶策略、IAM 最小权限、预签名 URL、传输加密
    成本优化：S3 存储类别、生命周期规则、版本控制旧版本费用
    存储设计：对象版本、删除标记、最短存储时长与请求费用

成本提醒
    实验只用几个 KB 文本文件，费用几乎为 0。
    不要创建 KMS CMK：CMK 按月收费；本实验用默认 SSE-S3 加密即可。
    生命周期转换设置 30 天/90 天，实验期间不会真正触发转换，避免最短存储周期费用。
    开启版本控制后，旧版本也会占用存储并计费，所以最后要删掉所有版本。

🧩 核心数据流与资源关系
text

本地/CLI 或应用
  ├─ 通过 IAM 身份直接访问 S3（HTTPS）
  ├─ 通过预签名 URL 临时访问对象（无需公开桶）
  └─ 生命周期规则由 S3 后台按天评估并执行转换/过期

资源关系：

    S3 桶：开启 Block Public Access，保持私有。
    版本控制：同名对象多次上传产生多个版本；删除会产生 Delete Marker。
    生命周期规则：当前版本转 Standard-IA / Glacier IR / 过期；非当前版本过期删除。
    桶策略：拒绝非 HTTPS 请求，演示传输加密强制。
    预签名 URL：用生成者的 IAM 权限临时授权 GET，URL 过期后 403。
    SSE-S3：默认服务端加密，无额外 KMS 费用。

🛠️ 阶段一：创建私有桶并开启版本控制

全程使用 us-east-1，替换桶名为全局唯一名称，例如 saa-s3-lab-carawang-20261215。
```bash
export BUCKET="saa-s3-lab-carawang-20261215"
export REGION="us-east-1"

aws s3api create-bucket \
  --bucket "$BUCKET" \
  --region "$REGION"
```
开启 Block Public Access（也可以不执行，因为默认也是如此）：
```bash
aws s3api put-public-access-block \
  --bucket "$BUCKET" \
  --public-access-block-configuration \
  "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"
```
开启版本控制：
```bash
aws s3api put-bucket-versioning \
  --bucket "$BUCKET" \
  --versioning-configuration Status=Enabled
```
确认：
```bash
aws s3api get-bucket-versioning --bucket "$BUCKET"
```
🛠️ 阶段二：上传对象并观察版本
```bash
echo "version 1" > test.txt
aws s3 cp test.txt "s3://$BUCKET/test.txt"

echo "version 2" > test.txt
aws s3 cp test.txt "s3://$BUCKET/test.txt"
```
列出所有版本：
```bash
aws s3api list-object-versions \
  --bucket "$BUCKET" \
  --prefix test.txt \
  --query "Versions[].{Key:Key,VersionId:VersionId,IsLatest:IsLatest,Size:Size,StorageClass:StorageClass}" \
  --output table
```
你会看到 test.txt 有两个版本，IsLatest 为 True 的是 v2。

删除对象：
```bash
aws s3 rm "s3://$BUCKET/test.txt"
```
再列版本：
```bash
aws s3api list-object-versions \
  --bucket "$BUCKET" \
  --prefix test.txt \
  --query "{Versions:Versions[].{Key:Key,VersionId:VersionId,IsLatest:IsLatest},DeleteMarkers:DeleteMarkers[].{Key:Key,VersionId:VersionId}}" \
  --output json
```
你会看到出现一个 DeleteMarker。对象从默认读取视图消失，但旧版本仍在，仍在计费。

恢复：删除这个 DeleteMarker 的 VersionId：
```bash
aws s3api delete-object \
  --bucket "$BUCKET" \
  --key test.txt \
  --version-id "<DeleteMarker的VersionId>"
```
考点：

    删除对象默认只是加 Delete Marker，不是真删所有版本。
    旧版本会持续产生存储费用，必须用生命周期清理。

🛠️ 阶段三：配置生命周期成本优化

创建 lifecycle.json：
```json
{
  "Rules": [
    {
      "ID": "SAA-Cost-Lifecycle",
      "Filter": {"Prefix": ""},
      "Status": "Enabled",
      "Transitions": [
        {"Days": 30, "StorageClass": "STANDARD_IA"},
        {"Days": 90, "StorageClass": "GLACIER_IR"}
      ],
      "Expiration": {"Days": 365},
      "NoncurrentVersionExpiration": {"NoncurrentDays": 30}
    }
  ]
}
```

应用：
```bash
aws s3api put-bucket-lifecycle-configuration \
  --bucket "$BUCKET" \
  --lifecycle-configuration file://lifecycle.json
```
查看：
```bash
aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET"
```
考点：

    当前版本 30 天转 Standard-IA，90 天转 Glacier Instant Retrieval，365 天过期删除。
    非当前版本 30 天后删除，防止版本控制把成本堆高。
    Standard-IA 最短计费 30 天，Glacier IR 最短 90 天，Glacier Flexible 90 天，Deep Archive 180 天；对象小于 128KB 也按最低对象大小计费，所以小对象不一定适合 IA/Glacier。

    生命周期是异步按天评估，不是立即执行。

🛠️ 阶段四：桶策略拒绝非 HTTPS

创建 bucket-policy.json，把 YOUR_BUCKET 换成你的桶名：
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::YOUR_BUCKET",
        "arn:aws:s3:::YOUR_BUCKET/*"
      ],
      "Condition": {
        "Bool": {"aws:SecureTransport": "false"}
      }
    }
  ]
}
```
应用：
```bash
aws s3api put-bucket-policy \
  --bucket "$BUCKET" \
  --policy file://bucket-policy.json
```
这个策略只是拒绝 HTTP 明文请求，不会让桶公开；Block Public Access 仍然保持开启。

考点：
    S3 默认私有，Block Public Access 是账户/桶级保护层。
    桶策略 + IAM 策略共同决定访问权限。
    强制 HTTPS 是常见合规要求。

🛠️ 阶段五：预签名 URL 临时访问

生成一个 60 秒有效的 GET URL：
```bash
url=$(aws s3 presign "s3://$BUCKET/test.txt" --expires-in 60 --region "$REGION")
echo "$url"
```
立即测试：
```bash
curl -I "$url"
```
应返回 HTTP/1.1 200 OK。

等超过 60 秒再测：
```bash
sleep 70
curl -I "$url"
```
应返回 403 Forbidden，表示预签名过期。

考点：
    预签名 URL 不需要把桶公开。
    URL 使用生成者的 IAM 权限签名，有效期由 --expires-in 控制。
    如果对象被删除或生成者权限撤销，URL 也会失效。
    不要把长期有效的预签名 URL 当公开链接传播。

🧪 阶段六：查看对象加密与成本相关信息

查看对象元数据：
```bash
aws s3api head-object \
  --bucket "$BUCKET" \
  --key test.txt
```
你会看到默认 ServerSideEncryption: AES256，即 SSE-S3。

考点：
    SSE-S3：AWS 管理密钥，无额外 KMS 费用，默认加密。
    SSE-KMS：可审计、权限细、轮换，但 KMS 请求和 CMK 可能产生费用。
    SSE-C：客户自带密钥，S3 不存密钥。
    客户端加密：数据上传前已加密。

如果需要查看存储类，可在 list-object-versions 里看 StorageClass；刚上传是 STANDARD。生命周期未满天数前不会实际转。

🧹 阶段七：清理（版本控制桶必须删版本）

仅 aws s3 rb --force 对开启版本控制的桶可能失败，因为旧版本和 DeleteMarker 还在。对象少时，用控制台最直观：

    进入 S3 → 桶 → 勾选 “显示版本”。
    选中所有对象、旧版本、DeleteMarker，全部删除。
    再删除桶。

如果坚持 CLI，可先列出并删版本。对象少时单条删除：
```bash
aws s3api list-object-versions \
  --bucket "$BUCKET" \
  --query "Versions[].VersionId" \
  --output text
```
对每个 VersionId 执行：
```bash
aws s3api delete-object --bucket "$BUCKET" --key test.txt --version-id "<VersionId>"
```
DeleteMarker 同理：
```bash
aws s3api list-object-versions \
  --bucket "$BUCKET" \
  --query "DeleteMarkers[].VersionId" \
  --output text

aws s3api delete-object --bucket "$BUCKET" --key test.txt --version-id "<DeleteMarkerVersionId>"
```

💡 总结

    S3 默认私有且开启 Block Public Access；可用桶策略拒绝非 HTTPS。版本控制会产生多个旧版本和 Delete Marker，旧版本继续计费，需配合 NoncurrentVersionExpiration 清理。成本优化用生命周期将当前版本按访问模式转 STANDARD_IA / GLACIER_IR 并在长期后过期；小对象和最短存储周期要考虑费用。临时外部访问优先用短有效期预签名 URL，而不是公开桶。默认 SSE-S3 无额外 KMS 费用，KMS 适合合规审计但可能产生请求与密钥费用。

This response is AI-generated, for reference only.
