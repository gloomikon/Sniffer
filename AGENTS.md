# AGENTS.md

Project rules for coding agents live in `CLAUDE.md` (stack, build and test commands, security rules).

To install Sniffer on this Mac, follow `INSTALL.md`: run `make doctor`, then `make install`, then hand the password
and Keychain steps to the person. The section "Never do these as the agent" in `INSTALL.md` is mandatory: no `sudo`,
no admin `osascript`, no helper binary, no `networksetup -set…`, `launchctl`, `security add-trusted-cert` or
`security delete-*`, no typing or clicking the person's passwords, no turning off TLS checks.
