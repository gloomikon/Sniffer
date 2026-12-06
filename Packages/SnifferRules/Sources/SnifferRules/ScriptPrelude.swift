/// JavaScript evaluated in every script context before the rule's own file.
///
/// It defines the public helpers (`console`, `jwt`, `base64`, `now`, `uuid`, `delay`) and the
/// private entry points the host calls (`__sniffer.runRequest` / `runResponse` / `hooks` / `reset`).
/// Swift passes data in and out as JSON strings only. The only native functions are in
/// `__bridge` (log, base64, HMAC, uuid); there is no network, file or process access.
let scriptPrelude = #"""
(function (global) {
  "use strict";
  const bridge = global.__bridge;
  delete global.__bridge;

  // ---------- helpers ----------
  function fmt(a) {
    if (typeof a === "string") return a;
    if (a === undefined) return "undefined";
    if (a instanceof Error) return a.name + ": " + a.message;
    try {
      const s = JSON.stringify(a);
      return s === undefined ? String(a) : s;
    } catch (e) {
      return String(a);
    }
  }
  function logger(level) {
    return function () {
      bridge.log(level, Array.prototype.map.call(arguments, fmt).join(" "));
    };
  }
  global.console = Object.freeze({
    log: logger("info"), info: logger("info"), debug: logger("info"),
    warn: logger("warning"), error: logger("error")
  });

  let pendingDelay = 0;
  global.delay = function (ms) {
    const n = Number(ms);
    if (n > 0 && isFinite(n)) pendingDelay += n;
  };
  global.now = function () { return Math.floor(Date.now() / 1000); };
  global.uuid = function () { return bridge.uuid(); };

  function b64decode(s) {
    const r = bridge.b64dec(String(s));
    if (r === undefined || r === null) throw new Error("base64.decode: invalid input");
    return r;
  }
  global.base64 = Object.freeze({
    encode: function (s) { return bridge.b64enc(String(s), false); },
    decode: b64decode,
    encodeURL: function (s) { return bridge.b64enc(String(s), true); },
    decodeURL: b64decode
  });

  function jwtParts(token) {
    const parts = String(token).split(".");
    if (parts.length < 2) throw new Error("not a JWT: expected header.payload.signature");
    return parts;
  }
  global.jwt = Object.freeze({
    decode: function (token) {
      const p = jwtParts(token);
      return { header: JSON.parse(b64decode(p[0])), payload: JSON.parse(b64decode(p[1])), signature: p[2] || "" };
    },
    edit: function (token, changes) {
      const p = jwtParts(token);
      const payload = JSON.parse(b64decode(p[1]));
      const c = changes || {};
      for (const k of Object.keys(c)) {
        if (c[k] === null) delete payload[k]; else payload[k] = c[k];
      }
      p[1] = global.base64.encodeURL(JSON.stringify(payload));
      return p.join(".");
    },
    sign: function (payload, options) {
      const o = options || {};
      const alg = o.alg || "HS256";
      const header = Object.assign({ alg: alg, typ: "JWT" }, o.header || {});
      const input = global.base64.encodeURL(JSON.stringify(header)) + "." +
        global.base64.encodeURL(JSON.stringify(payload || {}));
      return input + "." + (alg === "none" ? "" : bridge.hmac(input));
    }
  });

  // ---------- headers ----------
  function headersObject(pairs) {
    const h = {};
    for (const pair of pairs) {
      const k = pair[0].toLowerCase();
      h[k] = Object.prototype.hasOwnProperty.call(h, k) ? h[k] + ", " + pair[1] : pair[1];
    }
    return h;
  }
  function headerLookup(headers, name) {
    const wanted = String(name).toLowerCase();
    let found = null;
    for (const key of Object.keys(headers || {})) {
      if (key.toLowerCase() !== wanted) continue;
      const v = headers[key];
      if (v === undefined || v === null) continue;
      found = Array.isArray(v) ? v.join(", ") : String(v);
    }
    return found;
  }
  // Back to an ordered list of [name, value]: untouched headers keep their original lines.
  function mergeHeaders(origPairs, obj) {
    const want = new Map();
    for (const key of Object.keys(obj || {})) {
      const v = obj[key];
      if (v === undefined || v === null) continue;
      const values = Array.isArray(v) ? v.map(String) : [String(v)];
      want.set(key.toLowerCase(), { name: key, values: values, keep: false });
    }
    const joined = headersObject(origPairs);
    const out = [];
    const done = new Set();
    for (const pair of origPairs) {
      const k = pair[0].toLowerCase();
      const w = want.get(k);
      if (!w) continue;
      if (done.has(k)) { if (w.keep) out.push([pair[0], pair[1]]); continue; }
      done.add(k);
      if (w.values.length === 1 && w.values[0] === joined[k]) {
        w.keep = true;
        out.push([pair[0], pair[1]]);
      } else {
        for (const v of w.values) out.push([pair[0], v]);
      }
    }
    for (const entry of want) {
      if (done.has(entry[0])) continue;
      for (const v of entry[1].values) out.push([entry[1].name, v]);
    }
    return out;
  }

  // ---------- message objects ----------
  function addBodyMethods(obj) {
    Object.defineProperty(obj, "header", { value: function (name) { return headerLookup(this.headers, name); } });
    Object.defineProperty(obj, "json", {
      value: function () {
        if (typeof this.body !== "string") return null;
        try { return JSON.parse(this.body); } catch (e) { return null; }
      }
    });
    Object.defineProperty(obj, "setJSON", {
      value: function (value) {
        this.body = JSON.stringify(value);
        if (this.header("content-type") === null) this.headers["content-type"] = "application/json";
      }
    });
    return obj;
  }
  function makeRequest(raw) {
    return addBodyMethods({
      method: raw.method, url: raw.url, host: raw.host, path: raw.path,
      query: raw.query, headers: headersObject(raw.headers), body: raw.body
    });
  }
  function makeResponse(raw) {
    return addBodyMethods({ status: raw.status, headers: headersObject(raw.headers), body: raw.body });
  }
  function bodyOut(value, origBody) {
    if (value === origBody) return { body: origBody, bodyChanged: false };
    if (value === undefined || value === null) return { body: null, bodyChanged: origBody !== null };
    return { body: typeof value === "string" ? value : JSON.stringify(value), bodyChanged: true };
  }
  function requestOut(req, raw) {
    const b = bodyOut(req.body, raw.body);
    return {
      method: String(req.method), url: String(req.url),
      headers: mergeHeaders(raw.headers, req.headers), body: b.body, bodyChanged: b.bodyChanged
    };
  }
  function responseOut(res, raw) {
    const b = bodyOut(res.body, raw.body);
    return { status: checkStatus(res.status), headers: mergeHeaders(raw.headers, res.headers), body: b.body, bodyChanged: b.bodyChanged };
  }
  function checkStatus(value) {
    const s = value === undefined ? 200 : Number(value);
    if (!Number.isInteger(s) || s < 200 || s > 599) throw new Error("invalid response status (200-599): " + value);
    return s;
  }
  // A response object returned by a hook: { status, headers, json | body }.
  function newResponse(obj) {
    const headers = Object.assign({}, obj.headers || {});
    let body = "";
    if (Object.prototype.hasOwnProperty.call(obj, "json")) {
      body = JSON.stringify(obj.json === undefined ? null : obj.json);
      if (headerLookup(headers, "content-type") === null) headers["content-type"] = "application/json";
    } else if (obj.body !== undefined && obj.body !== null) {
      body = typeof obj.body === "string" ? obj.body : JSON.stringify(obj.body);
    }
    return { status: checkStatus(obj.status), headers: mergeHeaders([], headers), body: body, bodyChanged: true };
  }

  // ---------- state and entry points ----------
  let state = {};
  let rule = { id: "", name: "" };

  function hook(name) {
    let fn;
    if (name === "onRequest") fn = typeof onRequest === "function" ? onRequest : undefined;
    else fn = typeof onResponse === "function" ? onResponse : undefined;
    return fn;
  }
  function makeCtx() {
    return { state: state, rule: { id: rule.id, name: rule.name } };
  }
  function finish(ctx, out) {
    if (ctx.state !== null && typeof ctx.state === "object") state = ctx.state;
    out.delay = pendingDelay;
    let saved = "{}";
    try { saved = JSON.stringify(state) || "{}"; } catch (e) { saved = "{}"; }
    out.state = saved;
    return JSON.stringify(out);
  }
  function checkSync(ret) {
    if (ret && typeof ret.then === "function") throw new Error("async hooks are not supported: return a value directly");
  }

  Object.defineProperty(global, "__sniffer", {
    value: Object.freeze({
      setup: function (ruleJSON, stateJSON) {
        rule = JSON.parse(ruleJSON);
        try { state = JSON.parse(stateJSON) || {}; } catch (e) { state = {}; }
      },
      reset: function () { state = {}; },
      hooks: function () {
        return JSON.stringify({ onRequest: hook("onRequest") !== undefined, onResponse: hook("onResponse") !== undefined });
      },
      runRequest: function (rawJSON) {
        pendingDelay = 0;
        const raw = JSON.parse(rawJSON);
        const req = makeRequest(raw);
        const ctx = makeCtx();
        const ret = hook("onRequest")(req, ctx);
        checkSync(ret);
        const out = {};
        if (ret !== undefined && ret !== null && typeof ret === "object" && ret !== req) out.response = newResponse(ret);
        else out.request = requestOut(req, raw);
        return finish(ctx, out);
      },
      runResponse: function (reqJSON, resJSON) {
        pendingDelay = 0;
        const rawReq = JSON.parse(reqJSON);
        const rawRes = JSON.parse(resJSON);
        const req = makeRequest(rawReq);
        const res = makeResponse(rawRes);
        const ctx = makeCtx();
        const ret = hook("onResponse")(req, res, ctx);
        checkSync(ret);
        const out = {};
        if (ret !== undefined && ret !== null && typeof ret === "object" && ret !== res) out.response = newResponse(ret);
        else out.response = responseOut(res, rawRes);
        return finish(ctx, out);
      }
    })
  });
})(this);
"""#
