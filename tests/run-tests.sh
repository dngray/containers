#!/bin/bash
# tests/run-tests.sh — Fortress regression tests.
#
# Pure shell + jq: the repo has no language toolchain beyond bash/coreutils, so
# a Python harness would add a dependency for no benefit. These tests assert the
# behaviour that is easy to break silently:
#
#   * no credential is ever exported into the launcher environment
#   * provider keys land in /run/secrets/fortress/<provider> (0600), never in
#     the podman argv
#   * the security baseline survives in every agent/role combination
#   * v1 and v2 differ only in port, probe path, and server argv
#   * the workspace path mapping rejects unlabelled roots
#
# Run: ./tests/run-tests.sh   (or `just fortress-test`)

set -u

TESTS_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd "$TESTS_DIR/.." && pwd)
FORTRESS_DIR="$REPO_ROOT/apps/fortress"
EXEC="$FORTRESS_DIR/fortress-exec"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf '  \033[32mPASS\033[0m %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf '  \033[31mFAIL\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '       %s\n' "$2"
}

check() {
  # check <description> <condition-result> [detail]
  if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "${3:-}"; fi
}

# Stub the two tools that would otherwise do real work or reach a host service.
# realpath/id/date must stay real: the executor uses realpath for its own
# self-location, and stubbing it breaks the script under test rather than
# exercising it.
#
# podman is deliberately SILENT (it only needs to answer "does this pod
# exist?" with an exit status). A stub that echoed to stdout would leak into the
# captured plan and be mistaken for a leaked secret.
install_stubs() {
  mkdir -p "$1/bin"
  printf '#!/bin/sh\necho %s\n' "$2" >"$1/bin/gopass"
  printf '#!/bin/sh\nexit 0\n' >"$1/bin/podman"
  chmod +x "$1/bin/gopass" "$1/bin/podman"
}

# Build a seat plan with stubbed secrets so no gopass/podman call happens.
# Prints the resolved podman argv, one shell-escaped argument per line.
plan() {
  _agent=$1
  _role=$2
  _api=${3:-v1}
  _variant=${4:-latest}

  # Reuse a caller-provided HOME when set, so two invocations differ only by
  # the arguments under test (mount paths leak the tempdir name into argv).
  _home=${PLAN_HOME:-}
  if [ -z "$_home" ]; then
    _home=$(mktemp -d)
    mkdir -p "$_home/src/proj" "$_home/bin"
    install_stubs "$_home" stubvalue
    _own_home=1
  else
    mkdir -p "$_home/src/proj" "$_home/bin"
    install_stubs "$_home" stubvalue
    _own_home=0
  fi

  (
    PATH="$_home/bin:$PATH"
    HOME="$_home"
    FORTRESS_HOME="$_home"
    FORTRESS_PATH="$_home/src/proj"
    OPENCODE_VARIANT="$_variant"
    HERMES_VARIANT="$_variant"
    export PATH HOME FORTRESS_HOME FORTRESS_PATH OPENCODE_VARIANT HERMES_VARIANT
    # "unset" leaves OPENCODE_API absent entirely. `set -u` distinguishes an
    # absent variable from an empty one, so exporting OPENCODE_API="" would
    # NOT reproduce a crash on an unguarded read.
    if [ "$_api" = unset ]; then
      unset OPENCODE_API
    else
      export OPENCODE_API="$_api"
    fi
    REG_URL="registry.example" "$EXEC" "$_agent" "$_role" --print-plan 2>/dev/null
  )
  [ "$_own_home" -eq 1 ] && rm -rf "$_home"
  return 0
}

echo "fortress tests"
echo

# ---------------------------------------------------------------------------
# 1. Security baseline present in every seat
# ---------------------------------------------------------------------------
echo "security baseline"
# podman accepts these as either "--opt=value" or two argv tokens; the
# executor uses the two-token form, so assert on the pairs the executor
# actually emits rather than one canonical spelling.
BASELINE=(
  "--cap-drop=ALL"
  "--log-driver=none"
  "--user"
)
# Identity mapping differs by agent: the pod-backed agents (opencode, goose)
# inherit the host uid and add the host's supplementary groups; standalone
# aider has no pod and instead maps the whole id range with --userns keep-id.
# Both are identity-preserving, which is what the baseline actually requires.
BASELINE_POD=("--group-add keep-groups")
BASELINE_STANDALONE=("--userns keep-id")
# Two-token options: assert the flag and its value appear adjacently.
BASELINE_PAIRS=(
  "--security-opt:no-new-privileges"
  "--security-opt:label=type:fortress_agent_t"
)
for combo in "opencode server" "opencode tui" "goose server" "goose session" "hermes gateway" "hermes tui" "aider "; do
  set -- $combo
  agent=$1
  role=${2:-}
  out=$(plan "$agent" "$role" v1 latest)
  ok_all=1
  for flag in "${BASELINE[@]}"; do
    case "$out" in
    *"$flag"*) ;;
    *)
      fail "$agent ${role:-<none>}: baseline has $flag"
      ok_all=0
      break
      ;;
    esac
  done
  if [ "$ok_all" -eq 0 ]; then continue; fi
  case "$agent" in
  aider)
    identity=("${BASELINE_STANDALONE[@]}")
    ;;
  *)
    identity=("${BASELINE_POD[@]}")
    ;;
  esac
  for flag in "${identity[@]}"; do
    case "$out" in
    *"$flag"*) ;;
    *)
      fail "$agent ${role:-<none>}: baseline has $flag"
      ok_all=0
      break
      ;;
    esac
  done
  if [ "$ok_all" -eq 0 ]; then continue; fi
  for pair in "${BASELINE_PAIRS[@]}"; do
    k=${pair%%:*}
    v=${pair#*:}
    # Normalise whitespace so "a  b" and "a b" compare equal.
    squashed=$(printf '%s' "$out" | tr -s '[:space:]' ' ')
    case "$squashed" in
    *"$k $v"*) ;;
    *)
      fail "$agent ${role:-<none>}: baseline has $k $v"
      ok_all=0
      break
      ;;
    esac
  done
  [ "$ok_all" -eq 0 ] && continue
  pass "$agent ${role:-<none>}: full security baseline"
done

# ---------------------------------------------------------------------------
# 2. No provider key ever reaches the podman argv for opencode
#    (opencode authenticates from the bind-mounted auth.json instead)
# ---------------------------------------------------------------------------
echo
echo "credential scoping"
for role in server tui; do
  out=$(plan opencode "$role" v1 latest)
  leaked=""
  for key in OPENROUTER_API_KEY OPENAI_API_KEY ANTHROPIC_API_KEY NANOGPT_API_KEY; do
    case "$out" in
    *"$key="*) leaked="$key" ;;
    esac
  done
  [ -z "$leaked" ] &&
    pass "opencode $role: no provider key in argv" ||
    fail "opencode $role: $leaked leaked into the container argv"
done

# Hermes keeps its provider key, API server key and dashboard basic-auth
# material in 0600 files under the per-project HERMES_HOME. None of them may
# appear in the container argv (which is also what --print-plan renders).
for role in gateway tui; do
  out=$(plan hermes "$role" v1 latest)
  leaked=""
  for key in NANOGPT_API_KEY API_SERVER_KEY HERMES_WEBAPP_PASS; do
    case "$out" in
    *"$key="* | *"$key"*) leaked="$key" ;;
    esac
  done
  case "$out" in
  *stubvalue*) leaked="raw gopass value" ;;
  esac
  [ -z "$leaked" ] &&
    pass "hermes $role: no secret value or secret env in argv" ||
    fail "hermes $role: $leaked leaked into the container argv"
done

# The server bind-password IS expected as a container env var: opencode has no
# config or auth-store representation for it. Guard the reason, not the absence.
# v2.6.1 hardcodes the HTTP Basic username to `opencode` and ignores
# OPENCODE_SERVER_USERNAME, so the fixed username must never be passed via env
# for either generation (v1 also defaults to `opencode`).
for api in v1 v2; do
  for role in server tui; do
    out=$(plan opencode "$role" "$api" latest)
    case "$out" in
    *OPENCODE_SERVER_PASSWORD=*) pass "opencode $api $role: bind-password passed explicitly (no config home)" ;;
    *) fail "opencode $api $role: bind-password missing" "TUI attach would fail" ;;
    esac
    case "$out" in
    *OPENCODE_SERVER_USERNAME=*) fail "opencode $api $role: fixed username must not be passed via env" ;;
    *) pass "opencode $api $role: fixed username not env-passed" ;;
    esac
  done
done

# fortress-probe authenticates as the fixed `opencode` user and mirrors v2's
# OPENCODE_PASSWORD > OPENCODE_SERVER_PASSWORD precedence.
probe_home=$(mktemp -d)
mkdir -p "$probe_home/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$PROBE_ARGS"\nexit 0\n' >"$probe_home/bin/curl"
chmod +x "$probe_home/bin/curl"
PROBE_ARGS="$probe_home/args" OPENCODE_SERVER_USERNAME=ignored OPENCODE_SERVER_PASSWORD=legacy \
  PATH="$probe_home/bin:$PATH" "$FORTRESS_DIR/fortress-probe" http://127.0.0.1:49374/api/info 2>/dev/null
probe_args=$(tr '\n' ' ' <"$probe_home/args")
case "$probe_args" in
*"-u opencode:legacy "*) pass "fortress-probe uses fixed username opencode" ;;
*) fail "fortress-probe auth wrong" "args: $probe_args" ;;
esac
rm -f "$probe_home/args"
PROBE_ARGS="$probe_home/args" OPENCODE_PASSWORD=preferred OPENCODE_SERVER_PASSWORD=legacy \
  PATH="$probe_home/bin:$PATH" "$FORTRESS_DIR/fortress-probe" http://127.0.0.1:49374/api/info 2>/dev/null
probe_args=$(tr '\n' ' ' <"$probe_home/args")
case "$probe_args" in
*"-u opencode:preferred "*) pass "fortress-probe prefers OPENCODE_PASSWORD like v2" ;;
*) fail "fortress-probe password precedence wrong" "args: $probe_args" ;;
esac
rm -rf "$probe_home"

# goose speaks the OpenAI-compatible protocol regardless of upstream, so the
# env var NAME is always OPENAI_API_KEY. Which key VALUE lands there depends on
# GOOSE_MODE, and the seat must never hold both providers' credentials. The
# plan is redacted, so assert the env wiring here and the unredacted value
# selection directly against the agent file below.
for mode in nanogpt openrouter; do
  home=$(mktemp -d)
  mkdir -p "$home/src/proj" "$home/bin"
  install_stubs "$home" stubvalue
  # Distinguishable secrets so a wrong-key regression is visible.
  printf '#!/bin/sh\ncase "$*" in *openrouter*) echo OR-KEY ;; *openai*) echo OA-KEY ;; *) echo OTHER ;; esac\n' \
    >"$home/bin/gopass"
  chmod +x "$home/bin/gopass"

  out=$(
    PATH="$home/bin:$PATH" HOME="$home" FORTRESS_HOME="$home" \
      FORTRESS_PATH="$home/src/proj" \
      GOOSE_MODE="$mode" REG_URL=registry.example \
      "$EXEC" goose server --print-plan 2>/dev/null
  )
  rm -rf "$home"

  case "$mode" in
  nanogpt) want=OA-KEY ;;
  openrouter) want=OR-KEY ;;
  esac
  # The plan is redacted, so assert the wiring (the flag is present with the
  # right key's name) and, separately, that no raw secret leaked into it.
  case "$out" in
  *"OPENAI_API_KEY=REDACTED"*) got=0 ;;
  *) got=1 ;;
  esac
  check "goose $mode: plan carries OPENAI_API_KEY (redacted)" "$got"

  case "$out" in
  *"$want"*) leak=1 ;;
  *) leak=0 ;;
  esac
  check "goose $mode: plan does NOT leak the key value" \
    "$([ "$leak" -eq 0 ] && echo 0 || echo 1)"
done

# Unredacted value selection: source goose.sh directly and inspect the env it
# would hand podman. This is the assertion the redacted plan cannot make --
# that GOOSE_MODE picks the right secret and that only one provider is present.
for mode in nanogpt openrouter; do
  home=$(mktemp -d)
  mkdir -p "$home/src/proj" "$home/bin"
  printf '#!/bin/sh\ncase "$*" in *openrouter*) echo OR-KEY ;; *openai*) echo OA-KEY ;; *) echo OTHER ;; esac\n' \
    >"$home/bin/gopass"
  printf '#!/bin/sh\nexit 0\n' >"$home/bin/podman"
  chmod +x "$home/bin/gopass" "$home/bin/podman"

  # The agent file is sourced the way fortress-exec sources it: with the shared
  # libs and the seat context already in place.
  seat_env=$(
    PATH="$home/bin:$PATH" HOME="$home" FORTRESS_HOME="$home" GOOSE_MODE="$mode" \
      REG_URL=registry.example \
      ROLE=server POD_NAME=fortress-pod-proj PROJECT_ID=proj \
      TARGET_PATH="$home/src/proj" REL_PATH="proj" \
      CUR_UID=1000 CUR_GID=1000 \
      bash -c '
        . "$1/lib/cli.sh"
        . "$1/lib/fortress.sh"
        . "$2/apps/fortress/agents/goose.sh"
        printf "%s\n" "${F_EXTRA_FLAGS[@]}"
      ' _ "$REPO_ROOT" "$REPO_ROOT" 2>&1
  )
  rm -rf "$home"

  case "$mode" in
  nanogpt) want=OA-KEY ;;
  openrouter) want=OR-KEY ;;
  esac
  other=OR-KEY
  [ "$want" = "OR-KEY" ] && other=OA-KEY

  case "$seat_env" in
  *"OPENAI_API_KEY=$want"*) got=0 ;;
  *) got=1 ;;
  esac
  check "goose $mode: seat env holds $want" "$got" \
    "env was: $(printf '%s' "$seat_env" | tr '\n' ' ')"

  case "$seat_env" in
  *"$other"*) leak=1 ;;
  *) leak=0 ;;
  esac
  check "goose $mode: seat env does NOT hold $other" \
    "$([ "$leak" -eq 0 ] && echo 0 || echo 1)"
done

# A plan is a debugging artifact that reaches scrollback, CI logs and bug
# reports, so every secret-bearing flag must be masked.
for combo in "opencode server" "opencode tui" "goose server" "goose session" "aider "; do
  set -- $combo
  out=$(plan "$1" "${2:-}" v1 latest)
  case "$out" in
  *"REDACTED"*) found=0 ;;
  *) found=1 ;;
  esac
  check "$1 ${2:-<none>}: plan redacts secrets" "$found" "no REDACTED marker in plan"

  case "$out" in
  *stubvalue*) raw=1 ;;
  *) raw=0 ;;
  esac
  check "$1 ${2:-<none>}: plan has no raw secret value" \
    "$([ "$raw" -eq 0 ] && echo 0 || echo 1)" "gopass stub value appeared verbatim"
done

# Planning must not require podman on PATH or a live pod: it exists to render
# an argv before the first launch. Regression guard for agents that gated the
# pod check unconditionally, which made `just fortress-plan` fail on a clean host.
_nopm=$(mktemp -d)
mkdir -p "$_nopm/src/proj" "$_nopm/bin"
printf '#!/bin/sh\necho stubvalue\n' >"$_nopm/bin/gopass"
chmod +x "$_nopm/bin/gopass"
for combo in "opencode server" "opencode tui" "goose server" "goose session" "hermes gateway" "hermes tui"; do
  set -- $combo
  pout=$(
    PATH="$_nopm/bin:/usr/bin:/bin" HOME="$_nopm" FORTRESS_HOME="$_nopm" \
      FORTRESS_PATH="$_nopm/src/proj" \
      OPENCODE_API=v1 REG_URL=registry.example \
      "$EXEC" "$1" "$2" --print-plan 2>/dev/null
  )
  case "$pout" in
  "" | *"command not found"* | *"Launch via fortress"*) rc=1 ;;
  *) rc=0 ;;
  esac
  check "$1 $2: plan renders without podman or a live pod" "$rc" \
    "$(printf '%s' "$pout" | head -1)"
done
rm -rf "$_nopm"

# A long-lived shell (or one predating a systemd-homed migration) can carry a
# stale HOME=/home/<user> while passwd says /var/home/<user>. The .fc labels
# are keyed on passwd's HOME_DIR, so the path checks must use passwd too.
_stale=$(mktemp -d)
mkdir -p "$_stale/bin" "$_stale/home/.local/bin" "$_stale/newroot/src/proj"
printf '#!/bin/sh\necho stubvalue\n' >"$_stale/bin/gopass"
chmod +x "$_stale/bin/gopass"
sout=$(
  PATH="$_stale/bin:/usr/bin:/bin" \
    HOME="$_stale/home" FORTRESS_HOME="$_stale/newroot" \
    FORTRESS_PATH="$_stale/newroot/src/proj" OPENCODE_API=v1 REG_URL=registry.example \
    "$EXEC" opencode server --print-plan 2>/dev/null
)
check "stale \$HOME: path under the passwd home still plans" \
  "$([ -n "$sout" ] && printf '%s' "$sout" | grep -q 'fJail\|/home/opencode/workspace' && echo 0 || echo 1)" \
  "$(printf '%s' "$sout" | head -1)"
rm -rf "$_stale"

# ---------------------------------------------------------------------------
# 3. v1 vs v2 differ only in port, probe path and server argv
# ---------------------------------------------------------------------------
echo
echo "v1 / v2 divergence"
# Pin one HOME across both runs: otherwise the mktemp path leaks into the
# mount arguments and the comparison fails for a reason unrelated to v1/v2.
DIFF_HOME=$(mktemp -d)
PLAN_HOME=$DIFF_HOME
v1=$(plan opencode server v1 latest)
v2=$(plan opencode server v2 latest)

# Ports and the server argv must change.
case "$v1" in *--port\ 4096*) p1=0 ;; *) p1=1 ;; esac
case "$v2" in *--port\ 49374*) p2=0 ;; *) p2=1 ;; esac
check "v1 server binds 4096" "$p1"
check "v2 server binds 49374" "$p2"

# fortress-exec is a documented standalone entrypoint for restarting a single
# in-pane seat, so the seat must resolve the generation default itself. The
# unguarded read it used to do died with "OPENCODE_API: unbound variable"
# under `set -u`, which only shows up when nothing exported the variable.
d=$(plan opencode server unset latest)
case "$d" in *--port\ 49374*) q0=0 ;; *) q0=1 ;; esac
check "seat defaults to v2 (49374) when OPENCODE_API is unset" "$q0"

# Everything else must be identical once the port token is normalised away.
norm() { printf '%s' "$1" | sed -E 's/(4096|49374)/PORT/g'; }
[ "$(norm "$v1")" = "$(norm "$v2")" ] &&
  pass "v1/v2 server plans identical apart from the port" ||
  fail "v1/v2 server plans differ beyond the port" \
    "$(diff <(printf '%s\n' "$(norm "$v1")") <(printf '%s\n' "$(norm "$v2")") | head -20)"

# The TUI probe path is the second documented difference.
t1=$(plan opencode tui v1 latest)
t2=$(plan opencode tui v2 latest)
case "$t1" in *"/api/info"*) q1=1 ;; *) q1=0 ;; esac
case "$t2" in *"/api/info"*) q2=0 ;; *) q2=1 ;; esac
check "v1 TUI probes / (not /api/info)" "$q1"
check "v2 TUI probes /api/info" "$q2"

# The TUI *argv* differs by generation too, not just the probe. v2 deleted the
# `attach` subcommand: the TUI is the root command and takes --server plus an
# optional [directory] positional. If v2 ever regressed to `attach`, opencode
# would print "unknown command" only once the container is already up.
case "$t1" in *"opencode attach"*) a1=0 ;; *) a1=1 ;; esac
case "$t2" in *"opencode attach"*) a2=1 ;; *) a2=0 ;; esac
case "$t2" in *'opencode --server'*) a3=0 ;; *) a3=1 ;; esac
check "v1 TUI attaches via 'opencode attach'" "$a1"
check "v2 TUI does not use the removed 'attach' subcommand" "$a2"
check "v2 TUI connects via root-command --server" "$a3"
rm -rf "$DIFF_HOME"
unset PLAN_HOME

# ---------------------------------------------------------------------------
# 3a. Seat scratch: TMPDIR is a mount, never the image's /tmp
#
# code-index-mcp (codebase_memory) resolves its settings dir from
# tempfile.gettempdir(). An image's /tmp belongs to the host that baked it, so a
# seat running under a different HOST_UID falls through os.access(W_OK) to
# ~/.code_indexer and dies with EACCES. The seat must point TMPDIR at a host
# bind instead, or that failure returns the moment an image is built elsewhere.
# ---------------------------------------------------------------------------
echo
echo "seat scratch (TMPDIR)"
# plan() stubs gopass/podman and carries the scratch-relevant paths; the
# executor's own prep still creates host dirs, as it does on a real launch.
TMP_HOME=$(mktemp -d)
PLAN_HOME=$TMP_HOME
sp_server=$(plan opencode server v2 latest)
sp_tui=$(plan opencode tui v2 latest)

_check_scratch() {
  # <description> <plan> -- the TMPDIR env must name the in-jail path that the
  # host scratch is mounted on (a host path leaking into the env would point
  # outside the namespace), and that mount must be present in the same plan.
  case "$2" in *"-e TMPDIR=/home/opencode/.cache/tmp"*) _e=0 ;; *) _e=1 ;; esac
  case "$2" in
  *"$TMP_HOME/.cache/fortress/opencode/tmp:/home/opencode/.cache/tmp"*) _b=0 ;;
  *) _b=1 ;;
  esac
  check "$1: TMPDIR points at the host scratch" "$_e"
  check "$1: scratch is bind-mounted into the jail" "$_b"
}
h_gw=$(plan hermes gateway v1 latest)
h_tui=$(plan hermes tui v1 latest)
_check_hermes_scratch() {
  # The whole host cache dir is mounted at /opt/data/.cache; TMPDIR and
  # XDG_RUNTIME_DIR point at pre-created subdirs inside it.
  case "$2" in *"-e TMPDIR=/opt/data/.cache/tmp"*) _e=0 ;; *) _e=1 ;; esac
  case "$2" in
  *"$TMP_HOME/.cache/fortress/hermes/proj:/opt/data/.cache"*) _b=0 ;;
  *) _b=1 ;;
  esac
  case "$2" in *"-e XDG_RUNTIME_DIR=/opt/data/.cache/runtime"*) _r=0 ;; *) _r=1 ;; esac
  check "$1: TMPDIR points at the host scratch" "$_e"
  check "$1: scratch cache is bind-mounted into the jail" "$_b"
  check "$1: XDG_RUNTIME_DIR points at the host runtime dir" "$_r"
  check "$1: runtime dir is a subdir of the mounted cache" \
    "$([ "$_b" -eq 0 ] && [ "$_r" -eq 0 ] && echo 0 || echo 1)"
}
_check_scratch "opencode server" "$sp_server"
_check_scratch "opencode tui" "$sp_tui"
_check_hermes_scratch "hermes gateway" "$h_gw"
_check_hermes_scratch "hermes tui" "$h_tui"

# The mount source must exist before any real launch: podman aborts on a
# missing bind source, and the executor's own prep is what creates it.
check "executor creates the scratch dir on the host" \
  "$([ -d "$TMP_HOME/.cache/fortress/opencode/tmp" ] && echo 0 || echo 1)"
check "executor creates the Hermes scratch dir on the host" \
  "$([ -d "$TMP_HOME/.cache/fortress/hermes/proj/tmp" ] && echo 0 || echo 1)"
rm -rf "$TMP_HOME"
unset PLAN_HOME

# ---------------------------------------------------------------------------
# 3c. Hermes seat
# ---------------------------------------------------------------------------
echo
echo "Hermes seat"
# Tags: moving upstream tags or a strict X.Y.Z version, nothing else.
tag_ok=0
for tag in latest stable main 0.0.1 1.2.3 10.20.30; do
  ( . "$REPO_ROOT/lib/fortress.sh"; fortress_hermes_tag_valid "$tag" ) || tag_ok=1
done
check "Hermes accepts latest|stable|main and strict X.Y.Z" \
  "$([ "$tag_ok" -eq 0 ] && echo 0 || echo 1)"
tag_bad=0
for tag in "" 1 1.2 1.2.3.4 v1.2.3 1.2.x 1..2 latest2 foo; do
  if ( . "$REPO_ROOT/lib/fortress.sh"; fortress_hermes_tag_valid "$tag" ); then
    tag_bad=1
  fi
done
check "Hermes rejects malformed tags" \
  "$([ "$tag_bad" -eq 0 ] && echo 0 || echo 1)"
himg=$(
  sh -c '. "$1/lib/fortress.sh"; fortress_hermes_image "$2"' _ "$REPO_ROOT" stable 2>/dev/null
)
check "Hermes image resolves to the upstream repo and tag" \
  "$([ "$himg" = "docker.io/nousresearch/hermes-agent:stable" ] && echo 0 || echo 1)" \
  "got '$himg'"

hh=$(mktemp -d)
PLAN_HOME=$hh
hgw=$(plan hermes gateway v1 latest)
htui=$(plan hermes tui v1 latest)
hstable=$(plan hermes gateway v1 stable)
hdef=$(
  PATH="$hh/bin:/usr/bin:/bin" HOME="$hh" FORTRESS_HOME="$hh" \
    FORTRESS_PATH="$hh/src/proj" REG_URL=registry.example \
    env -u HERMES_VARIANT "$EXEC" hermes gateway --print-plan 2>/dev/null
)

check "Hermes defaults to the upstream :latest tag" \
  "$(printf '%s' "$hdef" | grep -Fq 'docker.io/nousresearch/hermes-agent:latest' && echo 0 || echo 1)"
check "Hermes honors an explicit upstream tag" \
  "$(printf '%s' "$hstable" | grep -Fq 'docker.io/nousresearch/hermes-agent:stable' && echo 0 || echo 1)"
check "Hermes gateway bypasses the s6 entrypoint" "$(
  printf '%s' "$hgw" | grep -Fq -- '--entrypoint /opt/hermes/.venv/bin/hermes' &&
    printf '%s' "$hgw" | grep -Fq 'gateway run --no-supervise' &&
    ! printf '%s' "$hgw" | grep -Fq 'entrypoint-dispatch' &&
    echo 0 || echo 1
)"
check "Hermes gateway pins HERMES_HOME and no-supervise" "$(
  printf '%s' "$hgw" | grep -Fq -- '-e HERMES_HOME=/opt/data' &&
    printf '%s' "$hgw" | grep -Fq -- '-e HERMES_GATEWAY_NO_SUPERVISE=1' &&
    echo 0 || echo 1
)"
check "Hermes gateway mounts HERMES_HOME, cache and workspace" "$(
  printf '%s' "$hgw" | grep -Fq "$hh/.config/fortress/hermes/proj:/opt/data" &&
    printf '%s' "$hgw" | grep -Fq "$hh/.cache/fortress/hermes/proj:/opt/data/.cache" &&
    printf '%s' "$hgw" | grep -Fq "$hh/src/proj:/opt/data/workspace/proj" &&
    echo 0 || echo 1
)"
check "Hermes gateway is init-backed with a larger /dev/shm" "$(
  printf '%s' "$hgw" | grep -Fq -- '--init' &&
    printf '%s' "$hgw" | grep -Fq -- '--shm-size=1g' &&
    echo 0 || echo 1
)"
check "Hermes never disables the SELinux label" "$(
  if printf '%s\n%s' "$hgw" "$htui" | grep -Fq 'label=disable'; then echo 1; else echo 0; fi
)"
check "Hermes TUI waits for the control socket identify verb" "$(
  printf '%s' "$htui" | grep -Fq -- '--tty' &&
    printf '%s' "$htui" | grep -Fq -- '--entrypoint /bin/sh' &&
    printf '%s' "$htui" | grep -Fq '/opt/hermes/.venv/bin/python -' &&
    printf '%s' "$htui" | grep -Fq 'gateway.sock' &&
    printf '%s' "$htui" | grep -Fq 'identify' &&
    printf '%s' "$htui" | grep -Fq '/opt/hermes/.venv/bin/hermes --tui' &&
    echo 0 || echo 1
)"
if PATH="$hh/bin:/usr/bin:/bin" HOME="$hh" FORTRESS_HOME="$hh" \
  FORTRESS_PATH="$hh/src/proj" REG_URL=registry.example \
  "$EXEC" hermes bogus --print-plan >"$hh/bad-role.err" 2>&1; then
  hbad_role=0
else
  hbad_role=1
fi
check "Hermes rejects an unknown role" \
  "$([ "$hbad_role" -eq 1 ] && grep -Fq 'hermes requires a role' "$hh/bad-role.err" && echo 0 || echo 1)"
check "Hermes layout launches gateway and TUI panes" "$(
  grep -Fq 'fortress-exec hermes gateway' "$REPO_ROOT/layouts/hermes-fortress.kdl" &&
    grep -Fq 'fortress-exec hermes tui' "$REPO_ROOT/layouts/hermes-fortress.kdl" &&
    echo 0 || echo 1
)"
hermes_portcons_ok=0
hermes_sockrules_ok=0
hermes_configrules_ok=0
for ver in v1 v2; do
  for port in 8098 8642 9120; do
    grep -Fq "(portcon tcp $port " "$FORTRESS_DIR/selinux/$ver/selinux-fortress.ports" || hermes_portcons_ok=1
  done
  te="$FORTRESS_DIR/selinux/$ver/selinux-fortress.te"
  grep -Fq 'allow fortress_agent_t fortress_config_t:sock_file' "$te" || hermes_sockrules_ok=1
  grep -Fq 'allow fortress_agent_t fortress_cache_t:sock_file' "$te" || hermes_sockrules_ok=1
  grep -Fq 'allow fortress_agent_t self:unix_stream_socket connectto;' "$te" || hermes_sockrules_ok=1
  grep -Fq 'allow fortress_agent_t fortress_config_t:dir { manage_dir_perms relabelfrom relabelto };' "$te" || hermes_configrules_ok=1
  grep -Fq 'allow fortress_agent_t fortress_config_t:file { manage_file_perms relabelfrom relabelto map ioctl };' "$te" || hermes_configrules_ok=1
  grep -Fq 'allow fortress_agent_t fortress_config_t:lnk_file { manage_lnk_file_perms relabelfrom relabelto };' "$te" || hermes_configrules_ok=1
done
check "Hermes portcons cover 8098/8642/9120 in both generations" "$hermes_portcons_ok"
check "Hermes socket rules exist in both generations" "$hermes_sockrules_ok"
check "Hermes config dir/file/lnk relabel+link rules exist in both generations" "$hermes_configrules_ok"
check "Hermes image helper pulls the requested upstream tag" "$(
  hb=$(mktemp -d)
  mkdir -p "$hb/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$PODMAN_CALL"\n' >"$hb/bin/podman"
  chmod +x "$hb/bin/podman"
  PODMAN_CALL="$hb/call" PATH="$hb/bin:/usr/bin:/bin" \
    "$FORTRESS_DIR/hermes-image.sh" pull 1.2.3 >/dev/null 2>&1
  rc=1
  [ "$(cat "$hb/call" 2>/dev/null)" = "pull docker.io/nousresearch/hermes-agent:1.2.3" ] && rc=0
  if PATH="$hb/bin:/usr/bin:/bin" "$FORTRESS_DIR/hermes-image.sh" pull bogus >/dev/null 2>&1; then
    rc=1
  fi
  rm -rf "$hb"
  echo "$rc"
)"
rm -rf "$hh"
unset PLAN_HOME

# First-boot seeding: modes, config shape, hash, idempotency.
seed_home=$(mktemp -d)
if (
  HOME="$seed_home" FORTRESS_HOME="$seed_home" \
    FORTRESS_CONFIG="$seed_home/.config/fortress" \
    FORTRESS_CACHE="$seed_home/.cache/fortress" \
    PROJECT_ID=proj REL_PATH=proj \
    bash -c '. "$1/lib/fortress.sh"; fortress_hermes_seed "ng-key-abc" "web-pass-xyz"' _ "$REPO_ROOT"
); then
  pass "Hermes seeder succeeds"
else
  fail "Hermes seeder failed"
fi
hc="$seed_home/.config/fortress/hermes/proj"
hcache="$seed_home/.cache/fortress/hermes/proj"
for pair in \
  "$hc:700" "$hc/workspace/proj:700" "$hc/workspace:700" \
  "$hcache:700" "$hcache/tmp:700" "$hcache/runtime:700" \
  "$hc/.env:600" "$hc/config.yaml:600" "$hc/SOUL.md:600"; do
  p=${pair%:*}
  want=${pair##*:}
  got=$(stat -c '%a' "$p" 2>/dev/null || stat -f '%Lp' "$p" 2>/dev/null)
  check "Hermes seed mode $want: ${p#"$seed_home"/}" \
    "$([ "$got" = "$want" ] && echo 0 || echo 1)" "got $got"
done
check "Hermes seed writes the provider key to .env" \
  "$(grep -Fxq 'NANOGPT_API_KEY=ng-key-abc' "$hc/.env" && echo 0 || echo 1)"
api_key=$(sed -n 's/^API_SERVER_KEY=//p' "$hc/.env" | head -1)
case "$api_key" in
'' | *[!0-9a-f]*) api_bad=1 ;;
*) [ "${#api_key}" -eq 64 ] && api_bad=0 || api_bad=1 ;;
esac
check "Hermes seed generates a 64-hex API_SERVER_KEY" \
  "$([ "$api_bad" -eq 0 ] && echo 0 || echo 1)"
check "Hermes seed config pins provider, model and transport" "$(
  grep -Fq '  default: "deepseek/deepseek-v4.1-flash"' "$hc/config.yaml" &&
    grep -Fq '  provider: "nanogpt"' "$hc/config.yaml" &&
    grep -Fq '    base_url: "https://api.nano-gpt.com/api/v1"' "$hc/config.yaml" &&
    grep -Fq '    key_env: "NANOGPT_API_KEY"' "$hc/config.yaml" &&
    grep -Fq '    transport: "chat_completions"' "$hc/config.yaml" &&
    echo 0 || echo 1
)"
check "Hermes seed config pins Webapp, gateway fallback and API server ports" "$(
  grep -Fq '  api_port: 8098' "$hc/config.yaml" &&
    grep -Fq 'api_server:' "$hc/config.yaml" &&
    grep -Fq '    port: 8642' "$hc/config.yaml" &&
    grep -Fq 'host: "127.0.0.1"' "$hc/config.yaml" &&
    grep -Fq 'host: "0.0.0.0"' "$hc/config.yaml" &&
    grep -Fq '  port: 9120' "$hc/config.yaml" &&
    echo 0 || echo 1
)"
check "Hermes seed config enables the API server platform" "$(
  awk '/^platforms:/ {p=1; next} p && /^[^ ]/ {p=0} p' "$hc/config.yaml" |
    grep -Fq 'enabled: true' && echo 0 || echo 1
)"
check "Hermes seed config stores dashboard basic auth for fortress" "$(
  grep -Fq 'username: "fortress"' "$hc/config.yaml" &&
    grep -Fq "password_hash: 'scrypt\$16384\$8\$1\$" "$hc/config.yaml" &&
    echo 0 || echo 1
)"
dash_secret=$(sed -n 's/^    secret: "\(.*\)"$/\1/p' "$hc/config.yaml" | head -1)
case "$dash_secret" in
'' | *[!0-9a-f]*) dash_bad=1 ;;
*) [ "${#dash_secret}" -eq 64 ] && dash_bad=0 || dash_bad=1 ;;
esac
check "Hermes seed generates a 32-byte dashboard secret" \
  "$([ "$dash_bad" -eq 0 ] && echo 0 || echo 1)"
if command -v python3 >/dev/null 2>&1; then
  if python3 - "$hc/config.yaml" <<'PY'
import base64, hashlib, re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"password_hash: '([^']+)'", text)
assert m and "web-pass-xyz" not in text
scheme, n, r, p, salt_b64, dk_b64 = m.group(1).split("$")
assert scheme == "scrypt"
actual = hashlib.scrypt(
    b"web-pass-xyz",
    salt=base64.b64decode(salt_b64),
    n=int(n), r=int(r), p=int(p),
    dklen=len(base64.b64decode(dk_b64)),
    maxmem=0,
)
assert actual == base64.b64decode(dk_b64)
PY
  then
    pass "Hermes seed stores a verifiable scrypt hash (no plaintext)"
  else
    fail "Hermes seed scrypt hash does not verify"
  fi
else
  check "Hermes seed falls back to plaintext without python3" \
    "$(grep -Fq "password: 'web-pass-xyz'" "$hc/config.yaml" && echo 0 || echo 1)"
fi

old_cfg=$(cat "$hc/config.yaml")
(
  HOME="$seed_home" FORTRESS_HOME="$seed_home" \
    FORTRESS_CONFIG="$seed_home/.config/fortress" \
    FORTRESS_CACHE="$seed_home/.cache/fortress" \
    PROJECT_ID=proj REL_PATH=proj \
    bash -c '. "$1/lib/fortress.sh"; fortress_hermes_seed "ng-key-new" "web-pass-new"' _ "$REPO_ROOT"
)
new_api=$(sed -n 's/^API_SERVER_KEY=//p' "$hc/.env" | head -1)
check "Hermes re-seed preserves API_SERVER_KEY" \
  "$([ "$new_api" = "$api_key" ] && echo 0 || echo 1)"
check "Hermes re-seed refreshes the provider key" "$(
  grep -Fxq 'NANOGPT_API_KEY=ng-key-new' "$hc/.env" &&
    ! grep -Fq 'ng-key-abc' "$hc/.env" &&
    echo 0 || echo 1
)"
check "Hermes re-seed preserves config.yaml (hash and secret)" \
  "$([ "$(cat "$hc/config.yaml")" = "$old_cfg" ] && echo 0 || echo 1)"
check "Hermes re-seed keeps .env mode at 0600" \
  "$([ "$(stat -c '%a' "$hc/.env" 2>/dev/null || stat -f '%Lp' "$hc/.env")" = "600" ] && echo 0 || echo 1)"

# Planted symlinks in the agent-writable HERMES_HOME must not redirect the
# host seeder to host files (.env -> arbitrary file would otherwise be read
# back into the container, config/SOUL would chmod the target).
printf 'HOST_SECRET_SENTINEL\n' >"$seed_home/host-secret"
secret_mode=$(stat -c '%a' "$seed_home/host-secret" 2>/dev/null || stat -f '%Lp' "$seed_home/host-secret")
rm -f "$hc/.env" "$hc/config.yaml" "$hc/SOUL.md"
ln -s "$seed_home/host-secret" "$hc/.env"
ln -s "$seed_home/host-secret" "$hc/config.yaml"
ln -s "$seed_home/host-secret" "$hc/SOUL.md"
(
  HOME="$seed_home" FORTRESS_HOME="$seed_home" \
    FORTRESS_CONFIG="$seed_home/.config/fortress" \
    FORTRESS_CACHE="$seed_home/.cache/fortress" \
    PROJECT_ID=proj REL_PATH=proj \
    bash -c '. "$1/lib/fortress.sh"; fortress_hermes_seed "ng-key-sym" "web-pass-sym"' _ "$REPO_ROOT"
)
check "Hermes seeder replaces planted symlinks without touching targets" "$(
  [ ! -L "$hc/.env" ] && [ ! -L "$hc/config.yaml" ] && [ ! -L "$hc/SOUL.md" ] &&
    [ "$(cat "$seed_home/host-secret")" = "HOST_SECRET_SENTINEL" ] &&
    [ "$(stat -c '%a' "$seed_home/host-secret" 2>/dev/null || stat -f '%Lp' "$seed_home/host-secret")" = "$secret_mode" ] &&
    ! grep -Rq 'HOST_SECRET_SENTINEL' "$hc" &&
    grep -Fxq 'NANOGPT_API_KEY=ng-key-sym' "$hc/.env" &&
    echo 0 || echo 1
)"
rm -rf "$seed_home"

# Host launcher integration: pod publish scoped to hermes, seeded home, and
# secrets never exported into the zellij environment or podman argv.
lh=$(mktemp -d)
mkdir -p "$lh/src/proj" "$lh/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$PODMAN_LOG"\nexit 0\n' >"$lh/bin/podman"
printf '#!/bin/sh\ncase "$*" in *nanogpt-api-key*) echo launch-ng-key ;; *hermes-webapp-pass*) echo launch-web-pass ;; *) echo stubvalue ;; esac\n' >"$lh/bin/gopass"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$ZELLIJ_ARGS"\nenv > "$ZELLIJ_ENV_DUMP"\nexit 0\n' >"$lh/bin/zellij"
chmod +x "$lh/bin/podman" "$lh/bin/gopass" "$lh/bin/zellij"
if PODMAN_LOG="$lh/podman.log" ZELLIJ_ARGS="$lh/zellij.args" ZELLIJ_ENV_DUMP="$lh/zellij.env" \
  PATH="$lh/bin:/usr/bin:/bin" HOME="$lh" FORTRESS_HOME="$lh" \
  "$FORTRESS_DIR/fortress" "$lh/src/proj" hermes stable >"$lh/out" 2>"$lh/err"; then
  pass "fortress launches the hermes seat"
else
  fail "fortress hermes launch failed" "$(tail -5 "$lh/err" 2>/dev/null | tr '\n' ' ')"
fi
check "hermes pod publishes the webapp on host loopback only" "$(
  grep -F 'pod create' "$lh/podman.log" 2>/dev/null |
    grep -Fq -- '-p 127.0.0.1:9120:9120' && echo 0 || echo 1
)"
check "hermes launch selects the hermes layout and exports HERMES_VARIANT" "$(
  grep -Fq 'hermes-fortress.kdl' "$lh/zellij.args" &&
    grep -Fxq 'HERMES_VARIANT=stable' "$lh/zellij.env" &&
    echo 0 || echo 1
)"
check "hermes launch seeds HERMES_HOME before starting zellij" "$(
  grep -Fxq 'NANOGPT_API_KEY=launch-ng-key' "$lh/.config/fortress/hermes/proj/.env" &&
    echo 0 || echo 1
)"
check "hermes launcher passes no secret to podman or zellij env" "$(
  if grep -Fq -e 'launch-ng-key' -e 'launch-web-pass' "$lh/podman.log" "$lh/zellij.env" 2>/dev/null ||
    grep -Eq '^(NANOGPT_API_KEY|HERMES_WEBAPP_PASS|API_SERVER_KEY)=' "$lh/zellij.env"; then
    echo 1
  else
    echo 0
  fi
)"
if grep -Fq 'password_hash:' "$lh/.config/fortress/hermes/proj/config.yaml"; then
  check "hermes launcher stores a hash, not the plaintext password" \
    "$(grep -Fq 'launch-web-pass' "$lh/.config/fortress/hermes/proj/config.yaml" && echo 1 || echo 0)"
fi

# Invalid hermes tags must fail before any pod or credentials are touched.
: >"$lh/podman.log"
if PODMAN_LOG="$lh/podman.log" ZELLIJ_ARGS="$lh/zellij.args" ZELLIJ_ENV_DUMP="$lh/zellij.env" \
  PATH="$lh/bin:/usr/bin:/bin" HOME="$lh" FORTRESS_HOME="$lh" \
  "$FORTRESS_DIR/fortress" "$lh/src/proj" hermes bogus >"$lh/bad.err" 2>&1; then
  bad_rc=0
else
  bad_rc=1
fi
check "fortress rejects an invalid hermes tag" \
  "$([ "$bad_rc" -eq 1 ] && grep -Fq 'Invalid Hermes image tag' "$lh/bad.err" && echo 0 || echo 1)"
check "invalid hermes tag creates no pod" \
  "$([ ! -s "$lh/podman.log" ] && echo 0 || echo 1)"

# Non-hermes modes keep the pod private (no webapp port publish).
: >"$lh/podman.log"
if PODMAN_LOG="$lh/podman.log" ZELLIJ_ARGS="$lh/zellij.args" ZELLIJ_ENV_DUMP="$lh/zellij.env" \
  PATH="$lh/bin:/usr/bin:/bin" HOME="$lh" FORTRESS_HOME="$lh" \
  XDG_RUNTIME_DIR="$lh/run" \
  "$FORTRESS_DIR/fortress" "$lh/src/proj" opencode latest v1 >/dev/null 2>"$lh/oc.err"; then
  oc_rc=0
else
  oc_rc=1
fi
check "opencode pod create remains unpublished" \
  "$(if [ "$oc_rc" -eq 0 ] &&
    grep -Fq 'pod create' "$lh/podman.log" &&
    ! grep -F 'pod create' "$lh/podman.log" | grep -Fq -- '-p '; then
    echo 0
  else
    echo 1
  fi)"
rm -rf "$lh"

# ---------------------------------------------------------------------------
# 3b. opencode v2 config shape and pinned defaults
# ---------------------------------------------------------------------------
echo
echo "opencode config and defaults"
v2cfg="$REPO_ROOT/build/opencode/config/v2/opencode.jsonc"
check "v2 config parses as JSON" "$(jq empty "$v2cfg" 2>/dev/null && echo 0 || echo 1)"
check "v2 config uses native provider alias + deny policy + agents" "$(
  jq -e '
    .providers["nano-gpt-allowlist"].canonical == "nano-gpt" and
    ([.policies[]? | select(.action == "provider.use" and .resource == "nano-gpt" and .effect == "deny")] | length) == 1 and
    (.model | startswith("nano-gpt-allowlist/")) and
    (.agents.title.model | startswith("nano-gpt-allowlist/")) and
    (.agents.plan.model | startswith("nano-gpt-allowlist/")) and
    (.agents.build.model | startswith("nano-gpt-allowlist/")) and
    (has("provider") | not) and (has("whitelist") | not) and (has("small_model") | not) and (has("agent") | not)
  ' "$v2cfg" >/dev/null 2>&1 && echo 0 || echo 1
)"
check "v2 config names a protocol for every local MCP server" "$(
  jq -e '
    (.mcp.servers | length) == 4 and
    all(.mcp.servers[]; .type == "local" and (.protocol == "2026-07-28" or .protocol == "legacy"))
  ' "$v2cfg" >/dev/null 2>&1 && echo 0 || echo 1
)"
check "opencode v2 default version is 2.6.3" "$(
  grep -Fq 'v2) OC_DEFAULT_VERSION="2.6.3" ;;' "$REPO_ROOT/apps/opencode/opencode.sh" && echo 0 || echo 1
)"
check "buildah v2 default version is 2.6.3" "$(
  grep -Fq 'OC_DEFAULT_VERSION="${OC_DEFAULT_VERSION:-2.6.3}"' "$REPO_ROOT/apps/opencode/buildah-build.sh" && echo 0 || echo 1
)"
check "buildah defaults OPENCODE_API to v2" "$(
  grep -Fq 'OPENCODE_API="${OPENCODE_API:-v2}"' "$REPO_ROOT/apps/opencode/buildah-build.sh" && echo 0 || echo 1
)"
# Rune Web is built from the tag's own desktop sources by upstream's own
# script, and committed as its own layer. A vendored bundle extracted from the
# prebuilt binary is what this replaced, so its helper must not come back.
buildah_src="$REPO_ROOT/apps/opencode/buildah-build.sh"
buildah_code=$(grep -v '^[[:space:]]*#' "$buildah_src")
check "v2 source build consumes the rune-web layer" "$(
  printf '%s\n' "$buildah_code" | grep -Fq 'rune_web_for_ocbin_source' &&
    printf '%s\n' "$buildah_code" | grep -Fq 'OPENCODE_WEB_DIR=' &&
    printf '%s\n' "$buildah_code" | grep -Fq 'ensure rune_web "${RUNE_WEB_IMG}"' &&
    echo 0 || echo 1
)"
check "Rune Web bundle is not extracted from the prebuilt binary" "$(
  if [ -e "$REPO_ROOT/apps/opencode/extract-web-assets.mjs" ] ||
    printf '%s\n' "$buildah_code" | grep -Fq 'extract-web-assets'; then
    echo 1
  else
    echo 0
  fi
)"
check "Rune Web build runs upstream web.ps1 unmodified" "$(
  printf '%s\n' "$buildah_code" | grep -Fq 'pwsh scripts/web.ps1 -NoServe' && echo 0 || echo 1
)"
check "Rune Web toolchain pins are read from the tag" "$(
  printf '%s\n' "$buildah_code" | grep -Fq 'desktop/rust-toolchain.toml' &&
    printf '%s\n' "$buildah_code" | grep -Fq 'desktop/Cargo.lock' &&
    echo 0 || echo 1
)"
check "v2 source build never passes --skip-web-ui" "$(
  if printf '%s\n' "$buildah_code" | grep -Fq -- '--skip-web-ui'; then echo 1; else echo 0; fi
)"
check "Rune Web build is wrapped in measure-build" "$(
  if printf '%s\n' "$buildah_code" | grep -Fq 'measure-build ${RUNE_CACHE_MOUNT}/build-metrics-' &&
    [ -x "$REPO_ROOT/apps/opencode/measure-build.sh" ]; then
    echo 0
  else
    echo 1
  fi
)"
check "measure-build records the web_fast mode it measured" "$(
  grep -Fq 'web_fast=${WEB_FAST}' "$REPO_ROOT/apps/opencode/measure-build.sh" && echo 0 || echo 1
)"
# build_rune_web writes the bundle under RUNE_CACHE (${CACHE}/rune_web) and
# rune_web_for_ocbin_source reads it back from there. Both sides of that
# hand-off must agree, or a complete bundle is reported missing on the host
# right after web.ps1 succeeds.
check "Rune Web bundle path is shared between write and read" "$(
  if printf '%s\n' "$buildah_code" | grep -Fq '${CACHE}/opencode_web/${RESOLVED_HASH}'; then
    echo 1
  else
    printf '%s\n' "$buildah_code" | grep -Fq '${RUNE_CACHE}/opencode_web/${RESOLVED_HASH}' &&
      printf '%s\n' "$buildah_code" | grep -Fq 'OPENCODE_WEB_DIR=\"/mnt/host_cache/rune_web/opencode_web/' &&
      echo 0 || echo 1
  fi
)"

# ---------------------------------------------------------------------------
# 4. Workspace path mapping
# ---------------------------------------------------------------------------
echo
echo "workspace path mapping"
# shellcheck source=../lib/fortress.sh
. "$REPO_ROOT/lib/fortress.sh"
thome=$(mktemp -d)

rel_ok() {
  _got=$(FORTRESS_HOME="$thome" fortress_rel_path "$thome/src/foo" 2>/dev/null)
  [ "$_got" = "foo" ]
}
rel_rejects_outside() {
  _got=$(FORTRESS_HOME="$thome" fortress_rel_path "$thome/other/foo" 2>/dev/null)
  [ -z "$_got" ]
}
# ~/srcfoo must not be treated as inside ~/src (prefix without separator).
rel_rejects_prefix_trap() {
  _got=$(FORTRESS_HOME="$thome" fortress_rel_path "$thome/srcfoo/x" 2>/dev/null)
  [ -z "$_got" ]
}
check "maps ~/src/<rel>" "$(rel_ok && echo 0 || echo 1)"
check "rejects an unlabelled root" "$(rel_rejects_outside && echo 0 || echo 1)"
check "rejects the ~/srcfoo prefix trap" "$(rel_rejects_prefix_trap && echo 0 || echo 1)"

# A symlinked home must still match: SELinux labels inodes, and restorecon
# follows the symlink, so /home/<user>/src and /var/home/<user>/src are the
# same labelled tree. A textual prefix match wrongly rejected it.
shome=$(mktemp -d)
mkdir -p "$shome/var/src/proj"
ln -s "$shome/var" "$shome/home"
smatch=$(FORTRESS_HOME="$shome/home" fortress_rel_path "$shome/var/src/proj" 2>/dev/null)
check "resolves a symlinked home to the same physical tree" \
  "$([ "$smatch" = "proj" ] && echo 0 || echo 1)" "got '$smatch'"
sreject=$(FORTRESS_HOME="$shome/home" fortress_rel_path "$shome/elsewhere/proj" 2>/dev/null)
check "still rejects a path outside a symlinked home" \
  "$([ -z "$sreject" ] && echo 0 || echo 1)" "got '$sreject'"
rm -rf "$shome"

WORKSPACE_OK=$(FORTRESS_HOME="$thome" fortress_rel_path "$thome/workspace/deep/proj" 2>/dev/null)
check "maps ~/workspace/<rel>" \
  "$([ "$WORKSPACE_OK" = "deep/proj" ] && echo 0 || echo 1)" "got '$WORKSPACE_OK'"
rm -rf "$thome"

# ---------------------------------------------------------------------------
# 5. secrets writer: 0700 dir, 0600 files, raw key values, mounted :ro
# ---------------------------------------------------------------------------
echo
echo "secrets writer"
shome=$(mktemp -d)
(
  HOME="$shome"
  FORTRESS_HOME="$shome"
  FORTRESS_CONFIG="$shome/.config/fortress"
  XDG_RUNTIME_DIR="$shome/run"
  PROJECT_ID="testproj"
  export HOME FORTRESS_HOME FORTRESS_CONFIG XDG_RUNTIME_DIR PROJECT_ID
  . "$REPO_ROOT/lib/fortress.sh"
  OPENROUTER_API_KEY=or-key-value
  OPENAI_API_KEY=oa-key-value
  ANTHROPIC_API_KEY=an-key-value
  NANOGPT_API_KEY=ng-key-value
  fortress_write_secrets
)
sdir="$shome/run/fortress/secrets-testproj"
[ -d "$sdir" ] && pass "secrets directory created" || fail "secrets directory missing"
check "secrets directory mode is 0700" \
  "$([ "$(stat -c '%a' "$sdir" 2>/dev/null || stat -f '%Lp' "$sdir")" = "700" ] && echo 0 || echo 1)" \
  "mode $(stat -c '%a' "$sdir" 2>/dev/null || stat -f '%Lp' "$sdir")"
for pair in "openrouter:or-key-value" "openai:oa-key-value" "anthropic:an-key-value" "nanogpt:ng-key-value"; do
  p=${pair%%:*}
  want=${pair#*:}
  sf="$sdir/$p"
  [ -f "$sf" ] && pass "secret file written: $p" || fail "secret file missing: $p"
  check "$p secret mode is 0600" \
    "$([ "$(stat -c '%a' "$sf" 2>/dev/null || stat -f '%Lp' "$sf")" = "600" ] && echo 0 || echo 1)"
  check "$p secret content matches exact key" \
    "$([ "$(cat "$sf" 2>/dev/null)" = "$want" ] && echo 0 || echo 1)"
done
rm -rf "$shome"

# ---------------------------------------------------------------------------
# 6. Launcher must not export provider keys into the zellij environment
# ---------------------------------------------------------------------------
echo
echo "launcher credential hygiene"
if grep -Eq '^[[:space:]]*export .*(OPENROUTER_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|NANOGPT_API_KEY)' "$FORTRESS_DIR/fortress"; then
  fail "fortress exports a provider key" "grep found an export line"
else
  pass "fortress exports no provider key"
fi
if grep -Eq '^[[:space:]]*export .*(OPENCODE_SERVER_USERNAME|FORTRESS_SERVER_USERNAME)' "$FORTRESS_DIR/fortress"; then
  fail "fortress exports a username override" "v2.6.1 hardcodes username opencode"
else
  pass "fortress exports no username override"
fi
if grep -Eq '^[[:space:]]*export .*(HERMES_WEBAPP_PASS|API_SERVER_KEY)' "$FORTRESS_DIR/fortress"; then
  fail "fortress exports a Hermes secret" "grep found an export line"
else
  pass "fortress exports no Hermes secret"
fi

# ---------------------------------------------------------------------------
# 7. Naming: no legacy identifiers anywhere in the tracked tree
# ---------------------------------------------------------------------------
echo
echo "naming"
# This file necessarily contains the old names as search patterns, so it is
# excluded alongside the migration notes. Everything else must be clean.
legacy=$(cd "$REPO_ROOT" && git grep -lI -e 'ai-secure' -e 'code-fortress' -e 'ai_fortress' -e 'ai-fortress' -- \
  ':!readme.md' ':!justfile' ':!apps/opencode/buildah-build.sh' ':!tests/run-tests.sh' 2>/dev/null)
if [ -z "$legacy" ]; then
  pass "no legacy names outside intentional migration notes"
else
  fail "legacy names still present" "$legacy"
fi

# The SELinux module renames.
check "policy_module is selinux-fortress" \
  "$(grep -q '^policy_module(selinux-fortress, 1.0)$' "$FORTRESS_DIR/selinux/v1/selinux-fortress.te" && echo 0 || echo 1)"
check "policy_module is selinux-aerc" \
  "$(grep -q '^policy_module(selinux-aerc, 1.0.0)$' "$REPO_ROOT/apps/aerc/selinux-aerc.te" && echo 0 || echo 1)"
check "policy_module is selinux-snapclient" \
  "$(grep -q '^policy_module(selinux-snapclient, 1.0.0)$' "$REPO_ROOT/apps/snapclient/selinux-snapclient.te" && echo 0 || echo 1)"

# Declared types must be unchanged: the module rename must not renumber the
# types that the podman --security-opt labels and the quadlet units reference.
check "fortress types unchanged" \
  "$(grep -q '^type fortress_agent_t;$' "$FORTRESS_DIR/selinux/v1/selinux-fortress.te" && echo 0 || echo 1)"
check "aerc types unchanged" \
  "$(grep -q '^type aerc_t;$' "$REPO_ROOT/apps/aerc/selinux-aerc.te" && echo 0 || echo 1)"
check "snapclient type unchanged" \
  "$(grep -q '^type snapclient_t;$' "$REPO_ROOT/apps/snapclient/selinux-snapclient.te" && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 8. v1/v2 policy inputs: only .ports may differ
# ---------------------------------------------------------------------------
echo
echo "policy source parity"
for f in selinux-fortress.te selinux-fortress.fc selinux-fortress.spec; do
  if cmp -s "$FORTRESS_DIR/selinux/v1/$f" "$FORTRESS_DIR/selinux/v2/$f"; then
    pass "v1 == v2: $f"
  else
    fail "v1 != v2: $f" "$(diff -u "$FORTRESS_DIR/selinux/v1/$f" "$FORTRESS_DIR/selinux/v2/$f" | head)"
  fi
done
if cmp -s "$FORTRESS_DIR/selinux/v1/selinux-fortress.ports" "$FORTRESS_DIR/selinux/v2/selinux-fortress.ports"; then
  fail "v1/v2 .ports are identical" "the API port should differ"
else
  pass "v1/v2 .ports differ (the API port)"
fi

# ---------------------------------------------------------------------------
# 9. Credits HUD must throttle on every loop path
# ---------------------------------------------------------------------------
# Regression guard. The parse-error branch used to `continue` straight back to
# the top of the loop, skipping the single sleep at the tail. A persistent
# failure therefore became a ~5 req/s hot loop that cleared and redrew the
# zellij pane faster than it could render, so the counter looked absent rather
# than reporting an error. Every `continue` must be preceded by a sleep.
echo
echo "SELinux exec grants"
# This suite MUST exec the entrypoints directly. An earlier revision ran them as
# `bash "$EXEC"`, which only needs read permission, so a missing `execute` /
# `execute_no_trans` grant on the labelled source tree was invisible here while
# `just fortress-plan` failed on the host. The same reasoning had already
# downgraded the exec-bit probe at the end of this file to a git-mode check.
#
# plan() and friends now do the real execve, but a policy regression would make
# every downstream check fail with an unrelated message. This probe runs first
# and names the actual cause. It has to live inside the repo: a probe in /tmp is
# labelled tmpfs_t, which was always executable, so it would prove nothing.
_exec_probe_dir=$(mktemp -d ./.selinux-exec-probe.XXXXXX 2>/dev/null || true)
if [ -n "$_exec_probe_dir" ]; then
  # Clean up on interrupt as well as on the normal path: an aborted suite would
  # otherwise leave an untracked directory in the source tree (git tracks files,
  # not empty dirs, so the dir is only visible once probe.sh is written).
  trap 'rm -rf "$_exec_probe_dir"' EXIT INT TERM
  printf '#!/bin/bash\nexit 0\n' >"$_exec_probe_dir/probe.sh"
  chmod 755 "$_exec_probe_dir/probe.sh"
  if "$_exec_probe_dir/probe.sh" >/dev/null 2>&1; then
    pass "shebang script in the source tree execs (execute + execute_no_trans)"
  else
    fail "cannot exec a script inside the labelled source tree" \
      "Reload the policy, then re-run: just fortress-selinux-cil v1 && sudo semodule -i apps/fortress/selinux/v1/selinux-fortress.cil"
  fi
  rm -rf "$_exec_probe_dir"
  trap - EXIT INT TERM
else
  fail "could not create the exec probe in the source tree"
fi

echo
echo "credits HUD throttle"
CREDITS="$FORTRESS_DIR/fortress-credits"

# Two independent facts, checked two ways. git mode 100755 is the bit that
# lands in a fresh clone; the exec above is what actually happens on this host.
# An earlier revision probed only the git mode, citing "a false negative
# wherever SELinux denies exec on the labelled source tree" -- that was the
# policy bug being hidden rather than reported.
check "fortress-credits is executable (git mode 100755)" \
  "$(git ls-files -s -- apps/fortress/fortress-credits | grep -q '^100755 ' && echo 0 || echo 1)"
check "every continue is preceded by a sleep" \
  "$(awk '/^[[:space:]]*continue[[:space:]]*$/ { if (prev !~ /sleep/) bad = 1 }
           { prev = $0 } END { exit bad ? 1 : 0 }' "$CREDITS" && echo 0 || echo 1)"
check "credits refresh is 1200s" \
  "$(grep -q '^REFRESH_SECONDS=1200$' "$CREDITS" && echo 0 || echo 1)"
check "credits curl is bounded" \
  "$(grep -q -- '--max-time' "$CREDITS" &&
    grep -q -- '--connect-timeout' "$CREDITS" && echo 0 || echo 1)"

echo
echo "---------------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
