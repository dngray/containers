#!/bin/bash
# apps/opencode/measure-build.sh
#
# Wraps a long build command and records what it actually cost, so the next
# sizing decision is made from measurement instead of a guess.
#
# Nothing here can fail the build: a missing counter, an absent cgroup file or
# a sampling hiccup only loses a metric. The wrapped command's own exit status
# is the script's exit status, unchanged.
#
# Usage: measure-build.sh <metrics-file> -- <command> [args...]
#
# Metrics written (key=value, one per line) to <metrics-file> and to stdout so
# a layer build log carries them too:
#   tool, web_fast        provenance of the measurement (never compare a
#                         web_fast=1 record against a web_fast=0 one)
#   peak_rss_bytes/when   highest memory observed: kernel memory.peak when the
#                         cgroup exposes it, otherwise a sampled process-tree
#                         high-water mark (MEASURE_CGROUP=0 forces sampling)
#                         cgroup exposes it and it satisfies memory.max,
#                         otherwise a sampled process-tree high-water mark
#   wall_seconds          wall clock around the wrapped command
#   disk_target_bytes     size of $TARGET_DIR before/after, plus delta
#   artifacts_bytes       size of $ARTIFACT_DIR after the command
#   rustc/wasm_bindgen/wasm_opt   tool versions in effect for the build
#   wasm_opt_present     1/0. Upstream's web.ps1 warns and skips its -Oz pass
#                        when wasm-opt is absent, so an empty wasm_opt line
#                        alone does not say whether the bundle was optimised.
#   command_rc            the wrapped command's status
#
# Environment (all optional; the defaults are what buildah-build.sh uses):
#   TARGET_DIR      cargo target dir to size (default: ./target)
#   ARTIFACT_DIR    built bundle to size (default: unset)
#   SAMPLE_INTERVAL sampling period in seconds (default: 0.5)
#   WEB_FAST        value recorded as web_fast (default: ${OPENCODE_WEB_FAST:-0})
set -uo pipefail

if [ "${1:-}" = "--" ] || [ -z "${1:-}" ]; then
  echo "usage: measure-build.sh <metrics-file> -- <command> [args...]" >&2
  exit 2
fi

METRICS_FILE="$1"
shift
[ "${1:-}" = "--" ] && shift

if [ -z "${METRICS_FILE}" ] || [ "$#" -eq 0 ]; then
  echo "usage: measure-build.sh <metrics-file> -- <command> [args...]" >&2
  exit 2
fi

TARGET_DIR="${TARGET_DIR:-}"
ARTIFACT_DIR="${ARTIFACT_DIR:-}"
SAMPLE_INTERVAL="${SAMPLE_INTERVAL:-0.5}"
WEB_FAST="${WEB_FAST:-${OPENCODE_WEB_FAST:-0}}"

met_write() {
  mkdir -p "$(dirname "$METRICS_FILE")" 2>/dev/null || return 0
  printf '%s\n' "$@" >>"$METRICS_FILE" 2>/dev/null || true
  printf '%s\n' "$@" 2>/dev/null || true
}

dir_bytes() {
  [ -n "$1" ] && [ -e "$1" ] && du -sb "$1" 2>/dev/null | cut -f1 || echo ""
}

tool_version() {
  "$1" --version 2>/dev/null | head -1 || true
}

# Peak RSS of a whole process tree, in bytes. Two sources, in order:
#   * cgroup v2 memory.peak -- exact, kernel-tracked, no sampling gaps. Only
#     trusted when it is at or below memory.max; above that the high-water
#     mark is a pre-limit artefact of the parent cgroup and useless.
#   * otherwise a sampled sum of VmRSS over the tree rooted at $1, refreshed
#     every $2 seconds; the maximum is the recorded peak.
peak_rss_start() {
  local root="$1"
  local cg_dir="${CGROUP_DIR:-}"
  local peak_file="${cg_dir:+${cg_dir}/memory.peak}"
  if [ -n "${peak_file}" ] && [ -r "${peak_file}" ]; then
    # memory.peak is a running high-water mark for the whole cgroup, so it
    # already includes anything the container did before this command. It is
    # exact, and reading the baseline here keeps the intent explicit even
    # though peak_rss_finish re-reads it after the build.
    PEAK_SOURCE="cgroup"
    PEAK_BASE=$(cat "${peak_file}" 2>/dev/null || echo 0)
    : "${PEAK_BASE:=0}"
    return 0
  fi
  PEAK_SOURCE="sampled"
  rm -f "${PEAK_STATE}" 2>/dev/null || true
  (
    max=0
    when=""
    # The watcher stops on its own stop file rather than on the root process
    # disappearing: the wrapped command may be a shell whose children outlive
    # it for a moment, and the last sample must still be taken while those
    # children are alive.
    while [ ! -e "${PEAK_STOP}" ]; do
      total=0
      # Great-grandchildren matter here: cargo -> rustc -> cc is the chain
      # that actually peaks, and a depth-1 walk would report cargo alone.
      for pid in $(pstree -p "$root" 2>/dev/null | grep -o '([0-9]\+)' | tr -d '()'); do
        [ -r "/proc/$pid/status" ] || continue
        rss=$(awk '/^VmRSS:/ {print $2 * 1024}' "/proc/$pid/status" 2>/dev/null)
        total=$((total + ${rss:-0}))
      done
      if [ "$total" -gt "$max" ]; then
        max=$total
        when=$(date +%s)
      fi
      sleep "$SAMPLE_INTERVAL" 2>/dev/null || sleep 1
    done
    printf 'peak_rss_bytes=%s\npeak_rss_when=%s\n' "$max" "$when" >"${PEAK_STATE}" 2>/dev/null || true
  ) >/dev/null 2>&1 &
  PEAK_WATCHER=$!
}

peak_rss_finish() {
  local peak="" when=""
  case "${PEAK_SOURCE}" in
  cgroup)
    local now_file="${CGROUP_DIR}/memory.peak"
    peak=$(cat "$now_file" 2>/dev/null || echo "")
    when=$(date +%s)
    ;;
  sampled)
    if [ -n "${PEAK_WATCHER:-}" ]; then
      # Signal the watcher, then give it a bounded moment to write its final
      # high-water mark before the state file is read.
      : >"${PEAK_STOP}" 2>/dev/null || true
      local i=0
      while [ "$i" -lt 20 ] && kill -0 "$PEAK_WATCHER" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
      done
      kill "$PEAK_WATCHER" 2>/dev/null || true
    fi
    if [ -r "${PEAK_STATE}" ]; then
      peak=$(awk -F= '/^peak_rss_bytes=/ {print $2}' "${PEAK_STATE}" 2>/dev/null)
      when=$(awk -F= '/^peak_rss_when=/ {print $2}' "${PEAK_STATE}" 2>/dev/null)
    fi
    ;;
  esac
  PEAK_RSS_BYTES="${peak}"
  PEAK_RSS_WHEN="${when}"
}

# Sampling state shared between the watcher loop and peak_rss_finish.
PEAK_STATE="$(mktemp "${TMPDIR:-/tmp}/measure-build-peak.XXXXXX")" 2>/dev/null || PEAK_STATE=""
PEAK_STOP="$(mktemp -u "${TMPDIR:-/tmp}/measure-build-stop.XXXXXX")" 2>/dev/null || PEAK_STOP=""
trap 'rm -f "${PEAK_STATE:-}" "${PEAK_STOP:-}" 2>/dev/null || true' EXIT
CGROUP_DIR=""
# MEASURE_CGROUP=0 forces the sampled path, so both code paths stay testable
# on a host where the cgroup counter exists.
if [ "${MEASURE_CGROUP:-1}" = 1 ] && [ -r /proc/self/cgroup ]; then
  cg_path=$(awk -F: '/^0::/ {print $3}' /proc/self/cgroup 2>/dev/null)
  if [ -n "${cg_path:-}" ] && [ -r "/sys/fs/cgroup${cg_path}/memory.peak" ]; then
    CGROUP_DIR="/sys/fs/cgroup${cg_path}"
  elif [ -r /sys/fs/cgroup/memory.peak ]; then
    CGROUP_DIR="/sys/fs/cgroup"
  fi
fi

target_before=$(dir_bytes "$TARGET_DIR")

rm -f "$METRICS_FILE" 2>/dev/null || true

start_epoch=$(date +%s)
"$@" &
child_pid=$!
peak_rss_start "$child_pid"
wait "$child_pid"
rc=$?
end_epoch=$(date +%s)
peak_rss_finish

target_after=$(dir_bytes "$TARGET_DIR")
artifact_after=$(dir_bytes "$ARTIFACT_DIR")
target_delta=""
if [ -n "$target_before" ] && [ -n "$target_after" ]; then
  target_delta=$((target_after - target_before))
fi

met_write \
  "measured_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  "command=$*" \
  "web_fast=${WEB_FAST}" \
  "peak_rss_source=${PEAK_SOURCE:-unknown}" \
  "peak_rss_bytes=${PEAK_RSS_BYTES:-}" \
  "peak_rss_when=${PEAK_RSS_WHEN:-}" \
  "wall_seconds=$((end_epoch - start_epoch))" \
  "disk_target_bytes_before=${target_before:-}" \
  "disk_target_bytes_after=${target_after:-}" \
  "disk_target_bytes_delta=${target_delta}" \
  "artifacts_bytes=${artifact_after:-}" \
  "rustc=$(tool_version rustc)" \
  "wasm_bindgen=$(tool_version wasm-bindgen)" \
  "wasm_opt=$(tool_version wasm-opt)" \
  "wasm_opt_present=$([ -n "$(command -v wasm-opt 2>/dev/null)" ] && echo 1 || echo 0)" \
  "command_rc=${rc}"

rm -f "${PEAK_STATE}" "${PEAK_STOP}" 2>/dev/null || true
exit "$rc"
