# observability-lab

Lightweight observability lab for [`Im-Sage/cloudtask-go`](https://github.com/Im-Sage/cloudtask-go), progressing from local Docker Compose self-scraping (Stage 1) to a Kubernetes (`kind`) monitoring stack with native service discovery, alerting rules, and auto-provisioned Grafana dashboards (Stage 2).

## Repository Layout

```text
observability-lab/
├── .devcontainer/
│   ├── devcontainer.json                  # 4C16G GitHub Codespaces config (DinD, kubectl, kind, Go)
│   └── post-create.sh                     # Installs kind and verifies CLI tooling
├── compose.yaml                           # [Stage 1] Local Docker Compose Prometheus
├── compose.cloudtask.yaml                 # [Stage 1] Shared Docker network overlay
├── prometheus/
│   └── prometheus.yml                     # [Stage 1] Static scrape config
├── k8s/
│   ├── kind-cluster.yaml                  # Single-node kind cluster (NodePort -> 127.0.0.1)
│   └── monitoring/
│       ├── 00-namespace.yaml              # monitoring namespace
│       ├── 01-prometheus-rbac.yaml        # Read-only RBAC for Kubernetes Pod SD
│       ├── 02-prometheus-config.yaml      # ConfigMap: prometheus.yml (kubernetes_sd_configs)
│       ├── 03-prometheus-rules.yaml       # ConfigMap: 4 alerting rules (rate limit, P99, readiness, restarts)
│       ├── 04-prometheus-deploy.yaml      # Lightweight Prometheus v3.13.7 (12h / 512MB)
│       ├── 05-kube-state-metrics.yaml     # Scoped kube-state-metrics v2.15.0 (~32MiB)
│       ├── 06-grafana-provisioning.yaml   # Auto-provisioned Prometheus datasource + dashboard provider
│       ├── 07-grafana-deploy.yaml         # Lightweight Grafana 11.6.0
│       └── tests/
│           └── alerting_rules_test.yml    # promtool unit tests (including `for` anti-flapping)
├── grafana/
│   └── dashboards/
│       └── cloudtask-overview.json        # Auto-loaded dashboard (QPS, status breakdown, P95/P99, cache, 429)
├── scripts/
│   ├── up-kind-lab.sh                     # One-click kind + cloudtask-api + monitoring launcher
│   ├── verify-monitoring.sh               # Static (`--static`) and live cluster verification
│   ├── down-kind-lab.sh                   # Tear down kind cluster
│   ├── lib-experiment.sh                  # Shared helper library (port-forward, k6, PromQL snapshots)
│   ├── exp-a-hotspot-ratelimit.sh         # [Stage 3] warm/cold/limit coalescing & 429 alert drill
│   ├── exp-b-redis-outage.sh              # [Stage 3] Redis outage graceful-degradation drill
│   └── exp-c-postgres-outage.sh           # [Stage 3] PostgreSQL outage /readyz & readiness alert drill
└── docs/
    └── notes/
        ├── day01-prometheus-self-scrape.md
        └── stage03-monitoring-and-fault-drills.md  # [Stage 3] PromQL reference & live drill report
```

## Quick Start (Stage 2: kind + Codespaces)

1. Open this repo in GitHub Codespaces (4C16G preset via `.devcontainer/devcontainer.json`), or locally with `docker`, `kind`, `kubectl`, `jq`, and `curl`.
2. Bring up the full stack (builds `cloudtask-api:local` from `../cloudtask-go` so `/metrics` is enabled without touching `cloudtask-go`):

   ```bash
   ./scripts/up-kind-lab.sh
   ```

3. Access services (forwarded automatically in Codespaces):
   - **CloudTask API**: `http://127.0.0.1:8080`
   - **Prometheus UI**: `http://127.0.0.1:9090`
   - **Grafana Dashboard**: `http://127.0.0.1:3000` (anonymous Viewer enabled; admin login `admin` / `admin`)

4. Clean up the kind cluster:

   ```bash
   ./scripts/down-kind-lab.sh
   ```

## Stage 3: Monitoring Verification & Fault Drills

With the `kind` stack running, run the reproducible end-to-end experiments (`k6` CLI is used if installed; otherwise Docker falls back to `grafana/k6:0.54.0` automatically) and record metrics/screenshots in [`docs/notes/stage03-monitoring-and-fault-drills.md`](docs/notes/stage03-monitoring-and-fault-drills.md):

```bash
# Experiment A: hotspot singleflight coalescing & sustained 429 rate-limit alert (add --quick for 10s debounce test)
./scripts/exp-a-hotspot-ratelimit.sh --wait-resolve

# Experiment B: Redis outage (scale to 0) graceful degradation & recovery
./scripts/exp-b-redis-outage.sh

# Experiment C: PostgreSQL outage (scale to 0) /readyz detachment & readiness alert (add --bounce-test for anti-flapping)
./scripts/exp-c-postgres-outage.sh
```

## Verification

Static config, alerting rule syntax, and unit tests (including `for` debounce checks via `prom/prometheus:v3.13.7`):

```bash
./scripts/verify-monitoring.sh --static
```

Full live cluster check (verifies >=3 `cloudtask-api` targets + `prometheus` + `kube-state-metrics` are `UP`, all 4 rules are loaded, and Grafana dashboard `cloudtask-overview` is provisioned):

```bash
./scripts/verify-monitoring.sh
```

## Resource Budget (`monitoring` Namespace)

| Component | Requests (CPU / Mem) | Limits (CPU / Mem) |
|---|---|---|
| Prometheus (`v3.13.7`) | `100m` / `192Mi` | `500m` / `512Mi` |
| Grafana (`11.6.0`) | `50m` / `128Mi` | `300m` / `256Mi` |
| kube-state-metrics (`v2.15.0`) | `10m` / `32Mi` | `100m` / `96Mi` |
| **Total** | **`160m` / `352Mi`** | **`900m` / `864Mi`** |

## Alerting Rules

| Alert | Severity | Window (`for`) | Trigger |
|---|---|---|---|
| `CloudTaskOriginRateLimitHigh` | `warning` | `1m` | `task_read_origin` 429 rejection rate > `1 req/s` (`[1m]`) |
| `CloudTaskHighP99Latency` | `warning` | `2m` | Route P99 latency > `250ms` (`[2m]`) with rate > `0.5 req/s` |
| `CloudTaskPodReadinessDegraded` | `critical` | `2m` | Ready replicas / desired replicas < `100%` (tolerates ~46s self-healing) |
| `CloudTaskPodFrequentRestarts` | `warning` | `1m` | Container restarts >= `2` within `10m` |
