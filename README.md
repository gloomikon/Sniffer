# Sniffer

A local HTTP(S) debugging proxy for macOS: see what your iOS Simulator and Mac apps send, decode HTTPS, and rewrite
responses with rules (Map Local, JavaScript scripts). A coding agent can read traffic and set up rules through a local MCP server.

Everything stays on your Mac: no accounts, no analytics, no network calls of its own.

## Install

**Setting up a new Mac with a coding agent?** Point it at [INSTALL.md](INSTALL.md): step-by-step commands, checks,
what to hand to the person (passwords), and troubleshooting. `make doctor` checks the machine first.

Needs macOS 26+, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). No Apple account: builds are ad-hoc signed.

```bash
git clone https://github.com/gloomikon/Sniffer.git && cd Sniffer
make install        # Release build → /Applications/Sniffer.app
open /Applications/Sniffer.app
```

Update later with `git pull && make install`.

## First run

1. The **Welcome to Sniffer** window (opens on first launch; later Window → Welcome to Sniffer) sets everything up with one button:
   - installs the system proxy helper (one admin password prompt). It points the Mac's web proxy at Sniffer and puts your
     previous settings back when you turn it off, quit Sniffer, or Sniffer crashes;
   - installs Sniffer's root certificate on the booted simulators (later: Certificate → Install Certificate on iOS → Simulators…; for Android: Install Certificate on Android → Devices & Emulators…).
2. macOS asks for your login password because Sniffer uses the «Sniffer Root CA key» in your Keychain («export» only reads
   its public half; the private key is non-extractable). Click **Always Allow**. If you click Deny, quit and reopen Sniffer to be asked again.
3. Check that Tools → **Override macOS Proxy** is on (⌥⌘O toggles it) and use your app in the simulator.
4. HTTPS starts encrypted. Select a request and click **Enable only this domain** (⌥↩) or **Enable all domains from "App"**.
   Tools → SSL Proxying List shows what is decoded.

After each rebuild (`make install` again) repeat steps 1–2 once: the helper and the Keychain key only trust the exact build they were set up for.

Traffic with no app shown («System process») comes from macOS services running as root, which Sniffer can't inspect.
Apps that pin certificates, and HTTP/3 (QUIC) traffic, can't be decoded.

## Rules

Rules live in folders under `~/Library/Application Support/Sniffer/Rules` as plain files, so you can keep them in git
(never commit real tokens or real customer data). From a captured request: right-click → Map Local from This Response… or Script from This Request….
Script API: [`Packages/SnifferRules/SCRIPTING.md`](Packages/SnifferRules/SCRIPTING.md).

## Coding agents (MCP)

Settings → Agent → turn on agent access. Then connect any MCP client to the stdio server
`/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp`, e.g.:

```bash
claude mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"   # Claude Code
codex mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"    # Codex
```

Settings → Agent shows the command or JSON config for other clients (Gemini CLI, Cursor, …).

Whatever the agent reads goes to its model provider. By default tokens, cookies and secret-looking fields are masked,
rules the agent creates start disabled, and it can't change rules you made.

## Development

See `CLAUDE.md` for build and test commands, `docs/features.md` for scope, `docs/plan.md` for architecture.
