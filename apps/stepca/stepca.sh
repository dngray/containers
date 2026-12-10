#!/bin/sh
set -e

# shellcheck source=lib/cli.sh
REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
. "${REPO_ROOT}/lib/cli.sh"

STEPCA_TAG="${REG_URL:-localhost}/library/smallstep/step-ca:latest"

build_images() {
  info "==> Building Post-Quantum Step-CA + Step CLI (${STEPCA_TAG})..."
  podman build --no-cache \
    -f "${REPO_ROOT}/build/stepca/Containerfile" \
    -t "${STEPCA_TAG}" "${REPO_ROOT}"
}

case "$1" in
build)
  build_images
  ;;

publish)
  build_images

  warn "==> Distributing Step-CA container imagery..."
  podman push "${STEPCA_TAG}"
  ok "✔ Step-CA distribution loop completed!"
  ;;

clean)
  warn "🧹 Purging local Step-CA build imagery..."
  podman image rm "${STEPCA_TAG}" 2>/dev/null || true
  ;;

*)
  error "Error: Invalid command." >&2
  printf "Usage: %s {build|publish|clean}\n" "$0"
  exit 1
  ;;
esac
