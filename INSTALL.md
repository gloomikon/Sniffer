# Installing Sniffer on a Mac

Written so a coding agent (Claude Code, Codex, …) can do the install by itself and hand the few
password steps to the person. A person can follow it too.

**What you get:** `/Applications/Sniffer.app`, built from this repo and ad-hoc signed. No Apple account, team ID,
provisioning profile or notarization is needed, and nothing is downloaded at runtime.

## For the agent: do this

Work from the repo root. Run each step, check its result, and stop at the first failure (see Troubleshooting).

1. **Check the machine.**
   ```bash
   make doctor
   ```
   It changes nothing. For every ✗ it prints the fix.
   - You may run `brew install xcodegen` yourself (ask first if the user hasn't asked you to install things).
   - Anything with `sudo` (selecting Xcode, accepting the Xcode license): **don't run it**. Show the user the exact
     command and ask them to run it in their terminal, then run `make doctor` again.

2. **Build and install.**
   ```bash
   make install
   ```
   - The first build resolves Swift packages (swift-nio, swift-certificates, …) and takes about 3–6 minutes.
     Later builds take about 1 minute.
   - Success ends with `** BUILD SUCCEEDED **` and `Installed /Applications/Sniffer.app`.
   - Check: `codesign -dv /Applications/Sniffer.app 2>&1 | grep flags` shows `adhoc,runtime`.

3. **Launch.**
   ```bash
   open /Applications/Sniffer.app
   ```
   Check: `lsof -nP -iTCP:9190 -sTCP:LISTEN` lists `Sniffer`, and
   `curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:9190 http://example.com` prints `200`.

4. **Hand over to the user.** These steps need their password or a click in a system dialog, so the agent must
   not try to do them. Tell the user, in this order:
   1. In the **Welcome to Sniffer** window, click **Install & Start**. macOS asks for the **administrator password** once
      to install the proxy helper. This one button also turns on the system proxy and installs the certificate on
      simulators that are already booted.
   2. A Keychain dialog says *"Sniffer wants to export key … from your keychain"*. Enter the **Mac login password**
      and click **Always Allow**. (It only reads the public half of Sniffer's own key. The private key can't leave the Keychain.)
      If they clicked Deny: quit Sniffer (⌘Q) and open it again to get the dialog back. *Try Again* alone won't help.
   3. Check that **Tools → Override macOS Proxy** has a checkmark. Press ⌥⌘O only if it doesn't: the shortcut toggles,
      so pressing it while on turns the proxy **off**.
   4. Only for simulators booted after step 1: **Certificate → Install Certificate on iOS → Simulators…**.
      Android instead: **Certificate → Install Certificate on Android → Devices & Emulators…**.
   5. Run the app in the simulator. HTTPS rows start encrypted. Select one and click **Enable all domains from "<App>"**
      (or **Enable only this domain**, ⌥↩).

5. **Optional, MCP for the agent itself.** Only if the user wants the agent to read traffic or create rules:
   the user turns on **Settings → Agent → Let coding agents use Sniffer (MCP)**. Then, for Claude Code:
   ```bash
   claude mcp add sniffer -- "/Applications/Sniffer.app/Contents/MacOS/sniffer-mcp"
   ```
   Other clients: Settings → Agent shows the command or JSON config. Secrets are masked by default.
   Everything the agent reads through MCP goes to the agent's model provider. On a work Mac, keep secret masking on.

### Never do these as the agent

- Run `sudo`, the helper binary, `osascript … with administrator privileges`, `networksetup -set…`, `launchctl`,
  or `security add-trusted-cert`. Sniffer does all of that itself, after the user clicks and enters a password.
- Type the user's passwords anywhere, or click Keychain / password dialogs for them.
- Touch port 9090 or another proxy tool's settings (Proxyman, Charles). Sniffer uses 9190.
- Change global git, proxy, package-manager or network settings, or turn off TLS checks
  (`http.sslVerify false`, `NODE_TLS_REJECT_UNAUTHORIZED=0`, `curl -k`). Suggest them to the user instead.
- Delete anything under `/Library`, or Keychain and simulator items (`security delete-*`, `xcrun simctl keychain`).
- Commit rules with real responses, tokens or customer data.

## Updating

```bash
git pull && make install && open /Applications/Sniffer.app
```

Every new build has a new ad-hoc signature, so after each update the user repeats steps 4.1–4.2 once
(**Install Helper…** in the yellow bar, then **Always Allow** in the Keychain dialog).

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `xcode-select: error: tool 'xcodebuild' requires Xcode` | Only Command Line Tools are selected | User runs `sudo xcode-select -s /Applications/Xcode.app` |
| `You have not agreed to the Xcode license` | First Xcode launch not done | User runs `sudo xcodebuild -license accept && sudo xcodebuild -runFirstLaunch` |
| `xcodegen: command not found` | XcodeGen missing | `brew install xcodegen` |
| Build fails in package resolution | No access to github.com (corporate proxy or VPN) | Retry on a network that reaches GitHub. If git needs a corporate proxy, the user sets it up (not the agent) |
| `SDK "macosx26" cannot be located` / deployment target errors | Xcode older than 26 | Update Xcode |
| Yellow bar *"The system proxy helper needs to be installed for this build"* | New build after an update | User clicks **Install Helper…** |
| Certificate error mentioning the Keychain, or *"No simulator is running"* while one is | Keychain dialog was denied | Quit and reopen Sniffer, then **Always Allow** |
| Requests from the simulator don't appear | Override macOS Proxy is off, or another proxy app took over | Turn it on: Tools → Override macOS Proxy (⌥⌘O). Quit Proxyman/Charles if they are running. |
| HTTPS rows stay encrypted with a TLS error | Certificate not installed on that simulator, or the app pins certificates | Certificate → Install Certificate on iOS → Simulators…. Pinned apps can't be decoded. |
| Rows labelled **System process** | macOS services running as root, which Sniffer can't attribute | Expected |
| Port 9190 already in use | Another tool listens there | Quit it, or change the port in Settings → General |

## Removing Sniffer

The user does this, in the app first:
1. Turn off Override macOS Proxy. The previous proxy settings come back.
2. Certificate menu: remove the certificate from simulators and from the Mac (if it was trusted there).
3. Settings → General → **Remove Helper…**. It restores the proxy settings and removes itself.
4. Quit Sniffer, then delete `/Applications/Sniffer.app` and `~/Library/Application Support/Sniffer`.
   In Keychain Access (login keychain), delete the key *Sniffer Root CA key* and, if present, the certificate
   *Sniffer Root CA (<Mac name>)*.
