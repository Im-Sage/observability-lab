#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-cloudtask-dev}"
KIND_CONFIG="${LAB_DIR}/k8s/kind-cluster.yaml"
CLOUDTASK_REPO_DIR="${CLOUDTASK_REPO_DIR:-$(cd "${LAB_DIR}/.." && pwd)/cloudtask-go}"
CLOUDTASK_IMAGE="${CLOUDTASK_IMAGE:-cloudtask-api:local}"
APP_NAMESPACE="cloudtask-dev"
MON_NAMESPACE="monitoring"
PG_PASSWORD="${PG_PASSWORD:-cloudtask-dev-pg}"
REDIS_PASSWORD="${REDIS_PASSWORD:-cloudtask-dev-redis}"

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: required command '$1' not found." >&2
    exit 1
  }
}

check_stage1_port_conflict() {
  if docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -q 'prometheus.*9090'; then
    echo "WARNING: Stage 1 Compose Prometheus appears to be binding port 9090." >&2
    echo "         Stop it first with: (cd ${LAB_DIR} && docker compose down)" >&2
  fi
}

ensure_cloudtask_repo() {
  if [[ ! -d "${CLOUDTASK_REPO_DIR}" ]]; then
    echo "Cloning Im-Sage/cloudtask-go into ${CLOUDTASK_REPO_DIR}..."
    git clone --depth 1 https://github.com/Im-Sage/cloudtask-go.git "${CLOUDTASK_REPO_DIR}"
  fi
  if [[ ! -f "${CLOUDTASK_REPO_DIR}/Dockerfile" || ! -d "${CLOUDTASK_REPO_DIR}/deploy/k8s/base" ]]; then
    echo "ERROR: '${CLOUDTASK_REPO_DIR}' does not look like a valid cloudtask-go checkout." >&2
    exit 1
  fi
}

ensure_kind_cluster() {
  if kind get clusters | grep -Fxq "${KIND_CLUSTER_NAME}"; then
    echo "Using existing kind cluster '${KIND_CLUSTER_NAME}'."
  else
    echo "Creating kind cluster '${KIND_CLUSTER_NAME}' from ${KIND_CONFIG}..."
    kind create cluster --name "${KIND_CLUSTER_NAME}" --config "${KIND_CONFIG}" --wait 120s
  fi
  kubectl config use-context "kind-${KIND_CLUSTER_NAME}" >/dev/null
}

build_and_load_api_image() {
  echo "Building ${CLOUDTASK_IMAGE} from ${CLOUDTASK_REPO_DIR}..."
  docker build -t "${CLOUDTASK_IMAGE}" "${CLOUDTASK_REPO_DIR}"
  echo "Loading ${CLOUDTASK_IMAGE} into kind cluster '${KIND_CLUSTER_NAME}'..."
  kind load docker-image "${CLOUDTASK_IMAGE}" --name "${KIND_CLUSTER_NAME}"
}

ensure_secret() {
  local name="$1"
  shift
  if kubectl -n "${APP_NAMESPACE}" get secret "${name}" >/dev/null 2>&1; then
    echo "Secret ${APP_NAMESPACE}/${name} already exists, keeping existing value."
  else
    kubectl -n "${APP_NAMESPACE}" create secret generic "${name}" "$@"
  fi
}

deploy_cloudtask_app() {
  local base="${CLOUDTASK_REPO_DIR}/deploy/k8s/base"
  local mig="${CLOUDTASK_REPO_DIR}/db/migrations"

  echo "Deploying CloudTask base resources into namespace '${APP_NAMESPACE}'..."
  kubectl apply -f "${base}/00-namespace.yaml"
  kubectl apply -f "${CLOUDTASK_REPO_DIR}/deploy/k8s/kind/storageclass.yaml"
  kubectl apply -f "${base}/01-postgres-config.yaml"
  kubectl apply -f "${base}/09-app-config.yaml"

  ensure_secret postgres-secret --from-literal=POSTGRES_PASSWORD="${PG_PASSWORD}"
  ensure_secret redis-secret --from-literal=REDIS_PASSWORD="${REDIS_PASSWORD}"
  ensure_secret cloudtask-app-secret \
    --from-literal=DATABASE_URL="postgres://app:${PG_PASSWORD}@postgres:5432/cloudtask?sslmode=disable"

  kubectl -n "${APP_NAMESPACE}" create configmap cloudtask-migration \
    --from-file=000001_init.up.sql="${mig}/000001_init.up.sql" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n "${APP_NAMESPACE}" create configmap cloudtask-migration-v2 \
    --from-file=000002_tasks_status_id.up.sql="${mig}/000002_tasks_status_id.up.sql" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl apply -f "${base}/02-headless-service.yaml"
  kubectl apply -f "${base}/03-postgres-service.yaml"
  kubectl apply -f "${base}/04-statefulset.yaml"
  kubectl apply -f "${base}/05-redis-deployment.yaml"
  kubectl apply -f "${base}/06-redis-service.yaml"

  echo "Waiting for Postgres and Redis..."
  kubectl -n "${APP_NAMESPACE}" rollout status statefulset/postgres --timeout=180s
  kubectl -n "${APP_NAMESPACE}" rollout status deployment/redis --timeout=120s

  # 000001_init.up.sql runs CREATE TABLE without IF NOT EXISTS, so guard re-runs cleanly.
  local v1_succeeded="0"
  v1_succeeded="$(kubectl -n "${APP_NAMESPACE}" get job cloudtask-migrate-v1 -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "0")"
  if [[ "${v1_succeeded}" == "1" ]]; then
    echo "Migration job cloudtask-migrate-v1 already succeeded, skipping."
  elif kubectl -n "${APP_NAMESPACE}" exec statefulset/postgres -- \
      psql -U app -d cloudtask -tAc "SELECT to_regclass('public.tasks');" | grep -qx 'tasks'; then
    echo "Table public.tasks already exists in Postgres, skipping cloudtask-migrate-v1."
  else
    echo "Running cloudtask-migrate-v1..."
    kubectl -n "${APP_NAMESPACE}" delete job cloudtask-migrate-v1 --ignore-not-found
    kubectl apply -f "${base}/07-migration-job.yaml"
    kubectl -n "${APP_NAMESPACE}" wait --for=condition=complete job/cloudtask-migrate-v1 --timeout=120s
  fi

  local v2_succeeded="0"
  v2_succeeded="$(kubectl -n "${APP_NAMESPACE}" get job cloudtask-migrate-v2 -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "0")"
  if [[ "${v2_succeeded}" == "1" ]]; then
    echo "Migration job cloudtask-migrate-v2 already succeeded, skipping."
  else
    echo "Running cloudtask-migrate-v2..."
    kubectl -n "${APP_NAMESPACE}" delete job cloudtask-migrate-v2 --ignore-not-found
    kubectl apply -f "${base}/08-migration-v2-job.yaml"
    kubectl -n "${APP_NAMESPACE}" wait --for=condition=complete job/cloudtask-migrate-v2 --timeout=120s
  fi

  kubectl apply -f "${base}/10-app-deployment.yaml"
  kubectl apply -f "${base}/11-app-service.yaml"
  # Switch from private GHCR sha-cc3fe02 (pre-/metrics) to locally built image with full metrics.
  kubectl -n "${APP_NAMESPACE}" set image deployment/cloudtask-api "cloudtask-api=${CLOUDTASK_IMAGE}"
  kubectl -n "${APP_NAMESPACE}" patch deployment cloudtask-api --type=strategic \
    -p '{"spec":{"template":{"spec":{"imagePullSecrets":null}}}}'

  # Expose CloudTask API via NodePort 30080 without modifying cloudtask-go manifests.
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: cloudtask-api-nodeport
  namespace: ${APP_NAMESPACE}
  labels:
    app: cloudtask-api
spec:
  type: NodePort
  selector:
    app: cloudtask-api
  ports:
    - name: http
      port: 8080
      targetPort: http
      nodePort: 30080
      protocol: TCP
EOF

  echo "Waiting for cloudtask-api rollout (3/3 Ready)..."
  kubectl -n "${APP_NAMESPACE}" rollout status deployment/cloudtask-api --timeout=180s
}

deploy_monitoring_stack() {
  echo "Deploying lightweight monitoring stack into namespace '${MON_NAMESPACE}'..."
  kubectl apply -f "${LAB_DIR}/k8s/monitoring/00-namespace.yaml"

  kubectl -n "${MON_NAMESPACE}" create configmap grafana-dashboard-cloudtask \
    --from-file=cloudtask-overview.json="${LAB_DIR}/grafana/dashboards/cloudtask-overview.json" \
    --dry-run=client -o yaml | kubectl apply -f -

  for f in "${LAB_DIR}"/k8s/monitoring/0[1-7]-*.yaml; do
    kubectl apply -f "${f}"
  done

  kubectl -n "${MON_NAMESPACE}" rollout status deployment/kube-state-metrics --timeout=120s
  kubectl -n "${MON_NAMESPACE}" rollout status deployment/prometheus --timeout=120s
  kubectl -n "${MON_NAMESPACE}" rollout status deployment/grafana --timeout=120s
}

warmup_metrics() {
  echo "Sending warm-up requests to CloudTask API..."
  local api_url="http://127.0.0.1:8080"
  if curl -fsS --max-time 3 "${api_url}/healthz" >/dev/null 2>&1; then
    curl -sS -o /dev/null -X POST "${api_url}/tasks" \
      -H 'Content-Type: application/json' \
      -d '{"title":"observability-warmup","description":"seed metrics"}' || true
    for _ in 1 2 3; do
      curl -sS -o /dev/null "${api_url}/tasks/1" || true
    done
    curl -sS -o /dev/null "${api_url}/tasks/999999" || true
  else
    echo "INFO: ${api_url} not directly reachable on host (existing cluster without NodePort mapping?). Skipping host warm-up."
  fi
}

main() {
  require_cmd docker
  require_cmd kind
  require_cmd kubectl
  require_cmd curl
  require_cmd jq

  check_stage1_port_conflict
  ensure_cloudtask_repo
  ensure_kind_cluster
  build_and_load_api_image
  deploy_cloudtask_app
  deploy_monitoring_stack
  warmup_metrics

  echo "Running end-to-end verification..."
  "${SCRIPT_DIR}/verify-monitoring.sh"

  cat <<'EOF'

========================================
Observability Lab (kind) is UP!
  CloudTask API : http://127.0.0.1:8080
  Prometheus UI : http://127.0.0.1:9090
  Grafana UI    : http://127.0.0.1:3000  (anonymous Viewer enabled; admin/admin)
========================================
EOF
}

main "$@"
