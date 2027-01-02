#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.13.7}"
MON_NAMESPACE="${MON_NAMESPACE:-monitoring}"

MODE="live"
if [[ "${1:-}" == "--static" ]]; then
  MODE="static"
elif [[ $# -gt 0 ]]; then
  echo "Usage: $0 [--static]" >&2
  exit 2
fi

TMP_DIR="$(mktemp -d)"
PF_PIDS=()

cleanup() {
  for pid in "${PF_PIDS[@]:-}"; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

run_static_checks() {
  echo "==> [1/4] Checking shell script syntax..."
  for sh_file in "${LAB_DIR}"/scripts/*.sh "${LAB_DIR}"/.devcontainer/post-create.sh; do
    if [[ -f "${sh_file}" ]]; then
      bash -n "${sh_file}"
    fi
  done
  echo "    Shell syntax OK"

  echo "==> [2/4] Checking JSON files with jq..."
  jq empty "${LAB_DIR}/.devcontainer/devcontainer.json"
  jq -e '.uid == "cloudtask-overview" and (.panels | length) >= 10' \
    "${LAB_DIR}/grafana/dashboards/cloudtask-overview.json" >/dev/null
  echo "    JSON validation OK"

  echo "==> [3/4] Extracting Prometheus config and rules from ConfigMaps..."
  local py_bin=""
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    py_bin="$(command -v python3)"
  elif [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -c 'import yaml' >/dev/null 2>&1; then
    py_bin="/usr/bin/python3"
  fi

  if [[ -n "${py_bin}" ]]; then
    "${py_bin}" - "${LAB_DIR}" "${TMP_DIR}" <<'PY'
import pathlib, sys, yaml

lab_dir = pathlib.Path(sys.argv[1])
out_dir = pathlib.Path(sys.argv[2])
rules_dir = out_dir / "rules"
rules_dir.mkdir(parents=True, exist_ok=True)

cfg_cm = yaml.safe_load((lab_dir / "k8s/monitoring/02-prometheus-config.yaml").read_text())
(out_dir / "prometheus.yml").write_text(cfg_cm["data"]["prometheus.yml"])

rules_cm = yaml.safe_load((lab_dir / "k8s/monitoring/03-prometheus-rules.yaml").read_text())
rules_text = rules_cm["data"]["alerting_rules.yml"]
(rules_dir / "alerting_rules.yml").write_text(rules_text)
(out_dir / "alerting_rules.yml").write_text(rules_text)

test_src = lab_dir / "k8s/monitoring/tests/alerting_rules_test.yml"
(out_dir / "alerting_rules_test.yml").write_text(test_src.read_text())
PY
  elif command -v ruby >/dev/null 2>&1 && ruby -ryaml -e 'true' >/dev/null 2>&1; then
    ruby -ryaml -rfileutils -e '
      lab_dir, out_dir = ARGV
      rules_dir = File.join(out_dir, "rules")
      FileUtils.mkdir_p(rules_dir)
      cfg_cm = YAML.safe_load_file(File.join(lab_dir, "k8s/monitoring/02-prometheus-config.yaml"))
      File.write(File.join(out_dir, "prometheus.yml"), cfg_cm.fetch("data").fetch("prometheus.yml"))
      rules_cm = YAML.safe_load_file(File.join(lab_dir, "k8s/monitoring/03-prometheus-rules.yaml"))
      rules_text = rules_cm.fetch("data").fetch("alerting_rules.yml")
      File.write(File.join(rules_dir, "alerting_rules.yml"), rules_text)
      File.write(File.join(out_dir, "alerting_rules.yml"), rules_text)
      File.write(File.join(out_dir, "alerting_rules_test.yml"), File.read(File.join(lab_dir, "k8s/monitoring/tests/alerting_rules_test.yml")))
    ' "${LAB_DIR}" "${TMP_DIR}"
  else
    echo "ERROR: neither Python PyYAML nor Ruby YAML is available to extract ConfigMaps." >&2
    exit 1
  fi

  echo "==> [4/4] Running promtool check config, check rules, and test rules (${PROM_IMAGE})..."
  chmod -R a+rX "${TMP_DIR}"
  docker run --rm \
    -v "${TMP_DIR}:/check:ro" \
    -v "${TMP_DIR}/rules:/etc/prometheus/rules:ro" \
    --entrypoint /bin/sh \
    "${PROM_IMAGE}" \
    -ec '
      set -e
      promtool check config /check/prometheus.yml
      promtool check rules /etc/prometheus/rules/alerting_rules.yml
      cd /check && promtool test rules /check/alerting_rules_test.yml
    '
  echo "    Static checks PASSED"
}

resolve_base_url() {
  local direct_url="$1"
  local ready_path="$2"
  local svc_name="$3"
  local local_port="$4"
  local remote_port="$5"

  if curl -fsS --max-time 2 "${direct_url}${ready_path}" >/dev/null 2>&1; then
    echo "${direct_url}"
    return 0
  fi

  kubectl -n "${MON_NAMESPACE}" port-forward "svc/${svc_name}" "${local_port}:${remote_port}" >/dev/null 2>&1 &
  PF_PIDS+=("$!")
  local pf_url="http://127.0.0.1:${local_port}"
  for _ in $(seq 1 20); do
    if curl -fsS --max-time 2 "${pf_url}${ready_path}" >/dev/null 2>&1; then
      echo "${pf_url}"
      return 0
    fi
    sleep 0.5
  done

  echo "ERROR: could not reach ${svc_name} via ${direct_url} or port-forward ${pf_url}" >&2
  exit 1
}

run_live_checks() {
  echo "==> Waiting for Prometheus targets to be scraped (up to 60s)..."
  local prom_url
  prom_url="$(resolve_base_url "http://127.0.0.1:9090" "/-/ready" "prometheus" 19090 9090)"

  local targets_ok="false"
  for _ in $(seq 1 12); do
    local summary
    summary="$(curl -fsS "${prom_url}/api/v1/targets" | jq -r '
      .data.activeTargets
      | group_by(.labels.job)
      | map({job: .[0].labels.job, up: (map(select(.health == "up")) | length), total: length})
      | map("\(.job)=\(.up)/\(.total)")
      | join(" ")
    ')"
    echo "    Targets: ${summary}"

    if curl -fsS "${prom_url}/api/v1/targets" | jq -e '
      (.data.activeTargets | map(select(.labels.job == "cloudtask-api" and .health == "up")) | length) >= 3
      and (.data.activeTargets | map(select(.labels.job == "prometheus" and .health == "up")) | length) >= 1
      and (.data.activeTargets | map(select(.labels.job == "kube-state-metrics" and .health == "up")) | length) >= 1
    ' >/dev/null; then
      targets_ok="true"
      break
    fi
    sleep 5
  done

  if [[ "${targets_ok}" != "true" ]]; then
    echo "ERROR: expected >=3 cloudtask-api, >=1 prometheus, and >=1 kube-state-metrics targets UP." >&2
    exit 1
  fi
  echo "    Prometheus targets check OK"

  echo "==> Checking Prometheus alerting rules loaded..."
  curl -fsS "${prom_url}/api/v1/rules" | jq -e '
    [.data.groups[].rules[] | select(.type == "alerting") | .name] as $names
    | ["CloudTaskOriginRateLimitHigh", "CloudTaskHighP99Latency", "CloudTaskPodReadinessDegraded", "CloudTaskPodFrequentRestarts"]
    | all(. as $req | $names | index($req) != null)
  ' >/dev/null
  echo "    Prometheus alerting rules check OK (4/4 rules loaded)"

  echo "==> Checking Grafana health and provisioned dashboard..."
  local grafana_url
  grafana_url="$(resolve_base_url "http://127.0.0.1:3000" "/api/health" "grafana" 13000 3000)"
  curl -fsS "${grafana_url}/api/search?query=CloudTask" | jq -e '
    any(.[]; .uid == "cloudtask-overview")
  ' >/dev/null
  echo "    Grafana dashboard provisioning check OK (cloudtask-overview)"
}

main() {
  run_static_checks
  if [[ "${MODE}" == "live" ]]; then
    run_live_checks
  fi
}

main
