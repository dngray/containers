#!/bin/bash
# apps/opencode/buildah-build.sh
#
# Imperative buildah pipeline for the opencode container catalog.
#
# ---------------------------------------------------------------------------
# Model
# ---------------------------------------------------------------------------
# Every expensive / deterministic step is built ONCE as its own committed
# layer image and pushed to ${REG_URL}/library/opencode/... Compose of a
# runnable variant is then nothing more than "picking" which layer images
# to merge, so an opencode tag bump only rebuilds the ocbin layer (and the
# finals) -- it NEVER recompiles Python, lean-ctx, or pgvector.
#
# Layer  catalog (all under "${REG_URL}/library/opencode"):
#   base          v1                Debian runtime + tools + opencode user
#   tui-base      v1                slim Debian for the attach-only TUI
#   pydex         <PYVER>           sigstore-verified Python-from-source; the
#                                   image's ONLY python (see UV_PYTHON below)
#   ocbin-source  <hash>            opencode compiled from source (bun/turbo)
#   ocbin-binary  <hash>            pinned upstream, sha256-verified release
#   pgassets      <PGVER>           pgclient + pgvector (payload staging dir)
#   rusttools     latest            lean-ctx built from a git clone of the
#                                   upstream repo (zip dep repinned; see
#                                   build_rusttools)
#   gobin         latest            Go CLI tools (yq, gomplate, age) + hadolint release binary
#   uvbin         latest            uv / uvx binaries on a scratch rootfs
#   mcp           <PYVER>           Python agent toolchain (ruff, ty) + MCP/LSP
#                                   tools payload in /home/opencode/.local
#   ansible       <PYVER>           pinned uv-managed ansible-core + Galaxy
#                                   collections, staged in /ansible-layer
#   devtools      latest            agent validation/debug toolchain, merged from
#                                   the layer's own /usr,/etc,/var
#   rune-web-builder latest         pwsh + rustup + node: the toolchain web.ps1
#                                   needs (channel/wasm-bindgen pins are read
#                                   from the tag, not from here)
#   rune-web      <hash>            Rune Web bundle built from the tag's own
#                                   packages/desktop by upstream's web.ps1;
#                                   mounted as OPENCODE_WEB_DIR for v2 source
#                                   builds (binary variants carry it already)
#
# Variant  matrix (STACK x SRC) -> which layers final images pick:
#   full + source   pydex + mcp + ansible + pgassets + rusttools + ocbin-source (default)
#   full + binary   pydex + mcp + ansible + pgassets + rusttools + ocbin-binary
#   basic + source  pydex + mcp + ansible                  + ocbin-source
#   basic + binary  pydex + mcp + ansible                  + ocbin-binary
# full adds postgres and lean-ctx over basic; that is the only difference.
# Every variant also merges uvbin, gobin and devtools. The tui image is
# tui-base + ocbin (attach-only, so it deliberately gets none of them).
#
# Python topology: every variant builds FROM pydex, so the image has one
# Python and it is ${PYVER}. Debian's python3 still rides along in base
# because build_pydex needs it to bootstrap the sigstore venv, but nothing
# resolves to it at runtime. Do not add python3-* apt packages anywhere --
# they are built for Debian's 3.13 and are useless to a 3.14 venv. Python
# tooling goes in through uv with UV_PYTHON pinned to pydex, otherwise uv
# downloads and uses a managed interpreter of its own (its python-preference
# default is "managed") and the venvs stop being reproducible.
#
# That decoy is 3.13.x and it cannot be deleted: on trixie apt and dpkg are
# themselves python3 programs, so removing it breaks the package manager in
# the image. What keeps the agent honest is ordering -- python_path_prefix puts
# /opt/python-${PYVER}/bin ahead of /usr/bin, and /usr/local/bin/python3 is a
# symlink to the same -- plus the build-time import assertion in build_ansible.
# A tool that ignores both (an absolute path, a hardcoded #!/usr/bin/python3
# shebang from a Debian package, a venv it did not expect) still lands on the
# wrong one, so anything the agent runs should be resolved by name off PATH.
#
# Why devtools is a layer and not more build_base packages: `ensure` short-
# circuits on image presence, and the finals are `buildah from ${PYDEX_IMG}`,
# so anything appended to build_base only reaches them after base AND pydex are
# both force-removed and rebuilt (pydex alone is ~2.4G). A separate layer keeps
# the validation toolchain independent of that chain, exactly like the old
# yq-only layer did.
#
# opencode.json is copied verbatim from build/opencode/config/<api>/opencode.jsonc
# (the full-stack config); the basic stack drops the lean_ctx entry via jq.
# OPENCODE_API picks the file. The two generations are no longer byte-identical:
# v2.6.1 uses native `providers`/`policies`/`agents` (a `nano-gpt-allowlist`
# alias over the catalog `nano-gpt`, a provider.use deny on the bare catalog id,
# and model selections that point at the alias) and names a `protocol` for every
# local server (2026-07-28 for semble, repomix and lean-ctx; legacy for
# code-index-mcp). Leaving one on `auto` is what broke the seat: OpenCode 2.5.1
# probes with `server/discover`, gave up before semble's ~8 s cold start, lost
# that reply ("unknown message ID: server-discover-probe-1"), and fell back to an
# `initialize` the server refuses (semble >=0.7.3 pulls mcp>=2, whose stdio
# server locks the era on its first frame). v1 (opencode 1.19.4) has only the
# initialize handshake and never probes, so it keeps the bare entries;
# mcp-smoke.py enforces both contracts at compose time.
#
# OPENCODE_API (v1 | v2, default v2) is a third, orthogonal dimension: the
# STACK x SRC matrix above picks the layer set, while OPENCODE_API picks the
# API generation's config, SELinux policy and launcher wiring. It is
# deliberately NOT part of the variant name, so the image set stays the same
# for both generations and the variant selector is unchanged -- the fortress
# launcher carries it as its own trailing [v1|v2] argument instead, defaulting
# to v2.
#
# config_source() reads it to pick build/opencode/config/$OPENCODE_API, and the
# fortress SELinux policy is versioned the same way. Note that the image tag
# does not encode the generation -- as upstream does, the version tag carries
# it (1.x is v1, 2.x is v2) and :latest is a single mutable pointer.
#
# ---------------------------------------------------------------------------
# Environment (set by apps/opencode/opencode.sh or lib/cli.sh)
# ---------------------------------------------------------------------------
#   REQUIRED  REG_URL       private registry host
#   REQUIRED  RESOLVED_HASH 7-char tag hash that tags/shames ocbin layers
#   REQUIRED  OPENCODE_TAG  git tag / release tag, default v${LATEST_VERSION}
#   OPTIONAL  LATEST_VERSION, HOST_UID, HOST_GID (lib/cli.sh), STACK, SRC,
#             TAIL, OPENCODE_API (v1 | v2, default v2), BUILD_JOBS (parallelism,
#             default nproc),
#             PYTHON_VERSION (default 3.15.3), PGVECTOR_VERSION (default 0.8.2),
#             HADOLINT_VERSION (default v2.15.1), GOMPLATE_VERSION (default
#             v5.2.0), AGE_VERSION (default v1.3.2, covers age + age-keygen +
#             age-plugin-batchpass), NO_PUSH=1 (commit locally without push),
#             PUSH_CACHED=1 (also re-push layers already in the local cache;
#             defaulted on by the layers route, honoured by ensure())
#
# ---------------------------------------------------------------------------
# Notes
# ---------------------------------------------------------------------------
#   * `buildah mount` needs an unshared user+mount namespace when running
#     rootless, so the script re-execs itself once under `buildah unshare`.
#   * The host cache bind-mounts rely on SELinux type `container_file_t` so the
#     build-time `container_t` domain can manage them (see selinux_cache_guard
#     below). The fortress policy labels $HOME/{src,workspace} as fortress_src_t,
#     so under Enforcing the build cache needs an fcontext exception; the runtime
#     label comes from the selinux-fortress policy
#     (`--security-opt label=type:fortress_agent_t` in apps/fortress/fortress-exec).
#
# Subcommands: layers | server | tui | build

set -euo pipefail

# shellcheck disable=SC1007  # repo-convention empty assignment in CDPATH= cd
REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/../.." && pwd)
. "${REPO_ROOT}/lib/cli.sh"

# Inside `buildah unshare` the invoking user is remapped to namespace root, so
# the re-sourced lib/cli.sh would recompute HOST_UID/HOST_GID as 0. Stash the
# host values in the first invocation and restore them in the re-exec so build
# layers create the `opencode` user with the host uid/gid.
if [ -n "${_BUILDAH_UNSHARED:-}" ] && [ -n "${_HOST_UID_FOR_UNSHARE:-}" ]; then
  HOST_UID="${_HOST_UID_FOR_UNSHARE}"
  HOST_GID="${_HOST_GID_FOR_UNSHARE}"
  export HOST_UID HOST_GID
fi

# merge_payload() needs `buildah mount`, which in rootless mode requires an
# unshared user+mount namespace. Re-exec under `buildah unshare` exactly once
# (the marker env prevents a re-entry loop; root invocations skip this).
if [ "$(id -u)" -ne 0 ] && [ -z "${_BUILDAH_UNSHARED:-}" ]; then
  export _BUILDAH_UNSHARED=1
  export _HOST_UID_FOR_UNSHARE="${HOST_UID}" _HOST_GID_FOR_UNSHARE="${HOST_GID}"
  exec buildah unshare "$0" "$@"
fi

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------
NS="${REG_URL}/library/opencode"          # namespace for every layer/final image
CACHE="${REPO_ROOT}/build/opencode/cache" # host-side build cache (source, tarballs, debs)
DL="${CACHE}/opencode_dl"                 # downloaded opencode release tarballs
STAGE="${CACHE}/buildah_stage"            # scratch area for compose-time files

PYVER="${PYTHON_VERSION:-3.15.3}"
PY_CERT_ID="hugo@python.org"
PY_OIDC_ISSUER="https://github.com/login/oauth"

PGVER="${PGVECTOR_VERSION:-1.0.0}"
HADOLINT_VERSION="${HADOLINT_VERSION:-v2.17.0}"
GOMPLATE_VERSION="${GOMPLATE_VERSION:-v5.3.3}"
# age, age-keygen and age-plugin-batchpass all live in the ONE module
# filippo.io/age -- the plugin is cmd/age-plugin-batchpass inside the same
# repo/tag, not a separate module -- so a single pin covers all three and
# version skew between them is impossible. Pinned rather than @latest for the
# same reason gomplate is: a floating age would silently change the agent's
# crypto under an unchanged :latest layer tag. @latest currently resolves to
# v1.3.2, so pinning it changes nothing today.
AGE_VERSION="${AGE_VERSION:-v1.4.0}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"

# Ansible validation environment. Pinned rather than floating: the agent uses
# this to validate its own infrastructure work, so a silent upstream jump would
# change validation results without any image change to explain it.
# ansible-core is installed DIRECTLY, not as a dependency of the community
# `ansible` metapackage, and not as a uv tool. The metapackage declares exactly
# one console script -- the `ansible-community` info stub -- while the ten real
# CLIs (ansible, ansible-playbook, ansible-galaxy, ansible-doc, ...) belong to
# ansible-core, so the layer used to die on a missing ansible-galaxy before it
# could bake its collections. A tool env was the wrong fix for a second reason:
# it is invisible to the interpreter `python3` resolves to, so `import ansible`
# and its Jinja2/PyYAML deps stayed unresolved for every ad-hoc interpreter
# call and for the LSP. So ansible-core goes into the pydex python itself
# (uv pip install --system, not pip: UV_PYTHON pins the target), the ten CLIs
# come from the bin dir that is first on PATH, and the install run asserts the
# import. That is also the cheaper of the two shapes -- the alternative is a
# third copy of core, since the lint env carries its own. ansible-lint 26.9.0
# requires ansible-core>=2.16.19,!=2.17.*, so it resolves the same core.
# The metapackage's own bundled collections were never usable either: they sit
# in the tool venv's site-packages, which ANSIBLE_COLLECTIONS_PATH (set to the
# staged payload in compose_server) does not search. Dropping it costs 51MB and
# that one stub; the collections the agent actually gets are the two baked
# below.
ANSIBLE_CORE_VERSION="${ANSIBLE_CORE_VERSION:-2.22.1}"
ANSIBLE_LINT_VERSION="${ANSIBLE_LINT_VERSION:-26.11.1}"
ANSIBLE_POSIX_VERSION="${ANSIBLE_POSIX_VERSION:-2.2.2}"
ANSIBLE_COMMUNITY_GENERAL_VERSION="${ANSIBLE_COMMUNITY_GENERAL_VERSION:-14.1.0}"

# ---------------------------------------------------------------------------
# Per-generation constants.
#
# The single source of truth for what differs between the v1 and v2 API
# generations. The version fallback, the baked release channel and both ocbin
# builders all read this table. opencode.sh exports OC_DEFAULT_VERSION from its
# own copy of the same two literals; when it does, that value wins here, so the
# literals below are only the defaults for invoking this script directly.
#
# The bun toolchain is NOT part of this table: it is derived from the tag being
# built (oc_bun_image_for below). Each upstream tag declares its own
# "packageManager" bun pin and throws from packages/script/src/index.ts when the
# running bun does not satisfy it, and that declaration moves -- 1.3.14 on v1
# tags up to v1.19.3 and on every v2 tag up to v2.1.2, then 1.4.4 from v1.19.4
# (upstream commit baec69b) and v2.1.3 (commit 37d9737). Deriving the image from
# the tag means a future bun bump is picked up the moment a tag declares it,
# with no edit here.
#
# Two things upstream's own guard does NOT give us:
#   * It relaxes the pin to a caret range at v2.0.22 (packages/script/src/
#     index.ts, comment "relax version requirement") and tests
#     semver.satisfies(bun, "^<declared>"), so a v1 tree does not reject a
#     newer toolchain -- and per the repo owner a v1 tree built that way runs to
#     completion and then crashes at runtime. Do NOT go probing that pairing; it
#     costs a full build to re-learn something already observed.
#   * package.json is only readable once the tree is checked out, which happens
#     INSIDE the bun container -- far too late to choose the container.
# So oc_bun_image_for() reads the declaration from the tag itself on the host
# (raw.githubusercontent) and selects the image from it, and
# assert_bun_matches_tag() re-checks the checked-out tree against the
# declaration that chose the toolchain, so a tag ref that moved underneath us
# fails the build instead of compiling with the wrong bun.
# ---------------------------------------------------------------------------
OPENCODE_API="${OPENCODE_API:-v2}"
case "${OPENCODE_API}" in
v1)
  OC_DEFAULT_VERSION="${OC_DEFAULT_VERSION:-1.19.4}"
  OC_CHANNEL="prod"
  ;;
v2)
  OC_DEFAULT_VERSION="${OC_DEFAULT_VERSION:-2.6.7}"
  # MUST be a channel whose defaultPort() is 0xc0de (49374). service-config.ts
  # returns 0xc0de only for latest|dev|beta|next and otherwise HASHES the
  # channel name into 10000-59999, so baking v1's "prod" here would silently
  # move the server off the port the SELinux policy labels and off the one
  # the fortress probes.
  OC_CHANNEL="latest"
  ;;
*)
  error "Error: Unknown OPENCODE_API '${OPENCODE_API}' (expected v1 or v2)."
  exit 1
  ;;
esac

# Offline floor only. Used when the tag's package.json cannot be fetched; the
# post-checkout assert still decides whether that guess was right. Both pinned
# baselines (v1.19.4, v2.6.3) declare bun@1.4.4.
OC_BUN_FALLBACK="docker.io/oven/bun:1.4.4-debian"

: "${OPENCODE_TAG:=v${LATEST_VERSION:-$OC_DEFAULT_VERSION}}"
: "${RESOLVED_HASH:?resolve_version must run first}"

BASE_IMG="${NS}/base:${OPENCODE_API}"
TUI_BASE_IMG="${NS}/tui-base:${OPENCODE_API}"
PYDEX_IMG="${NS}/pydex:${PYVER}"
PGA_IMG="${NS}/pgassets:${PGVER}"
RUST_IMG="${NS}/rusttools:latest"
GOBIN_IMG="${NS}/gobin:latest"
UVBIN_IMG="${NS}/uvbin:latest"
# mcp and ansible are tagged by PYVER, not :latest, because their whole payload
# is bound to one interpreter: uv tool venvs hardcode /opt/python-<PYVER> as
# their base and `uv pip install --system` writes into that tree's
# site-packages/bin. With a :latest tag a PYVER bump silently reused the old
# layer, so the finals merged a foreign python's fragments (binary +
# site-packages, no stdlib) over the new pydex and every venv died with
# "ModuleNotFoundError: No module named 'encodings'" at runtime.
# The tag only protects a bump that changes it: `ensure()` reuses any locally
# present image and `opencode-clean` deliberately keeps the layer catalog, so a
# layer built against another python can still outlive the bump. compose_server
# therefore calls require_payload() before merging either of these -- that is
# what turns the remaining case into a named cause instead of a smoke test
# failing with "ruff: command not found".
# These four are additionally given a MUTABLE :latest alias by latest_alias()
# so they can be named without knowing the tuple in force. The alias never
# feeds a build: compose pins the version tag above, so a stale :latest cannot
# make it merge the wrong tree.
MCP_IMG="${NS}/mcp:${PYVER}"
DEVTOOLS_IMG="${NS}/devtools:latest"
ANSIBLE_IMG="${NS}/ansible:${PYVER}"
OC_SRC_IMG="${NS}/ocbin-source:${RESOLVED_HASH}"
OC_BIN_IMG="${NS}/ocbin-binary:${RESOLVED_HASH}"
# Rune Web is built from source, not lifted out of a prebuilt binary. The
# builder layer carries the desktop crate's toolchain (pwsh, rustup, wasm32,
# wasm-bindgen-cli) and the bundler layer carries the finished `web/` tree,
# both keyed by the resolved tag hash so a bump rebuilds them and nothing else.
RUNE_BUILDER_IMG="${NS}/rune-web-builder:latest"
RUNE_WEB_IMG="${NS}/rune-web:${RESOLVED_HASH}"
# Host-side cache + metrics for the Rune Web build. Kept beside opencode_src
# so the bundle survives a rebuild of the bundler layer and the recorded
# resource measurements survive everything.
RUNE_CACHE="${CACHE}/rune_web"
# Cargo download cache (registry + git checkouts). A host path: the builder
# layer keeps CARGO_HOME at /root/.cargo -- rustup refuses to run otherwise --
# and these two subdirectories of it are what gets bind-mounted over the host
# copies, so only the container-side destination is a mount path.
CARGO_HOME_CACHE="${RUNE_CACHE}/cargo"
RUNE_TARGET_DIR="${RUNE_CACHE}/target"
RUNE_CACHE_MOUNT="/mnt/host_cache/rune_web"
SERVER_IMG="${NS}/opencode-server"
TUI_IMG="${NS}/opencode-tui"

# apt tweaks: keep downloaded debs and redirect them onto the host cache so
# every build layer shares one package cache (bind-mounted at /mnt/host_cache).
APTDROP='rm -f /etc/apt/apt.conf.d/*clean*; printf "APT::Keep-Downloaded-Packages \"true\";\n" > /etc/apt/apt.conf.d/01keep-debs; printf "Dir::Cache::archives \"/mnt/host_cache/apt_cache\";\n" >> /etc/apt/apt.conf.d/01keep-debs'

mkdir -p "${DL}" "${STAGE}" "${CACHE}/apt_cache/partial"

# ---------------------------------------------------------------------------
# selinux_cache_guard()
#
# Description: fails fast when SELinux inhibits the build cache. The fortress
#   policy labels $HOME/{src,workspace}(/.*)? as fortress_src_t, a type the
#   build-time container_t domain may not read/write (only the runtime
#   fortress_agent_t domain can). A cache under the repo therefore needs the
#   container_file_t type; otherwise apt hits AVC denials on the /mnt/host_cache
#   bind mount ("E: Unable to lock directory .../apt_cache/", exit status 100).
#   Relabling needs root, so this only diagnoses + prints the fix.
# Globals:
#   CACHE (string): host cache dir; must resolve to container_file_t
# Outputs:
#   Exits 1 with the remediation snippet when the label is wrong
# ---------------------------------------------------------------------------
selinux_cache_guard() {
  [ "$(getenforce 2>/dev/null || echo Disabled)" = Enforcing ] || return 0
  cache_label=$(stat -c '%C' "${CACHE}" 2>/dev/null || true)
  # MLS categories (s0:c299,c646) are per-container. A directory carrying them
  # is invisible to any OTHER container: the build sees a missing file, not an
  # AVC, and the message it produces blames the payload. A cache root can pick
  # them up when a container creates a subdirectory and something later copies
  # with -a, so reject it here and name the fix.
  case "${cache_label}" in
  *:c[0-9]*,c[0-9]*)
    error "SELinux: ${CACHE} carries MLS categories (${cache_label}), which pin it to one container."
    item "Other build containers then cannot read it, and the failure looks like a missing file."
    item "Strip the categories (restorecon alone will NOT: the label already matches):"
    info "  sudo chcon -R -t container_file_t ${REPO_ROOT}/build/opencode/cache"
    item "This is the one condition the build cannot repair itself: the cache root is"
    item "already mounted into every layer run, so clearing it needs a host command."
    item "Every path BELOW it is created by the build and inherits this label."
    exit 1
    ;;
  esac
  case "${cache_label}" in
  *fortress_src_t*)
    error "SELinux: ${CACHE} is labeled fortress_src_t, which container_t (the build domain) cannot access."
    item "Relabel the build cache as container_file_t, then re-run:"
    info "  sudo semanage fcontext -a -t container_file_t '${REPO_ROOT}/build/opencode/cache(/.*)?'"
    info "  sudo restorecon -RFv ${REPO_ROOT}/build/opencode/cache"
    exit 1
    ;;
  esac
}

selinux_cache_guard

# ---------------------------------------------------------------------------
# img_exists(<image>)
#
# Description: true if an image with that name (or ID) already exists in the
#   local buildah store. Local existence is the layer "cache".
# Args:
#   $1  image (string): name, with tag, to look up
# Returns:
#   0 if the image exists, 1 otherwise.
# ---------------------------------------------------------------------------
img_exists() {
  [ -n "$(buildah images -q "$1" 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# run_container_init()
#
# Description: arms a trap that removes whatever working container the current
#   build function has created, before the process exits for any reason. A
#   failed buildh run leaves its container behind, and that container holds the
#   layer image open -- the next attempt then cannot purge or rebuild the image
#   ("image is in use by a container") and `ensure` reports it as a cached layer
#   that is actually unusable.
#   Callers set LC (and, for functions that also open a source container, LSC)
#   after `buildah from`; the trap reads them at exit, so it covers every
#   intermediate failure without a `buildah rm` at each step. `buildah commit
#   --rm` still removes the container on the happy path; these are best-effort
#   (|| true) so they never mask the original error.
# Globals:
#   LC, LSC (string): container ids created by the calling build function
# Outputs:
#   None directly; removes LC/LSC on exit
# ---------------------------------------------------------------------------
run_container_init() {
  LC=""
  LSC=""
  trap 'buildah rm "$LC" "${LSC}" >/dev/null 2>&1 || true' EXIT
}

# ---------------------------------------------------------------------------
# ensure(<layer_name>, <image>)
#
# Description: idempotent layer build+push. If <image> is already present
#   locally it is reused; otherwise the matching build_<layer_name> function
#   runs and the result is pushed to the registry (unless NO_PUSH=1).
#   Reuse is by TAG ONLY: a stale local image is trusted whatever its contents,
#   and nothing prunes the layer catalog (opencode-clean keeps it), so a layer
#   can outlive the change that invalidated it. That is why compose_server
#   calls require_payload() on the version-bound layers before merging.
# Args:
#   $1  layer_name (string): basename selecting build_${layer_name}()
#   $2  image (string): fully-qualified image name to commit/push
# Globals:
#   BUILD_JOBS (int): parallelism, read for the build log line
#   NO_PUSH (int): "1" commits locally without a registry push
#   PUSH_CACHED (int): "1" also re-pushes a layer that was already in the
#     local cache (set by default on the layers route; NO_PUSH wins)
# Outputs:
#   None directly; side effect is a new layer image, its mutable :latest alias
#   (see latest_alias), and an optional push of both
# ---------------------------------------------------------------------------
ensure() {
  if img_exists "$2"; then
    ok " Layer ready: $1 ($2)"
    # A cached layer used to be skipped whole, so anything built earlier
    # with NO_PUSH=1 (or pruned from the registry) would never be
    # republished. PUSH_CACHED=1 re-pushes the cached catalog; NO_PUSH
    # still wins so a local-only run never touches the registry.
    if [ "${PUSH_CACHED:-0}" = 1 ] && [ "${NO_PUSH:-0}" != 1 ]; then
      buildah push "$2"
      ok " Pushed layer: $2"
      # A reused layer re-points its :latest alias too, so the registry never
      # advertises a tuple older than the one this run pinned.
      if latest_alias "$2"; then
        buildah push "${2%:*}:latest"
        ok " Pushed layer alias: ${2%:*}:latest"
      fi
    fi
  else
    info "==> Building layer: $1 ($2) [BUILD_JOBS=${BUILD_JOBS}]"
    "build_${1}"
    if [ "${NO_PUSH:-0}" = 1 ]; then
      latest_alias "$2" || true
      ok " Committed locally (NO_PUSH=1): $2"
    else
      buildah push "$2"
      ok " Pushed layer: $2"
      if latest_alias "$2"; then
        buildah push "${2%:*}:latest"
        ok " Pushed layer alias: ${2%:*}:latest"
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# ocbin_for(<src>)
#
# Description: returns the ocbin layer image matching the requested opencode
#   provenance.
# Args:
#   $1  src (string): "binary" (pinned, sha256-verified release) or
#       "source" (compiled)
# Globals:
#   OC_BIN_IMG (string): image name returned for src=binary
#   OC_SRC_IMG (string): image name returned for src=source
# Returns:
#   Prints the chosen ocbin image name to stdout
# ---------------------------------------------------------------------------
ocbin_for() {
  [ "$1" = binary ] && echo "${OC_BIN_IMG}" || echo "${OC_SRC_IMG}"
}

# ---------------------------------------------------------------------------
# oc_bun_version(<declaration>)
#
# Description: normalises a packageManager bun declaration to the bare x.y.z
#   that oven/bun image tags use. Handles the "bun@1.4.4" form the tags publish
#   today and the caret/range form upstream's relaxed guard allows
#   ("bun@^1.4.2"), which reduces to its minimum -- the version upstream's own
#   semver.satisfies() check would accept.
# Args:
#   $1  declaration (string): value of package.json "packageManager"
# Returns:
#   0 and prints x.y.z; 1 and prints nothing when it is not a usable pin
# ---------------------------------------------------------------------------
oc_bun_version() {
  printf '%s\n' "${1#bun@}" |
    sed -E 's/^[[:space:]]*[~^>=<]+//; s/[[:space:]].*$//' |
    grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || return 1
}

# ---------------------------------------------------------------------------
# oc_bun_image_for(<tag>)
#
# Description: prints the bun image a tag asks for, read from that tag's own
#   package.json on GitHub. This runs on the HOST and before any container
#   exists, because the declaration lives in the tree we have not checked out
#   yet and the container has to be created FROM the bun image the buildah run
#   steps then use. Pinning a patch per generation here instead would go stale
#   on every upstream bun bump and refuse tags that are buildable with the bun
#   they name.
# Args:
#   $1  tag (string): git tag / ref to read
# Globals:
#   OC_BUN_FALLBACK (string): image used when the fetch or parse fails
# Returns:
#   0 with the tag-declared image on stdout; 1 with the fallback on stdout,
#   so the caller can warn that the choice is a guess
# ---------------------------------------------------------------------------
oc_bun_image_for() {
  local tag="$1" declared version
  declared=$(curl -fsSL --max-time 20 \
    "https://raw.githubusercontent.com/anomalyco/opencode/${tag}/package.json" 2>/dev/null |
    jq -r '.packageManager // ""' 2>/dev/null || true)
  version=$(oc_bun_version "$declared") || {
    printf '%s' "${OC_BUN_FALLBACK}"
    return 1
  }
  printf 'docker.io/oven/bun:%s-debian' "$version"
}

# ---------------------------------------------------------------------------
# assert_bun_matches_tag(<checkout_dir>)
#
# Description: fails the build when the bun declaration inside the checked-out
#   tree disagrees with the declaration that selected OC_BUN_IMAGE. The image is
#   chosen on the host from the tag's own package.json (oc_bun_image_for), which
#   covers the normal path; this re-reads the ACTUAL source about to be compiled
#   and catches what that choice cannot see -- a stale cached repo/ at another
#   ref, a tag that moved, or a fallback image used because the host lookup
#   failed.
# Args:
#   $1  checkout_dir (string): path to the checked-out opencode source tree
# Globals:
#   OC_BUN_IMAGE (string): image selected from the tag's declaration
#   OC_BUN_SOURCE (string): "tag" | "fallback", for the diagnostic only
# Outputs:
#   Exits 1 with both versions named when they disagree
# ---------------------------------------------------------------------------
assert_bun_matches_tag() {
  local checkout_dir="$1" want declared
  want=${OC_BUN_IMAGE##*:} # 1.4.4-debian
  want=${want%-debian}     # 1.4.4
  declared=$(jq -r '.packageManager // ""' "${checkout_dir}/package.json" 2>/dev/null || true)
  declared=$(oc_bun_version "$declared" 2>/dev/null || true)

  if [ -z "$declared" ]; then
    error "No usable packageManager pin in ${checkout_dir}/package.json; cannot verify the bun toolchain."
    info "  A v2 tree under packages/opencode has moved; check the tag is not a v1/v2 mix."
    return 1
  fi
  if [ "$declared" != "$want" ]; then
    error "bun toolchain mismatch: the checked-out tree declares bun@${declared}," \
      "but the build selected ${OC_BUN_IMAGE} (bun ${want})."
    if [ "${OC_BUN_SOURCE:-tag}" = fallback ]; then
      info "  The tag's package.json could not be fetched, so OC_BUN_FALLBACK was used."
    else
      info "  The image was chosen from ref ${OPENCODE_TAG}'s package.json, so the tree in"
      info "  ${CACHE}/opencode_src/repo is stale or at another ref. Remove it and rebuild."
    fi
    return 1
  fi
  ok " bun toolchain matches tag: bun@${declared} (${OC_BUN_IMAGE})"
}

# ---------------------------------------------------------------------------
# build_base()
#
# Description: Debian runtime foundation for the server. Installs the tool
#   layer for both stacks, seeds the repo CA bundle, and creates the
#   `opencode` user/workspace reflecting the host uid/gid, then commits.
# Globals:
#   HOST_UID (int): `opencode` user uid, from lib/cli.sh
#   HOST_GID (int): group gid for the opencode user, from lib/cli.sh
#   CACHE (string): host cache dir bind-mounted at /mnt/host_cache
#   APTDROP (string): apt snippet pinning debs to the host cache
#   BASE_IMG (string): image name committed when complete
# Outputs:
#   Commits ${BASE_IMG}
# ---------------------------------------------------------------------------
build_base() {
  run_container_init
  local container
  container=$(buildah from docker.io/library/debian:trixie-slim)
  LC="$container"
  # python3/python3-venv are Debian's 3.13 and stay ONLY to bootstrap
  # build_pydex's sigstore venv -- they are not the image's Python and nothing
  # at runtime resolves to them. Do not drop them, and do not add python3-*
  # library packages here: those are built for 3.13 and useless to pydex.
  buildah config --env DEBIAN_FRONTEND=noninteractive "$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    mkdir -p /mnt/host_cache/apt_cache/partial
    ${APTDROP}
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gcc libc6-dev coreutils fd-find findutils fzf gawk \
      git jq ripgrep sed util-linux shellcheck nodejs npm \
      python3 python3-venv
    ln -sf \"\$(command -v fdfind)\" /usr/local/bin/fd
  "
  buildah copy "$container" "${REPO_ROOT}/build/opencode/roots" /usr/local/share/ca-certificates/custom-roots
  buildah run "$container" -- bash -ec '
    set -e
    for f in /usr/local/share/ca-certificates/custom-roots/*.pem; do
      [ -e "$f" ] && mv "$f" "${f%.pem}.crt"
    done
    chmod -R a+rX /usr/local/share/ca-certificates/custom-roots
    update-ca-certificates
  '

  buildah config --env CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt "$container"
  buildah config --env SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt "$container"
  buildah config --env HOME=/home/opencode "$container"
  buildah run "$container" -- bash -ec "
    groupadd -f -g ${HOST_GID} opencode
    useradd -m -u ${HOST_UID} -g 0 -s /bin/bash opencode
    mkdir -p /home/opencode/workspace
    chown -R ${HOST_UID}:0 /home/opencode
    # useradd -m leaves the home 0755, and the seat's hitting identity is the
    # HOST uid of whatever host RUNS the image, not the one that baked it. A
    # tool that creates a dot-dir inside HOME itself (code-index-mcp's
    # ~/.code_indexer fallback) then fails with EACCES on a foreign-uid bake.
    # Widen the home once here; compose_server re-asserts it for older layers.
    chmod 0777 /home/opencode
  "
  buildah commit --rm "$container" "${BASE_IMG}"
}

# ---------------------------------------------------------------------------
# build_tui_base()
#
# Description: minimal Debian for the attach-only TUI client (no compilers,
#   no node, just the CA trust and the opencode xdg state dirs).
# Globals:
#   HOST_UID (int): `opencode` user uid, from lib/cli.sh
#   HOST_GID (int): group gid for the opencode user, from lib/cli.sh
#   CACHE (string): host cache dir bind-mounted at /mnt/host_cache
#   APTDROP (string): apt snippet pinning debs to the host cache
#   TUI_BASE_IMG (string): image name committed when complete
# Outputs:
#   Commits ${TUI_BASE_IMG}
# ---------------------------------------------------------------------------
build_tui_base() {
  run_container_init
  local container
  container=$(buildah from docker.io/library/debian:trixie-slim)
  LC="$container"
  buildah config --env DEBIAN_FRONTEND=noninteractive "$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    mkdir -p /mnt/host_cache/apt_cache/partial
    ${APTDROP}
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl coreutils jq git
  "
  buildah copy "$container" "${REPO_ROOT}/build/opencode/roots" /usr/local/share/ca-certificates/custom-roots
  buildah run "$container" -- bash -ec '
    set -e
    for f in /usr/local/share/ca-certificates/custom-roots/*.pem; do
      [ -e "$f" ] && mv "$f" "${f%.pem}.crt"
    done
    chmod -R a+rX /usr/local/share/ca-certificates/custom-roots
    update-ca-certificates
  '
  buildah config --env CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt "$container"
  buildah config --env SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt "$container"
  buildah config --env HOME=/home/opencode "$container"
  buildah run "$container" -- bash -ec "
    groupadd -f -g ${HOST_GID} opencode
    useradd -m -u ${HOST_UID} -g 0 -s /bin/bash opencode
    mkdir -p /home/opencode/workspace /home/opencode/.config/opencode \
      /home/opencode/.local/share/opencode /home/opencode/.local/state/opencode \
      /home/opencode/.cache/opencode
    chown -R ${HOST_UID}:0 /home/opencode
  "
  buildah commit --rm "$container" "${TUI_BASE_IMG}"
}

# ---------------------------------------------------------------------------
# build_rune_web_builder()
#
# Description: toolchain for building the Rune Web bundle from the desktop
#   crate. Deliberately does NOT pin versions here: rustc, wasm-bindgen-cli and
#   the wasm target are all read at build time from the tag's own
#   packages/desktop/{rust-toolchain.toml,Cargo.lock}, so an upstream bump that
#   moves the Rust channel or wasm-bindgen needs no edit to this script.
#   That read happens in build_rune_web (the bundler layer, which checks the
#   tree out); this layer only carries what fetching those pins requires.
#
#   Why pwsh and not a port of web.ps1: the script is executed verbatim, as
#   upstream runs it on their own ubuntu runner. A port would be a fork we own
#   and would have to be kept in step with a 1,183-line build script whose
#   asset staging and rune-split manifest handling a partial reimplementation
#   turns into a silently broken page rather than a failed build.
#   Binaryen is left to web.ps1's own sha256-pinned download unless WASM_OPT
#   is set; the fetch needs curl + tar, which are already here.
# Globals:
#   CACHE (string): host cache dir; apt debs bound at /mnt/host_cache
#   APTDROP (string): apt snippet pinning debs to the host cache
#   RUNE_BUILDER_IMG (string): image name committed when complete
# Outputs:
#   Commits ${RUNE_BUILDER_IMG} with pwsh, rustup, node
# ---------------------------------------------------------------------------
build_rune_web_builder() {
  run_container_init
  local container
  container=$(buildah from docker.io/library/debian:trixie-slim)
  LC="$container"
  buildah config --env DEBIAN_FRONTEND=noninteractive "$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    mkdir -p /mnt/host_cache/apt_cache/partial
    ${APTDROP}
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl git jq nodejs tar xz-utils

    # PowerShell 7 from Microsoft's APT repo, declared in deb822 (.sources)
    # form like the pgdg/LLVM layers in this file.
    #
    # The config package is taken for its keyring, not its source list: the
    # InRelease for microsoft-debian-trixie-prod is signed by EE4D7792F748182B,
    # while keys/microsoft.asc only carries BC528686B50D79E339D3721CEB3E94ADBE1229CF.
    # Verifying against the wrong bundle fails as 'Missing key ...' (sqv), not
    # as a bad signature, which reads like a sources-file problem and is not
    # one. The package comes over HTTPS from the same host that serves the
    # repo, so this is no weaker than the key URL next to it.
    apt-get install -y --no-install-recommends curl gnupg
    curl -fsSL -o /tmp/packages-microsoft-prod.deb \
      https://packages.microsoft.com/config/debian/13/packages-microsoft-prod.deb
    dpkg -i /tmp/packages-microsoft-prod.deb
    rm -f /tmp/packages-microsoft-prod.deb
    tee /etc/apt/sources.list.d/microsoft-prod.sources >/dev/null <<EOF
Types: deb
URIs: https://packages.microsoft.com/repos/microsoft-debian-trixie-prod
Suites: trixie
Components: main
Architectures: \$(dpkg --print-architecture)
Signed-By: /usr/share/keyrings/microsoft-prod.gpg
EOF
    # Drop the legacy one-line list: this layer declares the repo itself, in
    # deb822 form, with the architecture pinned.
    rm -f /etc/apt/sources.list.d/microsoft-prod.list
    apt-get update && apt-get install -y --no-install-recommends powershell

    # rustup only; the channel and components come from the tag's
    # rust-toolchain.toml when cargo first runs inside packages/desktop.
    # RUSTUP_HOME/CARGO_HOME are pinned explicitly rather than left to default:
    # the PATH below is absolute, so nothing here may depend on a later run's HOME.
    export RUSTUP_HOME=/root/.rustup CARGO_HOME=/root/.cargo
    curl --proto '=https' --tlsv1.3 -sSf https://sh.rustup.rs |
      sh -s -- -y --no-modify-path --default-toolchain none
    # The installer puts rustup in \$CARGO_HOME/bin, which this layer has
    # overridden to /root/.cargo. Check there first, then fall back to the
    # conventional paths, so a future move of the installer's target does not
    # fail the build for a path guess.
    for rustup_dir in /root/.cargo/bin /root/.rustup/bin /usr/local/bin; do
      if [ -x \$rustup_dir/rustup ]; then
        \$rustup_dir/rustup --version
        break
      fi
    done
    if [ ! -x /root/.cargo/bin/rustup ]; then
      echo 'rustup was not installed where this layer expects it (/root/.cargo/bin).' >&2
      echo 'List /root/.cargo/bin and /root/.rustup/bin to see where it landed.' >&2
      ls -la /root/.cargo/bin /root/.rustup/bin 2>&1 || true
      exit 1
    fi
  "
  # The toolchain is installed as root and lives under /root, so both the binary
  # dir and the rustup/cargo homes are baked into the image env. This is a
  # fallback, not the load-bearing part: `buildah run` does not reliably apply a
  # committed image env to its shell, which is why build_rune_web sets PATH
  # itself rather than trusting this. CARGO_HOME is rebound to the host cache
  # there too, so the toolchain install lands the same way for root and for the
  # bundle build.
  buildah config --env RUSTUP_HOME=/root/.rustup "$container"
  buildah config --env CARGO_HOME=/mnt/host_cache/rune_web/cargo "$container"
  buildah config --env PATH=/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "$container"
  buildah commit --rm "$container" "${RUNE_BUILDER_IMG}"
}

# ---------------------------------------------------------------------------
# build_pydex()
#
# Description: installs CPython into /opt/python-<PYVER> from a sigstore
#   VERIFIED release tarball (identity hugo@python.org, GitHub OIDC) with
#   optimizations + LTO + experimental JIT, then commits. The tarball and
#   provenance bundle are cached on the host so verification only happens
#   once. Requires clang-21/llvm-21 for the JIT build (installed from
#   apt.llvm.org, deb822 format). The run is root with
#   HOME=/root exported inside it: the image env carries the agent's HOME, and
#   a root run must never write into it (see the note in the body).
# Globals:
#   PYVER (string): CPython version; selects tarball, /opt prefix and tag
#   BUILD_JOBS (int): parallelism for the CPython make
#   CACHE (string): host cache dir; python tarball + sigstore bundle cached
#   PYDEX_IMG (string): image name committed when complete
# Outputs:
#   Commits ${PYDEX_IMG}; adds /usr/local/bin/python3 + python<PYVER> symlinks
# ---------------------------------------------------------------------------
build_pydex() {
  run_container_init
  local container python_tarball python_sigstore_bundle
  container=$(buildah from "${BASE_IMG}")
  LC="$container"
  python_tarball="Python-${PYVER}.tar.xz"
  python_sigstore_bundle="Python-${PYVER}.tar.xz.sigstore"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    # This run is root, and base bakes HOME=/home/opencode into the image env,
    # so the sigstore bootstrap's pip writes its wheel cache into the agent's
    # home AS ROOT: /home/opencode/.cache ships root-owned inside the pydex
    # layer, and every layer built on pydex then dies installing anything as
    # --user opencode (uv: \"Failed to initialize cache at
    # /home/opencode/.cache/uv\"). Point root's HOME at root's own home for
    # this run; the committed image keeps the agent's HOME, so this stays an
    # export inside the run rather than a buildah config --env.
    export HOME=/root
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential libssl-dev zlib1g-dev libncurses5-dev libreadline-dev \
      libsqlite3-dev liblzma-dev libffi-dev ca-certificates curl gnupg

    # Python 3.15's experimental JIT (Tools/jit/build.py) hard-requires LLVM 21:
    # it shells out to clang-21 plus llvm-objdump/llvm-readobj/llvm-dwarfdump,
    # each resolved as <tool>-21 on PATH. Debian 13 only ships LLVM 19/20, so
    # pull LLVM 21 from apt.llvm.org (deb822 source). The interpreter itself is
    # still built with gcc (CC left untouched) -- only the JIT needs clang-21,
    # so CPython's clang-only LTO/PGO checks for llvm-ar/llvm-profdata never run.
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | gpg --dearmor -o /etc/apt/keyrings/llvm.gpg
    chmod 644 /etc/apt/keyrings/llvm.gpg
    tee /etc/apt/sources.list.d/llvm21.sources >/dev/null <<'EOF'
Types: deb
URIs: https://apt.llvm.org/trixie/
Suites: llvm-toolchain-trixie-21
Components: main
Signed-By: /etc/apt/keyrings/llvm.gpg
EOF
    apt-get update && apt-get install -y --no-install-recommends \
      clang-21 llvm-21
    python3 -m venv /opt/sigstore-venv
    /opt/sigstore-venv/bin/pip install sigstore
    if [ -f /mnt/host_cache/python_src/${python_tarball} ]; then
      cp /mnt/host_cache/python_src/${python_tarball} /tmp/
      cp /mnt/host_cache/python_src/${python_sigstore_bundle} /tmp/
    else
      curl -fL -o /tmp/${python_tarball} https://www.python.org/ftp/python/${PYVER}/${python_tarball}
      curl -fL -o /tmp/${python_sigstore_bundle} https://www.python.org/ftp/python/${PYVER}/${python_sigstore_bundle}
      mkdir -p /mnt/host_cache/python_src
      cp /tmp/${python_tarball} /tmp/${python_sigstore_bundle} /mnt/host_cache/python_src/
    fi
    cd /tmp
    /opt/sigstore-venv/bin/python3 -m sigstore verify identity \
      --bundle /tmp/${python_sigstore_bundle} \
      --cert-identity ${PY_CERT_ID} \
      --cert-oidc-issuer ${PY_OIDC_ISSUER} \
      /tmp/${python_tarball}
    tar -xf /tmp/${python_tarball}
    cd /tmp/Python-${PYVER}
    ./configure --enable-optimizations --with-lto --enable-experimental-jit \
      --prefix=/opt/python-${PYVER}
    make -j${BUILD_JOBS}
    make install
    cd /tmp && rm -rf Python-${PYVER} /tmp/${python_tarball} /tmp/${python_sigstore_bundle}
    rm -rf /home/opencode/.cache
  "
  buildah run "$container" -- bash -ec "
    ln -sf /opt/python-${PYVER}/bin/python3 /usr/local/bin/python3
    ln -sf /opt/python-${PYVER}/bin/python3 /usr/local/bin/python${PYVER}
  "
  buildah commit --rm "$container" "${PYDEX_IMG}"
}

# ---------------------------------------------------------------------------
# build_ocbin_source()
#
# Description: builds the opencode binary from the pinned git tag using the bun
#   base image that tag declares. The source tree and bun dependency cache live
#   on the host so repeat runs are incremental (git fetch + no-op install).
#
#   v2 additionally compiles the Web UI in: build.ts calls buildAppArchive(),
#   which requires a prebuilt Rune Web bundle (index.html, boot.js, app.js,
#   app_bg.wasm) under OPENCODE_WEB_DIR or packages/desktop/target/web, and
#   --skip-web-ui embeds an empty archive instead (a server with no UI). The
#   bundle comes from the rune-web layer, built from the tag's own
#   packages/desktop sources by upstream's web.ps1 -- not lifted out of a
#   prebuilt binary -- and is bound at /mnt/host_cache/rune_web/opencode_web/<hash>.
#
#   Two toolchain steps, not one: the tag's packageManager is read on the host
#   BEFORE the container exists (oc_bun_image_for -- the container is created
#   FROM that bun image), then assert_bun_matches_tag re-reads the same field
#   from the checked-out tree in the host cache. Splitting them is what catches
#   a stale cached repo/ or a moved tag, which host-side selection alone cannot
#   see; the assert still lands between the checkout and the twenty-minute
#   compile.
# Globals:
#   OPENCODE_TAG (string): git tag to build from
#   LATEST_VERSION (string): version baked into the binary at build time
#   OC_BUN_IMAGE (string): bun base image selected from the tag's declaration
#   OC_BUN_SOURCE (string): "tag" | "fallback" (diagnostics in the assert)
#   OC_CHANNEL (string): release channel baked into the binary (see the
#       generation table: v2 must bake "latest" or the server port hashes)
#   BUILD_JOBS (int): bun/turbo concurrency
#   CACHE (string): host cache dir; source tree + bun store cached
#   DL (string): host dir holding the integrity-verified official binary
#   RESOLVED_HASH (string): tag hash; keys the downloaded binary + web cache
#   OC_SRC_IMG (string): image name committed when complete
# Outputs:
#   Commits ${OC_SRC_IMG} with /usr/local/bin/opencode
# ---------------------------------------------------------------------------
build_ocbin_source() {
  run_container_init
  local container release_tag web_env_line="" oc_web_dir=""
  release_tag="${OPENCODE_TAG}"
  ocbin_source_layout

  # v2.6.x no longer compiles the Web UI in-container: build.ts requires a
  # prebuilt Rune Web bundle. It comes from the rune-web layer (already built
  # and published by the layers route), staged into the host cache so this
  # layer's build mounts it the same way it mounts the bun cache.
  #
  # The staged path is captured rather than re-derived: the env line must name
  # where the copy actually landed, not a second guess at the same string.
  if [ "${OPENCODE_API}" = "v2" ]; then
    oc_web_dir=$(rune_web_for_ocbin_source)
    web_env_line="export OPENCODE_WEB_DIR=\"/mnt/host_cache/rune_web/opencode_web/${RESOLVED_HASH}\""
  fi

  # 0. toolchain: the tag's own bun pin decides the base image. A failed host
  #    lookup falls back to OC_BUN_FALLBACK and lets the post-checkout assert
  #    decide, so an unreachable raw.githubusercontent does not zero-shot the
  #    build into the wrong toolchain silently.
  if OC_BUN_IMAGE=$(oc_bun_image_for "${release_tag}"); then
    OC_BUN_SOURCE=tag
  else
    OC_BUN_IMAGE="${OC_BUN_FALLBACK}"
    OC_BUN_SOURCE=fallback
    warn " Could not read packageManager from ${release_tag}; falling back to ${OC_BUN_IMAGE}."
  fi
  info "==> bun toolchain for ${release_tag}: ${OC_BUN_IMAGE}"

  container=$(buildah from "${OC_BUN_IMAGE}")
  LC="$container"
  buildah config --env HOME=/mnt/host_cache/bun "$container"
  buildah config --env NODE_OPTIONS=--max-old-space-size=4096 "$container"

  # 1. toolchain + source checkout (cheap; nothing compiled yet)
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    export HOME=/mnt/host_cache/bun
    mkdir -p /mnt/host_cache/opencode_src
    apt-get update && apt-get install -y --no-install-recommends \
      git curl ca-certificates jq ca-certificates
    cd /mnt/host_cache/opencode_src
    if [ ! -d repo/.git ]; then
      git clone --branch ${release_tag} --depth 1 \\
        https://github.com/anomalyco/opencode.git repo
    else
      cd repo
      git fetch --tags --depth 1 origin ${release_tag}
      git checkout FETCH_HEAD
      cd ..
    fi
    rm -rf /src/opencode
    mkdir -p /src/opencode
    cp -r /mnt/host_cache/opencode_src/repo/. /src/opencode/
  "

  # 2. fail fast if the checkout's declared bun differs from the one that chose
  #    the image (stale cache / moved tag / fallback guess)
  assert_bun_matches_tag "${CACHE}/opencode_src/repo"

  # 2b. v2: prove the staged bundle is visible from INSIDE this container at the
  #     exported path, before a twenty-minute compile can fail on it. A label
  #     mismatch shows up here as a plain missing file, which is the whole point
  #     of checking: the same absence three steps later is reported by build.ts
  #     as a broken bundle with no hint about why.
  if [ -n "${oc_web_dir}" ]; then
    info "==> Checking staged Rune Web bundle is visible in-container..."
    # The failure this catches is a host-side staging problem (incomplete copy,
    # or a label/MLS-category mismatch that makes the tree invisible to THIS
    # container), so name the host path, its label and the fix instead of only
    # the asset name -- "not visible in-container" alone sends you looking at
    # the bundle build, which is not where the cause is.
    if ! buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec '
      set -e
      for asset in index.html boot.js app.js app_bg.wasm; do
        [ -s "/mnt/host_cache/rune_web/opencode_web/'"${RESOLVED_HASH}"'/$asset" ] || {
          echo "missing: $asset" >&2
          exit 1
        }
      done
    '; then
      error "Rune Web bundle is not visible inside the build container."
      error "  host path: ${oc_web_dir}"
      error "  label:     $(stat -c '%C' "${oc_web_dir}" 2>/dev/null || echo unknown)"
      error "  contents:  $(find "${oc_web_dir}" -type f 2>/dev/null | wc -l) files"
      error ""
      error "Nothing here needs a manual host step: this is a cache/build mismatch,"
      error "not a label to fix by hand. The bundle is written by build_rune_web"
      error "directly into the host cache, so rebuild the two layers together:"
      error "  podman rmi ${RUNE_WEB_IMG} && rm -rf ${oc_web_dir} && just opencode-layers"
      exit 1
    fi
  fi

  # 3. install + build. OPENCODE_VERSION and OPENCODE_CHANNEL are the same two
  #    variables both generations read for the baked-in version/channel; the
  #    channel is what decides the server port, so it comes from the table
  #    rather than being written here.
  #
  #    The cache volume is re-mounted here as well as in step 1: HOME is
  #    /mnt/host_cache/bun, so without --volume bun's module cache would live on
  #    the container's throwaway layer and every build would re-download the
  #    whole dependency tree.
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    export HOME=/mnt/host_cache/bun
    cd /src/opencode
    export OPENCODE_VERSION=\"${LATEST_VERSION:-$OC_DEFAULT_VERSION}\"
    export OPENCODE_CHANNEL=${OC_CHANNEL}
    export HUSKY=0
    export BUN_CONFIG_MAX_WORKERS=${BUILD_JOBS}
    ${web_env_line}
    $(ocbin_source_install_cmds)
    $(ocbin_source_build_cmds)
    chmod +x ${OC_SRC_OUT}
    cp ${OC_SRC_OUT} /usr/local/bin/opencode
    rm -rf /src/opencode
  "
  buildah commit --rm "$container" "${OC_SRC_IMG}"
}

# ---------------------------------------------------------------------------
# rune_web_ensure_source()
#
# Description: materializes the opencode tag's packages/desktop tree on the
#   host, so the Rune Web build reads exactly the sources the ocbin layer is
#   compiled from rather than a second clone of the same tag. Keyed by
#   RESOLVED_HASH: the tree is replaced whenever the hash moves (a stale
#   desktop/ from another tag would otherwise build the wrong UI silently).
#   Cloning writes .git/, which under SELinux is git_t and unreadable from the
#   build domain, so the checkout is exported as a plain tree afterwards.
#
#   Only `packages/` is fetched: a sparse cone over packages/, because the 2.6k
#   desktop files are the input and the rest of the tag (app images, services,
#   workflows) is not.
# Globals:
#   OPENCODE_TAG (string): tag to check out
#   RESOLVED_HASH (string): tag hash keying the tree
#   RUNE_CACHE (string): host cache root for the Rune Web build
# Outputs:
#   Writes ${RUNE_CACHE}/src-<hash>/desktop (the tag's packages/desktop tree,
#   including the dotfiles .cargo/ and .gitignore that cargo relies on)
# ---------------------------------------------------------------------------
rune_web_ensure_source() {
  local dest="${RUNE_CACHE}/src-${RESOLVED_HASH}" tmpname
  if [ -d "${dest}/desktop" ]; then
    ok " Rune Web source tree ready: ${dest}/desktop"
    return 0
  fi
  mkdir -p "${RUNE_CACHE}"
  info "==> Fetching ${OPENCODE_TAG} packages/desktop into ${dest}..."
  rm -rf "${dest}.tmp" "${dest}"
  # tarball, not a clone: the tree is then git-free by construction, so no
  # git_t-labelled .git reaches the build domain under SELinux, and nothing
  # outside packages/desktop is fetched. Only that subtree is extracted, then
  # promoted to the final layout.
  tmpname="$(basename "${dest}.tmp")"
  curl -fsSL "https://codeload.github.com/anomalyco/opencode/tar.gz/refs/tags/${OPENCODE_TAG}" |
    tar -xz -C "${RUNE_CACHE}" --one-top-level="${tmpname}" \
      -f - "opencode-${OPENCODE_TAG#v}/packages/desktop"
  mkdir -p "${dest}"
  mv "${dest}.tmp/opencode-${OPENCODE_TAG#v}/packages/desktop" "${dest}/desktop"
  rm -rf "${dest}.tmp"
  if [ ! -f "${dest}/desktop/rust-toolchain.toml" ] || [ ! -f "${dest}/desktop/Cargo.lock" ]; then
    error "Rune Web source tree at ${dest}/desktop is incomplete (no rust-toolchain.toml or Cargo.lock)."
    rm -rf "${dest}"
    exit 1
  fi
  chmod -R a+rX "${dest}"
  ok " Rune Web source tree ready: ${dest}/desktop"
}

# ---------------------------------------------------------------------------
# build_rune_web()
#
# Description: builds the Rune Web bundle (index.html, boot.js, app.js,
#   app_bg.wasm plus split chunks, i18n, fonts, icons, math, mermaid/spell
#   wasm, split-manifest.json) from the tag's own packages/desktop sources by
#   running upstream's scripts/web.ps1 UNMODIFIED, then commits the result as
#   its own layer. build_ocbin_source mounts this layer and points
#   OPENCODE_WEB_DIR at it, which is what keeps v2 from needing --skip-web-ui
#   (that flag embeds an empty archive and ships a server with no UI).
#
#   Why a layer and not an in-tree build: the bundle changes only when the tag
#   does, and a cold build is tens of minutes of fat LTO. As a layer it is
#   built once per RESOLVED_HASH, published to the registry, and reused by every
#   variant and every later compose.
#
#   Toolchain pins are read from the tag, not from this script: the Rust
#   channel/components from desktop/rust-toolchain.toml, and wasm-bindgen-cli at
#   the version Cargo.lock records (web.ps1 refuses to build on a mismatch, so a
#   bump surfaces as a failed layer rather than a mislabelled bundle).
#
#   Both run bodies here are DOUBLE-quoted host strings, so ${...} expands at
#   build time and every container-side expansion has to be spelled \${...}.
#   Don't reach for $( ) inside them: the host evaluates it first and the parse
#   breaks. Where a command substitution is genuinely needed, use a here-doc
#   with an unquoted delimiter and \$( as the Microsoft repo block does.
#
#   OPENCODE_WEB_FAST is upstream's own switch for a faster, larger bundle
#   (thin LTO, 16 codegen units, no wasm-opt -Oz pass, no .br precompression).
#   Upstream sets it for every non-"latest" channel; this pipeline builds only
#   "latest", so it stays 0 -- the full -Oz path, as shipped. Set
#   OPENCODE_WEB_FAST=1 to trade bundle size for build time; measure-build.sh
#   stamps which mode a record came from.
# Globals:
#   CACHE (string): host cache dir; source tree, cargo caches, metrics
#   RUNE_CACHE / RUNE_TARGET_DIR / RUNE_CACHE_MOUNT (string): cache layout
#   RESOLVED_HASH (string): tag hash keying the source tree and the layer
#   LATEST_VERSION (string): baked into the bundle's build id
#   OC_CHANNEL (string): bundle channel
#   BUILD_JOBS (int): cargo parallelism
#   RUNE_WEB_IMG (string): image name committed when complete
# Outputs:
#   Commits ${RUNE_WEB_IMG} with /web/<bundle>
# ---------------------------------------------------------------------------
build_rune_web() {
  run_container_init
  local container rust_channel bindgen_version
  rune_web_ensure_source
  mkdir -p "${RUNE_TARGET_DIR}"

  # Read the tag's pins on the host so the build body can name them without a
  # second copy of the values living in this file.
  rust_channel=$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' \
    "${RUNE_CACHE}/src-${RESOLVED_HASH}/desktop/rust-toolchain.toml" | head -1)
  bindgen_version=$(awk '/^name = "wasm-bindgen"$/ {found = 1; next}
    found && /^version = / {gsub(/[",]/, "", $3); print $3; exit}' \
    "${RUNE_CACHE}/src-${RESOLVED_HASH}/desktop/Cargo.lock")
  if [ -z "${rust_channel}" ] || [ -z "${bindgen_version}" ]; then
    error "Could not read the Rust toolchain pins from ${OPENCODE_TAG}:"
    error "  rust-toolchain.toml channel='${rust_channel}' Cargo.lock wasm-bindgen='${bindgen_version}'"
    exit 1
  fi
  info "==> Rune Web toolchain for ${OPENCODE_TAG}: rust ${rust_channel}, wasm-bindgen ${bindgen_version}"

  container=$(buildah from "${RUNE_BUILDER_IMG}")
  LC="$container"
  # CARGO_HOME stays where the builder layer installed the toolchain
  # (/root/.cargo) for the whole of this layer. rustup refuses to run when
  # CARGO_HOME is not the prefix it was installed into ("rustup is not
  # installed at ..."), so pointing it at the host cache here -- as an earlier
  # revision did -- breaks every rustup command, not just cargo's downloads.
  # The download cache is kept on the host by mounting it at cargo's own
  # subdirectories instead (see the run bodies below), and the built bundle is
  # what this layer really needs to persist; cargo's cache is a speed-up.
  buildah config --env CARGO_BUILD_JOBS="${BUILD_JOBS}" "$container"
  buildah config --env RUSTUP_HOME=/root/.rustup "$container"
  buildah config --env CARGO_HOME=/root/.cargo "$container"
  buildah config --env RUSTUP_TOOLCHAIN="${rust_channel}" "$container"
  # The rust-toolchain.toml this tree declares would otherwise spawn a second
  # download of the same channel: this layer installs it explicitly just below,
  # and the desktop tree has no sibling toolchain file (the one under
  # tools/terminal-wasm/ targets a crate this build never compiles).
  buildah config --env RUSTUP_AUTO_INSTALL=0 "$container"
  # The run bodies below are DOUBLE-quoted host strings, so ${...} expands at
  # build time and every container-side expansion must be spelled \${...}. An
  # unescaped $( ) is a host-side command substitution and breaks the parse.
  #
  # Keep cargo's registry/git downloads on the host so a second tag does not
  # refetch them, without moving CARGO_HOME (see the comment above). Two
  # separate mounts, each under the toolchain prefix rustup was installed into.
  # Host paths, not the in-container ${CARGO_HOME_MOUNT}: that is where the
  # mount points to *inside* the container, and mkdir on it here fails outside
  # a rootless user namespace.
  mkdir -p "${CARGO_HOME_CACHE}/registry" "${CARGO_HOME_CACHE}/git"
  buildah run --volume "${CACHE}:/mnt/host_cache" \
    --volume "${CARGO_HOME_CACHE}/registry:/root/.cargo/registry" \
    --volume "${CARGO_HOME_CACHE}/git:/root/.cargo/git" \
    "$container" -- bash -ec "
    set -e
    cd /mnt/host_cache/rune_web/src-${RESOLVED_HASH}/desktop
    # buildah starts this shell without the committed image env, so PATH is
    # set explicitly. CARGO_HOME must match the prefix rustup was installed
    # into (/root/.cargo) or rustup refuses to run at all.
    export RUSTUP_HOME=/root/.rustup
    export CARGO_HOME=/root/.cargo
    # Both prefixes the installer has used across versions: CARGO_HOME/bin
    # (current) and RUSTUP_HOME/bin (older). Missing rustup is reported by
    # name, since the alternative is a bare 'command not found' with no next
    # step.
    export PATH=/root/.cargo/bin:/root/.rustup/bin:\$PATH
    if ! command -v rustup >/dev/null 2>&1; then
      echo 'rustup is missing from ${RUNE_BUILDER_IMG}; the builder layer is stale or its install failed.' >&2
      echo 'Purge it and rebuild: podman rmi ${RUNE_BUILDER_IMG} && just opencode-layers' >&2
      exit 1
    fi
    rustup toolchain install ${rust_channel} --profile minimal \
      --component clippy --component rustfmt
    rustup target add wasm32-unknown-unknown --toolchain ${rust_channel}
    cargo install wasm-bindgen-cli --version ${bindgen_version} --locked
    wasm-bindgen --version
  "

  # The measured build. web.ps1 resolves rune-cli from the Cargo checkout (it
  # derives the path from cargo metadata), stages the i18n/font/icon assets,
  # runs rune split + wasm-bindgen + wasm-opt + web-warm, then Brotli-packs the
  # result. -NoServe because this is a build, not a preview.
  buildah copy "$container" "${REPO_ROOT}/apps/opencode/measure-build.sh" /usr/local/bin/measure-build
  buildah run --volume "${CACHE}:/mnt/host_cache" \
    --volume "${CARGO_HOME_CACHE}/registry:/root/.cargo/registry" \
    --volume "${CARGO_HOME_CACHE}/git:/root/.cargo/git" \
    "$container" -- bash -ec "
    set -e
    export HOME=/root
    # The same toolchain env the install run used. Pinned here rather than read
    # from the committed image env because a stale builder image may lack it.
    export RUSTUP_HOME=/root/.rustup
    export CARGO_HOME=/root/.cargo
    export PATH=/root/.cargo/bin:\$PATH
    export OPENCODE_VERSION=\"${LATEST_VERSION:-$OC_DEFAULT_VERSION}\"
    export OPENCODE_CHANNEL=${OC_CHANNEL}
    export OPENCODE_WEB_FAST=${OPENCODE_WEB_FAST:-0}
    export CARGO_TARGET_DIR=${RUNE_CACHE_MOUNT}/target
    chmod +x /usr/local/bin/measure-build
    cd /mnt/host_cache/rune_web/src-${RESOLVED_HASH}/desktop
    # RUNE_CLI is deliberately NOT set: web.ps1 derives rune-cli's location from
    # cargo metadata and builds it from the checked-out rune rev. Pointing it at
    # a hardcoded path would have failed here (nothing builds that binary).
    # TARGET_DIR/ARTIFACT_DIR are passed explicitly: they default to relative
    # paths, which record nothing from inside a container, and an empty disk
    # column is worse than no column.
    TARGET_DIR=${RUNE_CACHE_MOUNT}/target ARTIFACT_DIR=${RUNE_CACHE_MOUNT}/opencode_web/${RESOLVED_HASH} \\
      measure-build ${RUNE_CACHE_MOUNT}/build-metrics-${RESOLVED_HASH}.txt -- \\
      pwsh scripts/web.ps1 -NoServe -Out ${RUNE_CACHE_MOUNT}/opencode_web/${RESOLVED_HASH}
  "
  # The bundle lands straight in the host cache, written by this container run,
  # and is verified HERE on the host -- no throwaway mount, no second container,
  # and no host-side repair step needed. .fc labels
  # build/opencode/cache(/.*)? container_file_t:s0; the next container inherits
  # the creating process's context through the bind mount, so the two runs that
  # matter (this one writing, the ocbin build reading) agree by construction.
  # Buildah rewrites the mount's SELinux context when it shares one.
  # The bundle is written under RUNE_CACHE (${CACHE}/rune_web), because the
  # build binds ${CACHE} at /mnt/host_cache and -Out names
  # ${RUNE_CACHE_MOUNT}/opencode_web/<hash>. Keep this in step with
  # rune_web_for_ocbin_source: reading ${CACHE}/opencode_web here looks one
  # directory too high and reports a complete bundle as missing.
  local _web="${RUNE_CACHE}/opencode_web/${RESOLVED_HASH}" _f _n=0
  for _f in index.html boot.js app.js app_bg.wasm; do
    [ -s "${_web}/${_f}" ] || {
      error "Rune Web bundle is missing ${_web}/${_f}"
      error "web.ps1 -Out did not write the expected tree; see the build log above."
      exit 1
    }
  done
  _n=$(find "${_web}" -type f | wc -l)
  [ "${_n}" -ge 4 ] || {
    error "Rune Web bundle at ${_web} has only ${_n} files"
    exit 1
  }
  ok " Rune Web bundle written to ${_web} (${_n} files)"
  buildah commit --rm "$container" "${RUNE_WEB_IMG}"
}

# ---------------------------------------------------------------------------
# rune_web_for_ocbin_source()
#
# Description: resolves the Rune Web bundle mount for a v2 source build. The
#   bundle is written directly into the host cache by build_rune_web, so this
#   only has to check it is there and complete. Nothing is copied out of the
#   layer and no container is opened: an earlier revision mounted the committed
#   layer into a throwaway container and cp'd the tree out, which is what let a
#   per-container MLS category ride along and made the tree invisible to the
#   next container. Prints the host-visible directory holding the bundle.
# Globals:
#   RUNE_WEB_IMG (string): committed bundle layer, named in the failure message
#   CACHE (string): host cache root
#   RESOLVED_HASH (string): tags the directory
# Outputs:
#   Prints the bundle directory to stdout; exits 1 when it is absent/incomplete
# ---------------------------------------------------------------------------
rune_web_for_ocbin_source() {
  # NOTE: only this function may print to stdout -- the caller captures stdout
  # as the staged path, so a log line here would corrupt it.
  local dest="${RUNE_CACHE}/opencode_web/${RESOLVED_HASH}" missing="" asset
  for asset in index.html boot.js app.js app_bg.wasm; do
    [ -s "${dest}/${asset}" ] || missing="${missing} ${asset}"
  done
  if [ -n "$missing" ]; then
    error "Rune Web bundle is missing at ${dest}:${missing}"
    error "It is written by build_rune_web; the layer ${RUNE_WEB_IMG} exists but"
    error "the host cache does not carry its output, so the bundle layer and the"
    error "cache disagree. Rebuild both:"
    error "  podman rmi ${RUNE_WEB_IMG} && rm -rf ${dest} && just opencode-layers"
    exit 1
  fi
  printf '%s\n' "${dest}"
}

# ---------------------------------------------------------------------------
# ocbin_source_layout()
#
# Description: sets OC_SRC_OUT, the in-tree path where the build leaves the
#   compiled binary. Differs per generation because the package layout does:
#   v1 has packages/opencode, v2 deleted it for the split
#   packages/{cli,server,client,tui,...} layout. Runs on the HOST (a plain
#   call, not a command substitution -- a subshell would discard the
#   assignment) and is called before the buildah run body quotes ${OC_SRC_OUT}.
# Globals:
#   OPENCODE_API (string): generation selector
# Outputs:
#   Sets OC_SRC_OUT (string)
# ---------------------------------------------------------------------------
ocbin_source_layout() {
  case "${OPENCODE_API}" in
  v1) OC_SRC_OUT="packages/opencode/dist/opencode-linux-x64/bin/opencode" ;;
  v2) OC_SRC_OUT="packages/cli/dist/cli-linux-x64/bin/opencode" ;;
  esac
}

# ---------------------------------------------------------------------------
# ocbin_source_install_cmds() / ocbin_source_build_cmds()
#
# Description: emit the shell fragment for the current generation's install and
#   build steps. Split out of build_ocbin_source because they run INSIDE a
#   double-quoted buildah run body, so an inline case there would be re-expanded
#   by the host shell and silently lose its own generation test. These return
#   the fragment instead, and the case is evaluated on the host where
#   OPENCODE_API still means what it says.
#
# v1 install: --ignore-scripts plus an explicit fix-node-pty call, because the
#   install is told not to run lifecycle scripts.
#
# v2 install: no --ignore-scripts, so the root postinstall
#   (bun run --cwd packages/core fix-node-pty) runs the way it does upstream.
#   It only chmods node-pty's prebuilt spawn-helper and no-ops when hoisted.
#   --frozen-lockfile makes the workspace resolve from the tag's own bun.lock
#   instead of re-resolving, so a rebuild of the same hash is byte-stable.
#   @opencode/pty (0.6.1 in v2.6.1) ships per-platform optional deps
#   (@opencode/pty-linux-x64-gnu); a normal host install pulls the linux-x64
#   glibc package that resolveOpencodePty() embeds.
#
# v2 build: packages/cli/script/build.ts is a single Bun.build + --compile of
#   src/index.ts into a self-contained executable. Flags that matter:
#     --single       build only the host platform/arch (linux-x64), so the
#                    result is one binary instead of twelve.
#     --skip-install do not let build.ts run its own
#                    `bun install --os=* --cpu=* --libc=*` of every platform's
#                    @opentui/core and @opencode/pty. The install above already
#                    put the host-platform packages in place, and --single only
#                    compiles the host target, so the all-platform install is
#                    wasted network + disk.
#     (no --skip-web-ui) v2.6.1 moved the Web UI to Rune Web. build.ts calls
#                    buildAppArchive(), which requires a prebuilt bundle in
#                    OPENCODE_WEB_DIR (or packages/desktop/target/web); passing
#                    --skip-web-ui embeds an empty archive and leaves the
#                    server with no UI. build_ocbin_source stages the rune-web
#                    layer's bundle at rune_web/opencode_web/<hash> and exports
#                    OPENCODE_WEB_DIR before this run.
#   ripgrep 16.0.0 is downloaded and sha256-checked by resolveRipgrep() during
#   the build, and the models snapshot is compiled from the committed
#   packages/core/src/models-dev/snapshot.txt in the checked-out tag.
#   Output lands in packages/cli/dist/cli-linux-x64/bin/opencode -- note the
#   directory is cli-linux-x64, not opencode-linux-x64 (build.ts rewrites the
#   target name before writing).
# Globals:
#   OPENCODE_API (string): generation selector
#   BUILD_JOBS (int): turbo concurrency (v1 only; v2 build.ts is single-pass)
# Outputs:
#   Prints a shell fragment
# ---------------------------------------------------------------------------
ocbin_source_install_cmds() {
  case "${OPENCODE_API}" in
  v1)
    printf '%s' "bun install --backend=copyfile --ignore-scripts --network-concurrency=1
    HUSKY=0 bun run --cwd packages/core fix-node-pty"
    ;;
  v2)
    printf '%s' "bun install --frozen-lockfile --network-concurrency=1"
    ;;
  esac
}

ocbin_source_build_cmds() {
  case "${OPENCODE_API}" in
  v1)
    printf '%s' "bun x turbo run build --filter=opencode --concurrency ${BUILD_JOBS} \\
      --env-mode=loose -- --single"
    ;;
  v2)
    printf '%s' "bun run --cwd packages/cli script/build.ts \\
      --single --skip-install --outdir=dist"
    ;;
  esac
}

# ---------------------------------------------------------------------------
# build_ocbin_binary()
#
# Description: layers the pinned upstream opencode release binary onto a scratch
#   rootfs, after VERIFYING it against a digest published by the upstream
#   registry. The registry differs per generation, but the property does not:
#   both paths pin a version and verify a digest computed by the publisher, so
#   a swapped or truncated download fails the build instead of becoming an image.
#
#   v1 -- GitHub Releases. The release for the tag carries
#   opencode-linux-x64.tar.gz with a sha256 `.digest`, checked with sha256sum.
#
#   v2 -- npm. A v2 tag now has a GitHub Release too, but the binary contract
#   we verify is the per-platform npm package @opencode/cli-linux-x64, whose
#   registry manifest carries a sha512 dist.integrity for the tarball. The
#   legacy npm launcher opencode-ai still tracks v1 (1.19.4); v2 ships as
#   @opencode/cli-*. Same guarantee, different authority.
# Globals:
#   OPENCODE_TAG (string): release tag whose binary is downloaded; v2 derives
#       the npm version from this tag itself
#   RESOLVED_HASH (string): tag hash; names the per-hash DL subdir
#   DL (string): host dir holding downloaded release tarballs
#   OC_BIN_IMG (string): image name committed when complete
# Outputs:
#   Commits ${OC_BIN_IMG} with /usr/local/bin/opencode
# ---------------------------------------------------------------------------
build_ocbin_binary() {
  local release_tag download_dir container
  release_tag="${OPENCODE_TAG}"
  download_dir="${DL}/${RESOLVED_HASH}"
  mkdir -p "${download_dir}"

  if [ ! -x "${download_dir}/opencode" ]; then
    case "${OPENCODE_API}" in
    v1) fetch_ocbin_v1 "${release_tag}" "${download_dir}" ;;
    v2) fetch_ocbin_v2 "${release_tag}" "${download_dir}" ;;
    esac
  fi
  chmod +x "${download_dir}/opencode"

  container=$(buildah from scratch)
  LC="$container"
  buildah copy "$container" "${download_dir}/opencode" /usr/local/bin/opencode
  buildah config --env OPENCODE_BINARY=1 "$container"
  buildah commit --rm "$container" "${OC_BIN_IMG}"
}

# ---------------------------------------------------------------------------
# fetch_ocbin_v1(<release_tag>, <download_dir>)
#
# Description: downloads the GitHub Release tarball for a v1 tag and verifies
#   it against the sha256 digest the release asset publishes.
# Globals:
#   DL (string): host dir the tarball is staged through
# Outputs:
#   Extracts <download_dir>/opencode
# ---------------------------------------------------------------------------
fetch_ocbin_v1() {
  local release_tag="$1" download_dir="$2" tarball asset_digest
  tarball="${download_dir}/opencode-linux-x64.tar.gz"

  info "==> Resolving pinned binary release digest (${release_tag})..."
  asset_digest=$(curl -fsSL "https://api.github.com/repos/anomalyco/opencode/releases/tags/${release_tag}" |
    jq -r '.assets[] | select(.name == "opencode-linux-x64.tar.gz") | .digest')
  if [ -z "${asset_digest}" ]; then
    error "No opencode-linux-x64.tar.gz digest published for ${release_tag}."
    info "  A v1 release must carry the asset; check the tag exists upstream."
    return 1
  fi
  ok " Digest locked: ${asset_digest}"

  curl -fL --retry 3 -o "${tarball}" \
    "https://github.com/anomalyco/opencode/releases/download/${release_tag}/opencode-linux-x64.tar.gz"
  echo "${asset_digest#sha256:}  ${tarball}" | sha256sum -c -
  tar -xzf "${tarball}" -C "${download_dir}"
  rm -f "${tarball}"
}

# ---------------------------------------------------------------------------
# ensure_ocbin_v2_binary(<release_tag>, <download_dir>)
#
# Description: makes sure the integrity-verified official linux-x64 binary for
#   <release_tag> exists at <download_dir>/opencode. Source builds use it only
#   as the carrier of the release's embedded Rune Web bundle, so they share
#   the binary build's download cache instead of keeping a second copy of the
#   ~270 MB executable.
# Globals:
#   (none)
# Outputs:
#   Ensures <download_dir>/opencode is executable
# ---------------------------------------------------------------------------
ensure_ocbin_v2_binary() {
  local release_tag="$1" download_dir="$2"
  mkdir -p "${download_dir}"
  if [ ! -x "${download_dir}/opencode" ]; then
    fetch_ocbin_v2 "${release_tag}" "${download_dir}"
  fi
  chmod +x "${download_dir}/opencode"
}

# ---------------------------------------------------------------------------
# fetch_ocbin_v2(<release_tag>, <download_dir>)
#
# Description: downloads the @opencode/cli-linux-x64 tarball for the version
#   named by <release_tag> and verifies it against the sha512 dist.integrity
#   the npm registry publishes, then lifts the single bin/opencode out of it.
#
#   The package name is not a free choice -- publish.ts derives it from the
#   build target (@opencode/cli- + the linux-x64 target), so a package that
#   resolves for the release tag is proof the release pipeline produced that
#   version. The version is derived from the tag itself rather than
#   LATEST_VERSION/OC_DEFAULT_VERSION so a pinned tag build cannot fetch a
#   different version's binary.
# Globals:
#   (none)
# Outputs:
#   Extracts <download_dir>/opencode
# Returns:
#   Exits 1 if the version is unpublished, the integrity field is missing, or
#     the tarball does not verify
# ---------------------------------------------------------------------------
fetch_ocbin_v2() {
  local release_tag="$1" download_dir="$2"
  local pkg version manifest tarball tarball_url integrity

  pkg="@opencode/cli-linux-x64"
  version="${release_tag#v}"
  tarball="${download_dir}/${pkg##*/}-${version}.tgz"

  info "==> Resolving pinned binary integrity (${pkg}@${version})..."
  manifest=$(curl -fsSL "https://registry.npmjs.org/${pkg//\//%2f}/${version}" 2>/dev/null || true)
  if [ -z "${manifest}" ]; then
    error "npm has no published ${pkg}@${version}."
    info "  Upstream only publishes a v2 binary once the release job runs; check the tag exists."
    return 1
  fi

  integrity=$(printf '%s' "${manifest}" | jq -r '.dist.integrity // empty')
  tarball_url=$(printf '%s' "${manifest}" | jq -r '.dist.tarball // empty')
  if [ -z "${integrity}" ] || [ -z "${tarball_url}" ]; then
    error "No dist.integrity/dist.tarball in the ${pkg}@${version} manifest; refusing an unverified download."
    return 1
  fi
  ok " Integrity locked: ${integrity}"

  curl -fL --retry 3 -o "${tarball}" "${tarball_url}"
  # dist.integrity is "sha512-<base64>" but sha512sum prints hex, so convert.
  # od/tr rather than xxd: xxd is a vim package, not a base install, and this
  # script runs on whatever host does the build.
  printf '%s  %s\n' \
    "$(printf '%s' "${integrity#sha512-}" | base64 -d | od -An -v -tx1 | tr -d ' \n')" \
    "${tarball}" | sha512sum -c -
  # npm tarballs carry a "package/bin/" prefix. Naming the single member keeps
  # the 236-byte package.json out of the image, and stripping TWO components
  # lands it at <download_dir>/opencode, matching the v1 layout that
  # build_ocbin_binary copies into the image.
  tar -xzf "${tarball}" -C "${download_dir}" --strip-components=2 package/bin/opencode
  rm -f "${tarball}"
}

# ---------------------------------------------------------------------------
# build_pgassets()
#
# Description: installs the postgres 18 client, dev headers and pgvector
#   (built from source) but stages what the server image needs into
#   /pg-layer/... so compose can cherry-pick the payload
#   (usr/lib/postgresql, usr/share/postgresql, libpq*.so).
# Globals:
#   PGVER (string): pgvector version; drives the git checkout
#   BUILD_JOBS (int): parallelism for the pgvector make
#   CACHE (string): host cache dir; pgvector git checkout cached
#   PGA_IMG (string): image name committed when complete
# Outputs:
#   Commits ${PGA_IMG} with the /pg-layer payload staging tree
# ---------------------------------------------------------------------------
build_pgassets() {
  local container
  container=$(buildah from "${BASE_IMG}")
  LC="$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    apt-get update && apt-get install -y --no-install-recommends gnupg lsb-release
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | \
      gpg --dearmor -o /usr/share/keyrings/postgresql.gpg
    printf 'Types: deb\nURIs: https://apt.postgresql.org/pub/repos/apt\nSuites: %s-pgdg\nComponents: main\nSigned-By: /usr/share/keyrings/postgresql.gpg\n' \
      \"\$(lsb_release -cs)\" > /etc/apt/sources.list.d/pgdg.sources
    apt-get update && apt-get install -y --no-install-recommends \
      postgresql-server-dev-18 postgresql-client-18 libpq-dev git make gcc
    cd /tmp
    if [ ! -d /mnt/host_cache/pgvector_src/pgvector-${PGVER} ]; then
      git clone --branch v${PGVER} --depth 1 \
        https://github.com/pgvector/pgvector.git \
        /mnt/host_cache/pgvector_src/pgvector-${PGVER}
    fi
    rm -rf /tmp/pgvector-${PGVER}
    cp -r /mnt/host_cache/pgvector_src/pgvector-${PGVER}/. /tmp/pgvector-${PGVER}/
    cd /tmp/pgvector-${PGVER}
    make -j${BUILD_JOBS}
    make install
    cd /tmp && rm -rf /tmp/pgvector-${PGVER}
  "
  buildah run "$container" -- bash -ec "
    set -e
    mkdir -p /pg-layer/usr/lib/postgresql /pg-layer/usr/share/postgresql
    cp -a /usr/lib/postgresql/. /pg-layer/usr/lib/postgresql/
    cp -a /usr/share/postgresql/. /pg-layer/usr/share/postgresql/
    mkdir -p /pg-layer/usr/lib/x86_64-linux-gnu
    cp -a /usr/lib/x86_64-linux-gnu/libpq* /pg-layer/usr/lib/x86_64-linux-gnu/
  "
  buildah commit --rm "$container" "${PGA_IMG}"
}

# ---------------------------------------------------------------------------
# build_rusttools()
#
# Description: bootstraps rustup inside the container, clones lean-ctx and
#   `cargo install`s it into /usr/local/bin. The only layer meant to be
#   rebuilt when lean-ctx upstream moves.
#   Why a clone instead of `cargo install lean-ctx`: the published crate still
#   pins `zip = "8.6"` and the zip 8.x line is yanked on crates.io, so it no
#   longer resolves (cargo: "version 8.6.0 is yanked"). Upstream `main` asks
#   for `zip = "9.0.4"` (the PR #2096 fix), so the build clones `main` and
#   repins `zip` to the zip2 git tag v9.0.4 via `[patch.crates-io]` -- kept on
#   git rather than crates.io so a future yank cannot break the build. Once a
#   9.0.4 build is confirmed working the repin can go back to the plain crate
#   (9.0.4 is not yanked); the clone itself stays until a lean-ctx release
#   ships the 9.0.4 pin.
# Globals:
#   BUILD_JOBS (int): CARGO_BUILD_JOBS + --jobs parallelism
#   CACHE (string): host cache dir; apt debs bound at /mnt/host_cache
#   APTDROP (string): apt snippet pinning debs to the host cache
#   RUST_IMG (string): image name committed when complete
# Outputs:
#   Commits ${RUST_IMG} with /usr/local/bin/lean-ctx
# ---------------------------------------------------------------------------
build_rusttools() {
  local container
  container=$(buildah from docker.io/library/debian:trixie-slim)
  LC="$container"
  buildah config --env DEBIAN_FRONTEND=noninteractive "$container"
  buildah config --env HOME=/root "$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    mkdir -p /mnt/host_cache/apt_cache/partial
    ${APTDROP}
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl git pkg-config libssl-dev
    curl --proto '=https' --tlsv1.3 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path
  "
  buildah config --env CARGO_BUILD_JOBS="${BUILD_JOBS}" "$container"
  buildah run "$container" -- bash -ec "
    set -e
    . \$HOME/.cargo/env
    git clone --branch main --single-branch https://github.com/yvgude/lean-ctx.git /tmp/lean-ctx
    cd /tmp/lean-ctx/rust

    cargo install --path ./crates/lean-ctx --root /usr/local --jobs ${BUILD_JOBS}

    cd /
    rm -rf /tmp/lean-ctx
  "
  buildah commit --rm "$container" "${RUST_IMG}"
}

# ---------------------------------------------------------------------------
# build_gobin()
#
# Description: the standalone CLI tools the image carries as single binaries.
#   yq + gomplate are Go, installed from module-proxy into /usr/local/bin via
#   the official golang image; the go module + build caches live on the host
#   bind-mount so repeat runs are incremental. The gomplate major must track
#   the `docker.io/hairyhenderson/gomplate` image the `just template` recipe
#   renders with: /v5 is current, and /v4 silently pins v4.3.3. It is pinned
#   exactly (not @latest) and stamped via -ldflags, because a go-installed
#   binary otherwise reports "gomplate version 0.0.0" -- the goreleaser
#   ldflags are not applied by `go install`, and the agent needs to be able to
#   tell which gomplate it is validating with. The -ldflags value is therefore
#   nested inside the `bash -ec "..."` argument, so its quotes MUST stay
#   escaped (\"): the host shell strips unescaped ones, which silently turns
#   the value into a second, @version-less package argument and fails the
#   build with "go: go.mod file not found" rather than at the flag. `grep`ping
#   the reported version back is what catches a stamp that silently dropped.
#   hadolint is Haskell, not Go (its repo is a .cabal project, so `go install`
#   cannot work), so it comes from the sha256-VERIFIED GitHub release,
#   host-side, like the ocbin binary.
# Globals:
#   CACHE (string): host cache dir; go module/build caches at /mnt/host_cache/go
#   DL (string): host dir holding the hadolint release download
#   HADOLINT_VERSION (string): hadolint release tag, default v2.15.1
#   GOMPLATE_VERSION (string): gomplate release tag, default v5.2.0
#   AGE_VERSION (string): age module tag, default v1.3.2. One pin covers age,
#     age-keygen and age-plugin-batchpass -- all three main packages live in
#     the same filippo.io/age module
#   GOBIN_IMG (string): image name committed when complete
# Outputs:
#   Commits ${GOBIN_IMG} with
#     /usr/local/bin/{yq,gomplate,hadolint,age,age-keygen,age-plugin-batchpass}
# ---------------------------------------------------------------------------
build_gobin() {
  run_container_init
  local container hadolint_asset hadolint_dir
  hadolint_asset="hadolint-linux-x86_64"
  hadolint_dir="${DL}/hadolint-${HADOLINT_VERSION}"
  mkdir -p "${hadolint_dir}"

  if [ ! -x "${hadolint_dir}/hadolint" ]; then
    info "==> Fetching ${hadolint_asset} ${HADOLINT_VERSION} (sha256 verified)..."
    curl -fL --retry 3 -o "${hadolint_dir}/${hadolint_asset}" \
      "https://github.com/hadolint/hadolint/releases/download/${HADOLINT_VERSION}/${hadolint_asset}"
    curl -fL --retry 3 -o "${hadolint_dir}/checksums.sha256" \
      "https://github.com/hadolint/hadolint/releases/download/${HADOLINT_VERSION}/checksums.sha256"
    # the release publishes one checksums file for every platform asset, so
    # verify just the line for ours (sha256sum -c on the whole file fails on
    # the macos/windows entries we did not download).
    (cd "${hadolint_dir}" &&
      grep -F " *${hadolint_asset}" checksums.sha256 | sha256sum -c -)
    cp "${hadolint_dir}/${hadolint_asset}" "${hadolint_dir}/hadolint"
    chmod +x "${hadolint_dir}/hadolint"
  fi

  container=$(buildah from docker.io/library/golang:latest)
  LC="$container"
  buildah config --env HOME=/root "$container"
  buildah config --env GOPATH=/mnt/host_cache/go "$container"
  buildah config --env GOMODCACHE=/mnt/host_cache/go/pkg/mod "$container"
  buildah config --env GOCACHE=/mnt/host_cache/go/cache "$container"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    export GOBIN=/usr/local/bin
    go install github.com/mikefarah/yq/v4@latest
    go install -ldflags \"-X github.com/hairyhenderson/gomplate/v5/version.Version=${GOMPLATE_VERSION}\" \
      github.com/hairyhenderson/gomplate/v5/cmd/gomplate@${GOMPLATE_VERSION}
    yq --version
    gomplate --version | grep -q \"${GOMPLATE_VERSION}\"
    # age + age-keygen + age-plugin-batchpass, all from the one pinned module.
    # The --version greps need no ldflags here because 'go install pkg@ver'
    # stamps debug.ReadBuildInfo().Main.Version, which is exactly what both
    # main packages print (unlike gomplate, whose stamp is a goreleaser one).
    # (No backticks in this comment: it lives inside a double-quoted argument,
    # so any would be command substitution in the HOST shell, not a comment.)
    go install filippo.io/age/cmd/age@${AGE_VERSION}
    go install filippo.io/age/cmd/age-keygen@${AGE_VERSION}
    go install filippo.io/age/cmd/age-plugin-batchpass@${AGE_VERSION}
    age --version | grep -q \"${AGE_VERSION}\"
    age-keygen --version | grep -q \"${AGE_VERSION}\"
    # The plugin is resolved BY NAME ON PATH (age searches PATH for
    # age-plugin-<name>), which no --version can prove, so the exec bit and
    # PATH-reachability are asserted directly and then exercised end to end.
    # Without this roundtrip a plugin that installed fine but is unreachable
    # would pass every check above and fail only in production. Work factor 1
    # keeps scrypt instant at build time.
    test -x /usr/local/bin/age-plugin-batchpass
    printf probe | AGE_PASSPHRASE=testpass AGE_PASSPHRASE_WORK_FACTOR=1 \
      age -e -j batchpass > /tmp/age-probe.age
    AGE_PASSPHRASE=testpass age -d -j batchpass /tmp/age-probe.age | grep -q probe
    rm -f /tmp/age-probe.age
  "
  buildah copy "$container" "${hadolint_dir}/hadolint" /usr/local/bin/hadolint
  buildah run "$container" -- chmod +x /usr/local/bin/hadolint
  buildah commit --rm "$container" "${GOBIN_IMG}"
}

# ---------------------------------------------------------------------------
# build_uvbin()
#
# Description: strips uv and uvx out of the official astral-sh image and
#   re-layers just those two binaries onto a scratch rootfs so merge_payload
#   can place them arbitrarily.
# Globals:
#   UVBIN_IMG (string): image name committed when complete
# Outputs:
#   Commits ${UVBIN_IMG} containing /uv and /uvx at the rootfs root
# ---------------------------------------------------------------------------
build_uvbin() {
  run_container_init
  local source_container container
  source_container=$(buildah from ghcr.io/astral-sh/uv:latest)
  LSC="$source_container"
  container=$(buildah from scratch)
  LC="$container"
  buildah copy --from="$source_container" "$container" /uv /uvx /
  buildah rm "$source_container"
  buildah commit --rm "$container" "${UVBIN_IMG}"
}

# ---------------------------------------------------------------------------
# build_mcp()
#
# Description: pre-installs the MCP/LSP tool payload into
#   /home/opencode/.local (uv tools + global npm packages) as ROOT, then
#   chowns it to the image's own `opencode` user; the whole .local tree is
#   later merged into composed servers, which chown /home/opencode again.
#   Includes: semble[mcp], code-index-mcp, repomix, bash-language-server,
#   yaml-language-server, dockerfile-language-server, @ast-grep/cli,
#   check-jsonschema, plus ruff and ty installed INTO the pydex python with
#   `uv pip install --system` rather than as uv tools: both are single-binary
#   CLIs, and a plain install drops them straight into /opt/python-${PYVER}/bin
#   -- first on PATH in the finals -- without a venv wrapper each. They are
#   deliberately UNPINNED, like every other tool in this layer (semble,
#   code-index-mcp, check-jsonschema, the npm globals): a new release only
#   changes the lint/type diagnostics the agent sees, so tracking upstream is
#   worth more than reproducibility here. Declares the uv tool/npm prefix env
#   the tools need.
#   Builds FROM pydex with UV_PYTHON pinned, so every uv tool here lands on the
#   image's one Python instead of a uv-managed download of its own.
# Globals:
#   PYDEX_IMG, UVBIN_IMG (string): base images (uv is not in pydex)
#   MCP_IMG (string): image name committed when complete
# Outputs:
#   Commits ${MCP_IMG} with the populated /home/opencode/.local plus a staged
#   /mcp-layer/opt/python-${PYVER} payload: the two CLIs (bin/ruff, bin/ty) and
#   their packages + dist-info, which compose_server contents-merges over the
#   identical pydex /opt the finals already carry.
# ---------------------------------------------------------------------------
build_mcp() {
  run_container_init
  local uv_container container
  container=$(buildah from "${PYDEX_IMG}")
  LC="$container"
  uv_container=$(buildah from "${UVBIN_IMG}")
  LSC="$uv_container"
  buildah copy --from="$uv_container" "$container" /uv /uvx /bin/
  buildah rm "$uv_container"
  buildah config --env HOME=/home/opencode "$container"
  buildah config --env UV_TOOL_DIR=/home/opencode/.local/share/uv/tools "$container"
  buildah config --env UV_TOOL_BIN_DIR=/home/opencode/.local/bin "$container"
  # uv's python-preference defaults to "managed", i.e. it downloads and uses
  # its own CPython and ignores both pydex and the system one. That would leave
  # the MCP/LSP tools on a floating interpreter that nothing in the build
  # controls. UV_PYTHON pins every uv tool below to pydex ${PYVER}.
  buildah config --env UV_PYTHON="/opt/python-${PYVER}/bin/python3" "$container"
  buildah config --env NPM_CONFIG_PREFIX=/home/opencode/.local "$container"
  # Root, not --user opencode, for the same two reasons build_pydex points its
  # own HOME at root's home:
  #   * the parent layer is shared through the registry and is built by root
  #     runs, so $HOME can carry root-owned state a non-root uid cannot write
  #     past -- that is exactly how a cached pydex killed this layer;
  #   * a bind mount is not userns-rewritten, so the host cache appears inside
  #     the container as uid 0 and only root can write it. Nothing in this body
  #     needs it (uv and npm both cache under $HOME), so it is not mounted.
  # The chown is by NAME, so it follows the uid the image's passwd gives
  # `opencode` rather than the baking host's HOST_UID -- the two differ per
  # host (systemd-homed bakes 60139, a normal account bakes 1000) and layers
  # are pushed to a registry both kinds of host build from.
  buildah run "$container" -- bash -ec '
    set -e
    uv tool install --with mcp "semble[mcp]"
    uv tool install "code-index-mcp"
    # ruff and ty go into the pydex python ITSELF, not a uv tool env. Both are
    # single-binary CLIs (no Python import surface), and `uv pip install
    # --system` lands them directly in the /opt/python-${PYVER}/bin the payload
    # below stages -- the dir compose_server puts first on PATH -- with no venv
    # wrapper each. uv, not pip, for the same reason build_ansible uses it:
    # UV_PYTHON pins the target and that interpreter carries no PEP 668 marker.
    # The which() check is PATH-scoped to that bin dir: the build run inside
    # this layer already carries the runtime PATH, so a bare shutil.which()
    # would be probed against the pydex default PATH instead of the dir the
    # publishes, and would report a correct install as missing.
    uv pip install --system --python "$UV_PYTHON" ruff
    uv pip install --system --python "$UV_PYTHON" ty
    "$UV_PYTHON" -c "import os, shutil, sys; d=os.path.dirname(sys.executable); p={t: shutil.which(t, path=d) for t in (\"ruff\", \"ty\")}; assert all(v and v.startswith(\"/opt/python-\") for v in p.values()), p; print(\"ruff/ty OK\", p)"
    npm install -g \
      --registry=https://registry.npmjs.org \
      --network-concurrency=8 \
      --fetch-retry-maxtimeout=300000 \
      --fetch-timeout=300000 \
      repomix bash-language-server \
      yaml-language-server dockerfile-language-server-nodejs \
      @ast-grep/cli
    uv tool install "check-jsonschema"
    rm -rf /home/opencode/.npm /home/opencode/.cache
    chown -R opencode: /home/opencode/.local
  '
  buildah run "$container" -- bash -ec "
    set -e
    mkdir -p /mcp-layer/opt/python-${PYVER}/lib/python${PYVER%.*} \
      /mcp-layer/opt/python-${PYVER}/bin
    # ruff and ty are installed into the pydex python (see the install run), so
    # their packages, dist-info and binaries are all under the one interpreter
    # tree staged here. Left root-owned to match the /opt pydex already puts in
    # the finals; the chown above covers /home/opencode only.
    # ONLY the two packages and their dist-info, never site-packages/ whole: a
    # whole-tree copy is a second copy of the pydex site-packages this layer
    # already carries FROM pydex, and the only entries it adds over the finals'
    # identical tree are ruff/ and ty/. The dist-info is not cosmetic --
    # 'python3 -m ruff' locates the executable through the package's
    # ruff._find_ruff, and 'import ruff' / 'import ty' are what metadata probes
    # and editors look for. A binary-only payload leaves both broken while
    # 'ruff --version' still passes.
    cp -a \
      /opt/python-${PYVER}/lib/python${PYVER%.*}/site-packages/ruff \
      /opt/python-${PYVER}/lib/python${PYVER%.*}/site-packages/ruff-*.dist-info \
      /opt/python-${PYVER}/lib/python${PYVER%.*}/site-packages/ty \
      /opt/python-${PYVER}/lib/python${PYVER%.*}/site-packages/ty-*.dist-info \
      /mcp-layer/opt/python-${PYVER}/lib/python${PYVER%.*}/
    # ONLY the two CLIs, not the whole bin dir. Staging all of bin also shipped
    # python3.15, pip, idle3 and the config scripts, which is what let a layer
    # tagged for one PYVER leave a foreign interpreter in the finals after a
    # bump -- an executable whose stdlib was not there. With the payload
    # narrowed, a drifted layer cannot ship an interpreter at all;
    # require_payload() in compose_server is what names it before the merge.
    cp -a /opt/python-${PYVER}/bin/ruff /opt/python-${PYVER}/bin/ty /mcp-layer/opt/python-${PYVER}/bin/
  "
  buildah commit --rm "$container" "${MCP_IMG}"
}

# ---------------------------------------------------------------------------
# build_devtools()
#
# Description: the agent's validation/debug toolchain as its own layer, so it
#   can be added to or changed without invalidating the base -> pydex chain.
#   Go and Rust are NOT here: they arrive as layers already (the gobin layer
#   for go, rustup in build_rusttools for lean-ctx).
#   apt installs straight into the rootfs and the layer is committed as-is;
#   compose_server merges /usr, /etc and /var straight out of the image. This
#   layer used to stage a copy into /dev-layer/{usr,etc,var} first, which was
#   pure duplication -- the whole base filesystem ended up in the layer twice
#   (once at /usr, once at /dev-layer/usr) and compose merged only the
#   duplicate back out. It cost ~1GB per layer and bought no isolation, since
#   /dev-layer was not shipped, just a copy of paths that were already there.
#   Contrast build_pgassets, which stages only targeted paths (/pg-layer/...)
#   because it installs those tools under a dedicated prefix and the rest of
#   its /usr is base's, unchanged.
# Globals:
#   CACHE (string): host cache dir; apt debs bound at /mnt/host_cache
#   APTDROP (string): apt snippet pinning debs to the host cache
#   DEVTOOLS_IMG (string): image name committed when complete
# Outputs:
#   Commits ${DEVTOOLS_IMG} with the toolchain installed in the rootfs
# ---------------------------------------------------------------------------
build_devtools() {
  run_container_init
  local container
  container=$(buildah from "${BASE_IMG}")
  LC="$container"
  buildah config --env DEBIAN_FRONTEND=noninteractive "$container"
  # ansible/ansible-core/ansible-lint are deliberately NOT here. They come from
  # the uv-managed environment in build_ansible so they run against pydex
  # ${PYVER} instead of Debian's system python3 -- the point of moving ansible
  # off the apt list. No python3-* libraries are installed here either: apt
  # wheels are built for Debian's python3, so they are useless to a 3.14 venv.
  # yamllint is a standalone binary and needs neither.
  # dnscrypt-proxy is here on purpose -- the agent validates the config it
  # writes with dnscrypt-proxy --check. Know what that buys: on 2.1.8 (what
  # trixie ships, above the 2.0.46 floor) --check and --list-all both exit 0
  # on a STAMP with a single mistyped base64 character, byte-identical output
  # and all. Only structural damage trips it, rc=255 with [FATAL] Stamp error.
  # So --check is not a content check: review stamps in git, and use this for
  # the shape of the file.
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    mkdir -p /mnt/host_cache/apt_cache/partial
    ${APTDROP}
    apt-get update && apt-get install -y --no-install-recommends \
      just \
      yamllint \
      dnscrypt-proxy \
      iproute2 iputils-ping bind9-dnsutils netcat-openbsd traceroute \
      procps psmisc lsof file tree strace \
      skopeo gnupg unzip zstd rsync sqlite3 \
      cpio initramfs-tools-core cryptsetup-bin
  "
  buildah commit --rm "$container" "${DEVTOOLS_IMG}"
}

# ---------------------------------------------------------------------------
# build_ansible()
#
# Description: the pinned uv-managed Python/Ansible validation environment.
#   Builds on PYDEX_IMG so ansible runs against the same CPython ${PYVER} the
#   agent's other tooling uses, not Debian's system python3 -- the point of
#   moving ansible off the apt list in build_devtools.
#   Installs ansible-core INTO the pydex python (uv pip install --system, so
#   the interpreter `python3` resolves to can import it) and ansible-lint as a
#   uv tool env (it needs black, ruamel.yaml and the rest of that closure),
#   then bakes the Galaxy collections (ansible.posix, community.general) into
#   the payload so validation works offline at runtime. Both are named
#   directly rather than pulled in as a dependency of the community `ansible`
#   package, which carries only the ansible-community stub.
#   Staged at /ansible-layer so compose_server can cherry-pick it the same way
#   it does for the mcp layer: /ansible-layer/home/opencode for the tool env and
#   the collections, /ansible-layer/opt for ansible-core's site-packages and
#   the CLI scripts. Unlike mcp, the /opt half IS the whole site-packages --
#   ansible-core and its closure are not in pydex, so there is nothing to
#   narrow against -- which is why compose's drift guard only checks that the
#   ansible CLIs for this PYVER are present.
# Args:
#   None
# Globals:
#   PYDEX_IMG, UVBIN_IMG (string): base images (uv is not in pydex)
#   ANSIBLE_CORE_VERSION, ANSIBLE_LINT_VERSION (string): pinned PyPI versions
#   ANSIBLE_POSIX_VERSION, ANSIBLE_COMMUNITY_GENERAL_VERSION (string): pinned
#     Galaxy collection versions
#   CACHE (string): host build cache, used to keep the Galaxy tarballs
# Outputs:
#   Commits ${ANSIBLE_IMG} with /ansible-layer staged
# ---------------------------------------------------------------------------
build_ansible() {
  run_container_init
  local container uv_container
  container=$(buildah from "${PYDEX_IMG}")
  LC="$container"
  uv_container=$(buildah from "${UVBIN_IMG}")
  LSC="$uv_container"
  buildah copy --from="$uv_container" "$container" /uv /uvx /bin/
  buildah rm "$uv_container"
  buildah config --env HOME=/home/opencode "$container"
  buildah config --env UV_TOOL_DIR=/home/opencode/.local/share/uv/tools "$container"
  buildah config --env UV_TOOL_BIN_DIR=/home/opencode/.local/bin "$container"
  buildah config --env UV_PYTHON="/opt/python-${PYVER}/bin/python3" "$container"
  # Both runs below are root, for the same two reasons as build_mcp's: a bind
  # mount is not userns-rewritten, so the host cache (owned by the invoking
  # uid) appears inside the container as uid 0 and only root can write it; and
  # the parent layer is shared through the registry and built by root runs, so
  # $HOME can carry root-owned state a non-root uid cannot write past. Galaxy
  # is the one step that reaches a non-PyPI index and the one step that writes
  # the host cache, so it keeps its own run and the volume stays on that run
  # only -- the install run does not mount it.
  # The payload is chowned to the image's own `opencode` user (by NAME, so it
  # follows the image's uid rather than the baking host's HOST_UID) before it
  # is staged, so the layer is uid-owned on its own; compose_server chowns
  # /home/opencode again after the merge, so neither copy depends on the other.
  # ANSIBLE_GALAXY_CACHE_DIR keeps the tarballs on the host cache (the supported
  # knob; `collection install` has no --download-path, that flag is on
  # `download`). build_base sets no PATH, so the bin dir beside the pydex
  # python is not on it either -- call ansible-galaxy by absolute path rather
  # than adding a PATH.
  # The version pins come in as $1/$2/$3 rather than being interpolated, so
  # the install run's body can stay single-quoted (like build_mcp) and keep its
  # comments free of quoting games.
  buildah run "$container" -- bash -ec '
    set -e
    # ansible-core goes into the pydex python ITSELF, not into a uv tool env.
    # A tool env is invisible to the interpreter that `python3` resolves to, so
    # `python3 -c "import ansible"`, the ad-hoc interpreter work and the LSP all
    # come up empty against it -- and ansible-core drags in Jinja2 and PyYAML, so
    # those are empty too. uv, not pip, because UV_PYTHON pins the target and
    # uv does not re-resolve an interpreter the way a bare `pip` can; --system
    # is what lets it write to a non-venv interpreter, and that interpreter
    # carries no PEP 668 marker, so nothing needs --break-system-packages.
    # Installing here rather than alongside the tool env is also the cheaper
    # half of the choice: the ten CLIs land in the bin dir beside the pydex
    # python, which is first on PATH, so there is no second copy to link into
    # .local/bin.
    uv pip install --system --python "$UV_PYTHON" \
      "ansible-core==$1"
    # ansible-lint keeps its own tool env: it needs black, ruamel.yaml and the
    # rest of its closure, and `uv tool install` is the only thing here that
    # resolves that. It also carries its own ansible-core, which is the second
    # and last copy -- the version assertion below has to cover it.
    uv tool install \
      "ansible-lint==$2"
    # UV_PYTHON pins the lint env to the pydex interpreter. Assert it rather
    # than trust it: a uv or venv change that let a managed interpreter in
    # would otherwise surface much later as the agent linting against a python
    # other than $3, with nothing in the image to explain it.
    # chr(46) is a dot, so the -c code carries no quotes of its own and this
    # body can stay single-quoted.
    got=$("$UV_TOOL_DIR/ansible-lint/bin/python" -c "import sys; print(*sys.version_info[:2], sep=chr(46))")
    [ "$got" = "$3" ] || { echo "tool venv ansible-lint is on python $got, not $3" >&2; exit 1; }
    # The agent imports ansible from the PATH python3, so prove the image can
    # do that before it ships -- a wrong install target would otherwise surface
    # as an unresolved import in the agent, with nothing in the build to explain
    # it. The decoy directory is the point. Playbook checkouts are full of
    # `ansible/` dirs, cwd is first on sys.path, and a directory with no
    # __init__.py is a valid NAMESPACE package: a bare `import ansible` against
    # one of those exits 0 and prints a __path__, so a test that only imported
    # ansible would pass against a tree with nothing installed. Importing
    # ansible.parsing.splitter is what gives it teeth -- no playbook layout has
    # that submodule -- and the sibling jinja2/yaml imports fail the same way.
    # $UV_PYTHON is the interpreter PATH resolves to at runtime; the -c code
    # takes its argument from argv so this body needs no quoting.
    mkdir -p /tmp/ansible-import-check/ansible/tasks
    cd /tmp/ansible-import-check
    "$UV_PYTHON" -c "import sys, ansible, jinja2, yaml; from ansible.parsing.splitter import split_args; print(ansible.__version__, jinja2.__version__, yaml.__version__, split_args(sys.argv[1]))" "a b  c"
    cd /
    rm -rf /home/opencode/.cache
  ' buildah-ansible "${ANSIBLE_CORE_VERSION}" "${ANSIBLE_LINT_VERSION}" "${PYVER%.*}"
  buildah run --volume "${CACHE}:/mnt/host_cache" "$container" -- bash -ec "
    set -e
    export ANSIBLE_GALAXY_CACHE_DIR=/mnt/host_cache/ansible_galaxy
    mkdir -p \"\$ANSIBLE_GALAXY_CACHE_DIR\"
    # -p is --collections-path here. ANSIBLE_COLLECTIONS_PATH is set in
    # compose_server so the runtime resolves this same path. The binary sits
    # beside the pydex python, not in .local/bin -- see the install run.
    /opt/python-${PYVER}/bin/ansible-galaxy collection install \
      -p /home/opencode/.ansible/collections \
      'ansible.posix:${ANSIBLE_POSIX_VERSION}' \
      'community.general:${ANSIBLE_COMMUNITY_GENERAL_VERSION}'
  "
  buildah run "$container" -- bash -ec "
    set -e
    mkdir -p /ansible-layer/home/opencode
    # ansible-core is installed into the pydex python, so its two writable trees
    # have to travel with the payload: site-packages for the imports, bin for
    # the ten CLI scripts. The finals already carry an identical /opt from
    # pydex, so compose_server merges this over the top rather than replacing
    # it -- staging the whole interpreter instead would triple the layer.
    # Left root-owned on purpose, matching the /opt pydex already put there; the
    # chown below is for the /home/opencode payload only.
    # ONLY the ansible CLIs are staged out of bin, never bin/ wholesale: the
    # latter also drags python3.15, pip and the interpreter's other scripts into
    # every final, which is how a layer tagged for one PYVER could leave a
    # foreign python (with no stdlib) in an image whose pydex had moved on. The
    # pydex merge already supplies the interpreter itself.
    mkdir -p /ansible-layer/opt/python-${PYVER}/lib/python${PYVER%.*} \
      /ansible-layer/opt/python-${PYVER}/bin
    cp -a /opt/python-${PYVER}/lib/python${PYVER%.*}/site-packages /ansible-layer/opt/python-${PYVER}/lib/python${PYVER%.*}/
    cp -a /opt/python-${PYVER}/bin/ansible* /ansible-layer/opt/python-${PYVER}/bin/
    # cp -a preserves ownership, so the staged payload is only uid-owned if it
    # is chowned first -- including .ansible, which the root Galaxy run above
    # created after the install run already finished.
    chown -R opencode: /home/opencode/.local /home/opencode/.ansible
    cp -a /home/opencode/.local /ansible-layer/home/opencode/
    cp -a /home/opencode/.ansible /ansible-layer/home/opencode/
  "
  buildah commit --rm "$container" "${ANSIBLE_IMG}"
}

# ---------------------------------------------------------------------------
# merge_payload(<container>, <layer_image>, <source_rootfs_path>, <target_rootfs_path>)
#
# Description: layers a subtree from a committed layer image into a working
#   container using cp -a semantics, preserving ownership/permissions.
#   Both rootfs trees are buildah-mounted to the host, the payload is copied
#   root-first (a trailing '/' on <target_rootfs_path> means "into that dir").
#   A trailing "/." on <source_rootfs_path> requests CONTENTS-merge into an
#   existing target directory (cp -a of a <dir>/ onto an existing <dir>/
#   nests a subdirectory instead of merging the entries).
# Args:
#   $1  container (string): working container to receive the files
#   $2  layer_image (string): image the payload comes from
#   $3  source_rootfs_path (string): path inside <layer_image> rootfs
#   $4  target_rootfs_path (string): destination path inside <container> rootfs
# Outputs:
#   None directly; the <container> filesystem is modified and the temporary
#   source container is removed
# ---------------------------------------------------------------------------
merge_payload() {
  local container="$1" layer_image="$2" source_rootfs_path="$3" target_rootfs_path="$4"
  local source_container source_rootfs target_rootfs
  source_container=$(buildah from "$layer_image")
  LSC="$source_container"
  source_rootfs=$(buildah mount "$source_container")
  target_rootfs=$(buildah mount "$container")
  mkdir -p "$(dirname "${target_rootfs}${target_rootfs_path}")"
  cp -a "${source_rootfs}${source_rootfs_path}" "${target_rootfs}${target_rootfs_path}"
  buildah umount "$container"
  buildah umount "$source_container"
  buildah rm "$source_container"
}

# ---------------------------------------------------------------------------
# latest_alias(<layer_image>)
#
# Description: points the layer's :latest tag at the version-bound image that
#   was just committed, and remembers the pair for the push in ensure(). The
#   payload layers (pydex/mcp/ansible/pgassets) are tagged by the interpreter or
#   upstream version they were built against -- that is what stops a PYVER bump
#   from reusing a foreign-python layer -- but a bare `pydex:3.15.3` is awkward
#   to name by hand. :latest is a MUTABLE alias to whichever is current, never
#   a substitute for the version tag: compose still pins the version, and a
#   stale :latest cannot make it merge the wrong tree.
# Args:
#   $1  layer_image (string): version-bound image just committed
# Returns:
#   0 when a :latest alias was tagged, 1 when the layer is already on :latest
# Outputs:
#   buildah tag <repo>:<version> <repo>:latest
# ---------------------------------------------------------------------------
latest_alias() {
  local layer="$1" alias
  case "$layer" in
  *:*) alias="${layer%:*}:latest" ;;
  *) return 1 ;;
  esac
  # A layer already on :latest is not version-bound; nothing to alias.
  [ "$alias" = "$layer" ] && return 1
  buildah tag "$layer" "$alias"
}

# ---------------------------------------------------------------------------
# require_payload(<layer_image>, <payload_path>...)
#
# Description: asserts that a version-bound layer image carries the payload
#   paths compose is about to merge, and names the cause and the fix when it
#   does not. ensure() reuses any locally present image by tag and
#   opencode-clean deliberately keeps the layer catalog, so a layer built
#   against a different python (or against an intermediate revision of this
#   script) can survive a PYVER bump with a tag that still looks correct. Its
#   payload then sits under a /opt/python-* the finals never resolve to, and
#   the only symptom is the flow failing later with a bare "command not found".
#   Checking here costs one throwaway container per layer and says why.
# Args:
#   $1  layer_image (string): image that must carry the payload
#   $2.. payload_paths (string): rootfs paths that must exist in it
# Globals:
#   PYVER (string): the python this build expects, named in the message
# Returns:
#   Exits 1 after printing the remediation when any path is missing
# ---------------------------------------------------------------------------
require_payload() {
  local image="$1" path missing="" container rootfs
  shift
  container=$(buildah from "$image")
  LC="$container"
  rootfs=$(buildah mount "$container")
  for path in "$@"; do
    [ -e "${rootfs}${path}" ] || missing="${missing} ${path}"
  done
  buildah umount "$container" >/dev/null 2>&1 || true
  buildah rm "$container" >/dev/null 2>&1 || true
  if [ -n "$missing" ]; then
    error "Layer ${image} is missing:${missing}"
    error "It was built for a different python (this build wants ${PYVER})."
    error "Purge the stale layer and rebuild the catalog:"
    error "  podman rmi ${image} && just opencode-layers"
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# compose_server(<stack>, <src>, <tail>)
#
# Description: assembles the opencode-server image by picking layers per
#   the variant. Every variant builds FROM pydex (so the image has exactly one
#   python, and its bin dir is the PATH prefix); full additionally picks
#   pgassets and rusttools. Both merge ocbin, uvbin, gobin, mcp, ansible and
#   devtools, bake the opencode.json (lean_ctx only for full), normalise
#   /home/opencode ownership (chown HOST_UID:0, then chmod g=u), run the final
#   payload + MCP handshake smokes, and set
#   user/workdir/entrypoint before committing. tail controls the local tag:
#   empty -> latest + <version>, otherwise a distinct <tail> + <tail>-<version>.
# Args:
#   $1  stack (string): "full" or "basic"
#   $2  src (string): "source" or "binary"
#   $3  tail (string): "" (default variant) or a suffix like "basic",
#       "full-binary", "basic-binary"
# Globals:
#   PYVER (string): /opt/python-<PYVER>, the image's only python and PATH prefix
#   SERVER_IMG (string): namespace of the committed image
#   LATEST_VERSION (string): version tag suffix
#   STAGE (string): scratch dir holding the stripped -basic config
# Outputs:
#   Commits ${SERVER_IMG}:latest (or :<tail>) + version tag; prints ok
# ---------------------------------------------------------------------------
compose_server() {
  run_container_init
  local stack="$1" src="$2" tail="$3" container ocbin_image python_path_prefix config_source
  config_source="${REPO_ROOT}/build/opencode/config/${OPENCODE_API:-v2}/opencode.jsonc"
  if [ ! -f "${config_source}" ]; then
    error "No opencode config for API generation '${OPENCODE_API:-v2}': ${config_source}"
    exit 1
  fi
  # Both stacks build FROM pydex now, so there is exactly one Python in the
  # image and it is pydex ${PYVER}. Debian's python3 still ships in the base
  # layer (build_pydex needs it to bootstrap the sigstore venv) but nothing
  # at runtime resolves to it: python_path_prefix puts /opt/python-${PYVER}/bin
  # ahead of /usr/bin, and /usr/local/bin/python3 is a symlink to the same.
  container=$(buildah from "${PYDEX_IMG}")
  LC="$container"
  python_path_prefix="/opt/python-${PYVER}/bin:"
  ocbin_image=$(ocbin_for "$src")

  merge_payload "$container" "$ocbin_image" /usr/local/bin/opencode /usr/local/bin/opencode
  merge_payload "$container" "${UVBIN_IMG}" /uv /bin/uv
  merge_payload "$container" "${UVBIN_IMG}" /uvx /bin/uvx
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/yq /usr/local/bin/yq
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/gomplate /usr/local/bin/gomplate
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/hadolint /usr/local/bin/hadolint
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/age /usr/local/bin/age
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/age-keygen /usr/local/bin/age-keygen
  # The plugin binary is NOT optional to the pair: age resolves it by name on
  # PATH at call time, so an image carrying only `age` would fail every
  # `age -j batchpass` (and every AGE_PASSPHRASE= script) with "plugin not
  # found" rather than anything a version check could catch.
  merge_payload "$container" "${GOBIN_IMG}" /usr/local/bin/age-plugin-batchpass /usr/local/bin/age-plugin-batchpass
  # mcp carries two payloads: the uv/npm tool tree in /home, and its
  # python-bound half (bin/ruff, bin/ty and their two packages). Guard the
  # layer once, before either merge, so a stale one is named rather than
  # discovered by the smoke test at the end.
  require_payload "${MCP_IMG}" "/mcp-layer/opt/python-${PYVER}/bin/ruff"
  merge_payload "$container" "${MCP_IMG}" /home/opencode/.local /home/opencode/
  # Both stacks carry pydex, so contents-merging that subtree over the
  # identical /opt/python-${PYVER} adds the CLIs and nothing else (basic merges
  # mcp too, just not pgassets/rusttools). Merge the python-${PYVER} subtree
  # rather than /mcp-layer/opt/. so /opt itself keeps pydex's mode and a layer
  # built for a different PYVER cannot land a second tree beside it.
  merge_payload "$container" "${MCP_IMG}" "/mcp-layer/opt/python-${PYVER}/." "/opt/python-${PYVER}/"
  # ansible payload: the tool env and collections in /home, plus ansible-core's
  # trees in /opt. This one IS additive -- ansible-core, Jinja2, PyYAML and the
  # rest of its closure are not in pydex, so unlike mcp it has to merge its
  # whole site-packages. Contents-merge for the same reason the devtools
  # merges use "/.".
  require_payload "${ANSIBLE_IMG}" "/ansible-layer/opt/python-${PYVER}/bin/ansible-playbook"
  merge_payload "$container" "${ANSIBLE_IMG}" /ansible-layer/home/opencode/.local /home/opencode/
  merge_payload "$container" "${ANSIBLE_IMG}" /ansible-layer/home/opencode/.ansible /home/opencode/
  merge_payload "$container" "${ANSIBLE_IMG}" /ansible-layer/opt/. /opt
  # devtools: apt installs into the layer's own rootfs, so these merge straight
  # from the image. The "/." contents-merge spelling is still required -- the
  # target /usr,/etc,/var all exist, and plain cp -a of a <dir>/ onto an
  # existing <dir>/ would nest usr/ inside usr/.
  merge_payload "$container" "${DEVTOOLS_IMG}" /usr/. /usr/
  merge_payload "$container" "${DEVTOOLS_IMG}" /etc/. /etc/
  merge_payload "$container" "${DEVTOOLS_IMG}" /var/. /var/
  if [ "${stack}" = full ]; then
    merge_payload "$container" "${PGA_IMG}" /pg-layer/usr/lib/postgresql /usr/lib/postgresql
    merge_payload "$container" "${PGA_IMG}" /pg-layer/usr/share/postgresql /usr/share/postgresql
    merge_payload "$container" "${PGA_IMG}" /pg-layer/usr/lib/x86_64-linux-gnu/. /usr/lib/x86_64-linux-gnu/
    merge_payload "$container" "${RUST_IMG}" /usr/local/bin/lean-ctx /usr/local/bin/lean-ctx
  fi

  buildah config --env HOME=/home/opencode "$container"
  buildah config --env NPM_CONFIG_PREFIX=/home/opencode/.local "$container"
  buildah config --env UV_TOOL_DIR=/home/opencode/.local/share/uv/tools "$container"
  buildah config --env UV_TOOL_BIN_DIR=/home/opencode/.local/bin "$container"
  # /usr/sbin is in the list because dnscrypt-proxy lives there and the agent
  # reaches it by name; the rest is Debian's default order, so nothing shadows
  # differently than it would on a stock box.
  buildah config --env PATH="${python_path_prefix}/home/opencode/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "$container"
  # baked in the ansible layer, but named explicitly so a playbook run does not
  # depend on $HOME/.ansible defaulting the way the image user expects
  buildah config --env ANSIBLE_COLLECTIONS_PATH=/home/opencode/.ansible/collections "$container"
  buildah config --env ANSIBLE_HOME=/home/opencode/.ansible "$container"

  # the api config is the full-stack config; basic drops the lean_ctx entry.
  # v1 keeps it at mcp.lean_ctx, v2's native shape nests it at
  # mcp.servers.lean_ctx -- delete both so the basic stack cannot silently
  # start shipping lean_ctx when the v2 config is rewritten in its own shape.
  if [ "${stack}" = full ]; then
    buildah copy "$container" "${config_source}" /home/opencode/.config/opencode/opencode.json
  else
    jq 'del(.mcp.lean_ctx) | (if .mcp.servers then del(.mcp.servers.lean_ctx) else . end)' \
      "${config_source}" >"${STAGE}/opencode-basic.json"
    buildah copy "$container" "${STAGE}/opencode-basic.json" /home/opencode/.config/opencode/opencode.json
  fi
  buildah run "$container" -- bash -ec "
    mkdir -p /home/opencode/.local/share/opencode /home/opencode/.local/state/opencode \
      /home/opencode/.cache/opencode /home/opencode/.cache/tmp \
      /home/opencode/.config/opencode /home/opencode/.npm
    chown -R ${HOST_UID}:0 /home/opencode
    chmod -R g=u /home/opencode
    # uid-agnostic runtime state: the fortress may run the container with
    # --userns keep-id + --user <invoking-host-uid>, which differs from the
    # bake-time HOST_UID on other hosts (e.g. 60139 on a systemd-homed box).
    # Traverse/exec for every identity across home, plus world-write on the
    # mutable XDG/workspace dirs so any identity can create state; binary
    # execute bits under .local are preserved (X only adds x to dirs).
    chmod -R o+X /home/opencode
    chmod -R o+rwX /home/opencode/.local/share/opencode /home/opencode/.local/state/opencode \
      /home/opencode/.cache/opencode /home/opencode/.cache/tmp \
      /home/opencode/.config/opencode /home/opencode/workspace \
      /home/opencode/.npm
    # The home itself stays writable for any identity: a tool falling back to a
    # dot-dir in HOME (code-index-mcp's ~/.code_indexer) must not hit EACCES
    # because the seat's uid differs from the one this image was baked as.
    chmod o+rwx /home/opencode
    # ...and the XDG roots themselves must be writable, not just their
    # children: .local/.config/.cache land root-owned from the layer merges
    # and MCP servers (lean-ctx among them) mkdir their OWN state dir under
    # .local/share on first run, which is EACCES without this.
    chmod o+rwx /home/opencode/.local /home/opencode/.local/share \
      /home/opencode/.config /home/opencode/.cache
    # The interpreter tree is merged from root-owned layers and cp -a preserves
    # their modes, while the runtime user is whatever the fortress maps in.
    # Pin the invariant the smoke below relies on: every identity can read and
    # execute the one python, whatever umask built the layer it came from.
    chmod -R a+rX \"/opt/python-${PYVER}\"
  "
  # Final-image smoke. Two things can only be proven here, not in the layers:
  # every uv tool venv's base interpreter is the pydex tree this image actually
  # carries (the venv hardcodes /opt/python-<PYVER> from bake time), and the
  # /opt payloads merged over pydex are readable by the runtime user. A layer
  # that outlived a PYVER bump used to ship silently -- the venv's python
  # existed (the stale layer's bin copy) but its stdlib did not, so every MCP
  # server exited with "ModuleNotFoundError: No module named 'encodings'" at
  # runtime. Assert it at compose time instead.
  buildah run --user opencode "$container" -- bash -ec '
    set -e
    for v in "$UV_TOOL_DIR"/*/; do
      "$v/bin/python" -c "import sys, encodings; assert sys.base_prefix == sys.argv[1], (sys.prefix, sys.base_prefix)" "/opt/python-$1"
    done
    python3 -c "import ansible, jinja2, yaml"
    # Both halves of the mcp payload: the imports prove site-packages, and
    # python3 -m ruff proves the binary is where the package looks for it
    # (ruff._find_ruff resolves sysconfig scripts, i.e. the same bin dir).
    python3 -c "import ruff, ty"
    python3 -m ruff --version >/dev/null
    ruff --version
    ty --version
  ' check-mcp-payload "${PYVER}"
  # MCP handshake smoke. The baked config is a contract with each server's
  # protocol era, and a disagreement is otherwise invisible until the seat
  # starts: semble 0.9.0 answers only the 2026-07-28 envelope, so OpenCode 2.5.1
  # on `auto` probed, lost the slow reply, fell back to an initialize the server
  # refuses, and the seat shipped with no semble tools. apps/opencode/mcp-smoke.py
  # verifies every local entry in this image's own config (v2 requires an
  # explicit protocol so the probe path is never taken; v1 verifies the
  # initialize handshake) and exercises tools/list. It runs as root with a
  # scratch HOME under /tmp and kills each server after the handshake, so no
  # model cache or root-owned state lands in /home/opencode.
  buildah copy "$container" "${REPO_ROOT}/apps/opencode/mcp-smoke.py" /tmp/mcp-smoke.py
  buildah run "$container" -- python3 /tmp/mcp-smoke.py \
    /home/opencode/.config/opencode/opencode.json "${OPENCODE_API:-v2}"
  # Everything this run staged or spawned lands under /tmp, which is committed
  # into the image. Remove it all: a /tmp baked by THIS host's root is unusable
  # to a seat running under a different uid, and code-index-mcp would fall
  # through gettempdir() to ~/.code_indexer. mcp-smoke keeps its scratch TMPDIR
  # inside its own temp root, so this is belt-and-braces for older trees.
  buildah run "$container" -- rm -rf /tmp/mcp-smoke.py /tmp/mcp-smoke-* /tmp/code_indexer
  buildah config --user opencode "$container"
  buildah config --workingdir /home/opencode/workspace "$container"
  buildah config --entrypoint '["opencode"]' "$container"

  if [ -z "${tail}" ]; then
    buildah commit --rm "$container" "${SERVER_IMG}:latest"
    buildah tag "${SERVER_IMG}:latest" "${SERVER_IMG}:${LATEST_VERSION}"
  else
    buildah commit --rm "$container" "${SERVER_IMG}:${tail}"
    buildah tag "${SERVER_IMG}:${tail}" "${SERVER_IMG}:${tail}-${LATEST_VERSION}"
  fi
  ok " Server image ready: ${SERVER_IMG}:${tail:-latest}"
}

# ---------------------------------------------------------------------------
# compose_tui(<src>, <tail>)
#
# Description: assembles the slim attach-only opencode-tui image: tui-base +
#   the ocbin binary, xdg state dirs, and opencode as entrypoint.
#   The state-dir run below keeps --user opencode, unlike the payload installs
#   in build_mcp/build_ansible: build_tui_base creates and chowns those dirs
#   itself, so the mkdirs are no-ops and only the o+rwX widening matters, while
#   running it as root would leave the TUI's state dirs root-owned.
# Args:
#   $1  src (string): "source" or "binary"
#   $2  tail (string): "" (default variant) or a suffix for variant-distinct
#       tags like "basic"/"full-binary"/"basic-binary"
# Globals:
#   TUI_IMG (string): namespace of the committed image
#   LATEST_VERSION (string): version tag suffix
# Outputs:
#   Commits ${TUI_IMG}:latest (or :<tail>) + version tag
# ---------------------------------------------------------------------------
compose_tui() {
  run_container_init
  local src="$1" tail="$2" container ocbin_image
  container=$(buildah from "${TUI_BASE_IMG}")
  LC="$container"
  ocbin_image=$(ocbin_for "$src")
  merge_payload "$container" "$ocbin_image" /usr/local/bin/opencode /usr/local/bin/opencode

  buildah config --env HOME=/home/opencode "$container"
  buildah config --env PATH=/usr/local/bin:/usr/bin:/bin "$container"
  buildah run --user opencode "$container" -- bash -ec '
    mkdir -p /home/opencode/workspace /home/opencode/.cache/opencode \
      /home/opencode/.local/share/opencode /home/opencode/.local/state/opencode \
      /home/opencode/.config/opencode /home/opencode/.npm
    chmod -R o+X /home/opencode
    chmod -R o+rwX /home/opencode/workspace /home/opencode/.cache/opencode \
      /home/opencode/.local/share/opencode /home/opencode/.local/state/opencode \
      /home/opencode/.config/opencode /home/opencode/.npm
    chmod o+rwx /home/opencode/.local /home/opencode/.local/share \
      /home/opencode/.config /home/opencode/.cache
  '
  buildah config --user opencode "$container"
  buildah config --workingdir /home/opencode/workspace "$container"
  buildah config --entrypoint '["opencode"]' "$container"

  if [ -z "${tail}" ]; then
    buildah commit --rm "$container" "${TUI_IMG}:latest"
    buildah tag "${TUI_IMG}:latest" "${TUI_IMG}:${LATEST_VERSION}"
  else
    buildah commit --rm "$container" "${TUI_IMG}:${tail}"
    buildah tag "${TUI_IMG}:${tail}" "${TUI_IMG}:${tail}-${LATEST_VERSION}"
  fi
  ok " TUI image ready: ${TUI_IMG}:${tail:-latest}"
}

# ---------------------------------------------------------------------------
# ensure_all_layers(<stack>, <src>)
#
# Description: orders ensure() over every layer a variant needs. Everything
#   except rusttools and pgassets is shared by both stacks; those two only build
#   when the stack is full, which is now the whole full/basic difference.
#   pydex is shared because it is the image's only Python and mcp + ansible
#   both pin to it.
# Args:
#   $1  stack (string): "full" or "basic"
#   $2  src (string): "source" or "binary"
# Outputs:
#   Side effect of ensure(): each required layer image present locally/pushed
# ---------------------------------------------------------------------------
ensure_all_layers() {
  local stack="$1" src="$2"
  # One cleanup trap for the whole run. ensure() calls build_<layer>() functions
  # that each arm run_container_init for their own container; this outer trap
  # covers a failure between layers (a push, say) that leaves no container of
  # its own.
  run_container_init
  ensure base "${BASE_IMG}"
  ensure tui_base "${TUI_BASE_IMG}"
  ensure uvbin "${UVBIN_IMG}"
  # pydex is shared, not full-only: it is the one Python the image is allowed to
  # use, and both mcp and ansible pin their venvs to it. Ordering matters --
  # pydex has to exist before the two layers that build FROM it.
  ensure pydex "${PYDEX_IMG}"
  ensure gobin "${GOBIN_IMG}"
  ensure mcp "${MCP_IMG}"
  ensure ansible "${ANSIBLE_IMG}"
  ensure devtools "${DEVTOOLS_IMG}"
  # Rune Web is only consumed by a v2 source build (buildAppArchive needs the
  # bundle); every other variant either has no v2 config or embeds the bundle
  # in its pinned binary already. Building it here keeps the ordering
  # explicit: build_ocbin_source mounts a bundle that the layers route has
  # already committed and published.
  if [ "${src}" = source ] && [ "${OPENCODE_API:-v2}" = v2 ]; then
    ensure rune_web_builder "${RUNE_BUILDER_IMG}"
    ensure rune_web "${RUNE_WEB_IMG}"
  fi
  if [ "${stack}" = full ]; then
    ensure rusttools "${RUST_IMG}"
    ensure pgassets "${PGA_IMG}"
  fi
  ensure "ocbin_${src}" "$(ocbin_for "$src")"
}

# ---------------------------------------------------------------------------
# usage()
#
# Description: prints the valid subcommands and variant env knobs.
# Outputs:
#   Usage text to stderr
# Returns:
#   Exits 2 (usage error)
# ---------------------------------------------------------------------------
usage() {
  echo "usage: buildah-build.sh <layers|server|tui|build>" >&2
  echo "         STACK=full|basic  SRC=source|binary  TAIL=full-binary|basic|basic-binary" >&2
  exit 2
}

# ---------------------------------------------------------------------------
# Dispatch
#   layers  - ensure all layer images for the variant (build what is missing,
#             re-push the cached ones too; PUSH_CACHED defaults on here)
#   server  - compose the opencode-server image only
#   tui     - compose the opencode-tui image only
#   build   - layers, then compose both finals (the publish path)
# ---------------------------------------------------------------------------
case "${1:-}" in
layers)
  # Default PUSH_CACHED on so the layer catalog always ends up in the
  # registry; opencode.sh sets PUSH_CACHED=0 for `opencode-layers local`.
  PUSH_CACHED="${PUSH_CACHED:-1}" ensure_all_layers "${STACK:-full}" "${SRC:-source}"
  ;;
server)
  compose_server "${STACK:-full}" "${SRC:-source}" "${TAIL:-}"
  ;;
tui)
  compose_tui "${SRC:-source}" "${TAIL:-}"
  ;;
build)
  ensure_all_layers "${STACK:-full}" "${SRC:-source}"
  compose_server "${STACK:-full}" "${SRC:-source}" "${TAIL:-}"
  compose_tui "${SRC:-source}" "${TAIL:-}"
  ;;
*)
  usage
  ;;
esac
