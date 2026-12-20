#!/bin/sh
# apps/fortress/hermes-image.sh — upstream Hermes Agent image helper.
#
# The Hermes seat runs docker.io/nousresearch/hermes-agent directly (no local
# build/publish pipeline). These are the host image actions the justfile
# exposes: pull a tag and remove a pulled tag.
set -eu

REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
cd "$REPO_ROOT"

# shellcheck source=../../lib/cli.sh
. "$REPO_ROOT/lib/cli.sh"
# shellcheck source=../../lib/fortress.sh
. "$REPO_ROOT/lib/fortress.sh"

usage() {
  echo "Usage: hermes-image.sh <pull|clean> [latest|stable|main|X.Y.Z]" >&2
}

CMD=${1:-}
[ "$#" -gt 0 ] && shift
TAG=${1:-latest}

resolve_image() {
  IMAGE=$(fortress_hermes_image "$TAG") || {
    error "Invalid Hermes image tag '$TAG' (expected latest|stable|main|X.Y.Z)."
    usage
    exit 1
  }
}

case "$CMD" in
pull)
  resolve_image
  info "Pulling Hermes image: $IMAGE"
  podman pull "$IMAGE"
  ok "Hermes image ready: $IMAGE"
  ;;
clean)
  resolve_image
  if podman image exists "$IMAGE" 2>/dev/null; then
    podman rmi "$IMAGE"
    ok "Removed Hermes image: $IMAGE"
  else
    info "Hermes image not present: $IMAGE"
  fi
  ;;
*)
  usage
  exit 1
  ;;
esac
