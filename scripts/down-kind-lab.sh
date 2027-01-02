#!/usr/bin/env bash
set -euo pipefail

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-cloudtask-dev}"

if ! command -v kind >/dev/null 2>&1; then
  echo "ERROR: 'kind' not found." >&2
  exit 1
fi

if kind get clusters | grep -Fxq "${KIND_CLUSTER_NAME}"; then
  echo "Deleting kind cluster '${KIND_CLUSTER_NAME}'..."
  kind delete cluster --name "${KIND_CLUSTER_NAME}"
  echo "Done."
else
  echo "kind cluster '${KIND_CLUSTER_NAME}' does not exist."
fi
