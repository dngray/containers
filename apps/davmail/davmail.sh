#!/bin/sh
set -e

# shellcheck source=lib/cli.sh
REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
. "${REPO_ROOT}/lib/cli.sh"

DAVMAIL_IMG="${REG_URL:-localhost}/davmail:latest"
DAVMAIL_VERSION="${DAVMAIL_VERSION:-7.2.0}"
DAVMAIL_CONFIG="${HOME}/.config/davmail/davmail.properties"
DAVMAIL_TOKENS="${HOME}/.local/lib/davmail/tokens.properties"
DAVMAIL_LOG="${HOME}/.local/log/davmail/davmail.log"
DAVMAIL_PROPS="/davmail/davmail.properties"

# Build an effective properties file for the requested mode from the single
# user config, overriding only the mode-specific keys.
prepare_run() {
  _mode="$1"

  if [ ! -f "${DAVMAIL_CONFIG}" ]; then
    error "Missing ${DAVMAIL_CONFIG}"
    error "Install it from ${REPO_ROOT}/apps/davmail/davmail.properties.example"
    exit 1
  fi

  mkdir -p "$(dirname "${DAVMAIL_TOKENS}")" "$(dirname "${DAVMAIL_LOG}")"
  [ -f "${DAVMAIL_TOKENS}" ] || touch "${DAVMAIL_TOKENS}"
  [ -f "${DAVMAIL_LOG}" ] || touch "${DAVMAIL_LOG}"

  case "${_mode}" in
    manual)
      _server=true
      _auth=O365Manual
      ;;
    interactive)
      _server=false
      _auth=O365Interactive
      ;;
    *)
      error "Unknown run mode: ${_mode}"
      exit 1
      ;;
  esac

  _runtime_dir="${XDG_RUNTIME_DIR:-/tmp}"
  mkdir -p "${_runtime_dir}"
  DAVMAIL_EFFECTIVE="${_runtime_dir}/davmail-${_mode}.properties"

  (
    umask 077
    sed -e '/^davmail\.server=/d' -e '/^davmail\.authentication=/d' \
      "${DAVMAIL_CONFIG}" > "${DAVMAIL_EFFECTIVE}"
    printf '\ndavmail.server=%s\ndavmail.authentication=%s\n' \
      "${_server}" "${_auth}" >> "${DAVMAIL_EFFECTIVE}"
  )
}

case "$1" in
build)
  info "==> Assembling custom DavMail translator gateway (${DAVMAIL_VERSION})..."
  podman build -f "${REPO_ROOT}/build/davmail/Dockerfile" \
    --build-arg DAVMAIL_VERSION="${DAVMAIL_VERSION}" \
    -t "${DAVMAIL_IMG}" "${REPO_ROOT}/build/davmail"
  ;;

run)
  prepare_run manual
  info "==> Launching DavMail active exchange bridge..."
  podman run -it --replace --userns=keep-id \
    -e DAVMAIL_PROPERTIES="${DAVMAIL_PROPS}" \
    -p 1143:1143 -p 1025:1025 \
    -v "${DAVMAIL_EFFECTIVE}:${DAVMAIL_PROPS}:ro,z" \
    -v "${DAVMAIL_TOKENS}:/davmail/tokens.properties:z" \
    -v "${DAVMAIL_LOG}:/davmail/davmail.log:z" \
    --name davmail \
    "${DAVMAIL_IMG}" "${DAVMAIL_PROPS}"
  ;;

interactive)
  prepare_run interactive
  if [ ! -d /tmp/.X11-unix ]; then
    error "No X11 socket directory (/tmp/.X11-unix); start Xwayland first."
    exit 1
  fi
  info "==> Launching DavMail workstation UI for OAuth authentication..."
  podman run -it --replace --userns=keep-id \
    -e DAVMAIL_PROPERTIES="${DAVMAIL_PROPS}" \
    -e DISPLAY="${DISPLAY:-:0}" \
    -v /tmp/.X11-unix:/tmp/.X11-unix \
    --device /dev/dri \
    --security-opt label=disable \
    -p 1143:1143 -p 1025:1025 \
    -v "${DAVMAIL_EFFECTIVE}:${DAVMAIL_PROPS}:ro,z" \
    -v "${DAVMAIL_TOKENS}:/davmail/tokens.properties:z" \
    -v "${DAVMAIL_LOG}:/davmail/davmail.log:z" \
    --name davmail \
    "${DAVMAIL_IMG}" "${DAVMAIL_PROPS}"
  ;;

clean)
  warn "🧹 Purging DavMail containers and translation caches..."
  podman rm -f davmail 2>/dev/null || true
  podman image rm "${DAVMAIL_IMG}" 2>/dev/null || true
  ;;

*)
  error "Error: Invalid command sequence." >&2
  printf "Usage: %s {build|run|interactive|clean}\n" "$0"
  exit 1
  ;;
esac
