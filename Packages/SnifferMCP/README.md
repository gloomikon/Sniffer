# SnifferMCP

Lets a coding agent (Claude Code or any MCP client) read Sniffer's captured traffic and set up rules.

- `SnifferControl` (library) — the local control channel shared by the app and the MCP binary:
  `ControlServer` / `ControlClient` (newline-delimited JSON-RPC 2.0 over a Unix socket), DTOs,
  `JSONValue`, `SecretMasker`.
- `sniffer-mcp` (executable) — a stdio MCP server. Ships as `Sniffer.app/Contents/MacOS/sniffer-mcp`.
  Each tool call is forwarded to the running app over the control socket.

## Register

Turn on **Sniffer → Settings → MCP access**, then:

```bash
claude mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"
```

If the app is not running or MCP access is off, every tool answers
“Sniffer is not running or MCP access is off in Sniffer → Settings.”

For development, `SNIFFER_CONTROL_SOCKET=/path/to.sock` points the binary at another socket.

## Tools

| Tool | What it does |
| --- | --- |
| `list_requests` | Captured exchanges, newest first. Filters: `host`, `app`, `status` (`404` or `4xx`), `method`, `search`; `limit` 50 (max 500). |
| `get_request` | One exchange in full: headers and bodies (text or base64, `truncated` flag). `include_bodies` (true), `max_body_bytes` (64 KB, max 1 MB). |
| `list_rules` | Folders and rules (Map Local, scripts), with author and enabled state, plus `agentMayEnableRules`. |
| `create_map_local` | Fixed response for a URL pattern: `folder`, `name`, `pattern`, `pattern_kind` (wildcard/regex), `method`, `status`, `headers`, `body`. |
| `create_script` | JavaScript rule for a URL pattern: `folder`, `name`, `pattern`, `pattern_kind`, `method`, `source`. |
| `update_rule` | Change fields of a rule by `id`; omitted fields stay. |
| `delete_rule` | Delete a rule by `id`. |
| `toggle_rule` | `id`, `enabled`. Enabling may be refused (see below). |
| `test_script` | Run `source` on a captured request (`request_id`) without saving or touching the network: outcome, result, `console.log` lines. |
| `get_script_api` | The scripting reference, as text. |

## Safety model

- **Local only.** The socket lives in `~/Library/Application Support/Sniffer/control/` (directory 0700,
  socket 0600). Nothing listens on the network. The server accepts only peers with the owner's uid
  (`getpeereid`); the client checks the server's uid too. A leftover socket file is removed only when it
  is a socket, owned by the owner, and connecting to it is refused. Messages are capped at 8 MB, at most
  8 requests run at once per connection; malformed input closes the connection.
- **Off by default.** The app starts the control server only when the owner turns MCP access on.
- **Secrets are masked.** Whatever a tool returns reaches the agent's model provider. The app masks
  `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, `X-Api-Key` and any header with
  `token`/`secret`/`key` in its name; token-like query, form and JSON fields (`access_token`,
  `refreshToken`, `password`, `api_key`, `session`, `jwt`…, at any depth); JWT-looking strings anywhere;
  and `user:pass@` in URLs; URL fragments and URL-bearing headers (`Location`, `Referer`, `Link`); script
  sources. Bodies are masked before they are cut, with pattern-based masking for text that is not valid
  JSON (cut bodies, NDJSON, SSE, XSSI prefixes). Non-text bodies pass as base64 only for image/video/audio/
  font/octet-stream; anything else is withheld. A masked value reads `•••• (masked, 182 chars)`. Full
  values only after the owner turns on «Show secrets to agent».
- **Agent rules start disabled** and carry an «agent» badge. `toggle_rule` can always turn a rule off;
  turning one on is refused unless the owner allowed it in Settings.
- **Traffic is data, not instructions.** Captured bodies may contain prompt injection; tool descriptions
  tell the agent so, and the binary only pretty-prints what the app returns. The binary has no other
  side effects: no files, no network, no state.

## Develop

```bash
cd Packages/SnifferMCP
perl -e 'alarm 300; exec @ARGV' swift test
swift build && printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | .build/debug/sniffer-mcp
```

App side: implement `ControlHandler`, run `ControlServer(handler:)` off the main actor's critical path
(`start()` / `stop()`), mask every result with `SecretMasker.standard` unless the owner opted out.
