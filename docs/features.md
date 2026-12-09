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
   - **Scripting**: JavaScript (JavaScriptCore), hooks per URL pattern. Must cover multi-step flows such as 2FA, not just one-off edits:
     - `onRequest(req, ctx)` sees method, URL, path, query, headers (case-insensitive), body (`req.json()`). It may change the request and let it go on, or **return a response itself** (`{ status, headers, json | body }`) so the request never reaches the server.
     - `onResponse(req, res, ctx)` changes status, headers, body of the real response.
     - `ctx.state` — memory kept between requests per rule (e.g. "first PATCH already seen"), with a reset button in the app.
     - Helpers: `jwt.sign(payload, { alg })` (new token with any claims and a dummy signature), `jwt.edit(token, changes)` (keep a real token's header and signature, change only the payload claims), `jwt.decode(token)`. Apps don't hold the signing key, so they accept both; a backend that checks the signature rejects both, `base64`, `now()`, `uuid()`, `delay(ms)`.
     - Built-in editor, test on a captured request, `console.log` into the app's own log pane.
     - Example — turn a real response into a 2FA challenge: the backend answers the first `PATCH /profile` (no 2FA header) with `200`; `onResponse` replaces it with `401` + a JWT in the body; the retried `PATCH` with `X-2FA-Token` passes through and the real `200` reaches the app.
     - Example — fully mocked 2FA: first `PATCH /profile` gets `401` + a JWT in the body; a repeated `PATCH` with `X-2FA-Token` gets `200` (answered by the script, or forwarded with the header stripped).
   - **Map Remote**: URL pattern → another server (`prod → http://localhost:3000`). Scheme, host and port come from the destination; path and query are kept by default (the destination's path becomes a prefix); the Host header follows.
   - **Block List**: URL pattern → answer 403 (or another status) or drop the connection, without contacting the server.
   - **Order**: Block List, then Map Local, then scripts (in folder/rule order), then Map Remote. Block, Map Local and Map Remote match the URL the app sent.
   - **Share a folder** (owner request 2026-12-06): «Export…» writes one `<Folder>.snifferrules` file (a ZIP: `manifest.json`, `folder.json`, rule files and the bodies/scripts they use; no captured traffic). Opening it in Sniffer adds the folder; every rule arrives switched off with an «Imported» badge until the owner reviews it (patterns, destinations, script code). Re-importing a newer export of the same folder can replace the earlier import.
   - **Rules window** works like Proxyman's tools: quick filter by kind (Map Local / Map Remote / Block / Script), search, drag rules between folders, folder on/off checkbox.
   - **Create from traffic**: right-click a captured request → «Map Local…» / «Script…» prefills the pattern and the current response.
   - Rewritten requests are marked in the list (badge with the rule name).
9. **Local MCP server — an agent sets up rules for the owner** (owner request 2026-12-06).
   - A small stdio binary inside the app bundle (`Sniffer.app/Contents/MacOS/sniffer-mcp`), added to any MCP client (Claude Code: `claude mcp add sniffer -- <path>`; Codex, Gemini CLI, Cursor and others: see Settings → Agent). It talks to the running app over a local Unix socket in the app's container (owner-only permissions). Nothing listens on the network.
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

- **Android:** Certificate → Install Certificate on Android copies the root CA to an emulator or USB device with `adb` and opens its settings. The person confirms there (Android 11+ allows nothing else), adds a debug `networkSecurityConfig` to the app, and sets the device's proxy by hand.

## Later

- Real iPhone over Wi-Fi (proxy on the Mac's IP + profile with the root CA via local web page / QR).
- Breakpoints (pause and edit request/response by hand).
- Network conditions (slow 3G, offline, latency).
- HTTP/2, WebSocket frames, gRPC.
- Export/import HAR. Compare two requests.
- Replay / compose a request (like Postman-lite).

## Not planned

- Cloud sync, App Store build. (Sharing is file-based: `.snifferrules` archives or the rules folder in git.)
