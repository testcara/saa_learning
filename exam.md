# AWS SSA 错题知识点整理（按知识模块）

> 来源：原错题讲解记录。已合并重复条目、按知识模块重组，并修正/澄清了几处矛盾或易误导的表述（见文末「易混淆与易错辨析」）。
> 用法：① 先背「一页速记」建立条件反射（缩写不懂先查下面的「缩写速查」）；② 按模块过「题干关键词 → 选什么」，把生疏项标记出来反复看；③ 考前只看「一页速记」+「易混淆辨析」+「常见错误选项清单」。

---

## 一页速记

**安全六件套**：盾挡流量，WAF 挡应用；卫士抓行为，检查扫漏洞；Macie 翻数据，Hub 聚报告。
动手 vs 动嘴：只有 Shield、WAF 阻断，其余四个只告警/出报告/汇总。

```text
外网流量
  ↓ ① Shield（L3/L4）DDoS 缓解【阻断；Advanced 才防复杂 DDoS】
  ↓ ② WAF（L7）SQL 注入 / XSS / 恶意 Bot / IP 限流【阻断】
  ↓ ③ GuardDuty 行为威胁检测（CloudTrail / VPC Flow Logs / DNS）【只告警】
  ↓ ④ Inspector  EC2/ECR/Lambda 资产漏洞扫描（CVE）【只出报告】
  ↓ ⑤ Macie     扫描 S3 敏感数据（身份证、信用卡）【只告警】
  ↓ ⑥ Security Hub 汇总所有安全发现【统一看板】
```

**一句话选型口诀**

| 看到 | 秒选 |
| :-- | :-- |
| UDP 游戏流量、固定 IP 白名单 | NLB（+ EIP 提供固定 IP） |
| L7 路径/主机路由、SNI | ALB |
| 静态 S3 + 动态 ALB 统一加速 | CloudFront 多源分发（Origin Group 做主备） |
| 禁止绕过 CDN 直连 S3 | OAI/OAC + 桶策略 |
| 限用户会话访问私有内容 | CloudFront Signed Cookie |
| 限应用程序/单个资源访问私有内容 | CloudFront Signed URL |
| 全球用户向单一区域 S3 上传慢 | S3 Transfer Acceleration |
| 私有子网出公网、少运维 | 公有子网 NAT Gateway（每 AZ 一个） |
| 远程管理 EC2、不管密钥/22 端口/堡垒机 | SSM Session Manager + IAM Role |
| 多 EC2 共享 POSIX/NFS 文件系统 | EFS |
| 海量静态文件 + Web 访问 + 最具成本效益 | S3 |
| Windows / SMB / NTFS / AD / SharePoint | FSx for Windows（Multi-AZ 高可用） |
| HPC / 深度学习 / OS 旁路 / 低延迟 | EFA + FSx for Lustre |
| 共享文件系统 + 本地缓存 + 不改本地应用 | Storage Gateway（NFS → File；iSCSI 块 → Volume；虚拟磁带 → Tape） |
| 多账户 + 集中禁止某操作 + 零代码 | Organizations + SCP（事前预防） |
| 多账户 + 员工 SSO / 企业目录 | IAM Identity Center |
| 外部客户 App/Web 登录 | Cognito |
| 多账户 + 合并账单 / 集中采购 | Organizations |
| 跨账户共享 TGW / 子网 / License Manager 配置 / Resolver 规则 | RAM |
| 多资源集中备份、长期保留 | AWS Backup（托管优先，别自写 Lambda 快照） |
| 合规不可变 / WORM / 保留 N 年 | S3 Object Lock 或 Glacier Vault Lock |
| 访问模式不确定 / 自动降本 | S3 Intelligent-Tiering |
| 已有海量 S3 对象批量改属性 | S3 Inventory + S3 Batch Operations |
| 内存 / OS 磁盘指标缺失 | CloudWatch Agent（CPU/网络/EBS IOPS 是默认指标） |
| 预算阈值超支通知 | AWS Budgets + SNS |
| DynamoDB 毫秒变微秒 | DAX（专属缓存） |
| 同步复制 + 自动故障转移（同区域 HA，备库不可读） | Multi-AZ |
| 读扩展（异步复制，备库可读，手动 promote） | Read Replica |
| 跨区域读延迟 <1 秒 | Aurora Global Database |
| 跨区域本地读写、写延迟 <1 秒 | DynamoDB Global Tables |
| 能卖 Standard、能换 Convertible | RI |
| 折扣最大且可换实例系列/区域（含 Fargate/Lambda） | Compute Savings Plans |

### 缩写速查（看不懂的先查这里）

**网络与内容分发**

| 缩写 | 全称 | 中文含义 / 考试怎么认 |
| :-- | :-- | :-- |
| AZ | Availability Zone | 可用区，同一区域内独立供电与网络的机房；HA = 多 AZ，DR = 跨区域 |
| VPC | Virtual Private Cloud | 你在 AWS 上划出的私有虚拟网络，子网、路由表、安全组都在其中 |
| NAT | Network Address Translation | 让私有子网实例主动出公网，拒绝公网主动连入；网关放公有子网并绑 EIP |
| IGW | Internet Gateway | VPC 的互联网出口，公有子网路由 `0.0.0.0/0 → IGW` |
| EIP | Elastic IP | 静态公网 IP，可绑 NLB/EC2 做客户白名单；ALB 没有固定 IP |
| SG | Security Group | 实例级**有状态**防火墙，默认拒绝入站，只配允许规则 |
| NACL | Network Access Control List | 子网级**无状态**防火墙，进/出都要配，默认全拒绝 |
| LB / ALB / NLB / CLB | Load Balancer / Application / Network / Classic | ALB = L7 看路径与域名；NLB = L4 高吞吐 UDP 与固定 IP；CLB = 老一代，不支持 SNI |
| L3 / L4 / L7 | OSI 网络层 / 传输层 / 应用层 | L3/L4 看 IP/TCP/UDP（DDoS、NLB）；L7 看 HTTP 路径、域名、Header（WAF、ALB） |
| **SNI** | Server Name Indication | TLS 握手时客户端先声明「我要访问哪个域名」，同一入口才能挂多张 SSL 证书支持多域名 HTTPS。题干「多域名证书 / SNI 支持 / 避免 SNI 冲突」→ ALB、NLB 或 CloudFront，**排除 CLB** |
| CDN | Content Delivery Network | 内容分发网络，AWS 的 CDN 即 CloudFront（全球边缘缓存） |
| **OAI / OAC** | Origin Access Identity / Origin Access Control | CloudFront 用来「以专用身份读取私有 S3 桶」的机制，配桶策略后用户只能经 CDN 访问、不能绕过直连 S3。OAI 是旧机制，OAC 是新版（支持 SSE-KMS、动态请求），**新题优先 OAC** |
| GA | Global Accelerator | 全球加速入口，提供任播静态 IP 走 AWS 骨干网；端点不能填 S3 或 CloudFront |
| DX / VPN | Direct Connect / Virtual Private Network | DX = 专线（长期大流量、稳定低延迟）；VPN = 加密公网隧道（快速便宜、可作 DX 备份） |
| TGW / VGW | Transit Gateway / Virtual Private Gateway | TGW = 多 VPC 与本地的汇聚中心，可 RAM 跨账户共享、支持 ECMP；VGW = 单 VPC 连 VPN 的老网关，一 VPC 一个、不支持 ECMP |
| VIF | Virtual Interface | DX 专线上的虚拟接口（Private VIF 进 VPC，Public VIF 连公网服务） |
| ENI / ENA / EFA | Elastic Network Interface / Elastic Network Adapter / Elastic Fabric Adapter | ENI = 普通网卡；ENA = 高带宽普通网络（仍经 OS 内核）；EFA = HPC 专用、支持 OS 旁路，绕过内核降延迟 |
| ECMP | Equal-Cost Multi-Path | 等价多路径，多条 VPN 隧道同时分担流量（要 TGW + ECMP，不选 VGW） |
| CNAME | Canonical Name | DNS 域名别名记录；根域名不能配 CNAME，改用 Alias A/AAAA |
| UDP | User Datagram Protocol | 无连接低延迟传输协议，游戏/语音直播常用 → NLB |

**计算、存储与文件**

| 缩写 | 全称 | 中文含义 / 考试怎么认 |
| :-- | :-- | :-- |
| EC2 / AMI | Elastic Compute Cloud / Amazon Machine Image | 云服务器 / 服务器镜像模板；EBS 是挂给 EC2 的云硬盘 |
| EBS | Elastic Block Store | 块存储卷：gp2/gp3 = 通用 SSD；io1/io2 = 高 IOPS SSD；st1/sc1 = HDD 吞吐型 |
| IOPS | Input/Output Operations Per Second | 每秒读写次数；gp2 基准 IOPS = 容量(GB)×3，常靠算容量省钱而非直接上 io2 |
| ASG | Auto Scaling Group | 自动扩缩容实例组，默认冷却期 300 秒 |
| EFS | Elastic File System | 云内托管的 NFS 共享文件系统，多 EC2 同时挂载读写 |
| S3 | Simple Storage Service | 对象存储，存文件/图片/备份/数据湖，按存储类分层 |
| IA | Infrequent Access | 不频繁访问层（Standard-IA、One Zone-IA），**最少存 30 天** |
| WORM | Write Once Read Many | 一次写入不可改删，用于合规归档 → S3 Object Lock / Glacier Vault Lock |
| **S3 Inventory** | —（S3 清单功能） | 按天/周自动生成桶内所有对象的清单（键、大小、存储类、加密状态、标签），**只读不改**；要批量改海量存量对象的属性，必须再配 **S3 Batch Operations** |
| NFS / SMB / POSIX | Network File System / Server Message Block / Portable OS Interface | 文件共享协议：NFS/POSIX 常见于 Linux；SMB + NTFS 权限 + AD 是 Windows 文件服务 |
| NTFS / AD | New Technology File System / Active Directory | NTFS = Windows 文件权限体系；AD = Windows 域目录服务；经 S3 中转会丢 NTFS 权限 |
| SFTP / SSH | SSH File Transfer Protocol / Secure Shell | SFTP = 加密文件传输；SSH = 安全远程登录（Session Manager 可替代） |
| SSD / HDD | Solid State Drive / Hard Disk Drive | 固态盘（随机读写快）/ 机械盘（顺序吞吐便宜） |
| HPC | High Performance Computing | 高性能计算（仿真、基因、深度学习），网络选 EFA、存储选 FSx for Lustre |
| Storage Gateway | — | 本地部署的网关，把本地 NFS/iSCSI/虚拟磁带对接到 S3，保留本地缓存、不改应用 |

**数据库、分析与集成**

| 缩写 | 全称 | 中文含义 / 考试怎么认 |
| :-- | :-- | :-- |
| RDS / Aurora | Relational Database Service | 托管关系型数据库；Aurora 是 AWS 自研、兼容 MySQL/PostgreSQL 的高性能引擎 |
| Multi-AZ | Multiple Availability Zones | 同区域主备**同步**复制、自动故障转移、备库不可读 = HA |
| Read Replica | — | 只读副本，**异步**复制、备库可读、需手动 promote = 读扩展 |
| CDC | Change Data Capture | 捕获数据库「变化」持续同步（可达秒级 RPO），DMS 持续复制任务的核心机制 |
| DMS / SCT | Database Migration Service / Schema Conversion Tool | DMS 迁数据；SCT 转换异构库的表结构/视图/代码（如 Oracle → Aurora PG） |
| DAX | DynamoDB Accelerator | DynamoDB 专属内存缓存，毫秒级 → 微秒级，几乎不改代码 |
| RCU / WCU | Read / Write Capacity Unit | DynamoDB 读写容量单位；KCL 租约表报 expired iterator 常是 WCU 不足 |
| OLTP / OLAP | Online Transaction / Analytical Processing | 联机事务（高并发增删改查，DynamoDB/Aurora）vs 联机分析（大范围聚合，Redshift） |
| ACID | Atomicity, Consistency, Isolation, Durability | 事务四要素（原子/一致/隔离/持久），关系型数据库强项 |
| ETL | Extract, Transform, Load | 抽取-转换-加载，把 CSV/JSON 转为 Parquet/ORC → AWS Glue |
| KCL | Kinesis Client Library | 消费 Kinesis 流的客户端库，用 DynamoDB 租约表记录分片读取进度 |
| SQS / SNS | Simple Queue Service / Simple Notification Service | SQS = 持久化队列（点对点解耦）；SNS = 发布/订阅广播扇出 |
| SES | Simple Email Service | 发邮件服务；预算/告警通知扇出选 SNS，不选 SES |
| REST / WebSocket | Representational State Transfer / — | 普通请求-响应 API / 实时双向长连接 API |
| PITR | Point-In-Time Recovery | 时间点恢复，DynamoDB 连续备份可恢复到过去 35 天内任意一秒 |
| RPO / RTO | Recovery Point / Time Objective | 最多允许丢多少数据（RPO）/ 最多允许停多久（RTO），决定备份频率与 DR 等级 |
| HA / DR | High Availability / Disaster Recovery | 高可用（多 AZ，防单机房挂）/ 灾备（跨区域，防整区域挂） |

**安全、治理与成本**

| 缩写 | 全称 | 中文含义 / 考试怎么认 |
| :-- | :-- | :-- |
| IAM | Identity and Access Management | 身份与权限管理；EC2 访问 AWS 服务用 IAM Role 临时凭证，别建静态 AK |
| STS | Security Token Service | 签发临时凭证的服务；STS 凭证不能直接当数据库密码登录 RDS |
| MFA | Multi-Factor Authentication | 多因素认证，管理员/高权限账户必开 |
| SSO | Single Sign-On | 单点登录；AWS 托管版叫 IAM Identity Center（管员工访问多账户） |
| Cognito | — | 面向**外部客户** App/Web 的注册登录（区别于员工 SSO） |
| SCP | Service Control Policy | 组织级权限天花板，**事前**禁止多账户做某操作，零代码（配 Organizations） |
| OU | Organizational Unit | 组织中的账户分组（如生产/测试），便于批量挂 SCP 或 Control Tower 护栏 |
| **RAM** | AWS Resource Access Manager | 跨账户**共享具体资源**：TGW、子网、License Manager 配置、Route 53 Resolver 规则。不是「电脑内存」，也不负责禁止权限（那是 SCP） |
| KMS / CMK | Key Management Service / Customer Managed Key | 托管密钥服务（EBS/RDS/S3 静态加密底层）；CMK = 自己创建管理的密钥 |
| ACM / SSL·TLS | AWS Certificate Manager / Secure Sockets Layer · Transport Layer Security | ACM 免费托管证书（CloudFront 的证书必须在 us-east-1）；SSL/TLS 管传输加密 |
| HSM | Hardware Security Module | 专用加密硬件，CloudHSM 用于密钥独享与严格合规 |
| WAF | Web Application Firewall | Web 应用防火墙（L7），挡 SQL 注入、XSS、恶意 Bot |
| SSE-S3 / SSE-KMS | Server-Side Encryption with S3 / KMS keys | 服务端加密；CloudTrail 日志默认 SSE-S3/AES-256，无需额外配置 |
| CORS | Cross-Origin Resource Sharing | 浏览器跨源访问机制（S3 静态网站调 S3 API 时需配置） |
| **RI** | Reserved Instance | 预留实例：承诺 1 或 3 年换折扣，绑定实例系列/区域。**Standard RI** 不能换系列（可卖），**Convertible RI** 可手动交换；想自由换系列/区域选 Savings Plans |
| CUR | Cost and Usage Report | 最细粒度的原始账单，导出到 S3 后用 Athena/QuickSight 分析 |
| XSS / CVE | Cross-Site Scripting / Common Vulnerabilities and Exposures | 跨站脚本攻击 / 公开漏洞编号；Inspector 扫 CVE，WAF 挡 XSS |

---

## 模块 1｜网络与连接

### 1.1 安全组 vs NACL（高频错题）
| 特性 | 安全组 SG | 网络 ACL NACL |
| :-- | :-- | :-- |
| 状态 | 有状态，只管进，回包自动放行 | 无状态，进/出都要单独放行 |
| 默认 | 默认拒绝入站 | 默认全部拒绝（进和出） |
| 层级 | 实例级 | 子网级 |

- 「SSH 连不上 + NACL 拒绝出站」→ 改 NACL，不是改安全组。
- 客户端访问服务器 443 端口时源端口是随机临时端口 **32768–65535**，所以服务器回包的目标端口在该范围，NACL **出站规则必须放行 32768–65535**。

### 1.2 私有子网出公网 / NAT
- NAT Gateway 部署在**公有子网**并绑定 EIP；私有子网路由表 `0.0.0.0/0` 指向**同 AZ** 的 NAT Gateway；公有子网路由表指向 IGW。
- 高可用 + 成本最优：**每个有私有子网出网需求的 AZ 放 1 个 NAT**，不跨 AZ 共用，也不每 AZ 放多个。

### 1.3 VPC 端点与 PrivateLink
| 类型 | 服务 | 机制与边界 |
| :-- | :-- | :-- |
| Gateway Endpoint | S3、DynamoDB | 通过路由表引流，免费；仅 VPC 内生效 |
| Interface Endpoint（PrivateLink） | 其余 AWS 服务 | 私有 IP + ENI，按小时/流量计费 |

- VPC 端点让 EC2 在 VPC 内直达 AWS 服务，不经 Internet 或 NAT。
- **Gateway Endpoint 不能当本地经 VPN/DX 的通用代理**；本地要私有访问 S3，配 S3 Interface Endpoint 或经 DX/VPN 到私有入口（链路本身仍受带宽限制）。
- 完全私有 EKS（关闭公网端点 + 节点在私有子网 + 节点无法加入集群）→ 选 **Interface VPC Endpoint** 打通节点到控制平面，常配 EKS/ECR/STS/EC2 Interface Endpoint + S3 Gateway Endpoint。安全组只管放行/拦截，不负责建路由或私有接入点。
- RDS 不是 AWS 服务端点服务，直接用私有 IP 访问，无需 VPC 端点。

### 1.4 负载均衡与 Route 53
- **ALB**：L7，按路径/主机路由，支持 SNI，无静态 IP、不能绑 EIP，**必须部署在公共子网**，后端 EC2 可在私有子网。
- **NLB**：L4，适合 UDP 游戏流量、超高吞吐，可绑 EIP 提供**固定 IP**（客户防火墙白名单 → NLB + EIP 或 Global Accelerator）。
- **CLB**：不支持 SNI；多域名 SSL/SNI → 换 ALB/NLB 或前面套 CloudFront。CloudFront 绑 ACM 证书必须在 **us-east-1**。SNI 支持：ALB ✔、NLB ✔、CloudFront ✔、CLB ✘。
- **健康检查分工**：AWS 内部实例摘除故障节点 → ALB/NLB 目标组健康检查；AWS 外部公网端点 + DNS 摘除 → Route 53 健康检查。常组合：Route 53 指向带健康检查的 ALB，避免 DNS 返回不健康实例 IP 导致超时。
- **LB 可观测性**：逐条 HTTP 请求详情（客户端 IP、URL、状态码、延迟）→ ALB/NLB/CLB **Access Logs → S3**（约 5 分钟投递）；聚合性能曲线/5xx 阈值告警 → CloudWatch Metrics/Alarms；审计谁改了 LB 配置 → CloudTrail；**ALB 上装 Agent 是错误项**（托管服务不支持）。
- **Route 53 路由策略**：随机分发到所有健康实例 + DNS 层 → Multi-Value Answer；主备切换 → Failover；按比例分流/灰度 → Weighted；跨 AZ 容错要对称 → **2+2 优于 2+1**（单 AZ 故障仍保留一半容量）。
- 根域名不能配 CNAME → 用 **Alias A/AAAA** 替代。
- 多客户独立安全 URL 最高效：一个主域名 + Route 53 通配符 A 记录 + 同区域 ACM 通配符证书 + API Gateway **一个**自定义域名映射；不要「一客户一托管区」或「一客户一端点」。

### 1.5 CloudFront / Global Accelerator
- 静态 S3 + 动态 ALB，统一加速且少配置 → CloudFront 多源分发；**Origin Group** = 主源 5xx/超时自动切备用源（不同 AZ 的 EC2 或 ALB）。**ASG 不能直接作为 CloudFront 源**，要挂 ASG 后的 EC2 需先加 ALB，再以 ALB 为源。
- **Global Accelerator 标准加速器的端点不支持直接填 S3 桶或 CloudFront**；看到 GA 接 S3 / 接 CloudFront 直接排除。
- CloudFront 每个请求都回源、缓存不生效 → 查源站缓存头：`Cache-Control: max-age=0 / no-cache / no-store`；「新对象首次请求回源」才是正常 Cache Miss；Origin Group 用于高可用，不影响边缘缓存。
- CloudFront 可缓存静态与动态内容、隐藏源站 IP、缓解 DDoS。
- **禁止绕过 CDN 直连 S3** → OAI/OAC + S3 桶策略；**限制特定用户访问私有内容** → Signed URL（限应用程序/单个资源）或 Signed Cookie（限用户会话）；**S3 Pre-signed URL 直连 S3，不经过 CloudFront**，在「仅允许通过 CloudFront」场景下必错；Cloud Map（服务发现）、App Mesh（服务网格）均无关。

### 1.6 混合云连接与 HPC 网络
| 场景关键词 | 选什么 |
| :-- | :-- |
| 减少成本 / 最快部署 / 临时 | Site-to-Site VPN |
| 大量持续数据 / 不影响公网带宽 / 时间敏感 / 长期 | Direct Connect |
| 无网 / 带宽极低 / 离线搬一次 | Snowball / Snowmobile |
| 几十 TB 离线迁移 | Snowball Edge Storage Optimized |

- **DX 高可用两条路**：同区域第二条独立 Direct Connect + Private VIF（消除单连接/接口单点），或 DX 主链路 + 互联网 Site-to-Site VPN 备份（故障自动切 VPN）。Private VIF 对接私有子网所在的 VPC-1；多 VPC 时 VPC-1 是混合连接汇聚点，VPC-2 靠 VPC Peering 跟随，**不要把私有 VPN/Private VIF 终结到公有子网的 VPC-2**。
- **Transit Gateway**：跨账户附加 VPC 必须先用 **RAM 共享 TGW**，VPC 所有者接受邀请后建附件；TGW 的 VPN 附件必须在**拥有 TGW 的同一账户**中创建，各账户 VPC 经 RAM 共享挂载后流量经 TGW 路由到本地。
- **VGW**：一个 VPC 只能挂一个且不支持 ECMP；要扩展 Site-to-Site VPN 吞吐 → **TGW + ECMP + 多条 VPN 隧道**，不要选 VGW。
- **VPC Peering**：同/跨账号 VPC 私有互通最具成本效益，改路由表和安全组即可，无需额外 VPC 或复杂路由。
- **网络接口辨析**：ENI = 普通上网通信；ENA = 高带宽普通网络（仍经 OS 内核）；VIF = 本地专线连接；**EFA（Elastic Fabric Adapter）= HPC/深度学习集群，支持 OS 旁路，绕过内核直接访问网卡硬件，低延迟高吞吐**（看到「HPC + Linux + OS 旁路」秒选 EFA；配合 FSx for Lustre）。

### 1.7 其他网络/边缘服务
- **AWS Outposts**：把 AWS 硬件基础设施（服务器、存储、网络）装进自己的机房，本地运行 EC2/ECS/RDS 等并连接 AWS 区域。解决三件事：低延迟访问本地系统、数据驻留合规、与难迁移的本地系统紧密集成。
- **API Gateway 访问私有 VPC 资源** → 必须用 **VPC Link**（私有集成）；安全组不负责把托管服务接入私有子网。

---

## 模块 2｜计算、容器与部署

### 2.1 EC2 与存储启动方式
- **EC2 访问 AWS 服务 → IAM Role（临时凭证）**；管理员人工/高权限操作 → MFA；SSL/TLS 证书 → ACM；存密码/API Key/数据库凭据 → Secrets Manager / Parameter Store；**每台机器建 IAM User / 存静态 Access Key 是错误项**。
- **Instance Store（实例存储）**：临时易失块存储，Stop/Terminate 都丢数据，终止后自动删除；**只能在启动实例时指定，不能事后附加**；不能做快照；不适合关键业务。看到「Instance Store-backed AMI + Terminate」→ 秒选数据自动删除。
- **EBS-backed 实例**：可 Stop/Start 保留数据；Terminate 时根卷默认 `DeleteOnTermination=true` 会被删（除非关闭该属性）。
- **Storage Optimized 实例**：高顺序吞吐 + 高随机 IOPS + 低延迟；Instance Store 直接连主机服务器，极致 I/O 性能优于 EBS，适合临时数据、缓存、NoSQL。
- **T 系列 Burstable 实例**：受 CPU 积分限制，不适合不可预测的高负载，且不具备自动扩缩容能力。

### 2.2 ASG 与启动速度
- **默认冷却期 = 300 秒**，发生在**缩放之后**，压制后续缩放动作、等指标稳定；不是扩展前冷却，也不是防止缩容低于 Min capacity（那是 Min capacity 的作用）。
- **ASG 终止前收日志** → `Terminating:Wait` + Lifecycle Action 事件 + CloudWatch Agent。
- 「秒级响应」：ECS / Elastic Beanstalk / EC2 从检测负载到启动新实例并注册到 LB 通常需数十秒甚至更久，不满足秒级。
- **1 GB 模型常驻内存 + 异步大突发 + 极不规律使用** → **SQS + ECS + 按队列深度自动扩缩容**。Lambda 适合短小无状态、轻初始化；冷启动重载 1 GB 模型不划算，且不存在「给 Lambda 加 vCPU」的 Auto Scaling；App Mesh 是服务网格，不是扩容工具。

### 2.3 容器与 PaaS
- **ECS 两种启动类型**：EC2 启动类型 = 自己管 EC2 集群/AMI/容量/扩缩容节点/打补丁；Fargate = 无服务器，只需定义 Task 的 vCPU/内存，不管底层服务器。
- **Elastic Beanstalk**：传统 Web 应用（Java/PHP/Node/Python/.NET）迁移、快速部署/测试新版本（蓝绿 URL Swap）、最低运维 → 秒选 EB（PaaS）。对比：EC2 + ASG + ALB = IaaS 自己搭、运维重；AWS Load Balancer Controller 属 EKS/K8s 生态，不是 EC2 传统迁移首选。
- EB 代码包存 S3 做版本管理；服务器日志默认在 EC2 实例上，可配置导出到 S3 或 CloudWatch Logs 集中长期保留。

### 2.4 配置管理、部署与 IaC
| 题干关键词 | 选什么 |
| :-- | :-- |
| Chef / Puppet / 托管配置管理 / 混合云主机配置 | OpsWorks |
| 应用版本部署、蓝绿、回滚、EC2 + on-prem | CodeDeploy |
| 不想管服务器、交代码就跑、Java/.NET/Tomcat | Elastic Beanstalk |
| 模板、资源依赖、环境复制、无漂移纠正 | CloudFormation |
| 实例上批量跑命令、打补丁、会话管理 | Systems Manager |

- CloudFormation 模板四段：**Resources**（创建哪些资源）、**Parameters**（创建堆栈时输入动态值）、**Mappings**（静态键值映射）、**Outputs**（导出资源 ID/域名等属性）。
- **远程管理 EC2**：Session Manager + IAM Role，免 SSH 密钥、不开 22 端口、免堡垒机、合规审计；「bastion host + SSH key pair」在强调最少运维/安全最佳实践时是干扰项。
- **Amazon AppStream 2.0**：完全托管的应用程序流式传输，把桌面应用从 AWS 推到浏览器/设备，用户无需重写应用，企业集中管理访问。

---

## 模块 3｜存储、文件与数据迁移

### 3.1 S3 存储类与检索时效
| 存储类 | 特点 / 最小存储时长 | 检索 |
| :-- | :-- | :-- |
| S3 Standard | 频繁访问 | 毫秒 |
| Intelligent-Tiering | 访问模式不确定，自动优化成本 | 毫秒 |
| Standard-IA / One Zone-IA | **最少 30 天**；One Zone-IA 单 AZ，仅适合可重建的次要备份 | 毫秒 |
| Glacier Instant Retrieval | 归档但必须毫秒级取回 | 毫秒 |
| Glacier Flexible Retrieval | 1 年后不常看、可接受慢取 | Standard 3–5 小时；Bulk 5–12 小时；Expedited **1–5 分钟** |
| Glacier Deep Archive | 最便宜，可等 12 小时以上；**最少 180 天** | Standard ≤12 小时；Bulk ≤48 小时 |

- **最短存储时长陷阱**：只存 12 小时的数据不能选 Standard-IA / One Zone-IA（30 天）或 Deep Archive（180 天），即使按 12 小时计费也要按最小天数收全额。
- 一句话：1 年内随机访问 → Intelligent-Tiering；1 年后可慢取 → Glacier Flexible Retrieval；必须毫秒取 → Glacier Instant Retrieval；最便宜可等 12h+ → Deep Archive。

### 3.2 S3 功能、权限与保护
| 需求 | 选什么 |
| :-- | :-- |
| 保留历史版本、防覆盖 | S3 Versioning |
| 防意外/恶意永久删除版本 | MFA Delete（配合 Versioning） |
| 合规不可变 / 保留期不可删（N 年） | S3 Object Lock 或 Glacier Vault Lock（Compliance Mode 连管理员也不能删） |
| 桶上附加的策略 | Bucket Policy（资源策略），不要写 IAM 策略 |
| 浏览器阻止 JS 跨域名请求（S3 静态网站 + S3 API 端点） | S3 CORS |
| 管未来新对象加密 | Bucket Default Encryption |
| 管存量海量对象批量改属性（加密/存储类/标签/复制） | S3 Inventory（清单）+ S3 Batch Operations |
| 分析使用/访问模式、找冷数据降本、跨账户统一看板 | S3 Storage Lens |
| 直接对 S3 跑 SQL / 对 Glacier 归档对象筛选 | Amazon Athena / S3 Glacier Select |

- NFSv4 文件锁是并发控制，不是合规不可变锁；EFS/EBS 是活跃计算存储，不是长期合规归档。
- CloudTrail 默认将日志存 S3，采用 **SSE-S3/AES-256 加密，无需额外配置**；Athena 用标准 SQL 直接查 S3。但 **CloudTrail 不提供对象级访问详细日志**（需 S3 Server Access Logs 或 CloudTrail Data Events）。
- S3 是非结构化数据（文档、图片、备份）标准且最具成本效益的选择；**不要为了存元数据养一个 RDS**，用 Athena + S3。
- **CRR 跨区复制**：自动异步复制新对象，无需维护 EC2/Lambda，只付存储与跨区流量费，架构最简单；与 CORS（浏览器跨源）无关。

### 3.3 上传到 S3：加速与离线
- **全球用户向集中 S3 桶上传慢** → **S3 Transfer Acceleration**（经 CloudFront 全球边缘节点就近接收，再走 AWS 内部高速网络到目标桶）+ Multipart Upload。Multipart Upload 只提升大文件并行可靠性，不解决物理距离；Global Accelerator 面向 TCP/UDP 实时应用，不是 S3 上传方案。
- 无网络 / 低带宽 / 海量离线搬一次才选 Snowball / Snowmobile；「每天调度物理设备 + 多洲」违背降低操作复杂性。

### 3.4 文件、块与共享存储
| 需求 | 选什么 |
| :-- | :-- |
| 共享文件系统 + POSIX/NFS + 多 EC2 同时读写（小规模/必须文件系统语义） | EFS |
| 海量静态文件/文档/图片/备份 + Web 访问 + 最具成本效益（900TB、成本担忧） | S3 |
| Windows / SMB / NTFS 权限 / AD 域集成 / SharePoint / .NET Web | FSx for Windows File Server（高可用选 Multi-AZ） |
| Linux / NFS / POSIX | EFS |
| HPC 高性能文件系统 + S3 长期存储 | FSx for Lustre |
| 混合云本地缓存 + S3 后端 | Storage Gateway File Gateway |
| 同 AZ 多个 Nitro EC2 同时写同一块卷 | EBS Multi-Attach + io2（需集群文件系统支持并发写） |

- EBS 是块级存储，不支持跨卷文件共享：文档分散在两个 EBS 卷上、用户要一次看全 → 复制到 EFS 并修改应用把新文档写到 EFS。
- **EBS 选型速记**

| 类型 | 介质 | 核心场景 | 省钱/性能点 |
| :-- | :-- | :-- | :-- |
| gp3 / gp2 | SSD | 通用随机读写（默认） | 默认选 gp3；gp2 基准 IOPS = 容量(GB) × 3（基础 100 IOPS） |
| io1 / io2 | SSD | 高 IOPS、延迟极度敏感的关键业务、性能一致性 | 贵，随机 IOPS 敏感；Multi-Attach 用 io2 |
| st1 | HDD | 频繁访问的吞吐型（大数据、活跃日志） | 连续大 I/O，不支持系统引导，不适合数据库 |
| sc1 | HDD | 不常访问的吞吐型（冷数据、冷数仓） | 最便宜，大型连续 I/O，不支持系统引导 |

- **算 IOPS 再比价**：如峰值 1000 IOPS、留 2 倍 = 2000 IOPS，1 TB gp2 提供 1024×3 = 3072 IOPS，已超出且远便宜于 io2 → 选 gp2，别盲目选 io1/io2。题干若明确要求「性能一致性 + 高随机 IOPS」才指向 io1/io2。
- **EBS 加密覆盖范围**（底层 KMS，可选 AWS 托管密钥或 CMK）：卷内静止数据、卷与实例间移动的所有数据、从卷创建的快照、从这些快照创建的卷。ACM 管传输加密；CloudHSM 是专用 HSM 硬件，不是 EBS 加密默认答案。

### 3.5 Storage Gateway 四模式（高频）
| 模式 | 接口 | 数据位置与访问 | 典型场景 |
| :-- | :-- | :-- | :-- |
| **File Gateway** | NFS / SMB | 本地缓存热数据（最近 48 小时即时访问），完整数据异步上传 S3，旧数据按需回源 | 本地应用继续 NFS/SMB 访问，配 S3 生命周期降本；File Gateway + SMB 挂载配置量最小 |
| **Volume Gateway – Cached Volumes** | iSCSI 块 | 主数据在 S3，本地只缓存热数据 | 本地占用小 |
| **Volume Gateway – Stored Volumes** | iSCSI 块 | 主数据全在本地，异步**快照**备份到 S3 | 本地保存全量、低延迟块访问 + 自动备份 |
| **Tape Gateway (VTL)** | iSCSI 虚拟磁带 | 模拟物理磁带库，数据归档到 S3 Glacier | 现有备份软件不改即可上云，省物理磁带 |
| Hardware Appliance | — | 无虚拟化的物理硬件设备 | 本地硬件形态 |

- 判断口诀：**NFS 文件协议 → File Gateway；块/iSCSI → Volume Gateway；虚拟磁带 → Tape Gateway；无虚拟化 → Hardware Appliance**。
- 本地应用同时用块和 NFS、要本地缓存、不改应用 → **File Gateway + Volume Gateway 组合**。S3 不能直接当 NFS/块文件系统挂到本地；EFS 是云内 NFS，经 DX/VPN 挂载有延迟且没有本地网关缓存；Snowball Edge 是迁移设备，不是持续扩展方案。

### 3.6 迁移工具辨析
| 工具 | 用途 |
| :-- | :-- |
| **DataSync** | 本地文件/SAN/NFS/SFTP 迁到 S3/EFS/FSx；自动托管、无需自建中转 |
| **DMS** | 数据库到数据库迁移 + CDC 持续复制 |
| **SCT** | 异构数据库模式/代码转换（Oracle/SQL Server → Aurora PostgreSQL） |
| **AWS Backup** | 跨服务集中备份计划（计算、存储、数据库），托管优先 |
| **Snowball Edge** | 几十 TB 离线物理迁移 |

- **DataSync 标准套路**：本地部署 Agent → 配源 Location（底层是 NFS 就配 NFS Location，**DataSync 无原生 SFTP Location**，不按上层「SFTP 服务器」名字配）→ 配目标 Location → 创建 Task 同步。目标 EFS 时，EC2 与 EFS Mount Target **同 AZ**，挂载 EFS 运行 SFTP 服务；不要加 EBS 中转卷或手动 cp/scp。
- **Windows SMB + 保留 NTFS 权限 → DataSync 直传 FSx for Windows**（本地 Agent 或 Snowcone 上的 Agent）；只要中间经过 S3 / AWS CLI 拷贝到对象存储，**Windows 文件权限就会丢失**，直接排除。
- **数据库迁移**：同构（PostgreSQL → PostgreSQL / Aurora PG）直接 DMS，**不用 SCT**；异构（Oracle/SQL Server → Aurora PG）SCT 转模式 + DMS 迁数据；要求不停机/持续同步 → **DMS CDC 持续复制任务**，不是一次性全量任务。
- RDS 跨账户数据共享最佳实践：创建**加密快照并共享** + 通过共享 KMS 密钥给接收方解密权限，符合最小权限原则。
- 看到「多个/数百个资源 + 备份/恢复/合规保留 + 最少努力」→ AWS Backup；「自己写 Lambda 定时快照/自定义脚本编排」通常是「托管服务优先」的干扰项。

---

## 模块 4｜数据库与缓存

### 4.1 RDS / Aurora 高可用、读扩展与故障转移
| 特性 | Multi-AZ | Read Replica |
| :-- | :-- | :-- |
| 复制方式 | 同步 | 异步 |
| 主要目的 | 高可用（HA） | 读扩展 |
| 故障切换 | 自动 | 手动 promote |
| 备库能否读 | 不能 | 能 |

- **主库业务受影响 + 读/报表指标飙升 + 成本效益** → 加 Read Replica / Aurora Replica 卸载读负载；**不要升主实例/盲目加 IOPS**（解决不了 CPU，还抬升全天成本）。
- **RDS MySQL 加只读副本前提**：自动备份必须开启（保留期 > 0）→ 自动带出 binlog → 规划故障转移优先级；避免长事务干扰初始化（长事务要先等跑完）。「全局表」是 DynamoDB 的概念，别往 RDS 上套。
- **Aurora 故障转移先看有无副本**：只有单个 Aurora 实例（无副本）→ 故障时尝试在原 AZ 重建实例；已有 1 个或多个 Aurora 副本 → 提升现有读副本为写入主实例并切换端点。
- **RDS Proxy**：在 Lambda 与 RDS 之间维护持久连接池，复用空闲连接，避免频繁建连开销，防止连接耗尽、减少连接超时，**只需改连接端点、代码改动最小**；也用于减小数据库故障转移对应用连接的影响。注意区分：问「怎么执行 Aurora 故障转移」看有无副本；问「如何减少 Lambda/应用连接中断与停机」→ RDS Proxy。
- **跨区域场景**：全球/跨区域读、亚秒级（<1 秒）复制延迟、高动态读取 → **Aurora Global Database / 跨区域读副本**，不要选普通 RDS MySQL 跨区域读副本（慢）；跨区域**本地读写**、写延迟 <1 秒、全球统一表 → **DynamoDB Global Tables**（Aurora/RDS 跨区域副本只读，写要回主库）。
- **RDS Oracle 高可用** → Multi-AZ；RMAN 只是备份恢复不是 HA；RDS 不支持 Oracle RAC；单实例 Aurora 有单点故障。
- **Aurora Serverless v2**：按实际容量计费，启用 Auto-pause（最小 ACU = 0）且无连接时自动暂停，暂停期间不收计算费只收存储费，适合每周仅运行几小时的场景。
- **HA vs DR**：AWS 中多可用区 = 高可用，跨区域复制 = 灾难恢复；Multi-AZ 不等于跨区域 DR。

### 4.2 RDS 备份、安全与定时启停
- **自动备份保留期上限：RDS/Aurora 都是 35 天**；超过 35 天的长期保留 → **AWS Backup**（跨服务统一备份，保留期可远超 90 天）；数据库审计日志长期/无限期保存 → 导出到 CloudWatch Logs（Never Expire）或转存 S3。
- **数据库访问与安全速查**

| 题干出现 | 选什么 |
| :-- | :-- |
| 令牌 / 无密码 / 用 IAM 凭证访问数据库 / 避免硬编码密码 | IAM DB Authentication（STS 凭证不能直接登录数据库，能把它变成「数据库密码」的只有 IAM DB 认证） |
| 数据库密码自动轮换（如每 30 天） | Secrets Manager |
| 传输加密 / 强制加密连接 | SSL/TLS + `rds.force_ssl=1` |
| 静态加密 | KMS（RDS 存储加密） |
| 只允许应用服务器访问数据库 | 安全组引用安全组 + 私有子网 |
| 跨账号、审计数据库会话 | Database Activity Streams |

- **RDS 定时启停**（RDS 无原生功能）：Lambda + EventBridge 定时规则调 `StopDBInstance`/`StartDBInstance`（最灵活、官方最常用）；SSM Maintenance Windows + 自动化文档（不写代码）；AWS Instance Scheduler（开箱即用、支持跨账户、需额外部署）。

### 4.3 DynamoDB
- 非关系型 + 无需干预扩展 → **DynamoDB On-Demand**。
- **连续备份（Continuous Backups）**：自动将完整快照复制到 S3，支持 **PITR 恢复到过去 35 天内任意一秒**；后台异步、不消耗 RCU、不影响性能、无需写代码（满足「最少编码」）。对比：EMR/Hive 需集群与代码；DynamoDB Streams + Lambda 编码量大；定期 Scan/Query 导出消耗 RCU 且非连续。满足 RPO 15 分钟 / RTO 1 小时等严格恢复目标。
- **DAX vs ElastiCache vs Auto Scaling**：DAX 是 DynamoDB 专属内存缓存，几乎不改代码、毫秒→**微秒级**；ElastiCache 是通用缓存（Redis/Memcached），需自己写缓存逻辑，适合 RDS、自定义会话、排行榜等；DynamoDB Auto Scaling 只调 WCU/RCU 应对流量，不能直接降延迟量级；Device Farm 是移动设备测试，无关。
- **Kinesis + KCL + `expired iterator`**：KCL 用 DynamoDB 租约表跟踪分片，报过期迭代器时真正瓶颈是**吞吐（WCU 不足）**，不是存储空间 → 增加 WCU 或改 On-Demand；**DynamoDB 存储容量自动扩展，无需手动升存储**，DAX 也不解决此问题。

### 4.4 ElastiCache 与会话状态
- **Redis 同时要节点级 + AZ 级高可用且性能不降** → Multi-AZ 复制组 + Cluster Mode Enabled（多分片）+ 每分片多个节点（主从副本）。**AOF = 持久化防丢数据 ≠ HA；Auto Scaling = 弹性扩缩容 ≠ 故障转移**。
- **无状态 Web 应用的会话状态存储** → **DynamoDB / ElastiCache**（高性能键值/内存存储，低延迟高可用）。排除：RDS（延迟较高、成本不占优）、Redshift Spectrum（OLAP 数仓，延迟高）、S3 Glacier（归档，检索太慢）。
- ElastiCache 数据主要驻留内存，成本较高，定位是缓存/减轻数据库负载，**不适合存大量商品目录文件**。

### 4.5 OLTP vs OLAP
- **OLTP + 简单键值 + 超高并发 + 全球多区域写入** → DynamoDB
- **OLTP + ACID + 复杂 SQL/JOIN + 关系型 + 50TB 增长** → Aurora
- **OLAP / 大数据分析仓库** → Redshift
- 实时数据管道示例：Kinesis（吞吐与分发）+ Lambda（实时脱敏）+ DynamoDB（低延迟存储与 OLTP）；Redshift 用于数据仓库分析。

---

## 模块 5｜安全、身份与合规治理

### 5.1 安全服务六件套（见「一页速记」）
- **Shield Standard**：所有 AWS 账户免费自动启用，仅覆盖常见网络/传输层 DDoS，不提供复杂攻击的额外缓解与近实时可见性。
- **Shield Advanced**：在 Standard 之上增加大型且复杂（large and sophisticated）DDoS 的额外检测与缓解，对应题干「prevent complex DDoS attacks」。

### 5.2 身份与访问管理
- 基础四件套见模块 2.1（IAM Role / MFA / ACM / Secrets Manager / Parameter Store）。
- **Parameter Store Standard 层**：加密存储配置数据与密钥且**免费**，无自动轮换；只在明确需要自动轮换或跨区域复制时才付费用 Secrets Manager。
- **多 AWS 账户 + 企业集中目录 / SSO / 员工访问权限** → **AWS Organizations + IAM Identity Center**（可集成企业目录/Active Directory/IdP）。
  - 企业员工访问 AWS 多账户 → IAM Identity Center
  - 外部客户 App/Web/移动登录 → Cognito
  - 组织权限天花板/集中限制 → SCP
  - Organizations 管账户与集中账单，不管登录认证。
- **双向森林信任**：两个 AD 森林互相认证、互读数据；IAM Identity Center 要读取本地 AD 的用户和组信息时必须配置。
- **集中强制禁止某操作（多账户 + 最少开发）** → Organizations + **SCP（事前阻止、集中强制、零代码）**。对比：SSM Template / Service Catalog 提供标准模板/产品，需额外锁 IAM 才能防绕过；EventBridge + Lambda 是事后处理且要写代码，成本最高。

### 5.3 加密与证书
- EBS / RDS / S3 静态加密底层都是 **KMS**（AWS 托管密钥或 CMK）；ACM 管 SSL/TLS 传输证书；CloudHSM 用于专用 HSM 硬件/特定合规。
- **CloudFront 绑定 ACM 证书必须申请在 us-east-1**。
- **ACM 证书到期预警**：ACM 本身无基于时间的自动通知，也不支持自定义规则发 SNS → 用 **AWS Config 内置规则检查证书是否即将过期（如 30 天）→ EventBridge 规则 → SNS 通知**；Trusted Advisor 状态更新有延迟，不适合精确到期预警。
- **Lambda 环境变量**：可用 KMS 加密敏感值（如数据库密码），运行时自动解密。

### 5.4 多账户组织、共享与合规
| 服务 | 核心定位 |
| :-- | :-- |
| **AWS Organizations** | 统一管理多账户、创建 OU、附加策略、**合并账单 / 集中采购**（享阶梯折扣、统一付费）、SCP |
| **AWS RAM** | 跨账户/组织内安全共享特定资源：**Transit Gateway、子网、License Manager 配置、Route 53 Resolver 规则** |
| **AWS Control Tower** | 快速建立并持续治理安全合规的多账户 Landing Zone（建 OU、预置护栏 Guardrails、Account Factory 开通账户）；**Account Drift** 通知 OU/账户基线偏移 |
| **AWS Config** | 资源合规配置审计与汇总（Aggregated Rules），**不管 OU 层级结构** |
| **AWS Artifact** | 合规与协议门户：SOC/ISO/PCI DSS 报告、AWS 在线协议（Customer Agreement、BAA、NDA），用于审计取证 |

- 「集中采购 + 整合所有账户」→ Organizations；「跨账户共享 TGW / License Manager / Route 53 Resolver 规则」→ RAM。Directory Service 是目录服务、Service Catalog 是经批准的 IT 服务目录，都不提供合规报告。
- **预防性 vs 检测型**：AWS Config 托管规则只「发出警报」，属于检测型，无法满足「只能使用 ap-northeast-3、不得将 VPC 连互联网」这类强制禁止要求；应选 **Control Tower 数据驻留护栏（主动/预防性，底层基于 SCP）** 或 **SCP 直接拒绝**（`aws:RequestedRegion` 条件键限制区域；拒绝创建/附加 Internet Gateway、NAT Gateway）。
- **跨账户 TGW 与 VPN**：用 RAM 共享 TGW，VPC 所有者接受后才可建 VPC 附件；Site-to-Site VPN 连接必须在拥有 TGW 的同一账户创建。

---

## 模块 6｜监控、日志与审计

| 需求 | 选什么 |
| :-- | :-- |
| 自定义指标 / 默认拿不到内存或 OS 磁盘空间 | **CloudWatch Agent**（内存 Memory、OS 内部磁盘空间 Disk Space / Swap 必须装 Agent） |
| EC2 默认指标（无需 Agent） | CPU、网络数据包、EBS 磁盘读写 IOPS/字节数 |
| EKS / ECS 微服务集中监控指标 + 日志 | CloudWatch **Container Insights** |
| 普通 EC2 主机指标/日志 | CloudWatch Agent |
| 谁调用了 AWS API 改了配置 | CloudTrail |
| 服务网格流量治理 | App Mesh |
| 全文搜索 / 日志检索 / 实时监控分析 | OpenSearch（CloudWatch Logs 订阅直接馈送） |

- **CloudTrail**：默认存 S3 + SSE-S3/AES-256，用 Athena 跑 SQL 查询；但**不提供对象级访问详细日志**（S3 Server Access Logs / CloudTrail Data Events）。
- **OpenSearch** 是托管的搜索与分析引擎，专门做全文搜索、日志检索和实时监控分析；日志已在 CloudWatch Logs 时，直接配订阅馈送 OpenSearch 最省事。它**不是**业务分析数据湖和 KPI BI 的标准落点，且需预置管理节点容量，违背「最少运行开销」。
- ALB/NLB/CLB 逐条请求明细 → Access Logs → S3；聚合曲线与告警 → CloudWatch Metrics/Alarms；详见模块 1.4。
- ASG 终止前收集日志 → `Terminating:Wait` + Lifecycle Action + CloudWatch Agent（见模块 2.2）。
- ACM 证书到期 / 合规变更通知 → AWS Config + EventBridge + SNS（见模块 5.3）。

---

## 模块 7｜数据管道与分析

### 7.1 工具选型速查
| 场景关键词 | 选什么 |
| :-- | :-- |
| 实时 API 入口、高并发流缓冲 | Kinesis Data Streams / SQS |
| 流式转换 + 托管交付到 S3/Redshift | Kinesis Data Firehose（可配 Lambda 转换） |
| 批量 ETL、数据编目、Crawler、多作业编排 | AWS Glue |
| Glue 做流式处理的前提 | 数据已在 Kinesis/Kafka 里，Glue 消费做微批 ETL |
| 业务多步骤有状态流程编排 | Step Functions |
| 无服务器 SQL 查询 S3 / 一次性 ad-hoc 查询 | Amazon Athena |
| 数据仓库 OLAP / BI 仪表板 | Redshift（+ QuickSight） |

### 7.2 转换与扩展
- **CSV/JSON → Parquet/ORC、大规模、最少运维** → **Glue ETL 作业**（内置 Crawler 自动扫描 S3 推断 Schema，无需管计算资源）。实时触发入口可用 S3 Event → Lambda → 调 Glue `StartJobRun`。
- Lambda 只适合小文件、轻量逻辑、短时间转换（几 MB 到几十 MB）；**1 GB × 数百个文件必须用分布式托管 ETL（Glue/EMR）**。
- **Kinesis 吞吐扩展** → `UpdateShardCount` 增加分片数（吞吐量随分片数线性扩展）；KCL 租约表问题见模块 4.3。
- **JSON 不如 Parquet 适合大规模分析**（扫描量大、成本高）。

### 7.3 数据湖与 messaging/分析型业务
- 批量数据（不同数据库）+ 实时流数据（传感器/API）→ 统一摄取与 ETL → 构建 **S3 数据湖** + 分级到不同 S3 桶 + Athena 一次性查询 + BI 看 KPI；最少运行开销 → 全托管/无服务器优先。多个 OpenSearch 集群需管容量，不选。
- **Amazon Pinpoint**：移动 App 营销、多渠道旅程、双向 SMS、用户互动分析；发送 SMS、处理用户回复并存储一年 → Pinpoint 旅程 + 配置事件发到 **Kinesis Data Streams / Firehose → S3**。区分：呼叫中心/IVR/坐席 → Amazon Connect；简单通知/扇出 → SNS；队列解耦 → SQS。
- **AWS Data Exchange**：安全交换、订阅、访问第三方数据产品（视频素材、数据集等），内置合规与授权。

---

## 模块 8｜应用集成与消息队列

- **SQS**：持久化消息队列，用于解耦、缓冲异步突发；**SNS**：发布/订阅广播扇出。
- **SQS 长轮询**：`ReceiveMessageWaitTimeSeconds` 设为大于 0，消费者无消息时等待而非立即空返回，消除紧密循环的大量空响应，降低 EC2 CPU 消耗与 SQS 请求成本。
- **API Gateway**：访问私有 VPC 资源 → **VPC Link**（私有集成）；普通请求/响应 → REST API 或 HTTP API；实时双向长连接 → **WebSocket API**。安全组只负责放行/过滤，不负责把托管服务接入私有子网。
- **多客户独立安全 URL** 最高效方案见模块 1.4（Route 53 通配符 + ACM 通配符 + 一个自定义域名映射）。
- ⚠️ **API Key 辨析**：API Gateway 的 API Key 主要用于 Usage Plan 的配额与限流、识别调用方，**不能作为正式的身份认证/授权机制**（正式授权用 IAM、Cognito User Pool 或 Lambda Authorizer）。看到「阻止未授权用户访问」而只给 API Key 时要警惕。

---

## 模块 9｜成本优化与计费

| 工具 | 用途 | 判断词 |
| :-- | :-- | :-- |
| **Cost Explorer** | 可视化历史成本、按服务/标签/实例类型过滤拆账、趋势分析、导出成本报告做预算 | 图表对比、深入分析、自定义维度、最少运维 |
| **Billing Dashboard** | 当月总览、预测、最高花费服务 | 高层汇总、当月概览（不够细） |
| **AWS Budgets** | 设预算阈值、超支通知/控制 | 设阈值、每月用量/成本超过就通知 |
| **CUR + Athena/QuickSight** | 最细粒度原始账单导出到 S3、自定义 BI/SQL 分析 | 小时级/资源级明细、自定义报表（开销高） |
| **Pricing Calculator** | **构建前（Before）**估算规划 | 上线前算成本 |

- **编程方式访问成本**：先在脑中划掉所有「下载 / 邮件 / FTP / 手动」选项，只剩 API 与 CUR；再加「最少开销」→ **Cost Explorer API**。
- **超阈值通知** → AWS Budgets + **SNS**（告警通知扇出）；发邮件服务 → SES（不是通知扇出）。
- **RI vs Savings Plans**

| 方案 | 最高折扣 | 能否换实例系列 | 适用场景 |
| :-- | :-- | :-- | :-- |
| Compute Savings Plans | 66% | **能**（跨系列/大小/区域，也覆盖 Fargate/Lambda） | 需要最高灵活性 |
| EC2 Instance Savings Plans | 72% | 不能（锁定系列和区域，可换大小） | 锁定某系列长期使用 |
| Standard RI | 高 | 不能换系列 | 固定规格长期使用 |
| Convertible RI | 略低 | 能通过手动交换换系列 | 需要 RI 体系内交换 |

- 口诀：**能卖的是 Standard，能换的是 Convertible**；要省最多且允许换系列 → Compute Savings Plans；只要锁定系列换大小 → EC2 Instance Savings Plans。
- **Savings Plans 跨账户共享**：所有账户须属于同一 **AWS Organizations** 并启用**合并账单**，且必须在管理账户（付款人账户）的 AWS Billing and Cost Management → Preferences 中启用 **Discount sharing（折扣共享）**。由已有 Savings Plan 的账户作管理账户最直接。
- **存储降本**：S3 Storage Lens 找冷数据/访问模式；S3 Intelligent-Tiering 自动优化；S3 生命周期转低频/归档。

---

## 模块 10｜高可用与灾备（HA / DR）

- **职责划分**：多可用区 = 高可用（HA），跨区域复制 = 灾难恢复（DR）；Multi-AZ 只解决单区域内 HA，不等于区域级 DR。
- **DR 选型先看 RTO 与平时成本**

| 条件 | 选什么 |
| :-- | :-- |
| RTO 宽松（如 <4 小时）+ 平时最省资源 | 备份镜像（AMI）+ IaC（CloudFormation）自动重建 |
| RPO 30 秒 + RTO 60 分钟 + 最低成本（如 SQL Server Standard） | **DMS + CDC 持续同步到 RDS 热备**；不升 Enterprise 做双活、不每晚备份；CDC 就是秒级只同步变化的机制 |
| DR 区域低容量常驻、随需扩展、比 Pilot Light 恢复快 | **Warm Standby** |
| 跨区域低延迟读 + 最短 RTO | Aurora Global Database |
| 跨区域本地读写 + 写延迟 <1 秒 | DynamoDB Global Tables |

- **DMS CDC 易错点**：看到 Always On 先看是否要求升级 Enterprise、是否主动/主动、成本是否过高；**RPO 决定同步频率**（30 秒 → 必须持续 CDC，不能每日备份）；RTO 60 分钟不需要秒级双活，热备足够；**DMS CDC 不等于自动同步所有数据库对象和 Schema，故障切换通常手动**。
- **备份与恢复目标**：RDS/Aurora 自动备份与 DynamoDB PITR 均 35 天；超 35 天用 AWS Backup；审计日志长期用 CloudWatch Logs（Never Expire）或 S3；RPO 15 分钟 / RTO 1 小时 → DynamoDB PITR。
- **跨 AZ 对称容量**：2+2 优于 2+1（单 AZ 挂掉仍保留一半容量）。

---

## 易混淆与易错辨析（考前必看）

| # | 易混点 | 正确辨析 |
| :-- | :-- | :-- |
| 1 | Aurora 故障切换 vs RDS Proxy | 问「故障转移怎么发生」→ 看有无副本（无副本原 AZ 重建；有副本提升副本并切端点）；问「减少 Lambda/应用连接中断、连接耗尽、停机」→ RDS Proxy |
| 2 | io1/io2 vs gp2/gp3 | 明确「高随机 IOPS + 性能一致性」→ io1/io2；只给 IOPS 数字需求 → 先按 gp2 基准 IOPS = GB×3 算容量再比价，常是 gp2 更经济 |
| 3 | Multi-AZ / Read Replica / Global Database / Global Tables | Multi-AZ = 同区域同步 HA 不可读；Read Replica = 异步读扩展手动 promote；Aurora Global Database = 跨区域只读低延迟；DynamoDB Global Tables = 跨区域多地主写 |
| 4 | NLB / ALB / CloudFront / Global Accelerator | 固定 IP/UDP → NLB；L7 路径主机 → ALB；缓存静动态统一分发 → CloudFront；GA 不能接 S3 或 CloudFront |
| 5 | Signed URL / Signed Cookie / Pre-signed URL / OAI·OAC | 限资源/应用程序 → Signed URL；限用户会话 → Signed Cookie；禁止绕过 CDN 直连 S3 → OAI/OAC + 桶策略；S3 Pre-signed URL 直连 S3，与「仅允许经 CloudFront」冲突 |
| 6 | Transfer Acceleration / Multipart Upload / Snowball | 全球远距离上传慢 → Transfer Acceleration；大文件并行可靠 → Multipart（不解决距离）；无网/离线海量 → Snowball |
| 7 | Gateway Endpoint / Interface Endpoint / 本地私有访问 | Gateway 仅 S3/DynamoDB 且仅 VPC 内走路由表；其他服务/私有 EKS → Interface（PrivateLink）；本地私有访问 S3 需 Interface Endpoint 或经 DX/VPN |
| 8 | Storage Gateway 四模式 / EFS / FSx | 本地缓存 + 兼容 NFS/iSCSI/磁带且不改应用 → Storage Gateway；云内多 EC2 共享 NFS → EFS；Windows/AD/NTFS → FSx Windows；HPC → FSx Lustre |
| 9 | DataSync / DMS / SCT / AWS Backup | 文件 → DataSync（Agent + Location，底层协议）；数据库同构 → DMS，异构 → SCT + DMS，持续 → CDC；集中备份 → AWS Backup |
| 10 | DAX / ElastiCache / DynamoDB Auto Scaling | DAX = DynamoDB 专属微秒缓存；ElastiCache = 通用缓存自写逻辑；Auto Scaling 只调 WCU/RCU 不降延迟量级 |
| 11 | Config / Control Tower / SCP / RAM / Organizations | Config 检测告警；Control Tower 建并治理 Landing Zone + 护栏/SCP 事前禁止；Organizations 管账户与合并账单；RAM 共享具体资源 |
| 12 | Shield Standard / Advanced / WAF / GuardDuty / Inspector / Macie / Hub | 见「一页速记」；只有 Shield 与 WAF 阻断，其余只告警/报告/汇总；复杂 DDoS 要 Advanced |
| 13 | Cost Explorer / Budgets / CUR / Pricing Calculator | 构建前估算 → Pricing Calculator；建后分析图表 → Cost Explorer；超阈值通知 → Budgets；最细原始账单 → CUR |
| 14 | Route 53 健康检查 vs ALB 目标组健康检查 | AWS 内部实例摘除 → ALB/NLB 目标组；外部公网端点/DNS 摘除 → Route 53 |
| 15 | S3 最小存储时长 | Standard-IA / One Zone-IA = 30 天；Deep Archive = 180 天；短期（如 12 小时）只能 Standard 或 Intelligent-Tiering |
| 16 | EFA / ENA / ENI / VIF | OS 旁路 + HPC → EFA；高带宽普通网络仍过内核 → ENA；普通通信 → ENI；专线虚拟接口 → VIF |
| 17 | 会话状态存储 | DynamoDB / ElastiCache；RDS 延迟成本不占优，Redshift Spectrum 是 OLAP，Glacier 太慢 |
| 18 | NACL 出站端口 | 有状态 SG 自动放行回包；无状态 NACL 需显式放行客户端临时端口 32768–65535 |
| 19 | API Key 的身份认证 | API Key 用于 Usage Plan 配额/限流与识别，不是正式认证授权；正式授权用 IAM/Cognito/Lambda Authorizer |
| 20 | CloudWatch Agent 判断 | 缺内存或 OS 磁盘/Swap 才装 Agent；CPU/网络/EBS IOPS 都是默认指标 |
| 21 | 日志/审计落点 | 逐条 HTTP 请求明细 → ELB Access Logs → S3；聚合告警 → CloudWatch Metrics；API 调用审计 → CloudTrail；对象级访问 → S3 Server Access Logs / CloudTrail Data Events；全文检索 → OpenSearch |

### 常见错误选项清单（看到就排除）
- Global Accelerator 接 S3 或接 CloudFront
- bastion host + SSH key pair（题干强调最少运维/安全最佳实践时）
- 自写 Lambda 定时快照/脚本编排替代托管备份
- 为存元数据养一个 RDS；用 ELK/OpenSearch 做业务分析数据湖与 BI
- DataSync 加 EBS 中转卷、手动 cp/scp；经 S3 中转 Windows 文件到 FSx（丢 NTFS 权限）
- 把 S3 直接作为文件系统挂载到本地服务器；EFS 直接挂本地满足「本地缓存」
- 多客户时「一客户一托管区」或「一客户一端点」
- CLB + 多域名 SSL/SNI；VGW + ECMP；跨 AZ 共用 NAT 或每 AZ 多个 NAT
- 每台机器建 IAM User / 存静态 Access Key；SSM Template / EventBridge+Lambda 做事前强制禁止
- 升级主实例 / 盲目加 IOPS 解决读负载或 CPU 瓶颈
- Instance Store 加快照或启动后附加；ALB 上装 Agent；Lambda 常驻 1 GB 模型
- 12 小时数据选 Standard-IA / One Zone-IA / Deep Archive；CloudFront 用非 us-east-1 的 ACM 证书
- S3 Pre-signed URL 用于「仅允许经 CloudFront 访问」的场景
