# observability-lab

## 项目简介

`observability-lab` 是面向 [`Im-Sage/cloudtask-go`](https://github.com/Im-Sage/cloudtask-go) 的轻量级云原生可观测性实验仓库。项目以非侵入方式联动 `cloudtask-go`（不修改业务仓库代码），在 4C16G 的 GitHub Codespaces 或本地环境中，完整走通从单机指标自采集、Kubernetes 原生服务发现与告警，到真实故障注入与端到端闭环验证的三个阶段。

| 阶段 | 核心内容 | 关键产物 |
| --- | --- | --- |
| **Stage 1：本地自采集** | Docker Compose 启动 Prometheus，验证抓取链路与 TSDB 写入 | [compose.yaml](compose.yaml)、[prometheus.yml](prometheus/prometheus.yml)、[Day 1 笔记](docs/notes/day01-prometheus-self-scrape.md) |
| **Stage 2：K8s 监控栈** | 单节点 `kind` 集群部署 Prometheus Pod SD、`kube-state-metrics`、4 条防抖告警规则与自动加载的 Grafana 看板 | [k8s/monitoring/](k8s/monitoring/)、[cloudtask-overview.json](grafana/dashboards/cloudtask-overview.json)、[up-kind-lab.sh](scripts/up-kind-lab.sh) |
| **Stage 3：压测与故障演练** | 复用 `cloudtask-go/benchmarks/task-read.js`，执行热点限流、Redis 宕机、PostgreSQL 宕机 3 组可复现实验并归档真实数据与截图 | [exp-a/b/c 脚本](scripts/)、[Stage 3 实验记录](docs/notes/stage03-monitoring-and-fault-drills.md)、[docs/images/](docs/images/) |

[监控架构](#监控架构) · [仓库结构](#仓库结构) · [快速启动](#快速启动) · [故障演练与实测结论](#故障演练与实测结论stage-3) · [告警规则与资源预算](#告警规则与资源预算) · [静态与在线验收](#静态与在线验收) · [实验笔记索引](#实验笔记索引)

---

## 监控架构

```mermaid
flowchart LR
    K6["k6 / 客户端压测"] --> API["cloudtask-api (3 副本)\n/tasks/:id · /readyz · /metrics"]
    API --> Redis[("Redis 8\n(软依赖缓存)")]
    API --> PG[("PostgreSQL 17\n(硬依赖存储)")]

    Prom["Prometheus v3.13.7\n(Pod SD + 告警规则评估)"] -->|"直连 Pod IP 抓取 /metrics (15s)"| API
    Prom -->|"采集副本与重启状态"| KSM["kube-state-metrics v2.15.0"]
    KSM -.->|"Watch APIServer"| K8s["Kubernetes API Server"]
    Grafana["Grafana 11.6.0\n(免密浏览 / 自动加载看板)"] -->|"PromQL 查询"| Prom
```

**三个关键设计要点：**

- **非侵入式联动**：[up-kind-lab.sh](scripts/up-kind-lab.sh) 自动从同级目录（缺失时自动浅克隆）构建 `cloudtask-api:local` 并导入 `kind`，同时通过 `NodePort` 暴露 API（`8080`）、Prometheus（`9090`）与 Grafana（`3000`），不改动 `cloudtask-go` 仓库清单。
- **Pod SD 故障不失明**：Prometheus 使用 `kubernetes_sd_configs`（`role: pod`）直连 Pod IP 采集 `/metrics`，而非依赖 Service `Endpoints`。即便 PostgreSQL 故障导致 3 个 Pod 全部 `NotReady` 被摘流，监控目标仍保持 `UP`（`3/3`）。
- **软/硬依赖探针隔离**：`cloudtask-api` 的 `/readyz` 仅检查 PostgreSQL，`/healthz` 仅表示进程存活。因此 Redis 故障时有损降级但不摘流；PostgreSQL 故障时迅速摘流但不被 `livenessProbe` 误杀重启。

---

## 仓库结构

```text
observability-lab/
├── .devcontainer/
│   ├── devcontainer.json                      # 4C16G GitHub Codespaces 配置（DinD、kubectl、kind、Go）
│   └── post-create.sh                         # 自动安装 kind、jq 并检查基础 CLI 工具
├── compose.yaml                               # [Stage 1] 本地 Docker Compose Prometheus
├── compose.cloudtask.yaml                     # [Stage 1] 与 cloudtask-go 共享网络的覆盖配置
├── prometheus/
│   └── prometheus.yml                         # [Stage 1] 静态抓取配置
├── k8s/
│   ├── kind-cluster.yaml                      # 单节点 kind 集群配置（NodePort -> 127.0.0.1）
│   └── monitoring/
│       ├── 00-namespace.yaml                  # monitoring 命名空间
│       ├── 01-prometheus-rbac.yaml            # Pod 服务发现只读 RBAC
│       ├── 02-prometheus-config.yaml          # ConfigMap：prometheus.yml（kubernetes_sd_configs）
│       ├── 03-prometheus-rules.yaml           # ConfigMap：4 条告警规则（限流、P99、就绪率、重启）
│       ├── 04-prometheus-deploy.yaml          # 轻量级 Prometheus v3.13.7（保留 12h / 512Mi）
│       ├── 05-kube-state-metrics.yaml         # 精简版 kube-state-metrics v2.15.0（~32MiB）
│       ├── 06-grafana-provisioning.yaml       # 自动预置 Prometheus 数据源与看板目录
│       ├── 07-grafana-deploy.yaml             # 轻量级 Grafana 11.6.0
│       └── tests/
│           └── alerting_rules_test.yml        # promtool 告警规则单测（含 for 防抖校验）
├── grafana/
│   └── dashboards/
│       └── cloudtask-overview.json            # 自动加载看板（QPS、状态码拆分、P50/P95/P99、缓存、429、singleflight）
├── scripts/
│   ├── up-kind-lab.sh                         # 一键拉起 kind + cloudtask-api + 监控栈
│   ├── verify-monitoring.sh                   # 静态校验（--static）与在线集群端到端验收
│   ├── down-kind-lab.sh                       # 销毁 kind 集群
│   ├── lib-experiment.sh                      # Stage 3 公共库（port-forward、k6 封装、PromQL 快照）
│   ├── exp-a-hotspot-ratelimit.sh             # [Stage 3] 实验 A：热点合并与限流告警演练
│   ├── exp-b-redis-outage.sh                  # [Stage 3] 实验 B：Redis 故障降级与恢复演练
│   └── exp-c-postgres-outage.sh               # [Stage 3] 实验 C：PostgreSQL 故障摘流与告警演练
└── docs/
    ├── images/                                # [Stage 3] 实测归档的 5 张 Grafana / Prometheus 截图
    │   ├── stage03-exp-a-grafana-overview.png
    │   ├── stage03-exp-a-alert-firing.png
    │   ├── stage03-exp-b-redis-degrade-grafana.png
    │   ├── stage03-exp-c-readiness-alert.png
    │   └── stage03-exp-c-grafana-replicas.png
    └── notes/
        ├── day01-prometheus-self-scrape.md    # [Stage 1] Prometheus 自采集与故障判断笔记
        └── stage03-monitoring-and-fault-drills.md  # [Stage 3] PromQL 精讲与完整实测报告
```

---

## 快速启动

### Stage 2：`kind` + GitHub Codespaces（推荐）

1. 在 GitHub 仓库点击 **`<> Code` → `Codespaces` → `New with options...`**，选择 **`4-core (16 GB RAM)`** 创建环境（或本地准备 `docker`、`kind`、`kubectl`、`jq`、`curl`）。
2. 一键拉起 `kind` 集群、`cloudtask-api`（3 副本）、PostgreSQL、Redis、Prometheus 与 Grafana：

   ```bash
   ./scripts/up-kind-lab.sh
   ```

   > **提示**：GitHub Codespaces 默认的 `ubuntu-24.04` 镜像若未预装 PyYAML，`up-kind-lab.sh` 末尾自动调用 `verify-monitoring.sh` 的 `[3/4]` 步骤会提示缺少 `python3-yaml`（此时集群本身已全部部署就绪）。执行以下两行即可补齐验收：
   >
   > ```bash
   > sudo apt-get update && sudo apt-get install -y python3-yaml
   > ./scripts/verify-monitoring.sh
   > ```

3. 访问服务（Codespaces 中会在底部 `PORTS` 面板自动转发）：
   - **CloudTask API**：`http://127.0.0.1:8080`
   - **Prometheus UI**：`http://127.0.0.1:9090`
   - **Grafana Dashboard**：`http://127.0.0.1:3000`（已开启免密只读浏览；管理员登录 `admin` / `admin`）

4. 清理集群（Codespaces 用完请记得先 `git push` 再到网页端 `Delete` 实例，避免占用存储额度）：

   ```bash
   ./scripts/down-kind-lab.sh
   ```

### Stage 1：本地 Docker Compose 自采集

仅需体验单机 Prometheus 抓取链路时，直接使用根目录 [compose.yaml](compose.yaml)（详见 [Day 1 笔记](docs/notes/day01-prometheus-self-scrape.md)）：

```bash
docker compose config --quiet
docker compose up -d
```

---

## 故障演练与实测结论（Stage 3）

在 `kind` 环境就绪后，可直接运行 3 个端到端实验脚本（宿主机若无 `k6` 二进制，会自动回退至 Docker `grafana/k6:0.54.0`；实验 B / C 均配置 `EXIT` 安全钩子，退出或中断时自动将依赖恢复至 `1` 副本；加 `2>&1 | tee <name>.log` 可完整保留 `stderr` 诊断行）：

```bash
# 实验 A：warm 基线 -> 3 波 cold 击穿 -> 9×10s limit 随机穿透触发 429 告警 -> 等待恢复（加 --quick 仅跑 10s 验证防抖）
./scripts/exp-a-hotspot-ratelimit.sh --wait-resolve

# 实验 B：将 deployment/redis 缩容至 0，观测缓存命中率跌落、超时降级与恢复
./scripts/exp-b-redis-outage.sh 2>&1 | tee exp-b.log

# 实验 C：将 statefulset/postgres 缩容至 0，计时 T0~T6 探针摘流与告警响应（加 --bounce-test 验证 for: 2m 防抖）
./scripts/exp-c-postgres-outage.sh 2>&1 | tee exp-c.log
```

**已完成的实测摘要**（2027-01-02 · GitHub Codespaces 4C16G · `kind v0.27.0` / Kubernetes `v1.32.2` · 详细数据、PromQL 函数逐条精讲、原始日志与截图见 [Stage 3 实验记录](docs/notes/stage03-monitoring-and-fault-drills.md)）：

| 实验 | 场景与注入方式 | 核心实测结果 | 告警与隔离表现 |
| --- | --- | --- | --- |
| **实验 A** | `warm` / `cold`（3×100 并发）/ `limit`（9×10s `@60 req/s`） | 300 次冷击穿仅 **`8`** 次 PG `idx_scan`（削减 **`97.3%`**）；穿透累计精准拦截 **`2,606`** 次 HTTP `429`（单轮放行稳锁 `310 ~ 312`），`P99` 因 Fail-fast 降至 `2.39 ms` | `CloudTaskOriginRateLimitHigh` 完整走完 `inactive → pending → firing → inactive` |
| **实验 B** | `deployment/redis` 缩容至 `0` | `Cache Hit Ratio` 从 `100%` 跌至 **`0%`** 后恢复至 **`98.99%`**；`cache error` 最高 `9.78 ops/s`；吞吐 `5,456 → 74.87 → 4,929 req/s`；单热 Key 因 `3×100ms` 超时被 `singleflight` 合并 **`78.40%`** 未触发 `429` | `/readyz` 保持 `200`（`3/3 Ready`），业务 `100% HTTP 200`；`P99` 飙至 `497 ms` 触发 `CloudTaskHighP99Latency` 进入 **`pending`** |
| **实验 C** | `statefulset/postgres` 缩容至 `0` | `T1` `/readyz` `503`（`+0s`）→ `T2` 摘流（**`+15s`**，吻合 `5s×3`）→ `T3` `pending`（`+28s`）→ `T4` `firing`（**`+146s`**）→ 恢复后 `T5` `3/3 Ready`（`+10s`）→ `T6` 恢复（`+31s`） | `/healthz` 始终 `200`，重启增量 **`0`**，Pod SD 抓取目标数保持 **`3`**（故障不断链） |

---

## 告警规则与资源预算

### 告警规则（[03-prometheus-rules.yaml](k8s/monitoring/03-prometheus-rules.yaml)）

| 告警名称 | 级别 | 防抖窗口（`for`） | 触发条件 |
| --- | --- | --- | --- |
| `CloudTaskOriginRateLimitHigh` | `warning` | `1m` | `task_read_origin` 最近 `1m` 的 `429` 拒绝速率 `> 1 req/s` |
| `CloudTaskHighP99Latency` | `warning` | `2m` | 路由 P99 延迟 `> 250ms`（`[2m]`）且请求速率 `> 0.5 req/s` |
| `CloudTaskPodReadinessDegraded` | `critical` | `2m` | 就绪副本数 / 期望副本数 `< 100%`（容忍约 `46s` 单 Pod 自愈窗口） |
| `CloudTaskPodFrequentRestarts` | `warning` | `1m` | 任意 API 容器 `10m` 内重启次数 `>= 2` |

### `monitoring` 命名空间资源预算

| 组件 | Requests（CPU / 内存） | Limits（CPU / 内存） |
| --- | --- | --- |
| Prometheus（`v3.13.7`） | `100m` / `192Mi` | `500m` / `512Mi` |
| Grafana（`11.6.0`） | `50m` / `128Mi` | `300m` / `256Mi` |
| kube-state-metrics（`v2.15.0`） | `10m` / `32Mi` | `100m` / `96Mi` |
| **合计** | **`160m` / `352Mi`** | **`900m` / `864Mi`** |

---

## 静态与在线验收

静态配置、告警规则语法与单元测试（通过 `prom/prometheus:v3.13.7` 运行 `promtool` 校验，含 `for` 防抖单测）：

```bash
./scripts/verify-monitoring.sh --static
```

在线集群端到端检查（验证至少 3 个 `cloudtask-api`、`prometheus` 与 `kube-state-metrics` 目标均为 `UP`，4 条告警规则均已加载，且 Grafana 已自动预置 `cloudtask-overview` 看板）：

```bash
./scripts/verify-monitoring.sh
```

---

## 实验笔记索引

- [Day 1｜Prometheus 自采集与故障判断](docs/notes/day01-prometheus-self-scrape.md)：拉取链路、`up` / 空向量排障口径、指标与标签设计原则。
- [Stage 3｜监控验证与故障演练实验记录](docs/notes/stage03-monitoring-and-fault-drills.md)：3 副本理论换算、14 条核心 PromQL 与函数逐条精讲、实验 A/B/C 实测数据、日志摘录、截图证据与排障踩坑记录。
