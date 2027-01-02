#!/usr/bin/env bash
set -euo pipefail

KIND_VERSION="${KIND_VERSION:-v0.27.0}"

install_kind() {
  if command -v kind >/dev/null 2>&1; then
    echo "kind already installed: $(kind version)"
    return 0
  fi

  local arch
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)
      echo "Unsupported architecture for kind: $(uname -m)" >&2
      exit 1
      ;;
  esac

  local tmp
  tmp="$(mktemp)"
  echo "Installing kind ${KIND_VERSION} (linux-${arch})..."
  curl -fsSL -o "${tmp}" "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${arch}"
  chmod +x "${tmp}"
  sudo mv "${tmp}" /usr/local/bin/kind
  echo "Installed: $(kind version)"
}

main() {
  if ! command -v jq >/dev/null 2>&1; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq jq
  fi

  install_kind

  if [[ -d scripts ]]; then
    chmod +x scripts/*.sh 2>/dev/null || true
  fi

  echo "Tool check:"
  docker --version
  kubectl version --client=true
  kind version
  go version
  jq --version
  echo "Ready! Run ./scripts/up-kind-lab.sh to start kind + CloudTask + Prometheus + Grafana."
}

main "$@"
