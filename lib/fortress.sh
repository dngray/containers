#!/bin/sh
# lib/fortress.sh — single source of truth for Fortress seat definitions.
#
# Sourced by apps/fortress/fortress (host launcher) and
# apps/fortress/fortress-exec (in-pane executor) plus each
# apps/fortress/agents/<tool>.sh. Every mode-specific value lives here so the
# launchers never disagree about ports, paths, images, or probe endpoints.
#
# POSIX sh. No side effects beyond variable definitions.

# ---------------------------------------------------------------------------
# Home directory.
#
# Resolved from the passwd database, not $HOME. The policy's HOME_DIR macro
# also comes from passwd, so deriving our roots the same way keeps the shell
# checks and the SELinux labels agreeing by construction. Under systemd-homed
# that is /var/home/<user>, and a long-lived shell (or one inherited from
# before the homed migration) can still carry a stale HOME=/home/<user> --
# which made a perfectly valid path fail the source-root check below.
# ---------------------------------------------------------------------------
if [ -z "${FORTRESS_HOME:-}" ]; then
  FORTRESS_HOME=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)
  [ -n "$FORTRESS_HOME" ] || FORTRESS_HOME="${HOME:-/root}"
fi

# ---------------------------------------------------------------------------
# Layout paths. The state root was renamed (see
# apps/fortress/selinux/*/*.fc for the matching label rules).
# ---------------------------------------------------------------------------
FORTRESS_CONFIG="${FORTRESS_CONFIG:-$FORTRESS_HOME/.config/fortress}"
FORTRESS_CACHE="${FORTRESS_CACHE:-$FORTRESS_HOME/.cache/fortress}"
FORTRESS_SHARE="${FORTRESS_SHARE:-$FORTRESS_HOME/.local/share/fortress}"
FORTRESS_STATE="${FORTRESS_STATE:-$FORTRESS_HOME/.local/state/fortress}"

# Semble index cache is shared by every agent seat.
SEMBLE_CACHE="$FORTRESS_CACHE/semble"

# ---------------------------------------------------------------------------
# Host state directories that must exist before a seat launches. Podman aborts
# on a missing bind-mount source, so these are created up front.
# ---------------------------------------------------------------------------
FORTRESS_POD_PREFIX="fortress-pod"

# podman pod name for a project (the seat shares one pod across panes).
fortress_pod_name() {
  printf '%s-%s' "$FORTRESS_POD_PREFIX" "$1"
}

# ---------------------------------------------------------------------------
# Supported agents and API generations.
# ---------------------------------------------------------------------------
FORTRESS_AGENTS="aider goose opencode hermes"
FORTRESS_APIS="v1 v2"
FORTRESS_VARIANTS="latest full-binary basic-binary"

# Hermes Agent seat constants. The upstream image is pulled by tag (latest,
# stable, main or an explicit X.Y.Z). The in-container webapp binds 0.0.0.0:9120
# (published on host loopback only); the gateway's private fallback listener is
# pinned on 8098, and the OpenAI-compatible API server on 127.0.0.1:8642, so the
# listen ports are known to the SELinux policy (selinux-fortress.ports).
FORTRESS_HERMES_IMAGE_REPO="docker.io/nousresearch/hermes-agent"
FORTRESS_HERMES_WEBAPP_PORT="9120"
FORTRESS_HERMES_API_PORT="8098"
FORTRESS_HERMES_API_SERVER_PORT="8642"

# Per-agent key set. Providers authenticate from
# /run/secrets/fortress/<provider> (masked into the container by the share bind
# mount), so these are NOT injected as container env vars. The set is retained
# for the gopass pre-flight and for goose, which needs its key inline because
# goose is not opencode.
#
#   opencode -> provider keys, delivered via /run/secrets/fortress/<provider>
#   goose    -> exactly one key by GOOSE_MODE, passed as GOOSE_PROVIDER's key
#   aider    -> OPENROUTER_API_KEY (its model is openrouter/anthropic/...)
fortress_agent_keys() {
  case "$1" in
  opencode)
    printf '%s\n' ai/nanogpt-api-key
    # Uncomment if re-enabling additional providers:
    # printf '%s\n' ai/openrouter-api-key ai/openai-api-key ai/anthropic-api-key
    ;;
  goose)
    case "${GOOSE_MODE:-nanogpt}" in
    openrouter) printf '%s\n' ai/openrouter-api-key ;;
    nanogpt) printf '%s\n' ai/nanogpt-api-key ;;
    *) printf '%s\n' ai/openai-api-key ;;
    esac
    ;;
  aider) printf '%s\n' ai/openrouter-api-key ;;
  hermes) printf '%s\n' ai/nanogpt-api-key ai/hermes-webapp-pass ;;
  *) return 1 ;;
  esac
}
# ---------------------------------------------------------------------------
# opencode API generation differences.
#
# The two generations differ only in the HTTP port, the readiness probe path,
# and the server/client argv. Everything else (image, mounts, labels) is
# identical, which is what makes the v1/v2 diff gate meaningful.
# ---------------------------------------------------------------------------
fortress_api_port() {
  case "$1" in
  v1) printf '4096' ;;
  v2) printf '49374' ;;
  *) return 1 ;;
  esac
}

# Readiness probe path. v1 serves the TUI at /; v2 serves a JSON API info
# document at /api/info.
fortress_api_probe_path() {
  case "$1" in
  v1) printf '/' ;;
  v2) printf '/api/info' ;;
  *) return 1 ;;
  esac
}

# Resolve the container registry namespace. lib/cli.sh sources
# ~/.config/containers/containers.env and exports REG_URL.
fortress_registry() {
  printf '%s' "${REG_URL:-localhost}/library/$1"
}

# Resolve an opencode image reference for a role (server|tui).
# Tags are variant-only: the API generation selects which *config* is baked,
# not which image is pulled, so F_API deliberately does not appear here.
fortress_opencode_image() {
  case "$1" in
  server | tui) ;;
  *) return 1 ;;
  esac
  case "${F_VARIANT:-latest}" in
  latest | full-binary | basic-binary) ;;
  *) return 1 ;;
  esac
  printf '%s/opencode-%s:%s' "$(fortress_registry opencode)" "$1" "$F_VARIANT"
}

# Whether a tag is a valid Hermes image axis value: one of the moving upstream
# tags, or an explicit X.Y.Z version. Anything else is rejected rather than
# silently mapped onto an opencode variant.
fortress_hermes_tag_valid() {
  case "$1" in
  latest | stable | main) return 0 ;;
  esac
  case "$1" in
  *.*.*.* | '') return 1 ;;
  esac
  _ht=$1
  _ha=${_ht%%.*}
  _hr=${_ht#*.}
  case "$_hr" in
  *.*) ;;
  *) return 1 ;;
  esac
  _hb=${_hr%%.*}
  _hc=${_hr#*.}
  case "$_hc" in
  *.*) return 1 ;;
  esac
  for _hseg in "$_ha" "$_hb" "$_hc"; do
    case "$_hseg" in
    '' | *[!0-9]*) return 1 ;;
    esac
  done
  return 0
}

# Resolve the upstream Hermes image reference for a tag. Hermes is not built
# or published by this repo: the tag axis selects an upstream image directly.
fortress_hermes_image() {
  fortress_hermes_tag_valid "${1:-}" || return 1
  printf '%s:%s' "$FORTRESS_HERMES_IMAGE_REPO" "$1"
}

fortress_hermes_webapp_port() {
  printf '%s' "$FORTRESS_HERMES_WEBAPP_PORT"
}

fortress_hermes_api_port() {
  printf '%s' "$FORTRESS_HERMES_API_PORT"
}

# Per-project Hermes state roots. Upstream assumes one gateway owner per
# HERMES_HOME (gateway.sock, gateway.lock, state.db), so concurrent project
# pods must not share one; each project gets its own home and cache.
fortress_hermes_home() {
  printf '%s/hermes/%s' "$FORTRESS_CONFIG" "${1:-${PROJECT_ID:-default}}"
}

fortress_hermes_cache() {
  printf '%s/hermes/%s' "$FORTRESS_CACHE" "${1:-${PROJECT_ID:-default}}"
}

# Random lowercase hex from /dev/urandom (arguments: byte count). An empty or
# short read is a failure, never a silently empty secret.
fortress_rand_hex() {
  _rn_bytes=${1:-32}
  _rn_hex=$(od -An -N"$_rn_bytes" -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
  [ "${#_rn_hex}" -eq $((_rn_bytes * 2)) ] || return 1
  printf '%s' "$_rn_hex"
}

# Produce the scrypt hash format accepted by upstream's dashboard_auth basic
# plugin: scrypt$16384$8$1$<salt_b64>$<dk_b64>. Password travels on stdin,
# never in argv. Returns non-zero when no usable python3 is available so the
# caller can fall back to the plugin's plaintext password key.
fortress_hermes_hash_password() {
  command -v python3 >/dev/null 2>&1 || return 1
  printf '%s' "$1" | python3 -c '
import base64, hashlib, os, sys
password = sys.stdin.buffer.read()
salt = os.urandom(16)
dk = hashlib.scrypt(password, salt=salt, n=16384, r=8, p=1, dklen=32, maxmem=0)
print("scrypt$16384$8$1$%s$%s" % (base64.b64encode(salt).decode("ascii"), base64.b64encode(dk).decode("ascii")))
' 2>/dev/null
}

# Single-quote a value for YAML, doubling embedded single quotes.
fortress_yaml_squote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

# ---------------------------------------------------------------------------
# Workspace path mapping.
#
# A target path must live under a root the SELinux policy labels as
# fortress_src_t, otherwise the seat cannot read its own workspace. Two roots
# are labelled (see selinux/*/*.fc): ~/src and ~/workspace. Returns the path
# relative to the matching root; fails if the path is outside both, or if it
# matches a root prefix without the trailing separator (so ~/srcfoo does not
# silently map into ~/src).
# ---------------------------------------------------------------------------
# The two labelled roots, resolved to physical paths. Returns 1 if neither
# exists yet (a fresh host), in which case the literal paths are used.
fortress_labelled_roots() {
  for _root in "$FORTRESS_HOME/src" "$FORTRESS_HOME/workspace"; do
    _phys=$(CDPATH= cd -- "$_root" 2>/dev/null && pwd -P) || _phys=$_root
    printf '%s\n' "$_phys"
  done
}

# Map an absolute workspace path to its path relative to a labelled root.
#
# Compared physically, not textually. SELinux stores labels on inodes and
# restorecon follows symlinked home paths, so a tree reached as
# /home/<user>/src/... is frequently the same inode as /var/home/<user>/src/...
# (systemd-homed and the /home compatibility symlink). A textual prefix match
# rejects the very path the policy actually labels.
fortress_rel_path() {
  _abs=$1
  _phys=$(CDPATH= cd -- "$_abs" 2>/dev/null && pwd -P) || _phys=$_abs
  _rel=""
  while IFS= read -r _root; do
    case "$_phys" in
    "$_root"/*)
      _rel=${_phys#"$_root"/}
      break
      ;;
    esac
  done <<EOF
$(fortress_labelled_roots)
EOF
  [ -n "$_rel" ] || return 1
  printf '%s' "$_rel"
}

# Create the per-agent host state directories. Bind-mount sources must exist
# before podman run, otherwise it aborts with a statfs error.
fortress_prepare_dirs() {
  case "$1" in
  aider)
    mkdir -p "$FORTRESS_CONFIG/aider" \
      "$FORTRESS_SHARE/aider" \
      "$FORTRESS_STATE/aider/chats"
    ;;
  opencode)
    mkdir -p "$FORTRESS_CONFIG/opencode/share" \
      "$FORTRESS_CONFIG/opencode/state" \
      "$FORTRESS_CACHE/opencode/tmp"
    ;;
  goose)
    mkdir -p "$FORTRESS_CONFIG/goose"
    ;;
  hermes)
    _hermes_project=${PROJECT_ID:-default}
    _hermes_home=$(fortress_hermes_home "$_hermes_project")
    _hermes_cache=$(fortress_hermes_cache "$_hermes_project")
    (umask 077 && mkdir -p \
      "$_hermes_home/backups" \
      "$_hermes_home/cron" \
      "$_hermes_home/sessions" \
      "$_hermes_home/logs/gateways" \
      "$_hermes_home/hooks" \
      "$_hermes_home/memories" \
      "$_hermes_home/skills" \
      "$_hermes_home/skins" \
      "$_hermes_home/plans" \
      "$_hermes_home/workspace" \
      "$_hermes_home/home" \
      "$_hermes_home/pairing" \
      "$_hermes_home/platforms/pairing" \
      "$_hermes_home/webapp" \
      "$_hermes_home/.cache" \
      "$_hermes_cache/tmp" \
      "$_hermes_cache/runtime") || return 1
    # The workspace bind mounts below a host-side HERMES_HOME; podman needs
    # that destination mountpoint to exist in the bind tree before launch.
    if [ -n "${REL_PATH:-}" ]; then
      (umask 077 && mkdir -p "$_hermes_home/workspace/$REL_PATH") || return 1
    fi
    find "$_hermes_home" "$_hermes_cache" -type d -exec chmod 700 {} + || return 1
    chmod 700 "$(dirname "$_hermes_home")" "$(dirname "$_hermes_cache")" || return 1
    chmod -R go-w "$_hermes_home" "$_hermes_cache" || return 1
    # Keep SELinux labels aligned with the .fc wildcard when restorecon exists.
    if [ -d /sys/fs/selinux ] && command -v restorecon >/dev/null 2>&1; then
      restorecon -R "$_hermes_home" "$_hermes_cache" 2>/dev/null || true
    fi
    ;;
  *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Credential delivery.
#
# Provider API keys are written to opencode's own credential store rather than
# passed through the environment:
#
#   ~/.config/fortress/opencode/share/auth.json  (host, 0600)
#     -> bind-mounted to /home/opencode/.local/share/opencode
#     -> read natively by opencode (Global.Path.data/auth.json)
#
# auth.json is never baked into an image (buildah-build.sh copies only
# opencode.jsonc), so credentials stay out of published layers.
#
# The server bind-password has no config or auth-store representation in
# opencode, so it remains an environment variable scoped to the seat pane.
# ---------------------------------------------------------------------------
FORTRESS_SECRETS_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/fortress/secrets-${PROJECT_ID:-default}"

# Write each populated *_API_KEY into a 0600 single-line file under
# $FORTRESS_SECRETS_DIR (tmpfs) so OpenCode v2 reads them natively via
# {file:/run/secrets/fortress/<provider>} without touching opencode.db or env.
fortress_write_secrets() {
  rm -rf "$FORTRESS_SECRETS_DIR"
  mkdir -p -m 700 "$FORTRESS_SECRETS_DIR"
  if command -v chcon >/dev/null 2>&1 && [ -e "$FORTRESS_CONFIG/opencode" ]; then
    chcon --reference="$FORTRESS_CONFIG/opencode" "$FORTRESS_SECRETS_DIR" 2>/dev/null || true
  fi

  _openrouter=${OPENROUTER_API_KEY:-}
  _openai=${OPENAI_API_KEY:-}
  _anthropic=${ANTHROPIC_API_KEY:-}
  _nanogpt=${NANOGPT_API_KEY:-}

  for _pair in "openrouter:$_openrouter" "openai:$_openai" "anthropic:$_anthropic" "nanogpt:$_nanogpt"; do
    _provider=${_pair%%:*}
    _key=${_pair#*:}
    [ -n "$_key" ] || continue
    _target="$FORTRESS_SECRETS_DIR/$_provider"
    (umask 077 && printf '%s' "$_key" >"$_target")
    if command -v chcon >/dev/null 2>&1 && [ -e "$FORTRESS_CONFIG/opencode" ]; then
      chcon --reference="$FORTRESS_CONFIG/opencode" "$_target" 2>/dev/null || true
    fi
    chmod 600 "$_target"
  done
}

# ---------------------------------------------------------------------------
# Hermes seat seeding.
#
# The upstream image's default entrypoint runs an s6 PID-1 bootstrap that
# insists on root and remaps UIDs. Fortress bypasses it and runs the gateway as
# the invoking user, so the host launcher seeds everything the stage2 hook
# would otherwise create: state dirs, config.yaml, .env (0600), SOUL.md,
# API_SERVER_KEY and the dashboard basic-auth material. All secrets live in
# 0600 files under the per-project host HERMES_HOME; none are exported or
# passed in container argv.
#
# Arguments: <nanogpt_api_key> <webapp_password>
# ---------------------------------------------------------------------------
fortress_hermes_seed() {
  _hs_key=$1
  _hs_pass=$2
  [ -n "$_hs_key" ] || return 1
  [ -n "$_hs_pass" ] || return 1

  _hs_project=${PROJECT_ID:-default}
  _hs_home=$(fortress_hermes_home "$_hs_project")
  _hs_cache=$(fortress_hermes_cache "$_hs_project")
  fortress_prepare_dirs hermes || return 1

  # HERMES_HOME is agent-writable inside the seat, and the seat is allowed to
  # create symlinks there for git/plugin trees. Drop any symlink planted at the
  # seed-managed paths before reading or chmod'ing them so the host launcher
  # can never be redirected outside the project home (e.g. .env -> host file).
  for _hs_link in "$_hs_home/.env" "$_hs_home/config.yaml" "$_hs_home/SOUL.md"; do
    if [ -L "$_hs_link" ]; then
      rm -f "$_hs_link" || return 1
    fi
  done

  # --- .env: keep an existing API_SERVER_KEY (>=16 chars), refresh the provider key ---
  _hs_env="$_hs_home/.env"
  _hs_env_key=""
  if [ -f "$_hs_env" ]; then
    _hs_env_key=$(sed -n 's/^API_SERVER_KEY=//p' "$_hs_env" 2>/dev/null | head -1)
    if [ "${#_hs_env_key}" -lt 16 ]; then
      _hs_env_key=""
    fi
  fi
  if [ -z "$_hs_env_key" ]; then
    _hs_env_key=$(fortress_rand_hex 32) || return 1
  fi
  _hs_tmp="$_hs_env.tmp.$$"
  rm -f "$_hs_tmp"
  (
    set -C
    umask 077
    {
      if [ -f "$_hs_env" ]; then
        awk '/^NANOGPT_API_KEY=/ { next } /^API_SERVER_KEY=/ { next } { print }' "$_hs_env"
      fi
      printf 'NANOGPT_API_KEY=%s\n' "$_hs_key"
      printf 'API_SERVER_KEY=%s\n' "$_hs_env_key"
    } >"$_hs_tmp"
  ) || return 1
  chmod 600 "$_hs_tmp"
  mv -f "$_hs_tmp" "$_hs_env"

  # --- config.yaml: first-boot seed, preserved afterwards (with its secret) ---
  _hs_cfg="$_hs_home/config.yaml"
  if [ ! -f "$_hs_cfg" ]; then
    _hs_secret=$(fortress_rand_hex 32) || return 1
    _hs_hash=$(fortress_hermes_hash_password "$_hs_pass" || true)
    case "$_hs_hash" in
    'scrypt$16384$8$1$'*'$'*) _hs_auth="    password_hash: '$_hs_hash'" ;;
    *) _hs_auth="    password: $(fortress_yaml_squote "$_hs_pass")" ;;
    esac
    _hs_tmp_cfg="$_hs_cfg.tmp.$$"
    rm -f "$_hs_tmp_cfg"
    (
      set -C
      umask 077
      cat >"$_hs_tmp_cfg" <<EOF
_config_version: 60

model:
  default: "deepseek/deepseek-v4.1-flash"
  provider: "nanogpt"

providers:
  nanogpt:
    base_url: "https://api.nano-gpt.com/api/v1"
    key_env: "NANOGPT_API_KEY"
    default_model: "deepseek/deepseek-v4.1-flash"
    transport: "chat_completions"

gateway:
  api_port: 8098

platforms:
  api_server:
    enabled: true
    host: "127.0.0.1"
    port: 8642

webapp:
  enabled: true
  host: "0.0.0.0"
  port: 9120

dashboard:
  basic_auth:
    username: "fortress"
${_hs_auth}
    secret: "${_hs_secret}"
EOF
    ) || return 1
    chmod 600 "$_hs_tmp_cfg"
    mv -f "$_hs_tmp_cfg" "$_hs_cfg"
  else
    chmod 600 "$_hs_cfg"
  fi

  # --- SOUL.md: identity seed, never overwrite a customized one ---
  if [ ! -f "$_hs_home/SOUL.md" ]; then
    (
      set -C
      umask 077
      printf '%s\n' 'You are Hermes Agent, built by Nous Research. Be direct: match the length of your reply to the weight of the ask — a one-line question gets a one-line answer, and finished work gets a short report of what changed, what is verified, and what is left, never a replay of the process.' >"$_hs_home/SOUL.md"
    ) || return 1
    chmod 600 "$_hs_home/SOUL.md"
  fi

  return 0
}
