# 推送即上线（GitHub Actions + 阿里云 ACR + SSH）

一句话：`git push` 之后，GitHub 自动编译、打镜像、推到阿里云镜像仓库，再 SSH 到服务器重建容器。失败会自动回滚到上一个镜像。

## 链路

```
git push (deployment)
        │
        ▼
GitHub Actions  ── 1. docker build (linux/amd64)
                ── 2. docker push  →  registry.cn-hangzhou.aliyuncs.com/<ns>/openim-server:sha-xxxxxxx
                ── 3. ssh root@103.236.84.137 -p 30049
                                        │
                                        ▼
                          /opt/openim-deploy/deploy.sh openim <镜像>
                                        │
                          写 .env → docker compose pull → up -d
                                        │
                          轮询 10002 端口，60s 不就绪 → 自动回滚
```

chat 仓库走同一条链路，只是服务名换成 `chat`、端口换成 `10008`。

## 服务器上的目录

```
/opt/openim-deploy/
├── .env                 # OPENIM_IMAGE / CHAT_IMAGE 当前版本（部署脚本自动维护）
├── acr.env              # ACR 登录凭据（需手动创建，见下）
├── openim-compose.yml   # OpenIM 服务端容器定义（host 网络）
├── chat-compose.yml     # chat 业务层容器定义（host 网络）
├── deploy.sh            # 部署 / 回滚脚本
└── logs/{openim,chat}   # 日志挂载点

/opt/open-im-server/config     # 服务端配置（沿用现有，不动）
/opt/openim-chat/config        # chat 配置（从 chat 仓库 config/ 复制）
```

两个容器都用 `network_mode: host`，所以配置里的 `127.0.0.1:10002`、`localhost:37017` 全部不用改。

## 一次性准备（只做一次）

### 1. 准备自己的仓库

服务端仓库 `ouyushun/open-im-server` 已存在。chat 还需要一个：

- 打开 https://github.com/openimsdk/chat → Fork → 归属选 `ouyushun`，仓库名保持 `chat`

然后把本地分支推上去（本地 origin 仍指向官方仓库，另加一个自己的 remote）：

```bash
cd chat
git remote add mine git@github.com:ouyushun/chat.git
git push mine deployment:deployment
```

服务端同理：

```bash
cd open-im-server
git remote add mine git@github.com:ouyushun/open-im-server.git
git push mine deployment:deployment
```

> 只推 `deployment` 分支。GitHub Actions 只监听这个分支，其他分支不会触发上线。

### 2. 创建阿里云 ACR 命名空间

1. 控制台搜索「容器镜像服务」→ 个人实例（免费）
2. 命名空间 → 创建，例如 `ouyushun-openim`
3. 访问凭证 → 设置「固定密码」，记下用户名和密码
4. 仓库地域选杭州，registry 就是 `registry.cn-hangzhou.aliyuncs.com`

### 3. 配置 GitHub Secrets

两个仓库都要配（Settings → Secrets and variables → Actions → New repository secret）：

| Secret | 值 |
|---|---|
| `ACR_REGISTRY` | `registry.cn-hangzhou.aliyuncs.com` |
| `ACR_NAMESPACE` | 你的命名空间，如 `ouyushun-openim` |
| `ACR_USERNAME` | 阿里云账号全名，或固定密码对应的用户名 |
| `ACR_PASSWORD` | ACR 固定密码 |
| `DEPLOY_HOST` | `103.236.84.137` |
| `DEPLOY_PORT` | `30049` |
| `DEPLOY_USER` | `root` |
| `DEPLOY_SSH_KEY` | `~/.ssh/openim_ci_deploy` 的**全部内容**（含 BEGIN/END 行） |

`DEPLOY_SSH_KEY` 对应的公钥已经装到服务器 `root/.ssh/authorized_keys`，是专供 CI 的独立密钥，和个人登录密钥分开。

### 4. 服务器写入 ACR 凭据

```bash
cat > /opt/openim-deploy/acr.env <<'EOF'
ACR_REGISTRY=registry.cn-hangzhou.aliyuncs.com
ACR_USERNAME=你的用户名
ACR_PASSWORD=你的固定密码
EOF
chmod 600 /opt/openim-deploy/acr.env
```

### 5. 首次迁移：停掉裸进程

现在 OpenIM 是 13 个裸进程跑在 `/opt/open-im-server/_output/bin` 下，容器启动会抢 10001/10002 端口，必须先停：

```bash
/opt/open-im-server/stop-all.sh
```

停完再触发第一次流水线。如果首次部署失败想退回原状，重新执行 `/opt/open-im-server/start-all.sh` 即可。

## 日常使用

```bash
git add -A && git commit -m "feat: 改了什么" && git push mine deployment
```

然后去仓库的 Actions 页面看进度。构建约 5~10 分钟（有缓存后 1~2 分钟），部署 30 秒左右。

## 回滚

```bash
ssh -p 30049 root@103.236.84.137
/opt/openim-deploy/deploy.sh rollback openim   # 或 chat
```

`deploy.sh` 每次部署都会把上一个镜像记在 `.env` 的 `OPENIM_IMAGE_PREV` 里，回滚就是拿它重建容器。

## 排错

| 现象 | 原因 |
|---|---|
| `pull access denied` | 服务器没登录 ACR，检查 `/opt/openim-deploy/acr.env` |
| `检测到 OpenIM 裸进程仍在运行` | 忘了执行 `stop-all.sh` |
| 端口 10002 超时 | `docker logs openim-server`，多为 etcd/kafka 没起来 |
| 构建卡在 `go mod download` | 偶发网络问题，重跑一次 Actions |
| 内存不够 | 构建在 GitHub 上做，不占服务器；运行态约 1.3G |
