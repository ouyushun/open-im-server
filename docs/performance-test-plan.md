# OpenIM 单聊性能测试方案

> 目标：在不修改任何服务端代码的前提下，测出当前部署能承载的**单聊在线用户数**、**消息吞吐上限**和**端到端延迟**，并定位瓶颈。

---

## 0. 先明确一件事：现有机器测不了

当前环境：**4 核 / 4 GB / 40 GB**。这台机器上已经跑着：

| 组件 | 内存占用 |
|---|---|
| Kafka（JVM，Xmx1g） | ~1.0 GB |
| MongoDB / Redis / etcd / MinIO | ~0.6 GB |
| OpenIM 12 个进程（api/msggateway/msg-rpc/msgtransfer/push/...） | ~1.0 GB |
| chat 服务 + nginx | ~0.3 GB |
| **剩余可用** | **< 0.5 GB** |

在这个余量下加压，测出来的不是"性能上限"，而是"什么时候 OOM"。而且压测程序本身也要吃 CPU，自己压自己，数据没有意义。

**最低可测配置**：

| 角色 | 配置 | 说明 |
|---|---|---|
| 被测机 | 8 核 / 16 GB | 低于此不建议，Kafka 和 Mongo 会先崩 |
| 压测机 | 4 核 / 8 GB | **必须独立机器**，同内网 |
| 网络 | 同可用区，千兆内网 | 跨公网测出来的是带宽不是性能 |

推荐 16 核 / 32 GB，这样能测出比较真实的拐点。

---

## 1. 测试目标

必须回答的三个问题：

1. **能同时在线多少用户？** —— WebSocket 长连接数上限，以及维持这些连接时的内存/CPU 曲线
2. **单聊消息能跑多少 TPS？** —— 每秒发送并落库的消息数，以及此时的 P99 延迟
3. **什么时候开始劣化？** —— 找到"延迟突然上升 / 错误率突然升高"的拐点，这个点往前留 50% 余量就是安全水位

明确**不在本次范围**内：群聊、音视频通话、文件上传、消息推送（APNs/FCM）、跨机房。

---

## 2. 测试架构

```
┌─────────────┐        HTTP        ┌──────────────┐
│  压测机      │ ─────────────────▶ │  openim-api  │
│             │                    │    :10002    │
│  ① 数据准备  │                    └──────┬───────┘
│  ② 接口压测  │                           │
│  ③ 长连接压测│        WebSocket          ▼
│             │ ─────────────────▶ ┌──────────────┐
└─────────────┘                    │ msg_gateway  │
                                   │    :10001    │
                                   └──────┬───────┘
                                          ▼
                                   msg-rpc → Kafka → msg-transfer → MongoDB
```

三条链路分别对应三种测试手段，**全部从外部发请求，不改服务端一行代码**。

### 2.1 数据准备：官方 stress-test-v2

仓库里已经带了官方压测工具：

```
open-im-server/test/stress-test-v2/main.go
open-im-server/test/stress-test-v2/README.md
```

它的能力（见 `main.go` 顶部注释）：

```go
// 1. Create 100K New Users
// 2. Create 100 100K Groups
// 3. Create 1000 999 Groups
// 4. Send message to 100K Groups every second
// 5. Send message to 999 Groups every minute
```

用的是纯 HTTP 接口：`/user/user_register`、`/friend/import_friend`、`/msg/send_msg`、`/auth/user_token`。

**用途**：批量造用户、建好友关系、发消息压接口层。改 `TestTargetUserList` 就能定向压测，不需要动服务端。

### 2.2 接口层压测

用 stress-test-v2 或 k6 直接打 `/msg/send_msg`。

这条路径会完整走一遍：`openim-api → msg-rpc → Kafka → msg-transfer → MongoDB`，**能测出消息写入管道的吞吐上限**，但不包含 WebSocket 推送开销。

### 2.3 长连接压测（关键，也最难）

⚠️ **不能用 JMeter / k6 直接压 WebSocket**。OpenIM 的 WS 协议不是纯 JSON：

```go
// internal/msggateway/message_handler.go:44
ReqIdentifier int32  `json:"reqIdentifier"`
Token         string `json:"token"`
MsgIncr       string `json:"msgIncr"`
Data          []byte `json:"data"`      // protobuf 序列化后 base64
```

`data` 字段是 protobuf 编码的 `MsgData`，用通用工具构造极其麻烦。

**正确做法**：用 Go 写一个独立的压测程序，基于官方的 `openim-sdk-core`（就是前端 wasm SDK 的 Go 版本）：

```go
// 伪代码，约 100 行
for i := 0; i < connCount; i++ {
    go func(idx int) {
        sdk := openimsdk.New(...)          // 初始化
        sdk.Login(userID[idx], token[idx]) // 登录并建立 WS
        // 记录连接建立耗时
        // 定时发送单聊消息
        // 注册消息回调，计算端到端延迟
    }(i)
}
```

这个程序**不属于项目代码**，是独立的外部测试工具，放在压测机上跑。它是唯一能真实反映"长连接容量"的方式。

如果暂时不想写 Go 程序，退一步的方案：用 `/msg/send_msg` 压接口层，同时观察 `msg_gateway` 的 goroutine 数和内存曲线来**推算**连接容量（每个连接约 2 个 goroutine、10~30 KB 内存）。

---

## 3. 指标定义

### 容量指标

| 指标 | 定义 | 采集方式 |
|---|---|---|
| WS 连接数 | 同时保持的 WebSocket 连接 | 压测端计数 + `go_goroutines` 推算 |
| 登录 QPS | 每秒成功登录数 | 压测端统计 |
| 连接建立耗时 | 从 TCP 建连到登录成功的 P95 | 压测端埋点 |

### 性能指标

| 指标 | 定义 | 目标（参考） |
|---|---|---|
| 消息 TPS | 每秒成功发送并落库的消息数 | 视硬件，8C16G 预计 500~1500 |
| 发送延迟 P50/P95/P99 | 调用发消息接口到返回的耗时 | P99 < 500 ms |
| 端到端延迟 | A 发出 → B 收到推送的时间差 | P99 < 1 s |
| 错误率 | 非 0 errCode / 总请求数 | < 0.1% |

### 质量指标（容易被忽略，但最重要）

| 指标 | 检测方法 |
|---|---|
| 消息丢失 | 收到方按 seq 排序后检查连续性，缺号即丢失 |
| 消息重复 | 按 `clientMsgID` 去重后对比总数 |
| 消息乱序 | 检查接收顺序与 seq 单调性 |

**没有这三项，压测报告等于没写**——TPS 再高，丢消息就是不可用。

### 资源指标

| 组件 | 关键指标 |
|---|---|
| openim-api / msggateway / msg-rpc | CPU、RSS、`go_goroutines`、GC 暂停时间 |
| MongoDB | 写入延迟、连接数、锁等待 |
| Kafka | 消费 lag（积压是第一个暴露的瓶颈） |
| 整机 | CPU、内存、网络、磁盘 IO |

Prometheus 采集已经配好了（`config/prometheus.yml`），走服务发现：

```
http://127.0.0.1:10002/prometheus_discovery/api
http://127.0.0.1:10002/prometheus_discovery/msg_gateway
http://127.0.0.1:10002/prometheus_discovery/msg_transfer
```

启动：`docker compose --profile m up -d`，Grafana 在 13000 端口。

---

## 4. 测试数据准备

| 项目 | 数量 | 说明 |
|---|---|---|
| 测试用户 | 按目标连接数 × 1.2 | 留 20% 余量，避免登录失败拖累统计 |
| 好友关系 | 每用户 1~2 个好友 | 单聊不一定要求好友，但贴近真实场景 |
| 预置会话 | 每对用户 1 个 | 避免首次发消息时的冷启动开销影响数据 |

用户 ID 建议用有规律的编号（如 `perf_000001`），方便事后按 ID 定位问题。

**注意**：`chat` 服务配置了万能验证码 `code.superCode: "666666"`（`chat/config/chat-rpc-chat.yml`），批量注册时传 `verifyCode: "666666"` 即可，不需要真实短信。

---

## 5. 五轮执行

### P0 基线（10 分钟）

单用户、单消息，跑通全链路。确认：

- 登录 → 发消息 → 对方收到 → 落库，四步都正常
- 延迟是个位数毫秒
- 监控能看到数据

**这一轮不测性能，只验证测试环境本身是对的。** 跳过这步，后面所有数据都不可信。

### P1 登录压测（30 分钟）

只登录、不发消息，阶梯加：100 → 500 → 1000 → 2000 → 5000 并发登录。

观察：
- 登录成功率（低于 99% 即到此为止）
- 登录耗时 P95
- MongoDB 连接数是否打满

产出：**登录接口的 QPS 上限**。

### P2 长连接爬坡（1 小时）

建立 WS 连接后保持在线，不主动发消息（只接收心跳）。

阶梯：1k → 3k → 5k → 10k → 20k 连接。

每档稳定 5 分钟，记录：
- 内存增长曲线（**这是最关键的**，每连接多少 KB 可以直接算出来）
- goroutine 数
- CPU 使用率
- 有没有连接被服务端踢掉（`websocketMaxConnNum` 默认 100000，理论上够）

产出：**单机连接容量 + 每连接内存成本**。

### P3 消息吞吐爬坡（2 小时）

固定连接数（取 P2 结果的 50%），逐步提高发消息频率：

100 → 300 → 500 → 1000 → 2000 TPS。

每档稳定 5 分钟，重点看：
- Kafka 消费 lag 是否持续增长（**这是消息管道的真实瓶颈**）
- MongoDB 写入延迟
- 端到端延迟 P99
- 丢消息 / 重复 / 乱序

产出：**TPS 拐点**。lag 开始单调上升的那个 TPS，就是系统的实际上限。

### P4 混合稳定性（8 小时以上）

模拟真实场景：80% 用户在线但不发消息，20% 用户随机发消息（泊松分布），TPS 控制在 P3 拐点的 70%。

跑 8 小时，重点看：
- 内存是否持续增长（内存泄漏）
- 连接是否稳定（有没有逐渐掉线）
- 延迟是否随时间劣化（GC 压力累积）

**这一轮最能暴露真问题**，短时间压测看不到的泄漏、句柄耗尽都会在这里现形。

### P5 破坏性测试（可选，2 小时）

- kill 一个 msg-rpc → 观察重连和消息补偿
- MongoDB 主节点短暂不可用 → 观察消息是否堆积后恢复
- Kafka 重启 → 观察 lag 恢复时间

这轮不是测"能扛多少"，是测"挂了之后多久恢复"。

---

## 6. 瓶颈预判

按经验，这套架构的瓶颈出现顺序大概是：

| 顺序 | 瓶颈点 | 征兆 | 对策 |
|---|---|---|---|
| 1 | **内存** | OOM Killer 杀进程 | 加内存，或减少 Kafka 堆 |
| 2 | **Kafka 分区数** | 消费 lag 持续上涨 | 增加 topic 分区数 |
| 3 | **MongoDB 写入** | 写延迟升高、连接数打满 | 加索引、分片、调写关注 |
| 4 | **msg-rpc 的 goroutine 调度** | CPU 打满但 TPS 不涨 | 多实例 + 服务发现 |
| 5 | **网络带宽** | 延迟整体抬高 | 内网千兆起步 |

**最需要注意的是 Kafka 分区数**。默认单 topic 分区少，消费者并发上不去，很容易在 TPS 几百时就卡住。压测前先确认：

```bash
docker exec -it kafka kafka-topics.sh \
  --bootstrap-server localhost:9092 --describe --topic latestMsgToRedis
```

分区数直接决定消息管道的并行度上限。

---

## 7. 结果报告模板

```
测试环境：X 核 / X GB，Kafka 分区 N，MongoDB 单节点/副本集
测试时间：YYYY-MM-DD HH:MM ~ HH:MM
客户端：Go SDK vX.X，N 台压测机

【容量结论】
- 最大稳定连接数：X,XXX（此时内存 XX%，CPU XX%）
- 每连接内存成本：XX KB
- 登录 QPS 上限：XXX/s

【吞吐结论】
- 单聊消息 TPS 上限：X,XXX/s（P99 延迟 XXX ms）
- 端到端延迟：P50 XX ms / P95 XXX ms / P99 XXX ms
- 消息丢失率：0 / 重复率：0 / 乱序率：0

【瓶颈】
1. 第 1 瓶颈：XXX，出现在 TPS=XXX
2. 第 2 瓶颈：XXX

【安全水位建议】
按拐点 50% 计算，建议单机承载 X,XXX 在线用户、XXX TPS。
超过此水位需要水平扩展 XXX 组件。
```

---

## 8. 执行清单

```bash
# 1. 准备环境（被测机 + 独立压测机）
# 2. 启动监控
cd /root/code/im/open-im-server
docker compose --profile m up -d
# Grafana: http://<ip>:13000

# 3. 确认 Kafka 分区数
docker exec -it kafka kafka-topics.sh --bootstrap-server localhost:9092 --list
docker exec -it kafka kafka-topics.sh --bootstrap-server localhost:9092 \
  --describe --topic latestMsgToRedis

# 4. 造数据（在压测机上）
cd /root/code/im/open-im-server
go build -o /tmp/stress-test-v2 test/stress-test-v2/main.go
# 改 TestTargetUserList 后执行
/tmp/stress-test-v2 -c config/

# 5. P0 基线 → P1 登录 → P2 连接 → P3 吞吐 → P4 稳定性
# 6. 每轮结束导出监控截图 + 压测端统计
```

---

## 9. 三条纪律

1. **压测机必须独立。** 同机压测，测的是"压测程序和服务抢 CPU 的能力"。
2. **每轮只改一个变量。** 同时改连接数和消息频率，出了拐点不知道是谁造成的。
3. **必须校验消息完整性。** 只看 TPS 不看丢包，等于自欺欺人。

---

## 附：为什么不用 JMeter / Locust

| 工具 | 能压 HTTP | 能压 OpenIM 的 WS |
|---|---|---|
| JMeter | ✅ | ❌ 协议是 protobuf，插件搞不定 |
| k6 | ✅ | ❌ 同上 |
| Locust | ✅ | ❌ 同上 |
| **Go + openim-sdk-core** | ✅ | ✅ 官方 SDK，协议天然兼容 |

HTTP 部分用哪个都行，WS 部分只有 SDK 一条路。
