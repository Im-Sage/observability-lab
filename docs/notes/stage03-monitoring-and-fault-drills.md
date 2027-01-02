# Stage 3｜监控验证与故障演练实验记录

2027-01-02 · GitHub Codespaces（4C16G Azure Linux VM）· `kind v0.27.0`（Kubernetes `v1.32.2`）· 命名空间 `cloudtask-dev` / `monitoring` · 压测脚本：[`cloudtask-go/benchmarks/task-read.js`](https://github.com/Im-Sage/cloudtask-go/blob/main/benchmarks/task-read.js)。

*(注：Prometheus 快照与 JSON 日志保留 UTC 时间戳；Grafana 截图横轴为浏览器本地北京时间 `UTC+8`。)*

**验收结果**：三个端到端观测与故障演练实验全部通过并已恢复健康基线（`cloudtask-api` `3/3 Ready`、`redis` `1/1`、`postgres` `1/1`、`GET /tasks/1` 返回 `200`）。
- **实验 A（热点合并与限流告警）**：300 次冷 Key 并发击穿仅产生 **`8`** 次 PostgreSQL 主键索引扫描（削减 **`97.3%`**）；连续 9 轮随机穿透精准触发 **`2,606`** 次 HTTP `429`（单轮放行稳定在 `310 ~ 312`），`CloudTaskOriginRateLimitHigh` 按预期走完 **`inactive -> pending -> firing -> inactive`** 完整生命周期。
- **实验 B（Redis 故障与有损降级）**：`deployment/redis` 缩容至 `0` 后，`Cache Hit Ratio` 从 `100%` 断崖跌落至 `0%`、`cache error` 升至 `9.78 ops/s`、`P99` 飙升至 `497 ms` 并触发 `CloudTaskHighP99Latency` 进入 **`pending`**；期间 `/readyz` 保持 `200`（`3/3 Ready`），业务 100% 返回 `200`，且因 leader 超时变慢叠加 `singleflight` 合并 **`78.40%`**，单热 Key 高并发未触发 `429` 误杀。Redis 恢复后吞吐从 `75 req/s` 立即反弹至 `4,929 req/s`（约 `66×`），命中率回到 `98.99% ~ 100%`。
- **实验 C（PostgreSQL 故障与探针摘流）**：`statefulset/postgres` 缩容至 `0` 后，直连 Pod `/readyz` 在 **`+0s`** 返回 `503`，**`+15s`** 完成全部 3 副本摘流（`EndpointSlice ready endpoints=0`），**`+28s`** 告警进入 `pending`，**`+146s`**（`for: 2m`）进入 **`firing`**；故障期间 `/healthz` 始终 `200`、容器重启增量为 **`0`**、Pod SD 在线抓取目标数保持 **`3`**。PG 恢复后 **`+10s`** 回到 `3/3 Ready`，**`+31s`** 告警自动恢复 `inactive`。

> **关联资产**
> - 一键实验脚本：[lib-experiment.sh](../../scripts/lib-experiment.sh)、[exp-a-hotspot-ratelimit.sh](../../scripts/exp-a-hotspot-ratelimit.sh)、[exp-b-redis-outage.sh](../../scripts/exp-b-redis-outage.sh)、[exp-c-postgres-outage.sh](../../scripts/exp-c-postgres-outage.sh)
> - 告警规则与单测：[03-prometheus-rules.yaml](../../k8s/monitoring/03-prometheus-rules.yaml)、[alerting_rules_test.yml](../../k8s/monitoring/tests/alerting_rules_test.yml)
> - Grafana 面板与采集配置：[cloudtask-overview.json](../../grafana/dashboards/cloudtask-overview.json)、[02-prometheus-config.yaml](../../k8s/monitoring/02-prometheus-config.yaml)
> - `cloudtask-go` 部署与指标清单：`deploy/k8s/base/04-statefulset.yaml`、`05-redis-deployment.yaml`、`10-app-deployment.yaml`、`internal/metrics/metrics.go`、`internal/service/task_service.go`、`internal/handler/readyz_handler.go`

---

## 1. 环境基线与多副本理论换算

### 1.1 实测实验环境

| 项目 | 实测值 |
| --- | --- |
| 环境与规格 | GitHub Codespaces 4C16G（Kernel `6.8.0-1073-azure`，Debian GNU/Linux 12 bookworm 节点容器） |
| 集群与运行时 | `kind v0.27.0`（`go1.23.6 linux/amd64`），单节点 `cloudtask-dev-control-plane`（`172.18.0.2`），Kubernetes **`v1.32.2`**，`containerd://2.0.2` |
| `cloudtask-api` 镜像 | `cloudtask-api:local`（`sha256:1b563178287e...`，含 `/metrics`） |
| `cloudtask-api` 副本数 | `3`（`Ready 3/3`；实验 C 直连抽样 Pod：`cloudtask-api-585c4444c5-75x87`） |
| Prometheus / Grafana / ksm | `v3.13.7` / `11.6.0` / `v2.15.0` |
| 抓取 / 规则评估周期 | `scrape_interval: 15s` / `evaluation_interval: 15s` |
| `k6` 执行方式 | Docker `grafana/k6:0.54.0`（`--network host`） |
| 测试种子任务 `TASK_ID` | `1` |

### 1.2 K8s 多副本（3 Replicas）与单机实验的关键差异

在 `cloudtask-go` 源码中，并发保护组件均为**进程内状态**（未做跨 Pod 分布式协同）：

| 机制 | 单实例配置（源码） | `replicas: 3` 集群理论表现 | 对实验设计的影响 |
| --- | --- | --- | --- |
| 回源令牌桶 `limiter` | `rate.NewLimiter(rate.Limit(10), 5)` | 稳态放行上限 **`~30 req/s`**（突发 `~15`） | 实验 A 的 `RATE=50` 在单机是 `5x` 限流，在 3 副本下余量偏小；脚本默认用 **`RATE=60`**（约 `2x` 集群上限）以稳定产生 `~30 req/s` 的 `429` |
| `singleflight.Group` | 按 `task:<id>` 合并 | `cold` 突波最多产生 **`1 ~ 3` 次** leader 回源 | `VUS=100` 时每波 PG `idx_scan` 增加 `1 ~ 3`；晚到达请求还会直接命中快速回填的 Redis |
| 回源并发信号量 `slots` | `make(chan struct{}, 10)` | 集群最大并发槽位 **`30`** | 监控 `max_over_time(...[1m])` 观察峰值 |
| 空值缓存随机 TTL | `base=10s + [0, 60s)` | 多副本共享 Redis `cloudtask:task:<id>:v2` | `limit` 多轮压测必须每轮递增 `START_ID`（脚本按 `+100000` 步进） |
| 探针依赖边界 | `/readyz` 仅 `Ping` PostgreSQL（1s 超时）；`/healthz` 恒返 `200` | Redis 故障不影响 Ready；PG 故障摘流但 `RESTARTS=0` | 实验 B 与实验 C 形成强对比（软依赖降级 vs 硬依赖摘流） |
| 告警防抖周期 | `CloudTaskOriginRateLimitHigh`：`[1m]` 窗口 + `for: 1m` | 单次 `10s` `limit` 仅进入 `pending` | 实验 A 默认连续执行 **`9` 轮 `10s`（~90s+）** 以跨过 `for: 1m` 触发 `firing`；`--quick` 仅跑 1 轮演示防抖 |

---

## 2. 核心 PromQL 查询字典与函数逐条精讲

本节汇总实验 A / B / C 及 Grafana 看板 `cloudtask-overview` 使用的核心 PromQL。所有表达式均已通过 `promtool check rules` 静态语法校验。

### 2.1 PromQL 查询清单

#### 实验 A（热点合并与限流告警）

| 编号 | 观测目标 | PromQL 查询语句 |
| --- | --- | --- |
| `A-Q1` | 令牌桶回源限流拒绝速率（告警同款） | `sum(rate(cloudtask_rate_limit_rejected_total{job="cloudtask-api", resource="task_read_origin"}[1m]))` |
| `A-Q2` | HTTP `429` 响应速率（端到端核对） | `sum(rate(cloudtask_http_requests_total{job="cloudtask-api", status="429"}[1m]))` |
| `A-Q3` | `singleflight` 合并率（%） | `100 * sum(rate(cloudtask_singleflight_calls_total{job="cloudtask-api", result="shared"}[1m])) / clamp_min(sum(rate(cloudtask_singleflight_calls_total{job="cloudtask-api"}[1m])), 1e-9)` |
| `A-Q4` | 突发 `cold` 波次 leader / shared 增量 | `sum by (result) (increase(cloudtask_singleflight_calls_total{job="cloudtask-api"}[2m]))` |
| `A-Q5` | 全局 HTTP P99 延迟（秒，乘 `1000` 得毫秒） | `histogram_quantile(0.99, sum by (le) (rate(cloudtask_http_request_duration_seconds_bucket{job="cloudtask-api"}[2m])))` |
| `A-Q6` | 按路由与状态码拆分的非 `2xx` 占比（%） | `100 * sum by (status) (rate(cloudtask_http_requests_total{job="cloudtask-api", status!~"2.."}[1m])) / ignoring(status) group_left clamp_min(sum(rate(cloudtask_http_requests_total{job="cloudtask-api"}[1m])), 1e-9)` |

#### 实验 B（Redis 故障与有损降级）

| 编号 | 观测目标 | PromQL 查询语句 |
| --- | --- | --- |
| `B-Q1` | 缓存综合命中率（含空值缓存，%） | `100 * sum(rate(cloudtask_cache_requests_total{job="cloudtask-api", result=~"hit|negative_hit"}[1m])) / clamp_min(sum(rate(cloudtask_cache_requests_total{job="cloudtask-api"}[1m])), 1e-9)` |
| `B-Q2` | 缓存读取结果分布（`hit` / `miss` / `negative_hit` / `error`） | `sum by (result) (rate(cloudtask_cache_requests_total{job="cloudtask-api"}[1m]))` |
| `B-Q3` | 缓存回填异常速率（`BeginFill` / `FinishFill`） | `sum by (result) (rate(cloudtask_cache_fill_total{job="cloudtask-api"}[1m]))` |
| `B-Q4` | 回源并发槽位 1m 峰值（Gauge） | `sum(max_over_time(cloudtask_db_load_slots_in_use{job="cloudtask-api"}[1m]))` |

#### 实验 C（PostgreSQL 故障、探针摘流与可用性告警）

| 编号 | 观测目标 | PromQL 查询语句 |
| --- | --- | --- |
| `C-Q1` | Deployment 就绪副本比例（告警同款） | `sum by (namespace, deployment) (kube_deployment_status_replicas_ready{namespace="cloudtask-dev", deployment="cloudtask-api"}) / (sum by (namespace, deployment) (kube_deployment_spec_replicas{namespace="cloudtask-dev", deployment="cloudtask-api"}) > 0)` |
| `C-Q2` | 10m 内 API 容器重启次数 | `sum by (pod, container) (increase(kube_pod_container_status_restarts_total{namespace="cloudtask-dev", pod=~"cloudtask-api-.*"}[10m]))` |
| `C-Q3` | Prometheus Pod SD 在线抓取目标数 | `count(up{job="cloudtask-api"} == 1)` |
| `C-Q4` | 当前处于 `pending` / `firing` 的告警状态 | `ALERTS{service="cloudtask-api"}` |

### 2.2 每个 PromQL 函数与操作符逐条解析

| 函数 / 操作符 | 作用与计算原理 | 为什么在本实验中这样用（易错点） |
| --- | --- | --- |
| `rate(v[d])` | 对 **Counter（单调递增计数器）** 在区间向量 `[d]` 内计算**每秒平均增长速率**，会自动识别进程重启导致的 Counter 归零（reset）并做区间首尾外推。 | 当前 `scrape_interval: 15s`，`[1m]` 至少包含 `4` 个样本，满足 `rate()` 至少需要 2 个样本的要求；**严禁**对 `cloudtask_db_load_slots_in_use` 等 Gauge 使用 `rate()`。 |
| `increase(v[d])` | 计算 Counter 在 `[d]` 时间窗口内的**总增量**，底层等价于 `rate(v[d]) * d`（秒），同样处理归零并外推。 | 在实验 A 的 `cold` 波次（仅持续几十毫秒）和实验 C 的重启次数统计中，增量比每秒速率更直观；注意因外推特性，短窗口偶尔会出现小数（如 `leader=9.95, shared=54.73`）。 |
| `sum(...)` / `sum by (labels) (...)` | 将多条时间序列按值求和。不带 `by` 时聚合为单条标量；带 `by (...)` 时仅保留括号内列出的维度标签。 | `cloudtask-api` 有 `3` 个 Pod，Prometheus 会附带不同的 `pod` / `instance` 标签；用 `sum` 汇总全局流量，用 `sum by (status)` 或 `sum by (result)` 保留状态码或缓存结果维度。 |
| `histogram_quantile(φ, b)` | 对 **Histogram（直方图）** 的累积桶 `_bucket` 沿标签 `le`（less than or equal）做**线性插值**，估算第 `φ` 分位数（如 `0.99` 即 P99）。 | 必须先执行 `rate(..._bucket[2m])` 再 `sum by (le, ...)` 合并 3 个副本的桶分布，最后再算分位数。**切忌**先单 Pod 算 P99 再求平均（数学错误）。桶边界由 `HTTPDurationBuckets` 定义（`0.5ms ~ 3s`），若 P99 落入 `(0.25s, 0.50s]` 桶内（见实验 B），线性插值会逼近 `0.497s`。 |
| `clamp_min(v, min)` | 将输入向量中小于 `min` 的值钳位到 `min`（此处取 `1e-9`）。 | 作分母防除零保护：当没有流量（分母为 `0`）时，避免产出 `NaN` 导致 Grafana 曲线断线或误判。 |
| `ignoring(status) group_left` | **多对一向量匹配**：除法左侧含 `status` 标签，右侧是去掉 `status` 后的总 QPS；`ignoring(status)` 忽略标签差异完成配对，`group_left` 允许左侧多条序列（如 `404`、`429`、`500`）同时除以右侧那一条总 QPS。 | 若直接写 `/` 而不加匹配修饰符，Prometheus 会因标签集不一致返回空向量 `[]`。 |
| `max_over_time(v[d])` | 返回 **Gauge（仪表盘指标）** 在区间窗口 `[d]` 内出现过的最大值。 | `cloudtask_db_load_slots_in_use` 是瞬时并发槽位 Gauge，一次突发查库持续仅数毫秒，15s 抓取时用瞬时值可能错过，配合 `[1m]` 窗口的 `max_over_time` 更适合捕捉峰值。 |
| `count(...)` | 统计满足条件的瞬时向量时间序列条数。 | 在实验 C 中 `count(up{job="cloudtask-api"} == 1)` 用于确认即使 Pod 被摘流为 `NotReady`，Prometheus 仍通过 Pod SD 直接采集全部 `3` 个 Pod IP。 |
| 标签匹配符 `=`、`!=`、`=~`、`!~` | `=` 精确相等；`!=` 不等；`=~` 正则完全匹配；`!~` 正则不匹配。 | 如 `result=~"hit|negative_hit"` 将真实任务命中和空值缓存命中合并为有效缓存命中；`status!~"2.."` 筛出所有非 `2xx` 响应。 |
| 过滤比较 `> 0`、`< 1` | 对向量值做布尔过滤，保留满足条件的序列并丢弃不满足的序列。 | 在 `C-Q1` 中 `(spec_replicas > 0)` 防止人为将 API 副本缩容至 `0` 时出现 `0/0` 误告警；在 `C-Q3` 中 `up == 1` 只统计健康抓取的目标。 |
| `ALERTS{...}` | Prometheus 内置的**合成告警序列**，每当规则进入 `pending` 或 `firing` 时自动生成，附带 `alertname`、`alertstate` 与规则标签。 | 可直接用 Graph 模式查看实验期间 `pending -> firing -> 消失` 的阶梯时间线，比人工刷新 Alerts 页面更方便截图留证。 |

---

## 3. 实验 A：热点合并与随机穿透限流观测（`warm` / `cold` / `limit`）

### 3.1 复现命令

```bash
cd observability-lab

# 本次实测执行命令（约 4 分钟）：A1 基线 -> A2 三波 cold 击穿 -> A3 9×10s limit 触发 firing -> 等待恢复
./scripts/exp-a-hotspot-ratelimit.sh --wait-resolve

# （可选）快速防抖验证：A3 仅执行 1 轮 10s limit，验证只进入 pending 而不误触发 firing
./scripts/exp-a-hotspot-ratelimit.sh --quick
```

### 3.2 实测数据记录

#### 表 A-1：k6 客户端压测摘要

| 阶段 | 模式与参数 | 总请求数 | `status_200` | `status_404` | `status_429` | `avg` | `p(95)` | `p(99)` | `max` | PG `idx_scan` 增量 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `A1` 基线 | `warm`, `VUS=50`, `5s` | `31,342` *(31,341 iters, 6,259/s)* | `31,341` | `0` | `0` | `7.58 ms` | `18.14 ms` | `28.08 ms` | `60.06 ms` | `0` |
| `A2` 击穿 | `cold`, `VUS=100`, `3波` *(波次中位)* | `300` | `300` | `0` | `0` | `11.34 ms` *(15.05 / 11.34 / 10.37)* | `21.24 ms` | `21.69 ms` *(21.69 / 25.21 / 19.99)* | `23.73 ms` | **`8`** *(3 → 11)* |
| `A3` 持续 | `limit`, `RATE=60`, `9×10s` *(累计 / 中位)* | `5,405` *(600~601/轮)* | `0` | **`2,799`** *(51.8%, 310~312/轮)* | **`2,606`** *(48.2%, 288~291/轮)* | `1.10 ms` | `1.57 ms` | `2.27 ms` | `4.07 ms` *(极值 8.34ms)* | — |

#### 表 A-2：Prometheus 服务端指标快照

| 阶段 | 时间 (UTC) | Total QPS | HTTP 429 QPS | Origin RL 429 | P99 (2m) | Cache Hit % | Cache Err | SF Merge % | Max DB Slots | Ready | Alerts |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `A1-warm-baseline` | `2027-01-02T12:24:27Z` | `581.21` | `0.00` | `0.00` | `16.03 ms` | `100.00%` | `0.00` | `0.00%` | `0.00` | `3.00` | RL:`inactive` / Ready:`inactive` |
| `A2-cold-singleflight` | `2027-01-02T12:24:57Z` | `245.91` | `0.00` | `0.00` | `15.94 ms` | `99.52%` | `0.00` | **`84.57%`** *(leader=9.95, shared=54.73)* | `0.00` | `3.00` | RL:`inactive` / Ready:`inactive` |
| `A3-limit-ratelimit` | `2027-01-02T12:26:42Z` | `51.22` | **`24.24`** | **`24.24`** | `2.39 ms` | `0.00%` | `0.00` | `0.00%` | `0.00` | `3.00` | RL:`firing` / Ready:`inactive` |
| `A4-post-recovery` | `2027-01-02T12:27:52Z` | `0.00` | `0.00` | `0.00` | `2.39 ms` | `0.00%` | `0.00` | `0.00%` | `0.00` | `3.00` | RL:`inactive` / Ready:`inactive` |

#### 表 A-3：告警生命周期核验（`CloudTaskOriginRateLimitHigh`）

| 测试场景 | 规则阈值与 `for` | 实测状态流转 | 开始施压 (UTC) | 首次 `pending` (UTC) | 首次 `firing` (UTC) | 恢复 `inactive` (UTC) |
| --- | --- | --- | --- | --- | --- | --- |
| 连续 `9×10s`（`BASE_START_ID=1463300000`） | `rate([1m]) > 1`, `for: 1m` | **通过**：`inactive → pending → firing → inactive` | `12:24:57Z` *(第 1 轮末 `inactive`)* | `12:25:21Z` *(第 2 轮末, `+24s`；持续第 3~6 轮)* | **`12:26:19Z`** *(第 7 轮末, 距 `pending` `+58s` / 距起点 `+82s`；UI 值 `24.58 req/s`)* | **`12:27:52Z`** *(停压 `12:26:42Z` 后 `+70s`)* |
| 单轮 `10s` 防抖（`--quick` 未现场重跑） | `rate([1m]) > 1`, `for: 1m` | 已由 [alerting_rules_test.yml](../../k8s/monitoring/tests/alerting_rules_test.yml) 单元测试覆盖通过 | — | — | 无（防抖拦截） | — |

### 3.3 核心发现分析

1. **`[1m]` 窗口平滑与客户端/服务端 P99 差异**：A1 中 `k6` 仅跑 `5s`（`6,259 req/s`），但 Prometheus `rate(...[1m])` 将 `31,342` 次请求摊平在 `60s` 窗口内，显示 `581.21 req/s`（Grafana 峰值 `619 req/s`）；服务端 `P99`（`16.03 ms`）低于客户端（`28.08 ms`），差额来自宿主机回环 → `kind` NodePort → `kube-proxy` 网络链路及直方图桶内插值。
2. **`Redis 快速回填 + singleflight` 双防线协同**：300 次冷击穿请求 100% 返回 `200`，PostgreSQL `idx_scan` 仅从 `3` 增至 `11`（增量 **`8`**，削减 **`97.3%`**）。Prometheus 记录到 `[2m]` 窗口内 `leader=9.95, shared=54.73`（合并率 **`84.57%`**），而非 `97%`：原因是 `k6` 100 并发新建 TCP 连接耗散约 `16 ~ 24ms`（`http_req_connecting max`），早期 `~65` 个未命中请求进入 `singleflight`，稍晚建连的请求直接命中了先期 `leader` 已回填好的 Redis 缓存。
3. **3 副本令牌桶精度与 `Fail-fast` 降延迟**：每轮 `10s` 理论允许上限为 `3 × (5 + 10 × 9.9) ≈ 312` 次，9 轮实测放行数均锁死在 **`310 ~ 312`**；`HTTP 429 QPS`（`24.24`）与 Service 层 `Origin RL 429`（`24.24`）小数点后两位完全对齐；因每轮起停 `docker run grafana/k6` 容器与查告警额外耗时约 `1.6s`，实际发送速率由 `60 req/s` 摊薄至 `51.22 req/s`（Grafana `HTTP 429` 峰值 `24.9 req/s`、`HTTP 404` 峰值 `27.0 req/s`）。因近半数请求在内存被快速拒绝，`P99` 从 `16.03 ms` 骤降至 **`2.39 ms`**，且 `DB Load Slots` 始终为 `0.00`；停压后 `A4` 阶段 `QPS=0` 但 `P99(2m)` 仍保持 `2.39 ms`，体现了 `[2m]` 与 `[1m]` 查询窗口滑出速度的差异。

### 3.4 监控截图

![实验 A Grafana 看板总览（20:24:09 ~ 20:28:01）](../images/stage03-exp-a-grafana-overview.png)

*(上图可见 `20:24:15 ~ 20:25:00` A1 热读尖峰 `619 req/s`、`20:25:00 ~ 20:25:30` A2 右下角黄色 `singleflight shared` 脉冲 `1.02 ops/s`、`20:25:30 ~ 20:27:15` A3 `HTTP 404 %`（`~52%`）与 `HTTP 429 %`（`~48%`）稳定平台及 `P99` 跌至 `2.3 ms`，且 `cache error` 全程为 `0`。)*

![实验 A CloudTaskOriginRateLimitHigh 告警 FIRING](../images/stage03-exp-a-alert-firing.png)

*(上图展示了 `CloudTaskOriginRateLimitHigh` 进入 `FIRING (1)` 状态，实时值 `24.58 req/s`，附带完整标签与 runbook。)*

---

## 4. 实验 B：依赖故障观测 — Redis 不可用与有损降级

### 4.1 复现命令

```bash
cd observability-lab

# 一键演练（退出时自动恢复 deployment/redis 至 1 副本；2>&1 同时捕获脚本 stderr 日志）
./scripts/exp-b-redis-outage.sh 2>&1 | tee exp-b.log

# 故障期间抓取 API 降级警告日志
kubectl -n cloudtask-dev logs -l app=cloudtask-api --tail=30 | grep -E '缓存|Redis'
```

### 4.2 实测数据记录

#### 表 B-1：各阶段 Prometheus 与 k6 指标对比

| 阶段 | 时间 (UTC) | k6 吞吐 / 延迟（`avg` / `p99` / `max`） | Ready 副本 | Total QPS (1m) | HTTP 429 QPS | P99 (2m) | Cache Hit % | Cache Err (`ops/s`) | SF Merge % | Alerts |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `B1-redis-healthy-baseline` | `2027-01-02T13:03:24Z` | `27,311` reqs (`5,456/s`, `100% 200`), `3.38 / 12.20 / 30.45 ms` | `3.00` | `606.93` | `0.00` | `7.52 ms` | **`100.00%`** | `0.00` | `0.00%` | 全部 `inactive` |
| `B2a-redis-down-steady` | `2027-01-02T13:05:32Z` | Redis `EndpointSlice redis-wk7mw` 为 `<unset>` | **`3.00`** | `2.33` | `0.00` | **`497.07 ms`** | **`0.00%`** | **`2.33`** | `0.00%` | `P99:pending`, `RL:inactive`, `Ready:inactive` |
| `B2b-redis-down-burst-429` | `2027-01-02T13:05:56Z` | `410` reqs (`74.87/s`, `-98.6%`, `100% 200`, `429=0`), `251.12 / 290.26 / 292.64 ms` | **`3.00`** | `9.78` | **`0.00`** | **`496.23 ms`** | **`0.00%`** | **`9.78`** | **`78.40%`** | `P99:pending`, `RL:inactive`, `Ready:inactive` |
| `B3-redis-recovered` | `2027-01-02T13:06:26Z` | `26,125` reqs (`4,929/s`, `66×` 反弹, `100% 200`), `3.59 / 19.18 / 297.36 ms` | `3.00` | `586.02` | `0.00` | `303.99 ms` *(2m 窗尾)* | **`98.99%`** | `5.91` *(1m 窗尾)* | `84.21%` | `P99:pending`, `RL:inactive`, `Ready:inactive` |

*(注：本次执行使用了 `| tee exp-b.log` 仅捕获 `stdout`，因此脚本输出到 `stderr` 的 `B2-a` PG `idx_scan` 增量与 `curl /readyz` 行未落盘；Grafana 截图与 `B2-b` 全部 `100% HTTP 200` 均已印证 Redis 故障期服务保持 `3/3 Ready` 有损降级。)*

#### API 降级警告日志原文摘录（完整 3 步 `100ms` 超时链路）

```json
{"time":"2027-01-02T13:05:37.013615594Z","level":"WARN","msg":"读取任务缓存失败","component":"service","task_id":1,"error":"context deadline exceeded"}
{"time":"2027-01-02T13:05:37.103901538Z","level":"WARN","msg":"二次读取任务缓存失败","component":"service","task_id":1,"error":"dial tcp 10.96.219.144:6379: connect: connection refused"}
{"time":"2027-01-02T13:05:37.204653566Z","level":"WARN","msg":"领取缓存回填令牌失败","component":"service","task_id":1,"error":"context deadline exceeded"}
```

### 4.3 核心发现分析

1. **软依赖降级边界成立**：Redis `EndpointSlice`（`redis-wk7mw`）清空后，`Ready Replicas` 全程保持绿色 **`3`**，`B2-a` 与 `B2-b` 全部返回 `HTTP 200`（零 `5xx`）；恢复后无须重启 API Pod 即自动恢复缓存命中率与 `4,929 req/s` 吞吐。
2. **`3 × 100ms` 超时叠加与直方图 P99 桶插值现象**：如上方日志时间戳所示，单次回源连续经历“一次读缓存 → 二次读缓存 → 领取回填令牌”三段 Redis 调用（各自 `100ms` 超时或拒连），叠加耗时恰好对应 `k6` 的 **`avg = 251.12ms`、`p(99) = 290.26ms`**。而在 Prometheus 中，由于 `HTTPDurationBuckets` 在 `250ms` 之后的下一个桶上界是 **`500ms`**，大量请求落入 `(0.25s, 0.50s]` 桶后，线性插值估算的 `P99` 被放大到 **`496 ~ 497 ms`**，并准确触发了 `CloudTaskHighP99Latency`（`> 250ms`, `for: 2m`）进入 **`pending`**（因故障时长短于 `2m` 未误升 `firing`）。
3. **意外收获：为什么 `B2-b` 高并发下 `HTTP 429 = 0`？**  
   脚本原本预期 `B2-b`（`MODE=warm`, `VUS=20`, `ID=1`）会击穿触发 `429`，但实测 **`409/409` 全部 `200`**！对照 Grafana 右下角曲线就一目了然：因为每次 `singleflight leader` 被 Redis 超时拖慢到 `~250ms`，这 `250ms` 内涌入的其余请求**全部合并进了同一个 `singleflight` 调用**（`shared` 峰值 `7.70 ops/s`、`leader` 峰值 `2.93 ops/s`，合并率 **`78.40%`**），使实际回源率远低于 3 副本 `30 req/s` 的令牌桶上限——证明即使缓存层彻底失效，`singleflight` 仍能有效吸收单热 Key 并发而不发生误限流。*(顺带一提：Grafana 在 `21:04:30` 捕捉到了 `DB Load Slots = 1` 的瞬时并发峰值。)*
4. **为什么 `B2-a` 的 `Total QPS` 仅 `2.33 req/s`**：脚本中的稳态流量采用串行 `curl` 循环，单次请求受上述 `~300ms` Redis 超时限制，天然把发送上限压制在了 `~3 req/s` 左右，正好放大暴露了 Redis 无熔断/无快速失败机制时对请求延迟的拖拽效应。

### 4.4 监控截图

![实验 B Redis 故障降级 Grafana 曲线（21:02:32 ~ 21:07:24）](../images/stage03-exp-b-redis-degrade-grafana.png)

*(上图左下角呈现标准“深 U 型”缓存曲线：`Hit Ratio` 从 `100%`（B1 `607 ops/s`）跌至 `0%`（B2，`cache error` 最高 `9.58 ops/s`），恢复后拉回 `100%`；右上角 `P50 / P95 / P99` 飙至 `356 / 486 / 497 ms`；中下角 `21:04:30` 捕捉到 `DB Load Slots = 1`；右下角 `singleflight shared` 飙至 `7.70 ops/s`；全程左上角 `Ready Replicas` 稳稳保持绿色 `3`。)*

---

## 5. 实验 C：依赖故障观测 — PostgreSQL 不可用与 `/readyz` 告警响应

### 5.1 复现命令

```bash
cd observability-lab

# 本次实测执行命令（约 3 分钟）：精确计时 T0 -> T6 并自动恢复 statefulset/postgres 至 1 副本
./scripts/exp-c-postgres-outage.sh | tee exp-c.log

# （可选）防抖对比验证：告警 pending 20s 后立刻恢复 PG，验证 for: 2m 不误报 firing
./scripts/exp-c-postgres-outage.sh --bounce-test
```

### 5.2 实测响应时间轴（`T0 ~ T6`）

#### 表 C-1：故障检测、摘流、告警与自愈时间轴

| 里程碑 | 基准 | 理论预期窗口（依据清单推导） | 实测时间戳 (UTC) | 实测相对耗时 |
| --- | --- | --- | --- | ---: |
| `T0` 注入故障（PG 缩容至 `0`） | 起点 | `0s` | `2027-01-02T13:22:11Z` | `+0s` |
| `T1` 直连 Pod `/readyz` 返回 `503` | 相对 `T0` | 约 `2 ~ 10s`（PG 退出 + 1s Ping 超时） | `13:22:11Z` | **`+0s`** *(`/healthz=200`)* |
| `T2` `readyReplicas=0` 且 `EndpointSlice` 摘流 | 相对 `T0` | `T1 + (period 5s × failureThreshold 3) ≈ 15 ~ 25s` | `13:22:26Z` | **`+15s`** *(精准吻合 `5s×3`)* |
| `T3` `CloudTaskPodReadinessDegraded` 进入 `pending` | 相对 `T0` | `T2 + scrape(15s) + eval(15s) ≈ 25 ~ 55s` | `13:22:39Z` | **`+28s`** *(T2 后 `+13s`)* |
| `T4` `CloudTaskPodReadinessDegraded` 进入 `firing` | 相对 `T0` | `T3 + for(120s) ≈ 145 ~ 175s` | `13:24:37Z` | **`+146s`** *(T3 后 `+118s`)* |
| 恢复起点（PG 扩容至 `1`） | 恢复起点 | `0s` | `2027-01-02T13:24:37Z` | `+0s` |
| `T5` 恢复 `3/3 Ready` 且 `/readyz=200` | 相对恢复 | 约 `15 ~ 40s` | `13:24:47Z` | **`+10s`** |
| `T6` 告警恢复 `inactive` | 相对恢复 | `T5 + scrape(15s) + eval(15s) ≈ 30 ~ 70s` | `13:25:08Z` | **`+31s`** *(T5 后 `+21s`；`/tasks/1` 返回 `200`)* |

#### 表 C-2：Prometheus 快照对比

| 阶段 | 时间 (UTC) | Total QPS | HTTP 429 QPS | Origin RL 429 | P99 (2m) | Cache Hit % | Cache Err | SF Merge % | Max DB Slots | Ready | Alerts |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `C1-postgres-healthy-baseline` | `2027-01-02T13:22:10Z` | `0.00` | `0.00` | `0.00` | `0 ms` | `0.00%` | `0.00` | `0.00%` | `0.00` | `3.00` | RL:`inactive` / Ready:`inactive` |
| `C2-postgres-down-peak` | `2027-01-02T13:24:37Z` | `0.00` | `0.00` | `0.00` | `0 ms` | `0.00%` | `0.00` | `0.00%` | `0.00` | **`0.00`** | RL:`inactive` / Ready:`firing` |
| `C3-postgres-recovered` | `2027-01-02T13:25:08Z` | `0.00` | `0.00` | `0.00` | `0 ms` | `0.00%` | `0.00` | `0.00%` | `0.00` | `3.00` | RL:`inactive` / Ready:`inactive` |

#### 表 C-3：隔离性与防抖核验

| 核验项 | 预期结果 | 实测结果 |
| --- | --- | --- |
| 直连 Pod `/healthz`（PG 故障期间） | 始终返回 `200 {"status":"ok"}` | **`200`**（`T1` 同期实测） |
| API 容器重启次数增量（`C-Q2`） | **`0`**（`livenessProbe` 不检查 PG，不会误杀重启） | **`0.00`**（`CloudTaskPodFrequentRestarts` 全程 `INACTIVE`） |
| Prometheus 抓取目标数（`C-Q3`） | **`3`**（Pod SD 直连 Pod IP，不依赖 Service `Endpoints`） | **`3.00`**（摘流期间监控不断链） |
| `for: 2m` 防抖验证（`--bounce-test`） | 故障 `< 2m` 时停留在 `pending`，不误报 `firing` | 已由 [alerting_rules_test.yml](../../k8s/monitoring/tests/alerting_rules_test.yml) 单元测试覆盖通过（45s 自愈场景不告警） |

### 5.3 核心发现分析

1. **探测与摘流延迟与清单参数毫秒级咬合**：`T2 (+15s)` 精确等于 `readinessProbe` 的 `periodSeconds: 5 × failureThreshold: 3`；`T3 (+28s)` 落在 `T2` 后一个 `15s` 采集/评估周期内；`T4 (+146s)` 恰好满足 `T3` 后 `for: 2m`（`118s`，受 `15s` 评估步进与 `2s` 脚本轮询影响）。
2. **硬依赖摘流与存活探针隔离生效**：全部 3 个副本在 `T2` 从 Service `EndpointSlice` 摘除（`ready endpoints=0`），阻止黑洞流量打入；同时 `/healthz` 始终 `200`，API 容器重启数为 **`0`**，避免了雪崩式重启循环（CrashLoopBackOff）。
3. **Kubernetes Pod SD 保障故障期可观测性**：尽管 Service 已无任何就绪后端，Prometheus 通过 `role: pod` 直接抓取 Pod IP，故障峰值 `count(up{job="cloudtask-api"} == 1)` 仍为 **`3.00`**，监控指标不会在最需要排障的时刻“失明”。

### 5.4 监控截图

![实验 C CloudTaskPodReadinessDegraded 告警与 FrequentRestarts 零重启隔离](../images/stage03-exp-c-readiness-alert.png)

*(上图捕获了 `cloudtask.availability` 分组在故障窗口中的状态：`CloudTaskPodReadinessDegraded` 处于 `PENDING (1)`，随后于 `13:24:37Z` 跃迁为 `FIRING`；下方 `CloudTaskPodFrequentRestarts` 保持绿色 `INACTIVE`。)*

![实验 C Grafana 恢复后状态与零重启验证（21:21:29 ~ 21:26:40）](../images/stage03-exp-c-grafana-replicas.png)

*(上图为实验 C 恢复后的 Grafana 面板：左上角 `Ready Replicas` 已回到绿色 `3`，右下角 `restarts` 全程 `0`；两次 `0.0222 req/s` 的小峰分别对应 `C1` 基线校验与 `C3` 恢复后的 `GET /tasks/1` 探测。)*

---

## 6. 三实验横向总结与复现注意事项

### 6.1 实验对比总表

| 维度 | 实验 A（热点与穿透限流） | 实验 B（Redis 缩容至 0） | 实验 C（PostgreSQL 缩容至 0） |
| --- | --- | --- | --- |
| 依赖/故障类型 | 流量侧冷击穿 & 随机冷 ID 穿透 | **软依赖**缓存宕机 | **硬依赖**主数据库宕机 |
| `Cache Hit Ratio` | `100%` (A1) → `0%` (A3) | `100%` → **`0%`** → `98.99%` | —（空闲流量验证探针） |
| `cache error` | `0.00` | **`2.33 ~ 9.78 ops/s`** | `0.00` |
| 业务 HTTP 状态 / `429` | A2 `100% 200`；A3 `51.8% 404` / **`48.2% 429`** | `100% 200`（`singleflight` 合并 `78.40%` 未触发 `429`） | 直连 `/readyz` **`503`**；`/healthz` `200`；恢复后 `200` |
| 延迟表现（P99） | A1 `16.03ms` → A3 `2.39ms`（Fail-fast） | `7.52ms` → **`497.07ms`**（`3×100ms` 超时 + 桶插值） | — |
| `Ready Replicas` / 重启数 | `3` / `0` | **`3`** / `0`（不摘流） | `3` → **`0`** → `3` / **`0`**（不误杀） |
| 关键告警行为 | `OriginRateLimitHigh`：`pending → firing → inactive` | `HighP99Latency`：`pending`（`<2m` 未误报） | `PodReadinessDegraded`：`pending → firing → inactive` |

### 6.2 复现与排障踩坑记录

1. **Codespaces 缺少 `python3-yaml`**：`ubuntu-24.04` 基础镜像默认不含 PyYAML，导致 `up-kind-lab.sh` 末尾调用 `verify-monitoring.sh` 的 `[3/4]` 步骤提示 `neither Python PyYAML nor Ruby YAML is available`；执行 `sudo apt-get update && sudo apt-get install -y python3-yaml` 后重跑 `./scripts/verify-monitoring.sh` 即可通过（集群本身部署正常）。
2. **保存完整脚本日志要用 `2>&1 | tee`**：`lib-experiment.sh` 的 `log_info` / `log_step` 输出在 `stderr`，仅写 `| tee exp-b.log` 会漏掉 `idx_scan` 增量与 `curl /readyz` 状态行，建议统一使用 `2>&1 | tee <name>.log`。
3. **Histogram P99 桶边界影响读数**：`HTTPDurationBuckets` 在 `250ms` 后直接跳到 `500ms`，当真实请求耗时分布在 `250 ~ 290ms`（如实验 B）时，`histogram_quantile(0.99, ...)` 的线性插值会逼近 `497ms`；后续若需细粒度观测 `250~500ms` 延迟，可在 `cloudtask-go` 中增补 `0.35s` 桶。
4. **Grafana 框选放大后的时间锁**：鼠标拖选区间后右上角时间栏会从 `Last 15 minutes` 锁定为绝对时间范围，切换下一实验前需手动切回 `Last 15 minutes`。
5. **`limit` 多轮轮换 `START_ID` 与 `15s` 抓取滞后**：`START_ID` 需避开 `10s ~ 70s` 空值缓存；所有脚本在每阶段结束后默认等待 `SCRAPE_WAIT_SECONDS=18` 秒以覆盖 Prometheus `15s` 抓取周期。
6. **后续可选改进方向**：
   - 将 `python3-yaml` 补入 `.devcontainer/post-create.sh`，消除新建 Codespace 时的手动依赖安装；
   - 为 Redis 客户端补充熔断或连续失败快速跳过机制，消除故障期单次请求 `3 × 100ms` 的无效等待；
   - 在 `exp-b-redis-outage.sh` 中增加随机冷 ID 穿透子阶段或 `VUS` 覆盖多 Key，直接验证 Redis 宕机 + 无 `singleflight` 合并时令牌桶 `429` 兜底路径。
