# Sniffer rules and scripting

Rules rewrite traffic as it passes through the proxy. Two kinds exist:

- **Map Local** — answer a request from a local file (status, headers, body). The request never reaches the server.
- **Script** — a JavaScript file with `onRequest` and/or `onResponse` hooks.

## Files on disk

```
~/Library/Application Support/Sniffer/Rules/
  sprava-paywall-states/          one directory per folder
    folder.json                   {"id", "name", "enabled", "order"}
    premium-user.rule.json        one rule
    premium-user.body.json        Map Local body (any name, referenced by "bodyFile")
    2fa-challenge.rule.json
    2fa-challenge.js              script (referenced by "script.file")
```

Rule files end in `.rule.json`, so body files can be `.json` too. JSON is written pretty-printed with sorted keys, so it diffs well in git. Files may be edited by hand: the app watches the directory and applies changes within a fraction of a second. A file that cannot be read is skipped and listed as a load error; it never stops other rules.

A Map Local rule:

```json
{
  "createdAt" : "2026-12-06T10:00:00Z",
  "createdBy" : "user",
  "enabled" : true,
  "id" : "6F1C2A8E-0B7D-4C55-9C1E-2B4A1D0F9E11",
  "kind" : "mapLocal",
  "mapLocal" : {
    "bodyFile" : "premium-user.body.json",
    "delayMs" : 300,
    "headers" : [ { "name" : "Content-Type", "value" : "application/json" } ],
    "status" : 200
  },
  "method" : "GET",
  "name" : "Premium user",
  "order" : 0,
  "pattern" : "api.sprava.app/v1/subscription",
  "patternKind" : "wildcard"
}
```

By hand, only `id`, `kind` and `pattern` are required; `headers` may also be an object (`{"Content-Type": "application/json"}`). A script rule has `"kind": "script"` and `"script": { "file": "name.js" }`. Body and script paths must stay inside the folder.

## Matching

- **Wildcard** (default): `*` matches any run of characters including `/`, `?` matches one character, `\` escapes the next one.
  - No scheme (`api.x.com/v1/*`) → matches http and https. With a scheme (`https://api.x.com/*`) → only that scheme.
  - No query → matches URLs with any query or none. A pattern has a query when a `?` is followed later by `=` (`api.x.com/search?q=*`); that `?` is the literal separator.
  - Scheme and host are case-insensitive, the path is not. Default ports (`:80`, `:443`) and the fragment are ignored. The whole URL must match.
- **Regex**: an `NSRegularExpression` searched in the full URL as sent (use `^` and `$` to anchor).
- **Method** (optional): case-insensitive; empty or `*` = any.

Order: folders by `order`, then rules by `order`. A disabled folder switches off all its rules. Rules are evaluated one after another against the request as rewritten so far:

- a script's `onRequest` runs; it may rewrite the request (evaluation continues) or return a response (evaluation stops);
- the first matching Map Local answers (evaluation stops); scripts after it do not run.

Every matching script that defines `onResponse` runs on the real response, in the same order.

## Script API

```js
function onRequest(req, ctx) { ... }        // optional
function onResponse(req, res, ctx) { ... }  // optional
```

Hooks are synchronous: `async` functions and promises are not supported.

### `req`

| | |
|---|---|
| `req.method` | `"GET"`, `"PATCH"`, … (mutable) |
| `req.url` | full URL (mutable — set it to change where the request goes) |
| `req.host`, `req.path` | read-only views of the URL (`path` is percent-encoded, e.g. `/v1/items`) |
| `req.query` | object of decoded query items (`{ a: "1" }`; repeated keys become arrays). Read-only: change `req.url` to change the query |
| `req.headers` | object with lowercase keys (mutable). Set a key to change or add a header, `delete` it to remove one, set an array for repeated lines. Duplicate incoming headers are joined with `", "` |
| `req.header(name)` | case-insensitive lookup, `null` if missing |
| `req.body` | body as a string (mutable). `null` when the body is not valid UTF-8 (binary); binary bodies pass through untouched unless the script assigns a string |
| `req.json()` | parsed body, or `null` |
| `req.setJSON(obj)` | `body = JSON.stringify(obj)`, and `content-type: application/json` if there is no content type |

Return nothing to forward the (possibly changed) request. Return a response object to answer without contacting the server:

```js
return { status: 401, headers: { "x-reason": "mock" }, json: { error: "nope" } };  // json → body + content-type
return { status: 200, body: "plain text" };
```

### `res` (in `onResponse`)

`res.status`, `res.headers`, `res.header(name)`, `res.body`, `res.json()`, `res.setJSON(obj)` — same rules as `req`. Change it in place, or return a new response object (`{ status, headers, json | body }`), which replaces the whole response.

### `ctx`

- `ctx.state` — a plain object kept between calls of this rule (e.g. “first PATCH already seen”). It survives edits of the script file and app-internal context restarts; the app's **Reset state** button clears it. It must be JSON-serializable (functions and class instances are dropped). State is in memory only: quitting the app clears it.
- `ctx.rule` — `{ id, name }`.

### Helpers

| | |
|---|---|
| `jwt.sign(payload, { alg: "HS256" })` | new token `header.payload.signature`. The signature is HMAC-SHA256 with a fixed, public dummy key (`alg: "none"` → empty signature). Apps that don't hold the key accept it; a backend that checks signatures rejects it |
| `jwt.edit(token, changes)` | keeps the token's header and signature bytes exactly, replaces only the payload: each key in `changes` is set, `null` deletes the claim |
| `jwt.decode(token)` | `{ header, payload, signature }` (no verification) |
| `base64.encode(s)` / `base64.decode(s)` | UTF-8 text ↔ base64. `decode` accepts both alphabets, with or without padding |
| `base64.encodeURL(s)` / `base64.decodeURL(s)` | URL-safe, no padding |
| `now()` | Unix time in seconds |
| `uuid()` | random UUID, lowercase |
| `delay(ms)` | delays this request / response by `ms` (summed if called twice; max 120 s). The delay is applied after the hook returns, it does not block the script |
| `console.log / info / warn / error(...)` | goes to the app's log pane, tagged with the rule name |

### Sandbox and limits

- Each script rule runs in its own JavaScriptCore context, on its own serial queue (never on the proxy's threads). Calls of the same rule run one at a time.
- No network, no files, no timers, no `require` / `import`: only the rule's own file and the helpers above.
- Each call has a CPU time limit of 1 second. A script that throws, has a syntax error or runs out of time does not break traffic: the request or response passes through unchanged and the error goes to the log.
- The proxy recomputes framing: after a body change it fixes `Content-Length` / `Transfer-Encoding` itself. Other headers are sent exactly as the script left them.

## Examples

### 2FA challenge on top of the real backend

The backend answers the first `PATCH /profile` (no 2FA header) with `200`. The script replaces that with `401` and a JWT. The app retries with `X-2FA-Token`, the script lets it through, and the real `200` reaches the app.

Pattern `api.x.com/profile`, method `PATCH`:

```js
function onResponse(req, res, ctx) {
  if (req.header("x-2fa-token")) return;          // retried request: let the real answer through
  if (ctx.state.challenged || res.status !== 200) return;
  ctx.state.challenged = true;                    // challenge once; Reset state to see it again
  const token = jwt.sign({ sub: "user-1", scope: "2fa", exp: now() + 300 });
  return { status: 401, json: { error: "two_factor_required", twoFactorToken: token } };
}
```

### Fully mocked 2FA

The first `PATCH /profile` gets `401` and a JWT without reaching the server. A repeated `PATCH` with the right `X-2FA-Token` is forwarded with the header stripped (or answer it with `return { status: 200, json: {...} }` instead).

```js
function onRequest(req, ctx) {
  const token = req.header("x-2fa-token");
  if (!token) {
    ctx.state.token = jwt.sign({ sub: "user-1", scope: "2fa", jti: uuid() });
    return { status: 401, json: { error: "two_factor_required", twoFactorToken: ctx.state.token } };
  }
  if (token !== ctx.state.token) return { status: 403, json: { error: "bad_token" } };
  delete req.headers["x-2fa-token"];
}
```

### Make a real token look like premium

```js
function onRequest(req) {
  const auth = req.header("authorization");
  if (auth && auth.startsWith("Bearer ")) {
    req.headers["authorization"] = "Bearer " + jwt.edit(auth.slice(7), { tier: "premium", exp: now() + 3600 });
  }
}
```

### Slow, then failing endpoint

```js
function onResponse(req, res, ctx) {
  ctx.state.n = (ctx.state.n || 0) + 1;
  delay(1500);
  if (ctx.state.n % 3 === 0) {
    res.status = 503;
    res.setJSON({ error: "try later" });
  }
}
```
