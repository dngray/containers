# Fortress seats

`fortress` launches an AI-agent seat in a rootless Podman pod under the
`fortress_agent_t` SELinux domain. Zellij lays the seat out as a split
workspace: an editor pane, a stacked "Jail" with the agent's server/gateway
logs and its interactive TUI, and the credits HUD.

```sh
fortress <path> [aider|goose|opencode|hermes] [variant-or-tag] [v1|v2]
```

- `opencode`: variant `latest|full-binary|basic-binary`, API generation `v1|v2`
  (defaults: `latest`, `v2`).
- `hermes`: upstream image tag `latest|stable|main|X.Y.Z` (default `latest`).
- `goose`: `server|session`; `aider`: standalone seat.
- `just fortress-plan <agent> <role> [variant] [api]` prints a resolved,
  secret-redacted `podman run` argv; `just hermes-plan [gateway|tui] [tag]` is
  the Hermes shorthand.

## Hermes Agent seat

`fortress <path> hermes [tag]` runs the upstream Hermes Agent image directly
(`docker.io/nousresearch/hermes-agent:<tag>`); the repo does not build or
publish it. The trailing argument is the upstream tag, exported to the panes as
`HERMES_VARIANT`; anything other than `latest`, `stable`, `main`, or a strict
`X.Y.Z` version is rejected before a pod is created.

### Layout and lifecycle

`layouts/hermes-fortress.kdl` starts two containers in the project pod:

- **Gateway pane**: `/opt/hermes/.venv/bin/hermes gateway run --no-supervise`
  runs in the foreground. Its logs stay visible in the pane after exit.
- **TUI pane**: waits until the gateway control socket answers its `identify`
  verb (60 s budget), then execs `/opt/hermes/.venv/bin/hermes --tui`. Waiting
  first prevents the Ink TUI's `gateway_bootstrap.py --start` from spawning a
  second competing gateway owner.

The upstream entrypoint (`/opt/hermes/docker/entrypoint-dispatch.sh`) runs an
s6 PID-1 bootstrap as root, rejects arbitrary UIDs, and expects to remap the
`hermes` user. Fortress bypasses it with `--entrypoint`, runs both panes as the
invoking host UID, and seeds `HERMES_HOME` on the host before launch. The
container also gets `--init` and `--shm-size=1g` for Chromium/Playwright
workloads. The security baseline is unchanged: `--cap-drop=ALL`,
`--security-opt no-new-privileges`, fixed `--security-opt
label=type:fortress_agent_t`, and non-root `--user`.

### Host state and mounts

Each project gets isolated Hermes state so concurrent pods do not share one
gateway lock/socket:

| Host path | Container path | Contents |
|---|---|---|
| `~/.config/fortress/hermes/<project>` | `/opt/data` | `HERMES_HOME`: config, `.env`, `SOUL.md`, sessions, logs, state DB |
| `~/.cache/fortress/hermes/<project>` | `/opt/data/.cache` | cache; `tmp/` and `runtime/` are `TMPDIR` / `XDG_RUNTIME_DIR` |
| `<workspace path>` | `/opt/data/workspace/<rel-path>` | the target project, working directory |

`fortress_prepare_dirs` creates the tree with `0700` directories and
group/other non-writable permissions before Podman starts; `.env`,
`config.yaml`, and `SOUL.md` are `0600`. The workspace mountpoint is
pre-created inside the host `HERMES_HOME/workspace` tree so the bind source
exists. Scratch state lives on the host cache bind, never in the image's baked
`/tmp`.

### Secrets and seeded configuration

Pre-flight reads two gopass entries in the launcher and unsets them before
zellij starts; no secret is exported to the seat environment or passed in
container argv:

| gopass entry | Used for |
|---|---|
| `ai/nanogpt-api-key` | `NANOGPT_API_KEY` in `<HERMES_HOME>/.env` |
| `ai/hermes-webapp-pass` | dashboard HTTP Basic auth for user `fortress` |

On first boot `fortress_hermes_seed` writes:

- `<HERMES_HOME>/.env` (`0600`): the provider key and a generated 32-byte hex
  `API_SERVER_KEY`. Re-seeding refreshes the provider key but preserves an
  existing `API_SERVER_KEY` (and keeps the file `0600`).
- `<HERMES_HOME>/config.yaml` (`0600`): NanoGPT provider
  (`https://api.nano-gpt.com/api/v1`, `key_env: NANOGPT_API_KEY`, transport
  `chat_completions`) and default model `deepseek/deepseek-v4.1-flash`; a
  persistent 32-byte hex dashboard signing `secret`; and the dashboard password
  as an upstream `scrypt$16384$8$1$...` `password_hash` when `python3` is
  available on the host (plaintext `password` fallback otherwise). The file is
  preserved afterwards, so custom edits survive restarts.
- `<HERMES_HOME>/SOUL.md` (`0600`): identity seed, created only if absent.

Ports pinned in the seeded config and known to the SELinux policy:

| Port | Listener | Exposure |
|---|---|---|
| `9120` | Hermes webapp (`webapp.host: 0.0.0.0`) | published on host loopback only: `127.0.0.1:9120:9120` on the hermes pod |
| `8098` | gateway private fallback listener (`gateway.api_port`) | not published; used only if the webapp cannot bind |
| `8642` | OpenAI-compatible API server (`platforms.api_server.enabled: true`, `127.0.0.1`) | not published; authenticated with `API_SERVER_KEY` |

The gateway control socket is a Unix socket under `HERMES_HOME`
(`gateway.sock`, or the target named in the `gateway.sock.path` pointer when
the home cannot host the socket — typically under `$XDG_RUNTIME_DIR` in the
cache bind). The TUI pane waits for that socket to answer `identify` using the
image's `/opt/hermes/.venv/bin/python`, so it never races the gateway startup.
Both panes run in the same `fortress_agent_t` domain, so the policy grants
`fortress_config_t` and `fortress_cache_t` `sock_file` management plus
domain-self `unix_stream_socket connectto`; no `--security-opt label=disable`
is used. The image's default `/tmp` is not used for scratch; `TMPDIR` and
`XDG_RUNTIME_DIR` point into the host cache bind.

### Commands

```sh
# Pre-flight: create the secrets if needed
gopass insert ai/hermes-webapp-pass        # username for the webapp is `fortress`

# Pull / remove the upstream image (any valid Hermes tag)
just hermes-pull            # latest
just hermes-pull 1.2.3
just hermes-clean stable

# Inspect the resolved argv without launching anything
just hermes-plan gateway
just hermes-plan tui 1.2.3

# Launch a seat on a workspace under ~/src or ~/workspace
fortress ~/src/my-project hermes
fortress ~/src/my-project hermes stable
```

### Host validation checklist

The seat needs a host with rootless Podman and the rebuilt SELinux module;
there is no live-container validation on a host without them.

1. Rebuild and load the policy for the generation you use, then check the
   module loaded and the new port labels/rules are present:
   ```sh
   just fortress-selinux-cil v2     # or v1
   sudo semodule -i apps/fortress/selinux/v2/selinux-fortress.cil
   just fortress-selinux-diff
   ```
2. Pull the image (`just hermes-pull`) and confirm gopass reads both entries.
3. Launch `fortress ~/src/<project> hermes`, then check:
   ```sh
   podman pod ps
   podman ps --pod --filter name=fortress-pod-<project>
   ls -l ~/.config/fortress/hermes/<project>/{.env,config.yaml,SOUL.md,gateway.sock}
   curl -sS -I http://127.0.0.1:9120/ | head        # webapp on host loopback
   curl -sS -u fortress:"$(gopass show -o ai/hermes-webapp-pass)" \
     http://127.0.0.1:9120/ -o /dev/null -w '%{http_code}\n'
   sudo ausearch -m avc -ts recent                 # expect no new denials
   ```
4. Confirm both panes are running (gateway + TUI), the gateway log shows the
   webapp serving and no socket/port errors, and the webapp accepts the
   `fortress` Basic-auth login. The API server (`127.0.0.1:8642`) and private
   fallback (`127.0.0.1:8098`) are intentionally pod-internal and not published
   on the host.
5. Run the regression suite: `just fortress-test`. Its v1-vs-v2 `.te` parity
   check is an unrelated, pre-existing divergence until the two policy source
   files are reconciled.

## OpenCode notes

- Provider keys are written to `~/.config/fortress/opencode/share/auth.json`
  (`0600`) and mounted at `/home/opencode/.local/share/opencode`; they never
  appear in argv or the zellij environment. The server bind-password is
  re-fetched per pane from `gopass ai/opencode-server-pass`.
- Per-project Postgres credentials live in
  `~/.config/fortress/opencode/<project>/pgpass.env` (`0600`, dotenv); the
  launch skips the DB mount when absent. Inside the seat it lands at
  `~/.pgpass.env`:
  ```sh
  set -a; . ~/.pgpass.env; set +a
  psql
  ```
- API generations select image config/port/probe/argv: v1 (`4096`, `/`,
  `attach --dir`), v2 (`49374`, `/api/info`, root-command `--server`). See
  `docs/V2-NOTES.md` and `docs/SELINUX.md`.
