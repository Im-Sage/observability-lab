# Stage 3｜监控验证与故障演练实验记录（模板）

`[待填写日期]` · GitHub Codespaces `kind` 集群 `cloudtask-dev`（命名空间 `cloudtask-dev` / `monitoring`）· 压测脚本：[`cloudtask-go/benchmarks/task-read.js`](https://github.com/Im-Sage/cloudtask-go/blob/main/benchmarks/task-read.js)。

本模板覆盖三个可复现的端到端观测实验：
- **实验 A（热点合并与限流告警）**：验证 `warm`、`cold`、`limit` 三种流量模式下，Prometheus/Grafana 中的 `429` 速率、`singleflight` 合并率、P99 延迟变化，以及 `CloudTaskOriginRateLimitHigh` 的 `for: 1m` 防抖与 `pending -> firing` 告警触发。
- **实验 B（Redis 故障与有损降级）**：将 `deployment/redis` 缩容至 `0`，观测缓存命中率跌落、`cache error` 激增、回源压力与令牌桶 `429` 兜底，并验证 `/readyz` 保持 `200`（软依赖降级）。
- **实验 C（PostgreSQL 故障与探针摘流）**：将 `statefulset/postgres` 缩容至 `0`，记录 `T0 ~ T6` 全链路响应时间（`/readyz` 返回 `503`、`EndpointSlice` 摘流、`CloudTaskPodReadinessDegraded` 告警 `pending -> firing -> resolved`），并验证 `/healthz` 存活隔离（`RESTARTS = 0`）与 Pod SD 持续抓取（`up = 1`）。

> **关联资产**
> - 一键实验脚本：[lib-experiment.sh](../../scripts/lib-experiment.sh)、[exp-a-hotspot-ratelimit.sh](../../scripts/exp-a-hotspot-ratelimit.sh)、[exp-b-redis-outage.sh](../../scripts/exp-b-redis-outage.sh)、[exp-c-postgres-outage.sh](../../scripts/exp-c-postgres-outage.sh)
> - 告警规则与单测：[03-prometheus-rules.yaml](../../k8s/monitoring/03-prometheus-rules.yaml)、[alerting_rules_test.yml](../../k8s/monitoring/tests/alerting_rules_test.yml)
> - Grafana 面板与采集配置：[cloudtask-overview.json](../../grafana/dashboards/cloudtask-overview.json)、[02-prometheus-config.yaml](../../k8s/monitoring/02-prometheus-config.yaml)
> - `cloudtask-go` 部署与指标清单：`deploy/k8s/base/04-statefulset.yaml`、`05-redis-deployment.yaml`、`10-app-deployment.yaml`、`internal/metrics/metrics.go`、`internal/service/task_service.go`、`internal/handler/readyz_handler.go`

---

## 1. 环境基线与多副本理论换算

### 1.1 实验环境记录

| 项目 | 预期配置 | 实测值（Codespaces 填写） |
| --- | --- | --- |
| 环境与规格 | Codespaces 4C16G + `kind` 单节点 | `[待填写]` |
| `cloudtask-api` 镜像 | `cloudtask-api:local`（含 `/metrics`） | `[待填写]` |
| `cloudtask-api` 副本数 | `3`（`Ready 3/3`） | `[待填写]` |
| Prometheus / Grafana | `v3.13.7` / `11.6.0` | `[待填写]` |
| 抓取 / 规则评估周期 | `scrape_interval: 15s` / `evaluation_interval: 15s` | `[待填写]` |
| `k6` 执行方式 | 本地 `k6` 或 Docker `grafana/k6:0.54.0` | `[待填写]` |
| 测试种子任务 `TASK_ID` | `1`（由 `up-kind-lab.sh` 或脚本自动创建） | `[待填写]` |

### 1.2 K8s 多副本（3 Replicas）与单机实验的关键差异

在 `cloudtask-go` 源码中，并发保护组件均为**进程内状态**（未做跨 Pod 分布式协同）：

| 机制 | 单实例配置（源码） | `replicas: 3` 集群理论表现 | 对实验设计的影响 |
| --- | --- | --- | --- |
| 回源令牌桶 `limiter` | `rate.NewLimiter(rate.Limit(10), 5)` | 稳态放行上限 **`~30 req/s`**（突发 `~15`） | 实验 A 的 `RATE=50` 在单机是 `5x` 限流，在 3 副本下余量偏小；脚本默认用 **`RATE=60`**（约 `2x` 集群上限）以稳定产生 `~30 req/s` 的 `429` |
| `singleflight.Group` | 按 `task:<id>` 合并 | `cold` 突波最多产生 **`1 ~ 3` 次** leader 回源 | `VUS=100` 时预期合并率 **`97% ~ 99%`**，PG `idx_scan` 每波增加 `1 ~ 3` |
| 回源并发信号量 `slots` | `make(chan struct{}, 10)` | 集群最大并发槽位 **`30`** | 监控 `max_over_time(...[1m])` 观察峰值 |
| 空值缓存随机 TTL | `base=10s + [0, 60s)` | 多副本共享 Redis `cloudtask:task:<id>:v2` | `limit` 多轮压测必须每轮递增 `START_ID`（脚本按 `+100000` 步进） |
| 探针依赖边界 | `/readyz` 仅 `Ping` PostgreSQL（1s 超时）；`/healthz` 恒返 `200` | Redis 故障不影响 Ready；PG 故障摘流但 `RESTARTS=0` | 实验 B 与实验 C 形成强对比（软依赖降级 vs 硬依赖摘流） |
| 告警防抖周期 | `CloudTaskOriginRateLimitHigh`：`[1m]` 窗口 + `for: 1m` | 单次 `10s` `limit` 仅进入 `pending` | 实验 A 默认连续执行 **`9` 轮 `10s`（~90s+）** 以跨过 `for: 1m` 触发 `firing`；`--quick` 仅跑 1 轮演示防抖 |

---

## 2. 核心 PromQL 查询字典与函数逐条精讲

本节汇总实验 A / B / C 及 Grafana 看板 `cloudtask-overview` 使用的核心 PromQL。所有表达式均可通过 `promtool check rules` 静态语法校验。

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
| `increase(v[d])` | 计算 Counter 在 `[d]` 时间窗口内的**总增量**，底层等价于 `rate(v[d]) * d`（秒），同样处理归零并外推。 | 在实验 A 的 `cold` 波次（仅持续几十毫秒）和实验 C 的重启次数统计中，增量比每秒速率更直观；注意因外推特性，短窗口偶尔会出现小数（如 `2.99`）。 |
| `sum(...)` / `sum by (labels) (...)` | 将多条时间序列按值求和。不带 `by` 时聚合为单条标量；带 `by (...)` 时仅保留括号内列出的维度标签。 | `cloudtask-api` 有 `3` 个 Pod，Prometheus 会附带不同的 `pod` / `instance` 标签；用 `sum` 汇总全局流量，用 `sum by (status)` 或 `sum by (result)` 保留状态码或缓存结果维度。 |
| `histogram_quantile(φ, b)` | 对 **Histogram（直方图）** 的累积桶 `_bucket` 沿标签 `le`（less than or equal）做**线性插值**，估算第 `φ` 分位数（如 `0.99` 即 P99）。 | 必须先执行 `rate(..._bucket[2m])` 再 `sum by (le, ...)` 合并 3 个副本的桶分布，最后再算分位数。**切忌**先单 Pod 算 P99 再求平均（数学错误）。桶边界由 `HTTPDurationBuckets` 定义（`0.5ms ~ 3s`），若 P99 落入 `0.25~0.5` 桶内，插值结果精确到桶宽量级。 |
| `clamp_min(v, min)` | 将输入向量中小于 `min` 的值钳位到 `min`（此处取 `1e-9`）。 | 作分母防除零保护：当没有流量（分母为 `0`）时，避免产出 `NaN` 导致 Grafana 曲线断线或误判。 |
| `ignoring(status) group_left` | **多对一向量匹配**：除法左侧含 `status` 标签，右侧是去掉 `status` 后的总 QPS；`ignoring(status)` 忽略标签差异完成配对，`group_left` 允许左侧多条序列（如 `404`、`429`、`500`）同时除以右侧那一条总 QPS。 | 若直接写 `/` 而不加匹配修饰符，Prometheus 会因标签集不一致返回空向量 `[]`。 |
| `max_over_time(v[d])` | 返回 **Gauge（仪表盘指标）** 在区间窗口 `[d]` 内出现过的最大值。 | `cloudtask_db_load_slots_in_use` 是瞬时并发槽位 Gauge，一次突发查库持续仅数毫秒，15s 抓取时用瞬时值可能错过，配合 `[1m]` 窗口的 `max_over_time` 更适合捕捉峰值。 |
| `count(...)` | 统计满足条件的瞬时向量时间序列条数。 | 在实验 C 中 `count(up{job="cloudtask-api"} == 1)` 用于确认即使 Pod 被摘流为 `NotReady`，Prometheus 仍通过 Pod SD 直接采集全部 `3` 个 Pod IP。 |
| 标签匹配符 `=`、`!=`、`=~`、`!~` | `=` 精确相等；`!=` 不等；`=~` 正则完全匹配；`!~` 正则不匹配。 | 如 `result=~"hit|negative_hit"` 将真实任务命中和空值缓存命中合并为有效缓存命中；`status!~"2.."` 筛出所有非 `2xx` 响应。 |
| 过滤比较 `> 0`、`< 1` | 对向量值做布尔过滤，保留满足条件的序列并丢弃不满足的序列。 | 在 `C-Q1` 中 `(spec_replicas > 0)` 防止人为将 API 副本缩容至 `0` 时出现 `0/0` 误告警；在 `C-Q3` 中 `up == 1` 只统计健康抓取的目标。 |
| `ALERTS{...}` | Prometheus 内置的**合成告警序列**，每当规则进入 `pending` 或 `firing` 时自动生成，附带 `alertname`、`alertstate` 与规则标签。 | 可直接用 Graph 模式查看实验期间 `pending -> firing -> 消失` 的阶梯时间线，比人工刷新 Alerts 页面更方便截图留证。 |

---

## 3. 实验 A：热点合并与随机穿透限流观测（`warm` / `cold` / `limit`）

### 3.1 直接执行命令

**方式一：一键自动化脚本（推荐）**

```bash
cd observability-lab

# 完整演练（约 2~3 分钟）：A1 基线 -> A2 三波 cold 击穿 -> A3 9×10s limit 触发 firing -> 等待恢复
./scripts/exp-a-hotspot-ratelimit.sh --wait-resolve

# 快速防抖验证（约 1 分钟）：A3 仅执行 1 轮 10s limit，验证只进入 pending 而不误触发 firing
./scripts/exp-a-hotspot-ratelimit.sh --quick
```

**方式二：分步手动执行（便于边跑边在 Grafana/Prometheus 截图）**

```bash
# 0. 若环境无 k6 二进制，可用 Docker 替代（下文 K6 别名通用）
k6_run() {
  if command -v k6 >/dev/null 2>&1; then
    k6 run "$@" ../cloudtask-go/benchmarks/task-read.js
  else
    docker run --rm -i --network host \
      -v "$(cd ../cloudtask-go/benchmarks && pwd):/benchmarks:ro" \
      grafana/k6:0.54.0 run "$@" /benchmarks/task-read.js
  fi
}

# 1. A1: warm 热点基线（5s）
k6_run -e BASE_URL=http://127.0.0.1:8080 -e MODE=warm -e ID=1 -e VUS=50

# 2. A2: cold 击穿前查 PG idx_scan -> 清 Redis 精确 key -> 100 并发突波 -> 复查 PG
kubectl -n cloudtask-dev exec statefulset/postgres -- \
  psql -U app -d cloudtask -tAc "SELECT COALESCE(idx_scan,0) FROM pg_stat_user_tables WHERE relname='tasks';"
kubectl -n cloudtask-dev exec deployment/redis -- \
  sh -ec 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli DEL "cloudtask:task:1:v2"'
k6_run -e BASE_URL=http://127.0.0.1:8080 -e MODE=cold -e ID=1 -e VUS=100
kubectl -n cloudtask-dev exec statefulset/postgres -- \
  psql -U app -d cloudtask -tAc "SELECT COALESCE(idx_scan,0) FROM pg_stat_user_tables WHERE relname='tasks';"

# 3. A3: 连续 9 轮 10s 随机冷 ID 穿透（每轮偏移 +100000 避开空值缓存）
BASE_START_ID=$(( 1000000000 + ($(date +%s) % 8000) * 100000 ))
for round in $(seq 1 9); do
  START_ID=$(( BASE_START_ID + (round - 1) * 100000 ))
  echo "--- Round ${round}/9 START_ID=${START_ID} ---"
  k6_run -e BASE_URL=http://127.0.0.1:8080 -e MODE=limit -e RATE=60 -e START_ID="${START_ID}"
done

# 4. 查询 Prometheus 告警当前状态
curl -fsS 'http://127.0.0.1:9090/api/v1/rules?type=alert' \
  | jq '.data.groups[].rules[] | select(.name=="CloudTaskOriginRateLimitHigh") | {name, state, alerts}'
```

### 3.2 实验数据记录表（跑完后填入脚本输出与 k6 摘要）

#### 表 A-1：k6 客户端压测摘要

| 阶段 | 模式与参数 | 总请求数 | `status_200` | `status_404` | `status_429` | `avg` | `p(95)` | `p(99)` | `max` | PG `idx_scan` 增量 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `A1` 基线 | `warm`, `VUS=50`, `5s` | `[待填写]` | `[待填写]` | `0` | `0` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | `0`（预期） |
| `A2` 击穿 | `cold`, `VUS=100`, `3波` | `300` | `[待填写]` | `0` | `0` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]`（预期 `3~9`） |
| `A3` 防抖 | `limit`, `RATE=60`, `1×10s` | `~601` | `0` | `[待填写]`（约 `305~315`） | `[待填写]`（约 `285~295`） | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | — |
| `A3` 持续 | `limit`, `RATE=60`, `9×10s` | `~5409` | `0` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` | — |

#### 表 A-2：Prometheus 服务端指标快照（直接粘贴脚本输出的 Markdown 行）

| 阶段 | 时间 (UTC) | Total QPS | HTTP 429 QPS | Origin RL 429 | P99 (2m) | Cache Hit % | Cache Err | SF Merge % | Max DB Slots | Ready | Alerts |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `A1-warm-baseline` | `[待填写]` | `[待填写]` | `0.00` | `0.00` | `[待填写]` | `[~100%]` | `0.00` | `0.00%` | `[0]` | `3.00` | RL:`inactive` / Ready:`inactive` |
| `A2-cold-singleflight` | `[待填写]` | `[待填写]` | `0.00` | `0.00` | `[待填写]` | `[待填写]` | `0.00` | `[97%~99%]` | `[待填写]` | `3.00` | RL:`inactive` / Ready:`inactive` |
| `A3-limit-ratelimit` | `[待填写]` | `[~60]` | `[~30]` | `[~30]` | `[待填写]` | `[~0%]` | `0.00` | `[0%]` | `[待填写]` | `3.00` | RL:`firing` / Ready:`inactive` |
| `A4-post-recovery` | `[待填写]` | `[0.00]` | `0.00` | `0.00` | `[待填写]` | `[待填写]` | `0.00` | `0.00%` | `[0]` | `3.00` | RL:`inactive` / Ready:`inactive` |

#### 表 A-3：告警触发与防抖核验（`CloudTaskOriginRateLimitHigh`）

| 测试场景 | 规则阈值与 `for` | 预期状态 | 实测状态 | 首次 `pending` 时间 | 首次 `firing` 时间 | 恢复 `inactive` 时间 |
| --- | --- | --- | --- | --- | --- | --- |
| 单轮 `10s`（`--quick`） | `rate([1m]) > 1`, `for: 1m` | 仅 `pending` 后自愈，**不** `firing` | `[待填写]` | `[待填写]` | 无 | `[待填写]` |
| 连续 `9×10s` | `rate([1m]) > 1`, `for: 1m` | `pending -> firing -> inactive` | `[待填写]` | `[待填写]` | `[待填写]` | `[待填写]` |

### 3.3 截图预留位

- **Grafana 看板总览**（截取包含 `429` 尖峰、`Singleflight` 合并脉冲与 `P99` 延迟对比的时间窗）：
  `![实验 A Grafana 看板总览](../images/stage03-exp-a-grafana-overview.png)`
- **Prometheus Alerts / Graph 视图**（截取 `CloudTaskOriginRateLimitHigh` `FIRING` 状态或 `ALERTS{alertname="CloudTaskOriginRateLimitHigh"}` 阶梯图）：
  `![实验 A 限流告警触发](../images/stage03-exp-a-alert-firing.png)`

---

## 4. 实验 B：依赖故障观测 — Redis 不可用与有损降级

### 4.1 直接执行命令

**方式一：一键自动化脚本（退出时自动恢复 `deployment/redis` 至 `1` 副本）**

```bash
cd observability-lab
./scripts/exp-b-redis-outage.sh
```

**方式二：分步手动执行**

```bash
# 1. B1 正常基线
docker run --rm -i --network host \
  -v "$(cd ../cloudtask-go/benchmarks && pwd):/benchmarks:ro" \
  grafana/k6:0.54.0 run -e BASE_URL=http://127.0.0.1:8080 -e MODE=warm -e ID=1 -e VUS=20 /benchmarks/task-read.js

# 2. 注入故障：将 Redis 缩容至 0，确认 EndpointSlice 为空
kubectl -n cloudtask-dev scale deployment/redis --replicas=0
kubectl -n cloudtask-dev get pods -l app=redis
kubectl -n cloudtask-dev get endpointslice -l kubernetes.io/service-name=redis

# 3. 核对软依赖边界：/readyz 与 /tasks/1 仍返回 200
curl -i -s http://127.0.0.1:8080/readyz
curl -i -s http://127.0.0.1:8080/tasks/1

# 4. 抓取 API 降级警告日志（读取任务缓存失败 / 领取缓存回填令牌失败）
kubectl -n cloudtask-dev logs -l app=cloudtask-api --tail=30 | grep -E '缓存|Redis' || true

# 5. B2-b 高并发冲击（预期触发 429 兜底，k6 返回退出码 99 属正常）
docker run --rm -i --network host \
  -v "$(cd ../cloudtask-go/benchmarks && pwd):/benchmarks:ro" \
  grafana/k6:0.54.0 run -e BASE_URL=http://127.0.0.1:8080 -e MODE=warm -e ID=1 -e VUS=20 /benchmarks/task-read.js || true

# 6. 恢复 Redis 并等待就绪
kubectl -n cloudtask-dev scale deployment/redis --replicas=1
kubectl -n cloudtask-dev rollout status deployment/redis --timeout=120s
```

### 4.2 实验数据记录表

| 阶段 | 时间 (UTC) | `/readyz` | Ready 副本 | Cache Hit % | Cache Err (`ops/s`) | Total QPS | HTTP 429 QPS | P99 (2m) | Max DB Slots | 备注 / PG `idx_scan` 增量 |
| --- | --- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `B1-redis-healthy-baseline` | `[待填写]` | `200` | `3.00` | `[~100%]` | `0.00` | `[待填写]` | `0.00` | `[待填写]` | `0` | 全部命中 Redis |
| `B2a-redis-down-steady` | `[待填写]` | `[200]` | `[3.00]` | `[0.00%]` | `[>0]` | `[~15]` | `[0.00]` | `[待填写]`（因 100ms 缓存超时变慢） | `[待填写]` | PG 增量：`[待填写]`（预期 `~300`） |
| `B2b-redis-down-burst-429` | `[待填写]` | `[200]` | `[3.00]` | `[0.00%]` | `[>0]` | `[待填写]` | `[>0]` | `[待填写]` | `[待填写]` | 单键仍可被 `singleflight` 部分合并；未合并回源受令牌桶保护 |
| `B3-redis-recovered` | `[待填写]` | `200` | `3.00` | `[~100%]` | `[0.00]` | `[待填写]` | `0.00` | `[待填写]` | `0` | k6 恢复 100% `200`（exit `0`） |

> **关键现象分析提示（填写实测结论时关注）**
> - `cache_requests_total{result="error"}` 与 `cache_fill_total{result="error"}` 激增后，因为每次读取/回填 Redis 均有 `100ms` `context.WithTimeout` 超时上限，单个请求延迟会显著上升（**可能顺带触发 `CloudTaskHighP99Latency` 告警**）。
> - 在 `B2-a` 低频稳态流量下，所有请求直穿透到 PostgreSQL，验证“无缓存保护时 DB 承受全部读流量”。
> - `GET /readyz` 始终返回 `200`，`CloudTaskPodReadinessDegraded` 保持 `inactive`——证明当前探针设计把 Redis 视为可降级软依赖，而非必须摘流的硬依赖。

### 4.3 截图预留位

- **Grafana 缓存命中率跌落与恢复曲线**（重点展示 `Cache Hit Ratio` `100% -> 0% -> 100%` 与 `cache error` 红色曲线）：
  `![实验 B Redis 故障降级 Grafana 曲线](../images/stage03-exp-b-redis-degrade-grafana.png)`
- **API 降级日志与 EndpointSlice 证据**：
  `![实验 B API 降级警告日志](../images/stage03-exp-b-api-warn-logs.png)`

---

## 5. 实验 C：依赖故障观测 — PostgreSQL 不可用与 `/readyz` 告警响应

### 5.1 直接执行命令

**方式一：一键自动化脚本（退出时自动恢复 `statefulset/postgres` 至 `1` 副本）**

```bash
cd observability-lab

# 完整演练（约 3~4 分钟）：精确计时 T0 -> T1(/readyz 503) -> T2(摘流) -> T3(pending) -> T4(firing) -> T5/T6(恢复)
./scripts/exp-c-postgres-outage.sh

# 防抖验证（约 1~2 分钟）：告警进入 pending 后仅维持 20s 即恢复 PG，验证 for: 2m 不误报 firing
./scripts/exp-c-postgres-outage.sh --bounce-test
```

**方式二：分步手动执行**

```bash
# 1. 选一个 API Pod 建立直连 port-forward（因为 Service 摘流后 8080 将无后端）
POD=$(kubectl -n cloudtask-dev get pods -l app=cloudtask-api -o jsonpath='{.items[0].metadata.name}')
kubectl -n cloudtask-dev port-forward "pod/${POD}" 18081:8080 &
PF_PID=$!

# 2. 注入故障：将 PostgreSQL StatefulSet 缩容至 0
date -u '+T0=%Y-%m-%dT%H:%M:%SZ'
kubectl -n cloudtask-dev scale statefulset/postgres --replicas=0

# 3. 持续观察 /readyz（503）vs /healthz（200）、EndpointSlice 与重启数
curl -i -s http://127.0.0.1:18081/readyz
curl -i -s http://127.0.0.1:18081/healthz
kubectl -n cloudtask-dev get pods -l app=cloudtask-api
kubectl -n cloudtask-dev get endpointslice -l kubernetes.io/service-name=cloudtask-api

# 4. 确认 Pod SD 仍正常采集（up == 1）且告警进入 pending -> firing
curl -fsS --get 'http://127.0.0.1:9090/api/v1/query' --data-urlencode 'query=count(up{job="cloudtask-api"} == 1)' | jq '.data.result'
curl -fsS 'http://127.0.0.1:9090/api/v1/rules?type=alert' \
  | jq '.data.groups[].rules[] | select(.name=="CloudTaskPodReadinessDegraded") | {name, state, alerts}'

# 5. 恢复 PostgreSQL 并清理 port-forward
kubectl -n cloudtask-dev scale statefulset/postgres --replicas=1
kubectl -n cloudtask-dev rollout status statefulset/postgres --timeout=180s
kubectl -n cloudtask-dev rollout status deployment/cloudtask-api --timeout=180s
kill "${PF_PID}" 2>/dev/null || true
```

### 5.2 响应时间轴记录表（`T0 ~ T6`）

| 里程碑 | 基准 | 理论预期窗口（依据清单推导） | 实测时间戳 (UTC) | 实测相对耗时 |
| --- | --- | --- | --- | ---: |
| `T0` 注入故障（PG 缩容至 `0`） | 起点 | `0s` | `[待填写]` | `+0s` |
| `T1` 直连 Pod `/readyz` 返回 `503` | 相对 `T0` | 约 `2 ~ 10s`（PG Pod 优雅退出 + 1s Ping 超时） | `[待填写]` | `[待填写]` |
| `T2` `readyReplicas=0` 且 `EndpointSlice` 摘流 | 相对 `T0` | `T1 + (period 5s × failureThreshold 3) ≈ 15 ~ 25s` | `[待填写]` | `[待填写]` |
| `T3` `CloudTaskPodReadinessDegraded` 进入 `pending` | 相对 `T0` | `T2 + scrape(15s) + eval(15s) ≈ 25 ~ 55s` | `[待填写]` | `[待填写]` |
| `T4` `CloudTaskPodReadinessDegraded` 进入 `firing` | 相对 `T0` | `T3 + for(120s) ≈ 145 ~ 175s` | `[待填写]` | `[待填写]` |
| 恢复起点（PG 扩容至 `1`） | 恢复起点 | `0s` | `[待填写]` | `+0s` |
| `T5` 恢复 `3/3 Ready` 且 `/readyz=200` | 相对恢复 | 约 `15 ~ 40s`（PG 启动 + 就绪探测通过） | `[待填写]` | `[待填写]` |
| `T6` 告警恢复 `inactive` | 相对恢复 | `T5 + scrape(15s) + eval(15s) ≈ 30 ~ 70s` | `[待填写]` | `[待填写]` |

#### 隔离性与自愈核验表

| 核验项 | 预期结果 | 实测结果 |
| --- | --- | --- |
| 直连 Pod `/healthz`（PG 故障期间） | 始终返回 `200 {"status":"ok"}` | `[待填写]` |
| API 容器重启次数增量（`C-Q2`） | **`0`**（`livenessProbe` 不检查 PG，不会误杀重启） | `[待填写]` |
| Prometheus 抓取目标数（`C-Q3`） | **`3`**（Pod SD 直连 Pod IP，不依赖 Service `Endpoints`） | `[待填写]` |
| `--bounce-test` 防抖验证（可选） | 故障持续 `< 2m`，告警仅停留 `pending` 后恢复，**不**触发 `firing` | `[待填写]` |

### 5.3 截图预留位

- **Prometheus Alerts / `ALERTS` 视图**（展示 `CloudTaskPodReadinessDegraded` `FIRING` 详情及 `pending -> firing` 阶梯）：
  `![实验 C 就绪率告警触发](../images/stage03-exp-c-readiness-alert.png)`
- **Grafana `Ready Replicas` 面板**（展示 `3 -> 0 -> 3` 跌落与恢复过程）：
  `![实验 C Grafana Ready Replicas 曲线](../images/stage03-exp-c-grafana-replicas.png)`

---

## 6. Codespaces 截图归档清单与复现注意事项

### 6.1 推荐截图文件清单（保存至 `observability-lab/docs/images/`）

- [ ] `stage03-exp-a-grafana-overview.png` — 实验 A：Grafana 看板总览（含 QPS、`429` 速率、P99、`Singleflight`）
- [ ] `stage03-exp-a-alert-firing.png` — 实验 A：`CloudTaskOriginRateLimitHigh` `FIRING` 状态与 PromQL 曲线
- [ ] `stage03-exp-b-redis-degrade-grafana.png` — 实验 B：`Cache Hit Ratio` `100% -> 0% -> 100%` 与 `cache error` 曲线
- [ ] `stage03-exp-b-api-warn-logs.png` — 实验 B：API 降级 WARN 日志与 `redis` `EndpointSlice` 截图
- [ ] `stage03-exp-c-readiness-alert.png` — 实验 C：`CloudTaskPodReadinessDegraded` `FIRING` 与 `ALERTS` 时间线
- [ ] `stage03-exp-c-grafana-replicas.png` — 实验 C：Grafana `Ready Replicas` `3 -> 0 -> 3` 曲线

### 6.2 复现踩坑提醒

1. **为什么 `limit` 要跑 9 轮而不是 1 轮？** `task-read.js` 的 `limit` 场景固定 `duration: '10s'`，而 `CloudTaskOriginRateLimitHigh` 的窗口和 `for` 防抖均为 `1m`。单轮 `10s` 突发只会短暂进入 `pending` 随后自动回落；连续跑 `9×10s` 才能跨越完整的 `for: 1m` 防抖期。
2. **为什么要动态轮换 `START_ID`？** 每次查不存在的 ID 会写入 `10s ~ 70s` 随机 TTL 的空值缓存。若相邻两轮复用相同 `START_ID`，第二轮会直接命中空值缓存（返回 `404` 但不消耗令牌桶），导致 `429` 归零。
3. **为什么实验 B 的 `B2-b` 允许 `k6` 退出码 `99`？** `task-read.js` 的 `warm` 模式设置了 `thresholds: { checks: ['rate==1'], http_req_failed: ['rate==0'] }` 且只将 `200` 视为预期响应；Redis 挂掉并施加高并发后，限流器返回的 `429` 会触发 `k6` 阈值校验失败（退出码 `99`），脚本已显式放行并继续采集指标与恢复 Redis。
4. **为什么实验 C 要额外直连 Pod `port-forward`？** Pod 变成 `NotReady` 后，Kubernetes 会立刻把它从 Service `EndpointSlice` 中剔除，通过 `http://127.0.0.1:8080`（NodePort -> Service）将无法继续探测 `/readyz` 和 `/healthz`。直连单个 Pod 的 `port-forward` 才能精准记录 `T1` 和验证 `/healthz == 200`。
5. **指标滞后 `15s`**：Prometheus 抓取周期为 `15s`，每次压测结束立即查询可能会看到上一周期的旧值；所有自动化脚本均默认等待 `SCRAPE_WAIT_SECONDS=18` 秒后再采集快照。
6. **实验后环境核对**：三个脚本都配置了 `EXIT` 安全兜底钩子（自动将 Redis / PostgreSQL 恢复至 `1` 副本并清理 `port-forward`）。若曾手动中断，可运行 `./scripts/verify-monitoring.sh` 复核集群全链路健康状态。
