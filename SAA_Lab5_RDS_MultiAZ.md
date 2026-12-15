🧪 SAA Lab 5：VPC 私有子网 + RDS Multi-AZ + Read Replica
实验目标

    创建独立 VPC，划出两个不同 AZ 的私有子网。
    配置 RDS 子网组与安全组，数据库不对公网开放。
    创建 MySQL RDS Multi-AZ 实例。
    创建 Read Replica 只读副本。
    手动触发主库故障转移，观察 DNS 端点和状态变化。

    理解：
        Multi-AZ：高可用/故障转移，不用于读扩展
        Read Replica：读扩展/分析查询，不自动故障转移
    实验结束立即清理，避免持续扣费。

0. 前置检查

确认身份和区域：
```bash
aws configure get region
aws ec2 describe-availability-zones \
  --query 'AvailabilityZones[0:2].ZoneName' --output text
```
确认输出中有两个 AZ，例如 us-east-1a us-east-1b。
1. 创建 VPC 和两个私有子网
```bash

export LAB5_VPC_CIDR="10.55.0.0/16"
VPC_ID=$(aws ec2 create-vpc \
  --cidr-block $LAB5_VPC_CIDR \
  --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=saa-lab5-vpc}]' \
  --query 'Vpc.VpcId' --output text)
echo "VPC_ID=$VPC_ID"

aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames
```
获取两个 AZ：
```bash

AZS=($(aws ec2 describe-availability-zones \
  --query 'AvailabilityZones[0:2].ZoneName' --output text))
AZ1=${AZS[1]}
AZ2=${AZS[2]}
echo "AZ1=$AZ1 AZ2=$AZ2"
```
创建两个私有子网：
```bash

SUBNET1=$(aws ec2 create-subnet \
  --vpc-id $VPC_ID \
  --cidr-block 10.55.1.0/24 \
  --availability-zone $AZ1 \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab5-private-a}]' \
  --query 'Subnet.SubnetId' --output text)

SUBNET2=$(aws ec2 create-subnet \
  --vpc-id $VPC_ID \
  --cidr-block 10.55.2.0/24 \
  --availability-zone $AZ2 \
  --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=saa-lab5-private-b}]' \
  --query 'Subnet.SubnetId' --output text)

echo "SUBNET1=$SUBNET1 SUBNET2=$SUBNET2"
```
这个实验不创建 NAT Gateway / IGW，RDS 私有实例不需要公网出站，能省成本。

2. 创建 RDS 子网组
```bash
aws rds create-db-subnet-group \
  --db-subnet-group-name saa-lab5-subnet-group \
  --db-subnet-group-description "SAA Lab5 private subnets" \
  --subnet-ids $SUBNET1 $SUBNET2
```
查看：
```bash
aws rds describe-db-subnet-groups \
  --db-subnet-group-name saa-lab5-subnet-group \
  --query 'DBSubnetGroups[0].Subnets[].SubnetIdentifier' \
  --output table
```
3. 创建安全组：模拟 App SG → RDS SG

先创建应用层安全组（即使不启动 EC2，也用来做安全组引用实验）：
```bash
APP_SG=$(aws ec2 create-security-group \
  --group-name saa-lab5-app-sg \
  --description "SAA Lab5 app layer SG" \
  --vpc-id $VPC_ID \
  --query 'GroupId' --output text)
echo "APP_SG=$APP_SG"
```
创建 RDS 安全组：
```bash
RDS_SG=$(aws ec2 create-security-group \
  --group-name saa-lab5-rds-sg \
  --description "SAA Lab5 RDS SG - only allow from app SG" \
  --vpc-id $VPC_ID \
  --query 'GroupId' --output text)
echo "RDS_SG=$RDS_SG"
```
给 RDS 数据库的安全组添加一条入站规则，只允许挂着“应用层安全组（APP_SG）”的实例访问数据库的 3306 端口（MySQL）：
```bash
aws ec2 authorize-security-group-ingress \
  --group-id $RDS_SG \
  --protocol tcp \
  --port 3306 \
  --source-group $APP_SG
```
验证：
```bash
aws ec2 describe-security-groups \
  --group-ids $RDS_SG \
  --query 'SecurityGroups[0].IpPermissions' \
  --output json
```
4. 创建 RDS MySQL Multi-AZ 实例

注意：RDS 创建通常需要 5–15 分钟。密码自己改，别提交到 Git。
```bash
export DB_PASSWORD='SaaLab5Passw0rd!'

aws rds create-db-instance \
  --db-instance-identifier saa-lab5-mysql \
  --db-instance-class db.t4g.micro \
  --engine mysql \
  --master-username admin \
  --master-user-password "$DB_PASSWORD" \
  --allocated-storage 20 \
  --storage-type gp3 \
  --db-subnet-group-name saa-lab5-subnet-group \
  --vpc-security-group-ids $RDS_SG \
  --multi-az \
  --no-publicly-accessible \
  --backup-retention-period 1
```
等待可用：
```bash
aws rds wait db-instance-available \
  --db-instance-identifier saa-lab5-mysql
```
查看主库信息：
```bash
aws rds describe-db-instances \
  --db-instance-identifier saa-lab5-mysql \
  --query 'DBInstances[0].{
    Status:DBInstanceStatus,
    MultiAZ:MultiAZ,
    Public:PubliclyAccessible,
    Endpoint:Endpoint.Address,
    Port:Endpoint.Port,
    AZ:AvailabilityZone,
    SecondaryAZ:SecondaryAvailabilityZone,
    SG:VpcSecurityGroups[0].VpcSecurityGroupId
  }' \
  --output json
```
重点观察：
    MultiAZ: true
    Public: false
    SecondaryAZ 已生成

5. 创建 Read Replica
```bash
aws rds create-db-instance-read-replica \
  --db-instance-identifier saa-lab5-mysql-ro \
  --source-db-instance-identifier saa-lab5-mysql \
  --db-instance-class db.t4g.micro \
  --no-publicly-accessible
```
等待只读副本可用：
```bash
aws rds wait db-instance-available \
  --db-instance-identifier saa-lab5-mysql-ro
```
查看读写端点：
```bash
aws rds describe-db-instances \
  --query 'DBInstances[?starts_with(DBInstanceIdentifier, `saa-lab5`)].{
    Id:DBInstanceIdentifier,
    Role:Role,
    Status:DBInstanceStatus,
    MultiAZ:MultiAZ,
    Endpoint:Endpoint.Address,
    ReadReplicaSource:ReadReplicaSourceDBInstanceIdentifier
  }' \
  --output table
```
你会看到：
    saa-lab5-mysql：Writer / Multi-AZ
    saa-lab5-mysql-ro：Reader / Read Replica

6. 故障转移实验

触发主库强制故障转移：
```bash
aws rds reboot-db-instance \
  --db-instance-identifier saa-lab5-mysql \
  --force-failover
```
观察事件（等 1–3 分钟）：
```bash
aws rds describe-events \
  --source-identifier saa-lab5-mysql \
  --source-type db-instance \
  --duration 60 \
  --query 'Events[].{Time:Date,Message:Message}' \
  --output table
```
观察状态：
```bash
aws rds describe-db-instances \
  --db-instance-identifier saa-lab5-mysql \
  --query 'DBInstances[0].{
    Status:DBInstanceStatus,
    AZ:AvailabilityZone,
    SecondaryAZ:SecondaryAvailabilityZone,
    Endpoint:Endpoint.Address
  }' \
  --output json
```
要点：
    DNS 端点不变，AZ 主备切换。
    这就是 Multi-AZ 对应用透明的故障转移。
    Read Replica 不会自动变主，不会自动参与故障转移。

7. 可选：验证私有网络隔离

查看子网路由表：
```bash
aws ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'RouteTables[].{
    Id:RouteTableId,
    Assoc:Associations[].SubnetId,
    Routes:Routes[].{
      Dest:DestinationCidrBlock,
      Gateway:GatewayId,
      Nat:NatGatewayId
    }
  }' \
  --output json
```
预期：私有子网只有 local 路由，没有 0.0.0.0/0 指向 IGW/NAT；RDS 又设置了 PubliclyAccessible=false，公网无法直达。

📌 实验后需要记住的 SAA 对比点
| 特性	| Multi-AZ | Read Replica |
| :--- | :--- | :--- |
| 目的	| 高可用、故障转移	| 读扩展、卸载读流量 |
| 故障切换	| 自动，DNS 不变	| 不自动，需要手动 promote |
| 同步方式	| 同步复制	| 异步复制 |
| 跨 Region | 否（同 Region 不同 AZ）|	支持跨 Region |
| 是否提升读性能 | 否 | 是 |