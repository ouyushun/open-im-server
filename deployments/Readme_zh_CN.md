# Kubernetes 部署

## 资源需求

- CPU：2 核
- 内存：4 GiB
- 磁盘空间：20 GiB（Node 节点）

## 前置条件

确保已经部署以下组件：

- Redis
- MongoDB
- Kafka
- MinIO

## 使用原生清单部署

### 进入目标目录

```shell
cd ./deployments/deploy/
```

### 配置应用和依赖组件

根据实际部署环境修改 ConfigMap 文件 `openim-config.yml`。**更多配置说明请参考官方文档。**

需要重点修改 `openim-config.yml` 中的以下配置：

**discovery.yml**

- `kubernetes.namespace`：当前固定为 `openim`，部署清单中的 namespaced 资源也已统一声明为 `openim`。

**mongodb.yml**

- `address`：设置为已经部署的 MongoDB 地址，或者 MongoDB 的 Service 名称和端口。
- `database`：设置为 MongoDB 数据库名称，该数据库需要提前创建。
- `authSource`：设置为用户凭据所在的 MongoDB 认证数据库名称，需要提前在该数据库中创建相应用户。

**kafka.yml**

- `address`：设置为已经部署的 Kafka 地址，或者 Kafka 的 Service 名称和端口。

**redis.yml**

- `address`：设置为已经部署的 Redis 地址，或者 Redis 的 Service 名称和端口。

**minio.yml**

- `internalAddress`：设置为已经部署的 MinIO Service 名称和端口。
- `externalAddress`：设置为已经暴露的 MinIO 外部访问地址。

### 配置 Secret

Secret 用于保存密码、密钥等少量敏感数据，其使用方式与 ConfigMap 类似。

#### Redis

将 Redis 密码进行 Base64 编码，然后更新 `redis-secret.yml` 中的 `redis-password`：

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openim-redis-secret
type: Opaque
data:
  redis-password: b3BlbklNMTIz # 更新为 Redis 密码的 Base64 编码；如果密码为空，可以设置为 ""
```

#### MongoDB

将 MongoDB 用户名和密码进行 Base64 编码，然后更新 `mongo-secret.yml` 中的 `mongo_openim_username` 和 `mongo_openim_password`：

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openim-mongo-secret
type: Opaque
data:
  mongo_openim_username: b3BlbklN # 更新为 MongoDB 用户名的 Base64 编码；如果用户名为空，可以设置为 ""。该用户需要在 authSource 指定的数据库中创建
  mongo_openim_password: b3BlbklNMTIz # 更新为 MongoDB 密码的 Base64 编码；如果密码为空，可以设置为 ""
```

#### MinIO

将 MinIO 的 Access Key ID 和 Secret Access Key 进行 Base64 编码，然后更新 `minio-secret.yml` 中的 `minio-root-user` 和 `minio-root-password`：

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openim-minio-secret
type: Opaque
data:
  minio-root-user: cm9vdA== # 更新为 MinIO Access Key ID 的 Base64 编码；如果为空，可以设置为 ""
  minio-root-password: b3BlbklNMTIz # 更新为 MinIO Secret Access Key 的 Base64 编码；如果为空，可以设置为 ""
```

#### Kafka

将 Kafka 密码进行 Base64 编码，然后更新 `kafka-secret.yml` 中的 `kafka-password`：

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openim-kafka-secret
type: Opaque
data:
  kafka-password: b3BlbklNMTIz # 更新为 Kafka 密码的 Base64 编码；如果密码为空，可以设置为 ""
```

### 应用 Secret

```shell
kubectl apply -n openim -f redis-secret.yml -f minio-secret.yml -f mongo-secret.yml -f kafka-secret.yml
```

### 应用全部配置

```shell
kubectl apply -n openim -f ./openim-config.yml
```

> 注意：如果使用 `default` 命名空间，可以应用 `clusterRole.yml`，为默认 ServiceAccount 创建 ClusterRoleBinding。
>
> 命名空间配置位于 `openim-config.yml` 的 `discovery.yml` 中，可以通过 `kubernetes.namespace` 修改为实际使用的命名空间。

应用 `clusterRole.yml`：

```shell
kubectl apply -f ./clusterRole.yml
```

### 启动所有 Deployment 和 Service

> 注意：部署主要应用之前，请确保 MinIO、Redis、Kafka 等基础组件已经正常运行。

```bash
kubectl apply -n openim \
  -f openim-api-deployment.yml \
  -f openim-api-service.yml \
  -f openim-crontask-deployment.yml \
  -f openim-rpc-user-deployment.yml \
  -f openim-rpc-user-service.yml \
  -f openim-msggateway-deployment.yml \
  -f openim-msggateway-service.yml \
  -f openim-push-deployment.yml \
  -f openim-push-service.yml \
  -f openim-msgtransfer-service.yml \
  -f openim-msgtransfer-deployment.yml \
  -f openim-rpc-conversation-deployment.yml \
  -f openim-rpc-conversation-service.yml \
  -f openim-rpc-auth-deployment.yml \
  -f openim-rpc-auth-service.yml \
  -f openim-rpc-group-deployment.yml \
  -f openim-rpc-group-service.yml \
  -f openim-rpc-friend-deployment.yml \
  -f openim-rpc-friend-service.yml \
  -f openim-rpc-msg-deployment.yml \
  -f openim-rpc-msg-service.yml \
  -f openim-rpc-third-deployment.yml \
  -f openim-rpc-third-service.yml
```

### 验证部署

服务部署完成后，可以使用以下命令检查运行状态：

```bash
# 查看所有 Pod 的状态
kubectl get pods -n openim

# 查看所有 Service
kubectl get svc -n openim

# 查看所有 Deployment
kubectl get deployments -n openim

# 查看当前命名空间中的主要资源
kubectl get all -n openim
```

### 清理资源

```shell
kubectl delete -n openim -f ./
```

### 注意事项

- ClusterRole 和 ClusterRoleBinding 是集群级资源，不需要添加 `-n`；其余资源统一部署在 `openim` 命名空间。
