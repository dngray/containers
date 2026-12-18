#!/usr/bin/env python3
"""MCP handshake smoke for the baked opencode image.

Reads the baked opencode config and, for every local MCP server, proves the
server completes a handshake plus `tools/list` in the protocol era the config
declares. This is the build-time guard for the failure that motivated it:

  * `semble >= 0.7.3` depends on `mcp >= 2`, whose stdio server locks a
    connection's protocol era on its FIRST frame and then refuses `initialize`.
  * OpenCode 2.5.1's `auto` mode probes with `server/discover` first. semble's
    cold start is slow enough that the probe reply arrived after the client had
    stopped waiting, so the client logged "unknown message ID:
    server-discover-probe-1", fell back to a legacy `initialize` on that same
    now-modern connection, and the server refused it: the seat reported
    `mcp reconnect failed` and exposed no semble tools.

A probe whose timeout races a server's startup cannot be validated from a
build, so v2 forbids the probe path outright: every local server must name its
`protocol` (that is what OpenCode's docs recommend for servers known to speak
the 2026-07-28 revision or known to predate it). The declared era is then
exercised for real. v1 has only the initialize handshake, so it rejects a
`2026-07-28` declaration and verifies every server negotiates legacy.

Servers are spawned with a scratch HOME and TMPDIR under the system temp dir
because some of them (semble) start loading their embedding model at startup and
others (code-index-mcp) key their state off `tempfile.gettempdir()`; nothing
from the probe may land in the image. Stdlib only: the image's Python is the
pydex interpreter and this check must not depend on an MCP SDK being importable.
"""

import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

MODERN = "2026-07-28"
HANDSHAKE = "2025-11-25"
META_VERSION = "io.modelcontextprotocol/protocolVersion"
META_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
META_INFO = "io.modelcontextprotocol/clientInfo"
CLIENT = {"name": "opencode-build-smoke", "version": "0"}
REQUEST_TIMEOUT = 60.0
EXIT_GRACE = 5.0


class SmokeFailure(Exception):
    pass


class Server:
    """One spawned MCP server plus line-framed JSON-RPC I/O."""

    def __init__(self, name, entry, cwd):
        self.name = name
        self.entry = entry
        self.cwd = cwd
        self.proc = None
        self.lines = queue.Queue()

    def __enter__(self):
        env = dict(os.environ)
        env.update({str(k): str(v) for k, v in (self.entry.get("environment") or {}).items()})
        env.setdefault("HOME", os.environ.get("HOME", "/root"))
        cmd = self.entry["command"]
        try:
            self.proc = subprocess.Popen(
                cmd,
                cwd=self.cwd,
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
        except OSError as exc:
            raise SmokeFailure(f"could not spawn {cmd!r}: {exc}") from exc
        threading.Thread(target=self._pump, daemon=True).start()
        return self

    def _pump(self):
        for raw in self.proc.stdout:
            self.lines.put(raw)

    def __exit__(self, *exc_info):
        if self.proc and self.proc.poll() is None:
            for sig, wait in ((signal.SIGTERM, EXIT_GRACE), (signal.SIGKILL, 2.0)):
                try:
                    os.killpg(self.proc.pid, sig)
                except ProcessLookupError:
                    break
                try:
                    self.proc.wait(timeout=wait)
                    break
                except subprocess.TimeoutExpired:
                    continue
        return False

    def stderr_tail(self):
        try:
            data = self.proc.stderr.read() if self.proc.stderr else b""
        except Exception:
            data = b""
        text = data.decode("utf-8", "replace").strip()
        return text[-600:] if text else "(no stderr)"

    def send(self, message):
        payload = json.dumps(message, separators=(",", ":")).encode() + b"\n"
        try:
            self.proc.stdin.write(payload)
            self.proc.stdin.flush()
        except (BrokenPipeError, OSError):
            raise SmokeFailure(f"server closed stdin; stderr: {self.stderr_tail()}")

    def request(self, message, expect_id):
        self.send(message)
        while True:
            try:
                raw = self.lines.get(timeout=REQUEST_TIMEOUT)
            except queue.Empty:
                raise SmokeFailure(
                    f"no reply to {message['method']} within {REQUEST_TIMEOUT:.0f}s "
                    f"(process {'exited' if self.proc.poll() is not None else 'alive'}); "
                    f"stderr: {self.stderr_tail()}"
                )
            try:
                reply = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(reply, dict) or reply.get("id") != expect_id:
                continue
            if "error" in reply:
                error = reply["error"]
                detail = error.get("message") if isinstance(error, dict) else error
                raise SmokeFailure(f"{message['method']} rejected: {detail}")
            result = reply.get("result")
            if not isinstance(result, dict):
                raise SmokeFailure(f"{message['method']} returned no result object")
            return result


def envelope():
    return {
        "_meta": {
            META_VERSION: MODERN,
            META_CAPABILITIES: {},
            META_INFO: CLIENT,
        }
    }


def tools_count(result):
    tools = result.get("tools")
    if not isinstance(tools, list):
        raise SmokeFailure("tools/list returned no tools array")
    return len(tools)


def modern_tools(server):
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": envelope()}
    return tools_count(server.request(request, 1))


def legacy_tools(server):
    init = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": HANDSHAKE,
            "capabilities": {},
            "clientInfo": CLIENT,
        },
    }
    result = server.request(init, 1)
    negotiated = result.get("protocolVersion")
    if not isinstance(negotiated, str):
        raise SmokeFailure("initialize returned no protocolVersion")
    server.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    listing = server.request({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}, 2)
    return tools_count(listing), negotiated


def check(name, entry, generation, cwd):
    declared = entry.get("protocol", "auto")
    if declared not in ("auto", "legacy", MODERN):
        raise SmokeFailure(f"unknown protocol {declared!r}")

    if generation == "v1":
        if declared == MODERN:
            raise SmokeFailure(
                "v1 cannot speak the 2026-07-28 revision (its client only has the "
                "initialize handshake); drop `protocol` or set `legacy`"
            )
        with Server(name, entry, cwd) as server:
            count, negotiated = legacy_tools(server)
        return f"legacy ({negotiated}), {count} tools"

    if declared == "auto":
        raise SmokeFailure(
            "left on `auto`, which probes with server/discover first; OpenCode 2.5.1 "
            "can lose a slow server's probe reply and fall back to an initialize the "
            f'server refuses. Set "protocol": "{MODERN}" (server speaks the modern '
            'revision) or "protocol": "legacy" (server predates it).'
        )

    if declared == MODERN:
        with Server(name, entry, cwd) as server:
            try:
                count = modern_tools(server)
            except SmokeFailure as exc:
                raise SmokeFailure(
                    f"declared {MODERN} but the modern request failed ({exc}); "
                    'set "protocol": "legacy" if this server predates the revision'
                ) from exc
        return f"{MODERN}, {count} tools (declared)"

    with Server(name, entry, cwd) as server:
        try:
            count, negotiated = legacy_tools(server)
        except SmokeFailure as exc:
            raise SmokeFailure(
                f"declared legacy but the initialize handshake failed ({exc}); "
                f'set "protocol": "{MODERN}" if this server only speaks the modern revision'
            ) from exc
    return f"legacy ({negotiated}), {count} tools (declared)"


def main(argv):
    if len(argv) != 3 or argv[2] not in ("v1", "v2"):
        print(f"usage: {argv[0]} <opencode.json> <v1|v2>", file=sys.stderr)
        return 2
    config_path, generation = argv[1], argv[2]

    with open(config_path, encoding="utf-8") as handle:
        config = json.load(handle)
    mcp = config.get("mcp") or {}
    servers = mcp.get("servers")
    if not isinstance(servers, dict):
        # v1's shape puts server names directly under `mcp`.
        servers = {
            name: entry
            for name, entry in mcp.items()
            if isinstance(entry, dict) and "command" in entry
        }
    if not servers:
        print("mcp-smoke: no local MCP servers in config; nothing to check")
        return 0

    root = tempfile.mkdtemp(prefix="mcp-smoke-")
    cwd = os.path.join(root, "work")
    os.makedirs(cwd)
    # Point TMPDIR inside the scratch root before anything spawns. Without it a
    # server keying its state off gettempdir() -- code-index-mcp writes
    # <tmp>/code_indexer -- creates it in the image's own /tmp, which for this
    # build is the BUILD host's /tmp and is only removed by compose's cleanup
    # pass. Keeping it in the scratch root makes the removal structural.
    scratch_tmp = os.path.join(root, "tmp")
    os.makedirs(scratch_tmp)
    os.environ["HOME"] = root
    os.environ["TMPDIR"] = scratch_tmp
    os.environ["SEMBLE_CACHE_LOCATION"] = os.path.join(root, ".semble")
    failures = []
    try:
        for name in sorted(servers):
            entry = servers[name]
            if not isinstance(entry, dict) or entry.get("type") != "local":
                print(f"mcp-smoke: skip {name} (not a local server)")
                continue
            if entry.get("disabled"):
                print(f"mcp-smoke: skip {name} (disabled)")
                continue
            try:
                summary = check(name, entry, generation, cwd)
            except SmokeFailure as exc:
                failures.append(f"{name}: {exc}")
                print(f"mcp-smoke: FAIL {name}: {exc}")
            else:
                print(f"mcp-smoke: ok   {name}: {summary}")
    finally:
        shutil.rmtree(root, ignore_errors=True)

    if failures:
        print("mcp-smoke: MCP handshake check failed", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
