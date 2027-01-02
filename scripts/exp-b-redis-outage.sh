#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/lib-experiment.sh
source "${SCRIPT_DIR}/lib-experiment.sh"

REDIS_SCALED_DOWN="false"

usage() {
  cat <<'EOF'
Usage: ./scripts/exp-b-redis-outage.sh [OPTIONS]

Experiment B: Redis dependency outage drill (scale deployment/redis to 0).
Verifies cache hit ratio dropping to 0%, cache error surge, DB origin fallback (with 429 protection on bursts),
and /readyz remaining 200 (Ready 3/3) because /readyz only checks PostgreSQL.
Automatically restores deployment/redis to 1 replica on exit.

Options:
  -h, --help      Show this help message and exit.

Environment Variables:
  WARM_VUS             VUs for Stage B1 baseline & Stage B3 recovery MODE=warm (default: 20)
  STEADY_RPS           Steady low-rate requests/sec in Stage B2-a (< 30 req/s cluster limiter; default: 15)
  STEADY_SECONDS       Duration in seconds for Stage B2-a steady fallback traffic (default: 20)
  BURST_VUS            VUs for Stage B2-b high-concurrency hot-key burst hitting 429 limiter (default: 20)
  TASK_ID              Existing task ID (default: auto-detect/seed ID 1)
  CLOUDTASK_REPO_DIR   Path to cloudtask-go checkout (default: ../cloudtask-go)
  K6_IMAGE             Docker image if k6 CLI is absent (default: grafana/k6:0.54.0)
  SCRAPE_WAIT_SECONDS  Wait time after each phase before reading Prometheus snapshot (default: 18)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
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

restore_redis_and_cleanup() {
  if [[ "${REDIS_SCALED_DOWN}" == "true" ]]; then
    log_warn "Safety trap: restoring deployment/redis to 1 replica..."
    kubectl -n "${APP_NAMESPACE}" scale deployment/redis --replicas=1 >/dev/null 2>&1 || true
    kubectl -n "${APP_NAMESPACE}" rollout status deployment/redis --timeout=120s >/dev/null 2>&1 || true
    REDIS_SCALED_DOWN="false"
  fi
  cleanup_port_forwards
}

wait_redis_pods_gone() {
  local i pods
  for i in $(seq 1 30); do
    pods="$(kubectl -n "${APP_NAMESPACE}" get pods -l app=redis -o name 2>/dev/null || true)"
    if [[ -z "${pods}" ]]; then
      log_info "Confirmed: all Redis pods terminated."
      return 0
    fi
    sleep 1
  done
  log_warn "Redis pods still terminating after 30s: ${pods}"
}

run_steady_traffic() {
  local rps="$1"
  local duration="$2"
  local total=$(( rps * duration ))
  local c200=0 c429=0 cother=0 sec i code
  local interval
  interval="$(awk -v r="${rps}" 'BEGIN { printf "%.4f", 1.0 / r }')"

  log_info "Sending steady traffic: ${rps} req/s for ${duration}s (~${total} reqs) to ${API_URL}/tasks/${TASK_ID}..."
  for sec in $(seq 1 "${duration}"); do
    local t_sec_start t_now sleep_rem
    t_sec_start="$(date +%s)"
    for i in $(seq 1 "${rps}"); do
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "${API_URL}/tasks/${TASK_ID}" || echo "000")"
      case "${code}" in
        200) c200=$(( c200 + 1 )) ;;
        429) c429=$(( c429 + 1 )) ;;
        *)   cother=$(( cother + 1 )) ;;
      esac
      if [[ "${i}" -lt "${rps}" ]]; then
        sleep "${interval}"
      fi
    done
    t_now="$(date +%s)"
    sleep_rem="$(( 1 - (t_now - t_sec_start) ))"
    if [[ "${sleep_rem}" -gt 0 ]]; then
      sleep "${sleep_rem}"
    fi
  done

  log_info "Steady fallback result: HTTP 200=${c200}, HTTP 429=${c429}, other=${cother}"
}

main() {
  parse_args "$@"
  trap restore_redis_and_cleanup EXIT

  require_cmd kubectl
  require_cmd curl
  require_cmd jq

  local warm_vus="${WARM_VUS:-20}"
  local steady_rps="${STEADY_RPS:-15}"
  local steady_seconds="${STEADY_SECONDS:-20}"
  local burst_vus="${BURST_VUS:-20}"

  log_step "Experiment B pre-flight checks"
  ensure_cluster_healthy
  ensure_api_url
  ensure_prom_url
  ensure_seed_task

  # Stage B1: healthy Redis baseline
  log_step "Stage B1: healthy Redis warm baseline (VUS=${warm_vus}, 5s)"
  run_k6 false -e "BASE_URL=${API_URL}" -e MODE=warm -e "ID=${TASK_ID}" -e "VUS=${warm_vus}"
  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  print_prom_snapshot "B1-redis-healthy-baseline"

  # Stage B2: inject Redis outage
  log_step "Stage B2: scaling deployment/redis to 0 replicas"
  REDIS_SCALED_DOWN="true"
  kubectl -n "${APP_NAMESPACE}" scale deployment/redis --replicas=0
  wait_redis_pods_gone

  local readyz_code healthz_code task_code
  readyz_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${API_URL}/readyz" || echo "000")"
  healthz_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${API_URL}/healthz" || echo "000")"
  task_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${API_URL}/tasks/${TASK_ID}" || echo "000")"
  log_info "Immediate probes with Redis down: /readyz=${readyz_code}, /healthz=${healthz_code}, /tasks/${TASK_ID}=${task_code}"
  log_info "Redis EndpointSlice:"
  kubectl -n "${APP_NAMESPACE}" get endpointslice -l kubernetes.io/service-name=redis || true

  # Sub-stage B2-a: steady low-rate traffic below 30 req/s cluster limiter
  log_step "Stage B2-a: steady fallback traffic (${steady_rps} req/s x ${steady_seconds}s)"
  local pg_before pg_after
  pg_before="$(pg_tasks_idx_scan)"
  run_steady_traffic "${steady_rps}" "${steady_seconds}"
  pg_after="$(pg_tasks_idx_scan)"
  log_info "PG tasks idx_scan delta during B2-a steady fallback: $(( pg_after - pg_before )) (${pg_before} -> ${pg_after})"
  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  print_prom_snapshot "B2a-redis-down-steady"

  # Sub-stage B2-b: high-concurrency burst hitting token-bucket fallback (allow k6 exit 99)
  log_step "Stage B2-b: high-concurrency burst with Redis down (MODE=warm, VUS=${burst_vus}, expect 429/errors & k6 exit 99 allowed)"
  run_k6 true -e "BASE_URL=${API_URL}" -e MODE=warm -e "ID=${TASK_ID}" -e "VUS=${burst_vus}"
  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  print_prom_snapshot "B2b-redis-down-burst-429"

  # Stage B3: restore Redis and confirm recovery
  log_step "Stage B3: restoring deployment/redis to 1 replica"
  kubectl -n "${APP_NAMESPACE}" scale deployment/redis --replicas=1
  kubectl -n "${APP_NAMESPACE}" rollout status deployment/redis --timeout=120s
  REDIS_SCALED_DOWN="false"

  log_info "Running recovery warm test (expect 100% 200 OK, exit 0)..."
  run_k6 false -e "BASE_URL=${API_URL}" -e MODE=warm -e "ID=${TASK_ID}" -e "VUS=${warm_vus}"
  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  print_prom_snapshot "B3-redis-recovered"

  log_step "Experiment B completed (Redis restored to 1/1)."
}

main "$@"
