#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/lib-experiment.sh
source "${SCRIPT_DIR}/lib-experiment.sh"

BOUNCE_TEST="false"
PG_SCALED_DOWN="false"

usage() {
  cat <<'EOF'
Usage: ./scripts/exp-c-postgres-outage.sh [OPTIONS]

Experiment C: PostgreSQL dependency outage drill (scale statefulset/postgres to 0).
Measures exact timeline T0..T6 across /readyz 503, Kubelet NotReady detachment, /healthz isolation (0 restarts),
Prometheus Pod SD up=1 continuity, and CloudTaskPodReadinessDegraded pending -> firing -> resolved transitions.
Automatically restores statefulset/postgres to 1 replica on exit.

Options:
  --bounce-test   Restore PostgreSQL ~20s after alert enters pending (total outage < 2m) to verify for: 2m anti-flapping.
  -h, --help      Show this help message and exit.

Environment Variables:
  TASK_ID              Existing task ID for final readback verification (default: auto-detect/seed ID 1)
  POD_PROBE_PORT       Local port for direct Pod port-forward (default: 18081)
  MAX_OUTAGE_WAIT      Max seconds to poll outage milestones T1..T4 (default: 240)
  MAX_RECOVER_WAIT     Max seconds to poll recovery milestones T5..T6 (default: 120)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bounce-test)
        BOUNCE_TEST="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "ERROR: unknown option '$1'" >&2
        usage >&2
        exit 2
        ;;
    esac
  done
}

restore_postgres_and_cleanup() {
  if [[ "${PG_SCALED_DOWN}" == "true" ]]; then
    log_warn "Safety trap: restoring statefulset/postgres to 1 replica..."
    kubectl -n "${APP_NAMESPACE}" scale statefulset/postgres --replicas=1 >/dev/null 2>&1 || true
    kubectl -n "${APP_NAMESPACE}" rollout status statefulset/postgres --timeout=180s >/dev/null 2>&1 || true
    kubectl -n "${APP_NAMESPACE}" rollout status deployment/cloudtask-api --timeout=180s >/dev/null 2>&1 || true
    PG_SCALED_DOWN="false"
  fi
  cleanup_port_forwards
}

get_ready_replicas() {
  local val
  val="$(kubectl -n "${APP_NAMESPACE}" get deployment cloudtask-api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  printf '%s' "${val:-0}"
}

get_ready_endpoints() {
  kubectl -n "${APP_NAMESPACE}" get endpointslice -l kubernetes.io/service-name=cloudtask-api -o json 2>/dev/null \
    | jq -r '[.items[].endpoints[]? | select(.conditions.ready == true)] | length' \
    || printf '0'
}

main() {
  parse_args "$@"
  trap restore_postgres_and_cleanup EXIT

  require_cmd kubectl
  require_cmd curl
  require_cmd jq

  local pod_probe_port="${POD_PROBE_PORT:-18081}"
  local max_outage_wait="${MAX_OUTAGE_WAIT:-240}"
  local max_recover_wait="${MAX_RECOVER_WAIT:-120}"

  log_step "Experiment C pre-flight checks"
  ensure_cluster_healthy
  ensure_api_url
  ensure_prom_url
  ensure_seed_task

  local sample_pod
  sample_pod="$(kubectl -n "${APP_NAMESPACE}" get pods -l app=cloudtask-api -o jsonpath='{.items[0].metadata.name}')"
  if [[ -z "${sample_pod}" ]]; then
    echo "ERROR: no cloudtask-api pods found in namespace ${APP_NAMESPACE}." >&2
    exit 1
  fi
  start_pod_port_forward "${sample_pod}" "${pod_probe_port}" 8080

  # Stage C1: Baseline
  log_step "Stage C1: PostgreSQL healthy baseline (direct probe Pod: ${sample_pod})"
  local r_code h_code init_ready init_alert
  r_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "${POD_PROBE_URL}/readyz" || echo "000")"
  h_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "${POD_PROBE_URL}/healthz" || echo "000")"
  init_ready="$(get_ready_replicas)"
  init_alert="$(prom_alert_state "CloudTaskPodReadinessDegraded")"
  log_info "Baseline: /readyz=${r_code}, /healthz=${h_code}, readyReplicas=${init_ready}, CloudTaskPodReadinessDegraded=${init_alert}"
  print_prom_snapshot "C1-postgres-healthy-baseline"

  # Stage C2: Inject PostgreSQL outage
  local t0_epoch t0_utc
  local t1_readyz="N/A" t2_unready="N/A" t3_pending="N/A" t4_firing="N/A"
  local t1_ts="-" t2_ts="-" t3_ts="-" t4_ts="-"

  log_step "Stage C2: scaling statefulset/postgres to 0 replicas (bounce-test=${BOUNCE_TEST})"
  t0_epoch="$(date +%s)"
  t0_utc="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  PG_SCALED_DOWN="true"
  kubectl -n "${APP_NAMESPACE}" scale statefulset/postgres --replicas=0

  local now elapsed ready_reps ready_eps alert_state
  while true; do
    now="$(date +%s)"
    elapsed="$(( now - t0_epoch ))"
    if [[ "${elapsed}" -ge "${max_outage_wait}" ]]; then
      log_warn "Reached MAX_OUTAGE_WAIT=${max_outage_wait}s without completing all milestones."
      break
    fi

    r_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${POD_PROBE_URL}/readyz" || echo "000")"
    h_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${POD_PROBE_URL}/healthz" || echo "000")"
    ready_reps="$(get_ready_replicas)"
    ready_eps="$(get_ready_endpoints)"
    alert_state="$(prom_alert_state "CloudTaskPodReadinessDegraded")"

    if [[ "${t1_readyz}" == "N/A" && "${r_code}" == "503" ]]; then
      t1_readyz="+${elapsed}s"
      t1_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T1 ${t1_readyz}] Direct Pod /readyz returned 503 (/healthz=${h_code})"
    fi

    if [[ "${t2_unready}" == "N/A" && "${ready_reps}" == "0" ]]; then
      t2_unready="+${elapsed}s"
      t2_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T2 ${t2_unready}] Deployment readyReplicas=0, EndpointSlice ready endpoints=${ready_eps}"
    fi

    if [[ "${t3_pending}" == "N/A" && ( "${alert_state}" == "pending" || "${alert_state}" == "firing" ) ]]; then
      t3_pending="+${elapsed}s"
      t3_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T3 ${t3_pending}] CloudTaskPodReadinessDegraded entered ${alert_state}"
      if [[ "${BOUNCE_TEST}" == "true" ]]; then
        log_info "Bounce-test mode: waiting 20s then verifying alert stays pending (no false firing)..."
        sleep 20
        alert_state="$(prom_alert_state "CloudTaskPodReadinessDegraded")"
        log_info "Bounce-test check after +20s: state=${alert_state} (expected pending)"
        break
      fi
    fi

    if [[ "${t4_firing}" == "N/A" && "${alert_state}" == "firing" ]]; then
      t4_firing="+${elapsed}s"
      t4_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T4 ${t4_firing}] CONFIRMED: CloudTaskPodReadinessDegraded is FIRING!"
      break
    fi

    sleep 2
  done

  local restarts_10m up_targets
  restarts_10m="$(prom_query_scalar "sum(increase(kube_pod_container_status_restarts_total{namespace=\"${APP_NAMESPACE}\", pod=~\"cloudtask-api-.*\"}[10m]))")"
  up_targets="$(prom_query_scalar 'count(up{job="cloudtask-api"} == 1)')"
  log_info "Isolation checks during outage: restarts_10m=${restarts_10m} (expected 0), up{job=\"cloudtask-api\"}==1 count=${up_targets} (expected 3)"
  print_prom_snapshot "C2-postgres-down-peak"

  # Stage C3: Restore PostgreSQL and measure recovery
  local t_recover_start t_recover_utc
  local t5_ready="N/A" t6_resolved="N/A"
  local t5_ts="-" t6_ts="-"

  log_step "Stage C3: restoring statefulset/postgres to 1 replica"
  t_recover_start="$(date +%s)"
  t_recover_utc="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  kubectl -n "${APP_NAMESPACE}" scale statefulset/postgres --replicas=1
  kubectl -n "${APP_NAMESPACE}" rollout status statefulset/postgres --timeout=180s

  while true; do
    now="$(date +%s)"
    elapsed="$(( now - t_recover_start ))"
    if [[ "${elapsed}" -ge "${max_recover_wait}" ]]; then
      log_warn "Reached MAX_RECOVER_WAIT=${max_recover_wait}s before full recovery."
      break
    fi

    r_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "${POD_PROBE_URL}/readyz" || echo "000")"
    ready_reps="$(get_ready_replicas)"
    alert_state="$(prom_alert_state "CloudTaskPodReadinessDegraded")"

    if [[ "${t5_ready}" == "N/A" && "${ready_reps}" == "3" && "${r_code}" == "200" ]]; then
      t5_ready="+${elapsed}s"
      t5_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T5 ${t5_ready}] Recovered: readyReplicas=3 and direct Pod /readyz=200"
    fi

    if [[ "${t5_ready}" != "N/A" && "${t6_resolved}" == "N/A" && "${alert_state}" == "inactive" ]]; then
      t6_resolved="+${elapsed}s"
      t6_ts="$(date -u '+%H:%M:%SZ')"
      log_info "[T6 ${t6_resolved}] CONFIRMED: CloudTaskPodReadinessDegraded resolved to inactive"
      break
    fi

    sleep 2
  done

  PG_SCALED_DOWN="false"
  local verify_task_code
  verify_task_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${API_URL}/tasks/${TASK_ID}" || echo "000")"
  log_info "Post-recovery API check GET /tasks/${TASK_ID}: HTTP ${verify_task_code}"
  print_prom_snapshot "C3-postgres-recovered"

  cat <<EOF

===== Experiment C Timeline Summary (bounce-test=${BOUNCE_TEST}) =====
| 里程碑 | 基准 | 时间戳 (UTC) | 相对耗时 |
| --- | --- | --- | --- |
| T0 注入故障（PG 缩容至 0） | 起点 | ${t0_utc} | +0s |
| T1 直连 Pod /readyz 返回 503 | 相对 T0 | ${t1_ts} | ${t1_readyz} |
| T2 readyReplicas=0 且摘流 | 相对 T0 | ${t2_ts} | ${t2_unready} |
| T3 告警进入 pending | 相对 T0 | ${t3_ts} | ${t3_pending} |
| T4 告警进入 firing | 相对 T0 | ${t4_ts} | ${t4_firing} |
| 恢复起点（PG 扩容至 1） | 恢复起点 | ${t_recover_utc} | +0s |
| T5 恢复 3/3 Ready 且 /readyz=200 | 相对恢复 | ${t5_ts} | ${t5_ready} |
| T6 告警恢复 inactive | 相对恢复 | ${t6_ts} | ${t6_resolved} |
=====================================================================
EOF

  log_step "Experiment C completed (PostgreSQL restored to 1/1)."
}

main "$@"
