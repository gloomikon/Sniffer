# Sniffer — features (MVP agreed with the owner 2026-12-06)

For: the owner, an iOS developer, debugging own apps and backend.
Shape: one main window — sidebar (apps / domains), request list, detail pane (request / response). Menu-bar icon shows capture on/off.

## MVP

1. **Capture** — start/stop. Sources: iOS Simulator (all booted devices) and Mac apps via system proxy.
2. **HTTPS** — one-click setup: generate root CA, install into Mac Keychain (trust) and into booted simulators. Per-domain SSL proxying on/off (default: off for Apple domains).
3. **Request list** — method, status, host, path, size, duration, time. Live updating, fast with thousands of rows.
4. **Filter and search** — by app, domain, method, status, text in URL/body.
5. **Detail** — headers, query, cookies, body. JSON pretty-print + tree, images preview, raw view.
6. **Copy as cURL**, copy body, copy URL.
7. **Pin domains** — keep only `sprava`, `vercel.app`, `firebase` etc. on top.
8. **Rules (smart rewriting)** — the main reason the app exists; added to MVP by the owner 2026-12-06.
   - **Folders of rules**: rules live in folders (e.g. «Sprava — paywall states», «Coach — empty day»). A folder and each rule switch on/off with one toggle. Stored as plain files on disk (`~/Library/Application Support/Sniffer/Rules/<folder>/`: a JSON per rule + body files), so they can be edited by hand and kept in git.
   - **Map Local**: URL pattern (wildcard or regex, method optional) → answer from a local file: status, headers, body. The request never reaches the server. Body file opens in the default editor; edits apply live.
   - **Scripting**: JavaScript (JavaScriptCore) with `onRequest(req)` / `onResponse(req, res)` hooks per URL pattern: change URL, headers, query, JSON body, status; add delay. Built-in editor with sample request to test the script, `console.log` into the app's own log pane.
   - **Create from traffic**: right-click a captured request → «Map Local…» / «Script…» prefills the pattern and the current response.
   - Rewritten requests are marked in the list (badge with the rule name).
9. **Local MCP server — an agent sets up rules for the owner** (owner request 2026-12-06).
   - A small stdio binary inside the app bundle (`Sniffer.app/Contents/MacOS/sniffer-mcp`), added to Claude Code with `claude mcp add sniffer -- <path>`. It talks to the running app over a local Unix socket in the app's container (owner-only permissions). Nothing listens on the network.
   - Tools: `list_requests` (filter by host/app/status), `get_request` (one exchange), `list_rules`, `create_map_local`, `create_script`, `update_rule`, `toggle_rule` / `toggle_folder`, `test_script` (run a script on a captured request, return the result + log).
   - Example: “make Sprava think I have premium” → agent finds `/api/subscription`, writes a script rule in folder «Sprava — states», tests it on the last captured response, turns it on.
   - Safety: the agent's model provider sees whatever the tools return. `Authorization`, `Cookie`, `Set-Cookie` and token-like fields are masked by default; full values only after the owner flips «Show secrets to agent» in the app. Rules made by the agent get an «agent» badge and land switched off unless the owner allows auto-enable. The MCP switch is off by default; one toggle in Settings.

## Decisions (2026-12-06)

- **iOS Simulator is the primary target.** The simulator has no network stack of its own: its apps go through the Mac's system proxy. So the system proxy is the main capture path for both the simulator and Mac apps.
- **System proxy via a privileged helper** (root launch daemon installed from the app; no Apple signing needed): admin password once, then on/off without prompts. Previous proxy settings are saved and restored on stop, quit and next launch after a crash.
- **HTTPS in the simulator:** root CA goes into every booted simulator with `xcrun simctl keychain <udid> add-root-cert`, by explicit action, with an undo. Newly booted simulators are offered the same.
- **Source attribution:** each connection is mapped to its process (PID → executable path). Paths under `CoreSimulator/Devices/<udid>` show as «<device name> → <app>»; the rest as Mac apps.
- **Known limit:** apps with certificate pinning or their own network stack may bypass the proxy. Fix later via a Network Extension (transparent proxy).
- **Visual style:** owner left it to Claude; offer 2 directions in the design.

## Later

- Real iPhone over Wi-Fi (proxy on the Mac's IP + profile with the root CA via local web page / QR).
- Map Remote (redirect host, e.g. prod → localhost), breakpoints (pause and edit request/response by hand).
- Network conditions (slow 3G, offline, latency).
- HTTP/2, WebSocket frames, gRPC.
- Export/import HAR. Compare two requests.
- Replay / compose a request (like Postman-lite).

## Not planned

- Team sharing, cloud sync, App Store build.
