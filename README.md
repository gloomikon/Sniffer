# Sniffer

A local HTTP(S) debugging proxy for macOS: see what your iOS Simulator and Mac apps send, decode HTTPS, and rewrite
responses with rules (Map Local, JavaScript scripts). A coding agent can read traffic and set up rules through a local MCP server.

Everything stays on your Mac: no accounts, no analytics, no network calls of its own.

## Install

Needs macOS 26+, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). No Apple account: builds are ad-hoc signed.

```bash
git clone <this repo> && cd Sniffer
make install        # Release build → /Applications/Sniffer.app
open /Applications/Sniffer.app
```

## First run

1. **Setup → System proxy:** click Install helper (one admin password prompt). The helper switches the Mac's web proxy to Sniffer
   and puts your previous settings back when you turn it off, quit Sniffer, or Sniffer crashes.
2. **Setup → Certificate:** Sniffer made its own root certificate on first launch (private key in your Keychain, it never leaves the Mac).
   Click Install next to each booted simulator. Optional: Trust on this Mac for Safari / Mac apps.
3. **Setup → Decode:** add the domains whose HTTPS you want to read (`api.example.com`, `*.example.com`), or turn on Decode all.
4. Turn on **Override macOS Proxy** in the toolbar and use your app in the simulator.

After each rebuild (`make install` again) the helper asks to be reinstalled once: it only talks to the exact build it was installed for.
macOS may also ask once for your login password because the new build wants to use («export») the «Sniffer Root CA key» in your Keychain:
that reads only its public half — the private key is created non-extractable and can't leave the Keychain. Click Always Allow.

Apps that pin certificates, and HTTP/3 (QUIC) traffic, can't be decoded.

## Rules

Rules live in folders under `~/Library/Application Support/Sniffer/Rules` as plain files, so you can keep them in git
(never commit real tokens or real customer data). From a captured request: right-click → Map Local from This Response… or Script from This Request….
Script API: [`Packages/SnifferRules/SCRIPTING.md`](Packages/SnifferRules/SCRIPTING.md).

## Coding agents (MCP)

Settings → MCP → Enable, then:

```bash
claude mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"
```

Whatever the agent reads goes to its model provider. By default tokens, cookies and secret-looking fields are masked,
rules the agent creates start disabled, and it can't change rules you made.

## Development

See `CLAUDE.md` for build and test commands, `docs/features.md` for scope, `docs/plan.md` for architecture.
