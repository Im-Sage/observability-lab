#!/usr/bin/env bash
# Shared helper library for observability-lab Stage 3 experiments.
# Source this file from scripts/exp-*.sh after setting SCRIPT_DIR and LAB_DIR.

set -euo pipefail

LAB_DIR="${LAB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
APP_NAMESPACE="${APP_NAMESPACE:-cloudtask-dev}"
MON_NAMESPACE="${MON_NAMESPACE:-monitoring}"
CLOUDTASK_REPO_DIR="${CLOUDTASK_REPO_DIR:-$(cd "${LAB_DIR}/.." && pwd)/cloudtask-go}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:0.54.0}"
SCRAPE_WAIT_SECONDS="${SCRAPE_WAIT_SECONDS:-18}"

API_URL="${API_URL:-}"
PROM_URL="${PROM_URL:-}"
POD_PROBE_URL="${POD_PROBE_URL:-}"
TASK_ID="${TASK_ID:-}"
EXP_PF_PIDS=()

log_info() {
  printf '[%s] [INFO] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

log_step() {
  printf '\n[%s] ==> %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

log_warn() {
  printf '[%s] [WARN] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: required command '$1' not found." >&2
    exit 1
  }
}

cleanup_port_forwards() {
  local pid
  for pid in "${EXP_PF_PIDS[@]:-}"; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
  EXP_PF_PIDS=()
}

_wait_http_ready() {
  local url="$1"
  local attempts="${2:-20}"
  local i
  for i in $(seq 1 "${attempts}"); do
    if curl -fsS --max-time 2 "${url}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

# Start port-forward in the parent shell (never inside $(...)) so cleanup_port_forwards owns the PID.
ensure_api_url() {
  local direct_url="${API_URL:-http://127.0.0.1:8080}"
  if curl -fsS --max-time 2 "${direct_url}/healthz" >/dev/null 2>&1; then
    API_URL="${direct_url}"
    log_info "Using CloudTask API at ${API_URL}"
    return 0
  fi

  local pf_port="${API_PF_PORT:-18080}"
  kubectl -n "${APP_NAMESPACE}" port-forward svc/cloudtask-api "${pf_port}:8080" </dev/null >/dev/null 2>&1 &
  EXP_PF_PIDS+=("$!")
  API_URL="http://127.0.0.1:${pf_port}"

  if _wait_http_ready "${API_URL}/healthz" 20; then
    log_info "Port-forwarded CloudTask API to ${API_URL}"
    return 0
  fi

  echo "ERROR: could not reach CloudTask API via ${direct_url} or port-forward ${API_URL}" >&2
  exit 1
}

ensure_prom_url() {
  local direct_url="${PROM_URL:-http://127.0.0.1:9090}"
  if curl -fsS --max-time 2 "${direct_url}/-/ready" >/dev/null 2>&1; then
    PROM_URL="${direct_url}"
    log_info "Using Prometheus at ${PROM_URL}"
    return 0
  fi

  local pf_port="${PROM_PF_PORT:-19090}"
  kubectl -n "${MON_NAMESPACE}" port-forward svc/prometheus "${pf_port}:9090" </dev/null >/dev/null 2>&1 &
  EXP_PF_PIDS+=("$!")
  PROM_URL="http://127.0.0.1:${pf_port}"

  if _wait_http_ready "${PROM_URL}/-/ready" 20; then
    log_info "Port-forwarded Prometheus to ${PROM_URL}"
    return 0
  fi

  echo "ERROR: could not reach Prometheus via ${direct_url} or port-forward ${PROM_URL}" >&2
  exit 1
}

# Port-forward directly to a specific Pod so /readyz and /healthz remain reachable after Service detaches NotReady endpoints.
start_pod_port_forward() {
  local pod_name="$1"
  local local_port="${2:-18081}"
  local remote_port="${3:-8080}"

  kubectl -n "${APP_NAMESPACE}" port-forward "pod/${pod_name}" "${local_port}:${remote_port}" </dev/null >/dev/null 2>&1 &
  EXP_PF_PIDS+=("$!")
  POD_PROBE_URL="http://127.0.0.1:${local_port}"

  if _wait_http_ready "${POD_PROBE_URL}/healthz" 20; then
    log_info "Port-forwarded Pod ${APP_NAMESPACE}/${pod_name} to ${POD_PROBE_URL}"
    return 0
  fi

  echo "ERROR: could not reach Pod ${APP_NAMESPACE}/${pod_name} via ${POD_PROBE_URL}" >&2
  exit 1
}

ensure_cluster_healthy() {
  log_info "Checking cluster readiness (${APP_NAMESPACE} & ${MON_NAMESPACE})..."
  kubectl cluster-info >/dev/null 2>&1 || {
    echo "ERROR: kubectl cannot connect to cluster. Run ./scripts/up-kind-lab.sh first." >&2
    exit 1
  }
  kubectl -n "${APP_NAMESPACE}" rollout status statefulset/postgres --timeout=60s >/dev/null
  kubectl -n "${APP_NAMESPACE}" rollout status deployment/redis --timeout=60s >/dev/null
  kubectl -n "${APP_NAMESPACE}" rollout status deployment/cloudtask-api --timeout=60s >/dev/null
  kubectl -n "${MON_NAMESPACE}" rollout status deployment/prometheus --timeout=60s >/dev/null
  log_info "Cluster workloads are healthy (postgres, redis, cloudtask-api, prometheus)."
}

ensure_seed_task() {
  local status
  if [[ -n "${TASK_ID}" ]]; then
    status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${API_URL}/tasks/${TASK_ID}" || echo "000")"
    if [[ "${status}" != "200" ]]; then
      echo "ERROR: specified TASK_ID=${TASK_ID} returned HTTP ${status} (expected 200)." >&2
      exit 1
    fi
    log_info "Using specified TASK_ID=${TASK_ID}"
    return 0
  fi

  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${API_URL}/tasks/1" || echo "000")"
  if [[ "${status}" == "200" ]]; then
    TASK_ID="1"
    log_info "Using existing seed task TASK_ID=1"
    return 0
  fi

  local created
  created="$(curl -fsS --max-time 5 -X POST "${API_URL}/tasks" \
    -H 'Content-Type: application/json' \
    -d '{"title":"stage3-observability-seed","description":"seed task for observability-lab"}')"
  TASK_ID="$(printf '%s' "${created}" | jq -r '.id // empty')"
  if [[ -z "${TASK_ID}" ]]; then
    echo "ERROR: failed to create seed task: ${created}" >&2
    exit 1
  fi

  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${API_URL}/tasks/${TASK_ID}" || echo "000")"
  if [[ "${status}" != "200" ]]; then
    echo "ERROR: created seed task TASK_ID=${TASK_ID} returned HTTP ${status} on readback." >&2
    exit 1
  fi
  log_info "Created and verified seed task TASK_ID=${TASK_ID}"
}

# Exact cache key format matches cloudtask-go/internal/cache/task_cache.go taskKey2().
clear_redis_task_key() {
  local task_id="$1"
  kubectl -n "${APP_NAMESPACE}" exec deployment/redis -- sh -ec \
    'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli DEL "cloudtask:task:'"${task_id}"':v2"' >/dev/null
}

pg_tasks_idx_scan() {
  sleep 1
  kubectl -n "${APP_NAMESPACE}" exec statefulset/postgres -- \
    psql -U app -d cloudtask -tAc \
    "SELECT COALESCE(idx_scan, 0) FROM pg_stat_user_tables WHERE relname = 'tasks';" \
    | tr -d '[:space:]'
}

# Run k6 natively when available, otherwise via Docker-in-Docker using host networking.
run_k6() {
  local allow_threshold_fail="$1"
  shift
  local script_path="${CLOUDTASK_REPO_DIR}/benchmarks/task-read.js"

  if [[ ! -f "${script_path}" ]]; then
    echo "ERROR: benchmark script not found at ${script_path} (set CLOUDTASK_REPO_DIR if needed)." >&2
    exit 1
  fi

  local rc=0
  if command -v k6 >/dev/null 2>&1; then
    k6 run "$@" "${script_path}" || rc=$?
  else
    require_cmd docker
    docker run --rm -i --network host \
      -v "${CLOUDTASK_REPO_DIR}/benchmarks:/benchmarks:ro" \
      "${K6_IMAGE}" run "$@" /benchmarks/task-read.js || rc=$?
  fi

  if [[ "${rc}" -eq 0 ]]; then
    return 0
  fi
  if [[ "${rc}" -eq 99 && "${allow_threshold_fail}" == "true" ]]; then
    log_info "k6 exited with code 99 (threshold crossed as expected during fault/429 test)."
    return 0
  fi
  echo "ERROR: k6 failed with exit code ${rc}" >&2
  return "${rc}"
}

prom_query_scalar() {
  local promql="$1"
  local default_val="${2:-0}"
  local raw
  raw="$(curl -fsS --get "${PROM_URL}/api/v1/query" \
    --data-urlencode "query=${promql}" \
    | jq -r '.data.result[0].value[1] // empty')"

  case "${raw}" in
    ""|"NaN"|"nan"|"+Inf"|"-Inf"|"Inf")
      printf '%s' "${default_val}"
      ;;
    *)
      awk -v v="${raw}" 'BEGIN { printf "%.2f", v + 0 }'
      ;;
  esac
}

prom_alert_state() {
  local alertname="$1"
  curl -fsS "${PROM_URL}/api/v1/rules?type=alert" \
    | jq -r --arg name "${alertname}" '
      [ .data.groups[].rules[]
        | select(.type == "alerting" and .name == $name)
        | (if (.alerts | any(.state == "firing")) then "firing"
           elif (.alerts | any(.state == "pending")) then "pending"
           else "inactive" end)
      ]
      | if any(. == "firing") then "firing"
        elif any(. == "pending") then "pending"
        else "inactive" end
    '
}

print_prom_snapshot() {
  local phase_name="$1"
  local ts_utc
  ts_utc="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

  local total_qps http_429_qps origin_rl_rate p99_ms cache_hit_pct cache_err_rate sf_merge_pct db_slots_max ready_replicas
  local alert_rl alert_p99 alert_ready alert_restart

  total_qps="$(prom_query_scalar 'sum(rate(cloudtask_http_requests_total{job="cloudtask-api"}[1m]))')"
  http_429_qps="$(prom_query_scalar 'sum(rate(cloudtask_http_requests_total{job="cloudtask-api", status="429"}[1m]))')"
  origin_rl_rate="$(prom_query_scalar 'sum(rate(cloudtask_rate_limit_rejected_total{job="cloudtask-api", resource="task_read_origin"}[1m]))')"
  p99_ms="$(prom_query_scalar '1000 * histogram_quantile(0.99, sum by (le) (rate(cloudtask_http_request_duration_seconds_bucket{job="cloudtask-api"}[2m])))')"
  cache_hit_pct="$(prom_query_scalar '100 * sum(rate(cloudtask_cache_requests_total{job="cloudtask-api", result=~"hit|negative_hit"}[1m])) / clamp_min(sum(rate(cloudtask_cache_requests_total{job="cloudtask-api"}[1m])), 1e-9)')"
  cache_err_rate="$(prom_query_scalar 'sum(rate(cloudtask_cache_requests_total{job="cloudtask-api", result="error"}[1m]))')"
  sf_merge_pct="$(prom_query_scalar '100 * sum(rate(cloudtask_singleflight_calls_total{job="cloudtask-api", result="shared"}[1m])) / clamp_min(sum(rate(cloudtask_singleflight_calls_total{job="cloudtask-api"}[1m])), 1e-9)')"
  db_slots_max="$(prom_query_scalar 'sum(max_over_time(cloudtask_db_load_slots_in_use{job="cloudtask-api"}[1m]))')"
  ready_replicas="$(prom_query_scalar "sum(kube_deployment_status_replicas_ready{namespace=\"${APP_NAMESPACE}\", deployment=\"cloudtask-api\"})")"

  alert_rl="$(prom_alert_state "CloudTaskOriginRateLimitHigh")"
  alert_p99="$(prom_alert_state "CloudTaskHighP99Latency")"
  alert_ready="$(prom_alert_state "CloudTaskPodReadinessDegraded")"
  alert_restart="$(prom_alert_state "CloudTaskPodFrequentRestarts")"

  cat <<EOF

----- Prometheus Snapshot: ${phase_name} (${ts_utc}) -----
  Total QPS (1m)         : ${total_qps} req/s
  HTTP 429 QPS (1m)      : ${http_429_qps} req/s
  Origin RL 429 (1m)     : ${origin_rl_rate} req/s
  Global P99 (2m)        : ${p99_ms} ms
  Cache Hit Ratio (1m)   : ${cache_hit_pct} %
  Cache Error Rate (1m)  : ${cache_err_rate} ops/s
  Singleflight Merge (1m): ${sf_merge_pct} %
  Max DB Load Slots (1m) : ${db_slots_max}
  Ready Replicas         : ${ready_replicas}
  Alerts                 : RL=${alert_rl}, P99=${alert_p99}, Ready=${alert_ready}, Restart=${alert_restart}

Markdown row:
| \`${phase_name}\` | ${ts_utc} | ${total_qps} | ${http_429_qps} | ${origin_rl_rate} | ${p99_ms} ms | ${cache_hit_pct}% | ${cache_err_rate} | ${sf_merge_pct}% | ${db_slots_max} | ${ready_replicas} | RL:\`${alert_rl}\` / Ready:\`${alert_ready}\` |
--------------------------------------------------------------------
EOF
}
