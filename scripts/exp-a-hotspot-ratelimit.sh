#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/lib-experiment.sh
source "${SCRIPT_DIR}/lib-experiment.sh"

QUICK_MODE="false"
WAIT_RESOLVE="false"

usage() {
  cat <<'EOF'
Usage: ./scripts/exp-a-hotspot-ratelimit.sh [OPTIONS]

Experiment A: Hotspot singleflight coalescing & random cold-ID token-bucket rate-limit (429) verification.
Combines cloudtask-go/benchmarks/task-read.js (warm / cold / limit) with live Prometheus queries and alerting checks.

Options:
  --quick         Run only 1 round (10s) of MODE=limit to demonstrate pending anti-flapping debounce (will not fire).
  --wait-resolve  After CloudTaskOriginRateLimitHigh reaches firing, wait until it resolves back to inactive.
  -h, --help      Show this help message and exit.

Environment Variables:
  WARM_VUS             VUs for Stage A1 warm baseline (default: 50)
  COLD_VUS             VUs per wave for Stage A2 cold hotspot burst (default: 100)
  COLD_WAVES           Number of cache-cleared cold waves in Stage A2 (default: 3)
  LIMIT_RATE           Arrival rate (req/s) for Stage A3 MODE=limit (default: 60; > 3x10 req/s cluster limit)
  LIMIT_ROUNDS         Consecutive 10s rounds for Stage A3 (default: 9; --quick sets 1)
  BASE_START_ID        Starting task ID base for Stage A3 (auto-rotates by timestamp to dodge negative cache)
  TASK_ID              Existing task ID for warm/cold stages (default: auto-detect/seed ID 1)
  CLOUDTASK_REPO_DIR   Path to cloudtask-go checkout (default: ../cloudtask-go)
  K6_IMAGE             Docker image if k6 CLI is absent (default: grafana/k6:0.54.0)
  SCRAPE_WAIT_SECONDS  Wait time after load before reading Prometheus snapshot (default: 18)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quick)
        QUICK_MODE="true"
        shift
        ;;
      --wait-resolve)
        WAIT_RESOLVE="true"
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

main() {
  parse_args "$@"
  trap cleanup_port_forwards EXIT

  require_cmd kubectl
  require_cmd curl
  require_cmd jq

  local warm_vus="${WARM_VUS:-50}"
  local cold_vus="${COLD_VUS:-100}"
  local cold_waves="${COLD_WAVES:-3}"
  local limit_rate="${LIMIT_RATE:-60}"
  local limit_rounds="${LIMIT_ROUNDS:-9}"
  if [[ "${QUICK_MODE}" == "true" ]]; then
    limit_rounds="1"
  fi
  local base_start_id="${BASE_START_ID:-$(( 1000000000 + ($(date +%s) % 8000) * 100000 ))}"

  log_step "Experiment A pre-flight checks"
  ensure_cluster_healthy
  ensure_api_url
  ensure_prom_url
  ensure_seed_task

  # Stage A1: warm baseline
  log_step "Stage A1: warm baseline (MODE=warm, ID=${TASK_ID}, VUS=${warm_vus}, 5s)"
  run_k6 false -e "BASE_URL=${API_URL}" -e MODE=warm -e "ID=${TASK_ID}" -e "VUS=${warm_vus}"
  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape (interval=15s)..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  print_prom_snapshot "A1-warm-baseline"

  # Stage A2: cold hotspot + singleflight coalescing across 3 replicas
  log_step "Stage A2: cold hotspot burst (MODE=cold, ID=${TASK_ID}, VUS=${cold_vus}, waves=${cold_waves})"
  local pg_before pg_after pg_delta total_cold_reqs wave
  pg_before="$(pg_tasks_idx_scan)"
  log_info "PG tasks idx_scan before cold waves: ${pg_before}"

  for wave in $(seq 1 "${cold_waves}"); do
    clear_redis_task_key "${TASK_ID}"
    log_info "Cold wave ${wave}/${cold_waves}: cleared cloudtask:task:${TASK_ID}:v2, firing ${cold_vus} concurrent reads..."
    run_k6 false -e "BASE_URL=${API_URL}" -e MODE=cold -e "ID=${TASK_ID}" -e "VUS=${cold_vus}"
    sleep 1
  done

  pg_after="$(pg_tasks_idx_scan)"
  pg_delta="$(( pg_after - pg_before ))"
  total_cold_reqs="$(( cold_waves * cold_vus ))"
  log_info "PG tasks idx_scan after cold waves : ${pg_after} (delta=${pg_delta} vs ${total_cold_reqs} HTTP requests; expected ~1..3 per wave across 3 replicas)"

  log_info "Waiting ${SCRAPE_WAIT_SECONDS}s for Prometheus scrape..."
  sleep "${SCRAPE_WAIT_SECONDS}"
  local sf_leaders sf_shared
  sf_leaders="$(prom_query_scalar 'sum(increase(cloudtask_singleflight_calls_total{job="cloudtask-api", result="leader"}[2m]))')"
  sf_shared="$(prom_query_scalar 'sum(increase(cloudtask_singleflight_calls_total{job="cloudtask-api", result="shared"}[2m]))')"
  log_info "Prometheus 2m singleflight increase: leader=${sf_leaders}, shared=${sf_shared}"
  print_prom_snapshot "A2-cold-singleflight"

  # Stage A3: random cold-ID penetration triggering token-bucket 429 & alert
  log_step "Stage A3: random cold-ID penetration (MODE=limit, RATE=${limit_rate}/s, rounds=${limit_rounds}x10s, BASE_START_ID=${base_start_id})"
  local round round_start_id alert_state
  for round in $(seq 1 "${limit_rounds}"); do
    round_start_id="$(( base_start_id + (round - 1) * 100000 ))"
    log_info "Limit round ${round}/${limit_rounds}: START_ID=${round_start_id} (10s @ ${limit_rate} req/s)"
    run_k6 false -e "BASE_URL=${API_URL}" -e MODE=limit -e "RATE=${limit_rate}" -e "START_ID=${round_start_id}"
    alert_state="$(prom_alert_state "CloudTaskOriginRateLimitHigh")"
    log_info "Alert CloudTaskOriginRateLimitHigh state after round ${round}: ${alert_state}"
  done

  if [[ "${limit_rounds}" -ge 7 ]]; then
    log_info "Polling up to 30s for CloudTaskOriginRateLimitHigh to reach firing..."
    local i fired="false"
    for i in $(seq 1 6); do
      alert_state="$(prom_alert_state "CloudTaskOriginRateLimitHigh")"
      if [[ "${alert_state}" == "firing" ]]; then
        log_info "CONFIRMED: CloudTaskOriginRateLimitHigh is FIRING at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        fired="true"
        break
      fi
      log_info "  poll ${i}/6: state=${alert_state}"
      sleep 5
    done
    if [[ "${fired}" != "true" ]]; then
      log_warn "CloudTaskOriginRateLimitHigh did not reach firing within poll window (last state: ${alert_state})."
    fi
  else
    log_info "Quick/short mode (${limit_rounds} round): waiting ${SCRAPE_WAIT_SECONDS}s to inspect debounce state..."
    sleep "${SCRAPE_WAIT_SECONDS}"
    alert_state="$(prom_alert_state "CloudTaskOriginRateLimitHigh")"
    log_info "CloudTaskOriginRateLimitHigh debounce state: ${alert_state} (expected pending or inactive, never firing on a single 10s spike)"
  fi

  print_prom_snapshot "A3-limit-ratelimit"

  if [[ "${WAIT_RESOLVE}" == "true" ]]; then
    log_step "Waiting for CloudTaskOriginRateLimitHigh to resolve back to inactive (up to 90s)"
    local j resolved="false"
    for j in $(seq 1 9); do
      alert_state="$(prom_alert_state "CloudTaskOriginRateLimitHigh")"
      log_info "  resolve poll ${j}/9: state=${alert_state}"
      if [[ "${alert_state}" == "inactive" ]]; then
        log_info "CONFIRMED: CloudTaskOriginRateLimitHigh resolved to inactive at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        resolved="true"
        break
      fi
      sleep 10
    done
    if [[ "${resolved}" != "true" ]]; then
      log_warn "Alert did not return to inactive within 90s (last state: ${alert_state})."
    fi
    print_prom_snapshot "A4-post-recovery"
  fi

  log_step "Experiment A completed."
}

main "$@"
