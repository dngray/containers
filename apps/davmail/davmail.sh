#!/bin/sh
set -e

# shellcheck source=lib/cli.sh
REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
. "${REPO_ROOT}/lib/cli.sh"

DAVMAIL_IMG="${REG_URL:-localhost}/davmail:latest"
DAVMAIL_VERSION="${DAVMAIL_VERSION:-7.2.0}"
DAVMAIL_CONFIG="${HOME}/.config/davmail/davmail.properties"
DAVMAIL_POD_CONFIG="${HOME}/.config/davmail/davmail-pod.properties"
DAVMAIL_TOKENS="${HOME}/.local/lib/davmail/tokens.properties"
DAVMAIL_LOG="${HOME}/.local/log/davmail/davmail.log"
DAVMAIL_PROPS="/davmail/davmail.properties"

# The in-pod DavMail container shares a network namespace with aerc-bridge,
# whose Proton Bridge listens on 1025 (SMTP) and 1143 (IMAP). Remap DavMail's
# SMTP/IMAP listeners for pod use so both bridges can run side by side.
DAVMAIL_POD_SMTP_PORT="${DAVMAIL_POD_SMTP_PORT:-2025}"
DAVMAIL_POD_IMAP_PORT="${DAVMAIL_POD_IMAP_PORT:-2143}"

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

  _runtime_dir="${XDG_RUNTIME_DIR:-/tmp}"

  case "${_mode}" in
    manual)
      _server=true
      _auth=O365Manual
      DAVMAIL_EFFECTIVE="${_runtime_dir}/davmail-manual.properties"
      _sed_args="-e /^davmail.server=/d -e /^davmail.authentication=/d"
      ;;
    interactive)
      _server=false
      _auth=O365Interactive
      DAVMAIL_EFFECTIVE="${_runtime_dir}/davmail-interactive.properties"
      _sed_args="-e /^davmail.server=/d -e /^davmail.authentication=/d"
      ;;
    pod)
      _server=true
      _auth=O365Manual
      DAVMAIL_EFFECTIVE="${DAVMAIL_POD_CONFIG}"
      _sed_args="-e /^davmail.server=/d -e /^davmail.authentication=/d -e /^davmail.imapPort=/d -e /^davmail.smtpPort=/d"
      ;;
    *)
      error "Unknown run mode: ${_mode}"
      exit 1
      ;;
  esac

  mkdir -p "$(dirname "${DAVMAIL_EFFECTIVE}")"

  (
    umask 077
    # shellcheck disable=SC2086 # _sed_args is a controlled list of sed rules
    sed ${_sed_args} "${DAVMAIL_CONFIG}" > "${DAVMAIL_EFFECTIVE}"
    printf '\ndavmail.server=%s\ndavmail.authentication=%s\n' \
      "${_server}" "${_auth}" >> "${DAVMAIL_EFFECTIVE}"
    if [ "${_mode}" = "pod" ]; then
      printf 'davmail.imapPort=%s\ndavmail.smtpPort=%s\n' \
        "${DAVMAIL_POD_IMAP_PORT}" "${DAVMAIL_POD_SMTP_PORT}" >> "${DAVMAIL_EFFECTIVE}"
    fi
  )
}

# Generate the stable headless config the davmail quadlet mounts. Called by
# apps/aerc/aerc.sh before starting the optional in-pod container.
prepare_pod() {
  prepare_run pod
  info "==> Prepared DavMail pod config: ${DAVMAIL_POD_CONFIG}"
  info "    In-pod IMAP: 127.0.0.1:${DAVMAIL_POD_IMAP_PORT}, SMTP: 127.0.0.1:${DAVMAIL_POD_SMTP_PORT}"
}

case "$1" in
build)
  info "==> Assembling custom DavMail translator gateway (${DAVMAIL_VERSION})..."
  podman build -f "${REPO_ROOT}/build/davmail/Dockerfile" \
    --build-arg DAVMAIL_VERSION="${DAVMAIL_VERSION}" \
    -t "${DAVMAIL_IMG}" "${REPO_ROOT}/build/davmail"
  ;;

pod-prepare)
  prepare_pod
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
  systemctl --user stop davmail.service 2>/dev/null || true
  podman rm -f davmail 2>/dev/null || true
  podman image rm "${DAVMAIL_IMG}" 2>/dev/null || true
  ;;

*)
  error "Error: Invalid command sequence." >&2
  printf "Usage: %s {build|pod-prepare|run|interactive|clean}\n" "$0"
  exit 1
  ;;
esac
