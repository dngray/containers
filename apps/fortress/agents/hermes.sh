#!/bin/bash
# apps/fortress/agents/hermes.sh — Hermes Agent seat spec.
#
# Sourced by fortress-exec. Contributes only image, mounts, env, and command;
# the security baseline is applied by the caller.
#
# The upstream image (docker.io/nousresearch/hermes-agent) normally runs an s6
# PID-1 bootstrap as root and remaps UIDs. Fortress bypasses that entrypoint,
# runs as the invoking uid, and seeds the per-project HERMES_HOME on the host
# before launch (lib/fortress.sh: fortress_hermes_seed). All secrets live in
# 0600 files in that home; none are passed in argv or exported to the seat
# environment.
#
# Invoked as: fortress-exec hermes gateway|tui

case "${ROLE:-}" in
gateway | tui) ;;
*)
  error "hermes requires a role: fortress-exec hermes gateway|tui"
  exit 1
  ;;
esac

# Both roles share the pod; the gateway pane starts first and the TUI waits.
# Skipped under --print-plan: planning is meant to work before the first
# launch, and it must not need podman on PATH just to render an argv.
if [ "${PRINT_PLAN:-0}" != "1" ]; then
  podman pod exists "$POD_NAME" || {
    error "Pod $POD_NAME not found. Launch via fortress."
    exit 1
  }
fi

HERMES_VARIANT=${HERMES_VARIANT:-latest}
F_IMAGE=$(fortress_hermes_image "$HERMES_VARIANT") || {
  error "Invalid Hermes image tag '$HERMES_VARIANT' (expected latest|stable|main|X.Y.Z)."
  exit 1
}

F_PROJECT=${PROJECT_ID:-default}
F_JAIL_HOME="/opt/data"
F_JAIL_WORK="$F_JAIL_HOME/workspace/$REL_PATH"
F_HERMES_HOME=$(fortress_hermes_home "$F_PROJECT")
F_HERMES_CACHE=$(fortress_hermes_cache "$F_PROJECT")
F_JAIL_TMP="$F_JAIL_HOME/.cache/tmp"
F_JAIL_RUNTIME="$F_JAIL_HOME/.cache/runtime"

# The image's own /tmp is baked at build time and can be unwritable for a seat
# running under a different uid; TMPDIR and XDG_RUNTIME_DIR live on the host
# cache bind instead. The writable state root /opt/data is the per-project
# host HERMES_HOME, with the project workspace nested at /opt/data/workspace.
F_EXTRA_FLAGS=(
  --pod "$POD_NAME"
  --group-add keep-groups
  --init
  --shm-size=1g
  -v "$F_HERMES_HOME:$F_JAIL_HOME"
  -v "$F_HERMES_CACHE:$F_JAIL_HOME/.cache"
  -v "$TARGET_PATH:$F_JAIL_WORK"
  -w "$F_JAIL_WORK"
  -e "HERMES_HOME=$F_JAIL_HOME"
  -e "HERMES_GATEWAY_NO_SUPERVISE=1"
  -e "TMPDIR=$F_JAIL_TMP"
  -e "XDG_RUNTIME_DIR=$F_JAIL_RUNTIME"
)

if [ "$ROLE" = "gateway" ]; then
  # Bypass /opt/hermes/docker/entrypoint-dispatch.sh (s6 bootstrap). The venv
  # binary is what the image's non-root shim execs anyway.
  F_EXTRA_FLAGS+=("-i" "--entrypoint" "/opt/hermes/.venv/bin/hermes")
  F_CMD=(gateway run --no-supervise)
else
  # The Ink TUI needs a real terminal, and must not boot before the gateway
  # owns the control socket: its upstream gateway_bootstrap.py --start would
  # spawn a competing owner. Probe the control socket's identify verb in a
  # loop (60s budget) before exec'ing the TUI.
  F_EXTRA_FLAGS+=("-i" "--tty" "--entrypoint" "/bin/sh")
  F_CMD=(-ec '
    deadline=$(( $(date +%s) + 60 ))
    while :; do
      if /opt/hermes/.venv/bin/python - <<"PY" >/dev/null 2>&1
import json, os, socket, struct, sys
home = os.environ["HERMES_HOME"]
direct = os.path.join(home, "gateway.sock")
pointer = os.path.join(home, "gateway.sock.path")
sock = None
use_direct = False
try:
    st = os.lstat(direct)
    use_direct = not (st.st_mode & 0o077)
except OSError:
    pass
if use_direct:
    sock = direct
else:
    try:
        with open(pointer, "r", encoding="utf-8-sig") as fh:
            target = fh.read().strip()
        if target and os.path.exists(target):
            sock = target
    except OSError:
        pass
if not sock:
    sys.exit(1)
client = None
try:
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(1.0)
    client.connect(sock)
    if hasattr(socket, "SO_PEERCRED"):
        creds = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
        if struct.unpack("3i", creds)[1] != os.getuid():
            sys.exit(1)
    client.sendall(b"{\"protocol\":1,\"verb\":\"identify\",\"id\":1}\n")
    data = b""
    while b"\n" not in data and len(data) < 524289:
        chunk = client.recv(65536)
        if not chunk:
            break
        data += chunk
    reply = json.loads(data.split(b"\n", 1)[0].decode("utf-8"))
    if not (reply.get("ok") is True and reply.get("protocol") == 1 and isinstance(reply.get("result"), dict)):
        sys.exit(1)
except Exception:
    sys.exit(1)
finally:
    if client is not None:
        client.close()
PY
      then
        break
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "hermes tui: gateway control socket did not answer identify within 60s" >&2
        exit 1
      fi
      sleep 0.5
    done
    exec /opt/hermes/.venv/bin/hermes --tui
  ')
fi
