# Sniffer — features (draft, to agree with the owner)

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

## Later

- Real iPhone over Wi-Fi (proxy on the Mac's IP + profile with the root CA via local web page / QR).
- Map Local (answer from a file), Map Remote (redirect host), breakpoints (edit request/response before it goes on).
- Scripting (JS/Swift) to change traffic.
- Network conditions (slow 3G, offline, latency).
- HTTP/2, WebSocket frames, gRPC.
- Export/import HAR. Compare two requests.
- Replay / compose a request (like Postman-lite).

## Not planned

- Team sharing, cloud sync, App Store build.
