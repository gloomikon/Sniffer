# CLAUDE.md

Own macOS app «Sniffer» (not for the App Store; runs only on the owner's Macs, including the work Mac). Proxy tools such as Charles are allowed at the owner's work; Sniffer replaces a paid Proxyman licence. An HTTP(S) debugging proxy in the spirit of Proxyman (https://proxyman.com): capture traffic from the iOS Simulator, the Mac and later a real iPhone, inspect requests and responses, and change them. Own name, icon and design — no copying of Proxyman's branding. Owner communicates in Russian.

Main use: debugging the owner's own apps (MyApp, Coach, OtherApp, OtherApp, OtherApp) and their backend in `myapp-web`.

## Stack

- macOS 26.0+, Swift 6, SwiftUI + AppKit where SwiftUI falls short (big tables, text views), MainActor by default (`SWIFT_DEFAULT_ACTOR_ISOLATION`). Copy `project.yml` shape from `~/Documents/SimKit` / `~/Documents/iCleaner`.
- Not sandboxed (`ENABLE_APP_SANDBOX = NO`): the app sets the system proxy, listens on a local port, installs its root certificate into simulators.
- Proxy core: SwiftNIO (`swift-nio`, `swift-nio-ssl`, `swift-nio-extras`) — HTTP/1.1 first, HTTP/2 later. HTTPS = man-in-the-middle with an own root CA generated on first launch (`swift-certificates` / `swift-crypto`), leaf certificates per host, cached.
- Root CA private key lives in the Keychain, never in files or logs. Certificate into simulators: `xcrun simctl keychain <udid> add-root-cert`.
- System proxy on/off: `networksetup -setwebproxy` / `-setsecurewebproxy` (needs admin) or a privileged helper later. Always restore the previous proxy settings on quit and on crash recovery at next launch.
- No backend, no analytics. Captured traffic stays local (may contain tokens).
- XcodeGen: `project.yml` is the source of truth; `Sniffer.xcodeproj` is generated and not in git.
- Bundle ID `com.gloomikon.sniffer` (Debug: `com.gloomikon.sniffer.debug`), team `34FSX4UXZR`.

## Build

Not scaffolded yet. When `project.yml` exists:

```bash
xcodegen generate                                   # `make open` = generate + open in Xcode
xcodebuild -project Sniffer.xcodeproj -scheme Sniffer -destination 'platform=macOS' \
  -derivedDataPath build.noindex CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Sniffer.xcodeproj -scheme Sniffer -destination 'platform=macOS' \
  -derivedDataPath build.noindex CODE_SIGNING_ALLOWED=NO test   # unit tests (Swift Testing)
open "build.noindex/Build/Products/Debug/Sniffer Debug.app"
```

Keep these commands up to date: the `verifier` agent reads them.

## Важные правила

- **Фичи, потом дизайн, потом код.** До первой строки кода приложения:
  1. описать фичи вместе с владельцем: для кого, что делает, экраны, флоу, MVP или потом. Черновик в `docs/features.md` — пройти его с владельцем;
  2. сделать дизайны экранов в Claude Design (Artifact, `quickstart` с `intent: "design"`), показать владельцу, править до «ок»;
  3. ссылку на дизайн записать сюда, в раздел «Design».
- Рабочий Mac: ничего из трафика не уходит наружу. MCP отдаёт данные модели агента — секреты маскируются по умолчанию. Правила с реальными ответами не коммитить в публичные репозитории.
- Безопасность: приватный ключ корневого сертификата — только в Keychain. Захваченный трафик (токены, куки) не пишется в общие логи и не уходит из Mac. Изменения системного прокси всегда откатываются.
- Любые изменения ОС (системный прокси, сертификаты в Keychain/симуляторах) — только по явному действию владельца, с кнопкой «вернуть как было».
- `security-auditor` обязателен на изменения в TLS, сертификатах, прокси-настройках.
- Личный проект: не предлагать маркетинг и продвижение.
- Verification workflow из глобального CLAUDE.md: reviewers лежат в `.claude/agents/`.

## Design

Canvas (draft, на согласовании с владельцем): https://claude.ai/artifact/NP1ykb4pjNMeAvLyACjsni — главное окно, Rules (папки, Map Local, скрипты, MCP), настройка сертификатов, меню-бар. Тёмная тема, Inter + JetBrains Mono в макете (в приложении — SF / SF Mono).

## Tasks in Notion («прочитай notion»)

Tickets live in the Notion database **Tasks**: https://www.notion.so/d5f80f39b76f4dc399fcf277fb9b6ffa (data source `collection://4722a712-ac7c-4f7c-9a76-dff904ce76dd`). This repo's tickets: `Project = "Sniffer"`.
Fields: `Status` (Todo → In progress → Review → Done), `Priority` (Critical > High > Medium > Low), `ID` (TASK-n), `Описание` (text), `Скрины` (files).

When the owner says «прочитай notion» or «возьми тикет»:
1. Query this repo's tickets with `Status = Todo`, sorted Critical → High → Medium → Low, then oldest first. Show the list in a few lines.
2. Take the top one, unless the owner names one (`TASK-12`).
3. Fetch the ticket: `Описание` (task text), `Скрины` (files property — download each and look at it), page body, comments. Images inside comments are NOT readable via the API; if the owner put one there, ask them to move it to `Скрины`.
4. Unclear ticket → ask in chat, don't guess. Can't proceed → comment why and leave it in `Todo`.
5. Set `Status = In progress`. Do the work under the usual verification workflow (reviewers, tests).
6. Finish: comment on the ticket (what changed, how to check, reviewers run, what's still open, commit/PR link), set `Status = Review`.
7. Never set Done — the owner does. Don't edit the ticket's title/description or delete tickets unless asked.
