# Day 1｜Prometheus 自采集与故障判断

**遇到空结果，先确认目标是否被采集，再判断抓取成败。** `up` 由 Prometheus 在抓取时生成。应用的 `/metrics` 暴露原始指标，查询界面展示写入时序数据库后的数据。

## 1. 一次抓取经历了什么

CloudTask 查询变慢时，用指标看影响范围，用日志查具体错误，用链路追踪拆解一次请求的各段耗时。今天只部署指标采集。

常驻服务适合 Pull，由 Prometheus 定时发起 HTTP GET。部分短命批处理会主动把指标推给中间网关，再由 Prometheus 拉取。自采集时，抓取方和被抓取方恰好是同一个进程。

1. Prometheus 根据配置确定目标，默认访问 `/metrics`。
2. 解析样本，附加目标标签。样本未指定时间戳时，使用抓取时间。
3. 将样本写入 TSDB。**指标名和完整标签集确定一条时间序列**，同一序列可以有多个时间点的值。
4. PromQL 查询或计算数据，由 Prometheus UI 或 Grafana 展示。

## 2. 本地实验基线

Compose 运行单个 `prom/prometheus:v3.13.7`，仅绑定宿主机 `127.0.0.1:9090`。配置目录只读挂载到 `/etc/prometheus`，数据卷挂载到 `/prometheus`。内存上限 512 MiB，保留时间 24 小时。

下列是 `prometheus/prometheus.yml` 的自采集参考配置。

```yaml
global:
  scrape_interval: 15s

storage:
  tsdb:
    retention:
      time: 24h

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["127.0.0.1:9090"]
        labels:
          env: local
```

`job` 默认取 `job_name`，`instance` 默认取目标地址，`env` 来自自定义标签。容器内的回环地址指向容器自己。浏览器从 Windows 访问同一地址时，走 Docker 端口映射。

## 3. 如何复验

在 Windows PowerShell 中进入 `observability-lab` 根目录。以下命令依次检查 Compose、校验采集配置、启动服务。配置校验应显示 `SUCCESS`，它不测试目标连通性。

```powershell
docker compose config --quiet
docker compose run --rm --no-deps --entrypoint /bin/promtool prometheus check config /etc/prometheus/prometheus.yml
docker compose up -d
```

等服务就绪并完成首次抓取后，在同一目录运行以下命令。正常情况下能看到自采集地址，`health` 为 `up`，`lastError` 为空。资源占用以本机输出为准。

```powershell
$base = 'http://127.0.0.1:9090'
Invoke-RestMethod "$base/-/ready"
$targets = (Invoke-RestMethod "$base/api/v1/targets").data
$targets.activeTargets | Select-Object scrapeUrl, health, lastScrape, lastError
docker stats --no-stream (docker compose ps -q prometheus)
```

打开 [查询页面](http://127.0.0.1:9090/query)，使用 Table 模式。

| PromQL | 预期观察 |
|---|---|
| `up{job="prometheus",env="local"}` | 抓取成功时有一条值为 1 的序列 |
| `up{job="prometheus",env="prod"}` | 仅有上述自采集目标时，结果为空 |
| `go_goroutines{env="local"}[1m]` | 稳定采集满一分钟后，可观察多个带时间戳的样本 |

## 4. 排障时先区分三种结果

| 即时查询结果 | 能确认什么 | 下一步 |
|---|---|---|
| 值为 1 | 最近一次抓取成功 | 查看业务错误率、延迟与依赖状态 |
| 值为 0 | 目标有抓取记录，最近一次失败 | 在 [Targets](http://127.0.0.1:9090/targets) 查看地址和 Last Error |
| 空向量 `[]` | 当前查询没有匹配到样本 | 放宽标签条件，检查目标列表、实际标签和首次抓取时间 |

**面试案例**　假设第 4 个 Pod 已运行，按它的 IP 查询却为空。15 秒控制已纳入采集的目标多久抓一次。静态列表只写了前三个地址时，等待不会自动加上第四个。若第 4 个已在目标列表，先核对实际 `job` 和 `instance`，再检查是否已经发生首次抓取。仅凭空结果无法判断 Pod 是否宕机。

**CloudTask 的边界**　启动时 Redis Ping 失败会记录警告并继续，当前 `/readyz` 只检查 PG 连接池。即便将来指标抓取成功，也需要单独观察 Redis 操作和业务请求。

## 5. 选指标与标签

| 类型 | 适用场景 |
|---|---|
| Counter | 累计请求或重试次数，进程重启可归零 |
| Gauge | 当前活跃 Worker 数、连接池占用 |
| Histogram | 按桶记录耗时分布，便于跨副本汇总后估算分位数 |
| Summary | 客户端可计算分位数，各实例 P95 不能直接平均得到全局 P95 |

计数器常用 `_total`，耗时用 `_seconds`，容量用 `_bytes`。路由标签使用 `/tasks/:id`。把每个任务 ID 写入标签会持续产生新序列，具体 ID 留给日志。

参考资料 · [Jobs 与 Instances](https://prometheus.io/docs/concepts/jobs_instances/) · [采集配置](https://prometheus.io/docs/prometheus/latest/configuration/configuration/#scrape_config) · [Targets API](https://prometheus.io/docs/prometheus/latest/querying/api/#targets)
