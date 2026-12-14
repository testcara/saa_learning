# 🧪 实验二：高可用与弹性架构（ALB + Auto Scaling）

**SAA-C03 考试关联**：弹性架构（26%）、高性能架构（24%）
**实验场景**：部署一个 Web 应用，要求跨可用区高可用；当其中一台服务器发生故障时，服务不中断，且系统能自动补齐故障的服务器。

牵涉到的aws resource有：
牵涉到的 AWS 资源：Application Load Balancer (ALB)、Target Group、Auto Scaling Group (ASG)、Security Group、VPC、Subnet、EC2 Launch Template。

1. Application Load Balancer (ALB)

- 提供可供外网访问的 DNS 名称。
- 如果配置了 HTTPS，承担 SSL/TLS 卸载。
- 支持基于路径/域名的路由（例如 /api 转给 A 目标组，/images 转给 B 目标组）。

2. Target Group

- 被 ALB 的侦听器规则关联。
- 存放 ASG 注册进来的 EC2，并保存健康检查规则与健康状态。
- ELB/ALB 按 Target Group 规则检查 EC2；ALB 只把流量转给 Healthy 节点。

3. Auto Scaling Group (ASG)
    
- 通过 Launch Template 启动 EC2，维持 Desired Capacity（期望实例数）。
- ASG 与 Target Group 关联后，会自动把新建 EC2 注册进 Target Group。
- ASG 与 ALB 没有直接调用关系：
流量走 Client -> ALB -> Target Group -> EC2。
若 ASG 健康检查类型设为 ELB，ASG 会采信 ELB/Target Group 的健康结果，终止并替换 Unhealthy 实例。
若为默认 EC2，ASG 只看实例是否 running，不因应用不健康而替换。
基本实验里 ASG 不因流量自动扩容；自动扩缩容需额外配置 CloudWatch + Scaling Policy。

4. Security Group、VPC、Subnet（基础网络配置）
- VPC 与 Subnet：VPC 划分公有子网和私有子网。标准架构中，ALB 放在公有子网，EC2 实例放在私有子网，不直接暴露公网。为满足高可用，ALB 和 ASG 都应跨至少 2 个可用区的子网部署。（注：实验中用默认 VPC 时子网实际为公有子网，但生产最佳实践是公私分离。）
- ALB 的安全组：允许公网（如 0.0.0.0/0）访问 80/443 端口。
- EC2 的安全组：允许来自 ALB 的流量访问 80 端口。最安全/标准的做法是源选择 ALB 的安全组 ID，而不是直接对 0.0.0.0/0 开放。

5. EC2 Launch Template
保存启动 EC2 的配置模板（AMI、实例类型、安全组、用户数据脚本等），供 ASG 扩缩容或替换实例时复用。