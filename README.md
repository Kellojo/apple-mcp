<p align="center">
  <a href="#-quick-start">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/hero-dark.jpg">
      <img alt="apple-mcp: an MCP server for Apple Calendar, Reminders and Maps, with a menu bar app" src="docs/screenshots/hero-light.jpg" width="100%">
    </picture>
  </a>
</p>

<p align="center">
  <b>Give your AI assistant your calendar, your to-dos and Apple Maps, served from your own Mac.</b><br>
  Calendar · Reminders · Maps · menu bar app · Tailscale-ready · one Swift binary, zero dependencies
</p>

<p align="center">
  <a href="#-quick-start"><b>Quick start</b></a> ·
  <a href="#-features"><b>Features</b></a> ·
  <a href="#-how-it-works"><b>How it works</b></a> ·
  <a href="#-tools"><b>Tools</b></a> ·
  <a href="#-security--privacy"><b>Security</b></a> ·
  <a href="https://github.com/Kellojo/apple-mcp/issues/new"><b>Report a bug</b></a>
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple&logoColor=white">
  <img alt="Swift 5.10" src="https://img.shields.io/badge/Swift-5.10-F05138?style=flat-square&logo=swift&logoColor=white">
  <img alt="No dependencies" src="https://img.shields.io/badge/dependencies-0-16a34a?style=flat-square">
  <img alt="MCP Streamable HTTP" src="https://img.shields.io/badge/MCP-Streamable%20HTTP-8b5cf6?style=flat-square">
  <img alt="Tailscale ready" src="https://img.shields.io/badge/Tailscale-ready-242424?style=flat-square&logo=tailscale&logoColor=white">
</p>

<br>

## 👋 What is apple-mcp?

apple-mcp is a small [Model Context Protocol](https://modelcontextprotocol.io) server that runs on
your Mac. It lets Claude or any other MCP client read and update **Apple Calendar** and
**Reminders** through EventKit, and look things up in **Apple Maps** through MapKit: places,
addresses, routes and travel times.

Because it uses Apple's own frameworks, your calendars and lists stay in Apple's databases and
keep syncing through iCloud as usual. A menu bar app shows what the server is doing. **It's one
Swift binary with zero dependencies,** running as a login agent.

<table>
  <tr>
    <td align="center" width="25%"><h3>🗓️</h3><b>Calendar & Reminders</b><br><sub>Search, create, move and tick off, including single occurrences of repeating events.</sub></td>
    <td align="center" width="25%"><h3>🗺️</h3><b>Maps that know your day</b><br><sub>Routes, travel times, leave-by times and "can I make it?" checks for your meetings.</sub></td>
    <td align="center" width="25%"><h3>🔐</h3><b>Private by default</b><br><sub>Localhost only, a bearer token on every request, remote access through your own tailnet.</sub></td>
    <td align="center" width="25%"><h3>🪶</h3><b>Tiny & native</b><br><sub>One Swift binary, zero dependencies. Starts at login and keeps going after restarts.</sub></td>
  </tr>
</table>

## 🚀 Quick start

```sh
git clone https://github.com/Kellojo/apple-mcp.git
cd apple-mcp
./install.sh
```

The installer builds the server, installs it as a launchd user agent that starts at login,
installs the menu bar app and prints your bearer token once. When macOS asks for **Calendars**
and **Reminders** access for *apple-mcp*, click **Allow**. Maps needs no permission and no API
key.

Then connect your client. For Claude Code:

```sh
claude mcp add --transport http apple http://127.0.0.1:3030/mcp \
  --header "Authorization: Bearer $(cat ~/Library/Application\ Support/apple-mcp/token)"
```

<details>
<summary><b>Other MCP clients (JSON config)</b></summary>

<br>

```json
{
  "mcpServers": {
    "apple": {
      "type": "http",
      "url": "http://127.0.0.1:3030/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

The menu bar app's **Copy** buttons put the URL and the token on your clipboard.

</details>

<details>
<summary><b>Install options</b></summary>

<br>

```sh
./install.sh                    # build, install, start now and at every login
./install.sh --read-only        # leave out the write tools
./install.sh --no-maps          # leave out Apple Maps (nothing is sent to Apple's map servers)
./install.sh --lan              # also listen on the local network (plain HTTP)
./install.sh --tailscale-only   # localhost only (the default); reach it via tailscale serve
./install.sh --port 3030 --host 127.0.0.1
./install.sh --no-menubar       # server only
./install.sh status             # state, masked token, recent log
./install.sh uninstall
```

Re-running `install.sh` keeps the current network mode unless you pass a new one.

</details>

> [!TIP]
> macOS ties Calendar and Reminders access to the exact binary, so it asks again after every
> update. `install.sh` only replaces the installed binary when the build actually changed.

## ✨ Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>💬 Ask in plain language</h3>
      "What's on this week?" or "remind me to buy wrapping paper on Friday" turns into
      <code>list_events</code> and <code>create_reminder</code> calls on your real calendars
      and lists.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/chat-dark.png">
        <img alt="An AI assistant answering with apple-mcp tool calls" src="docs/screenshots/chat-light.png">
      </picture>
    </td>
    <td width="50%" valign="top">
      <h3>📊 A menu bar app that shows what's going on</h3>
      An on/off switch, uptime, requests, tool calls and errors, a requests-per-minute chart
      for the last hour, the most used tools, recent clients (Tailscale users by name) and
      permission status. Stats survive restarts.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/menubar-dark.png">
        <img alt="The apple-mcp menu bar panel with stats" src="docs/screenshots/menubar-light.png" width="340">
      </picture>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🗺️ Apple Maps built in</h3>
      Search places, look up addresses, and get routes for driving, walking or cycling with
      traffic-aware times, tolls and turn-by-turn steps.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/map-route-dark.jpg">
        <img alt="A map with four numbered pins in central Berlin and a walking route" src="docs/screenshots/map-route-light.jpg">
      </picture>
    </td>
    <td width="50%" valign="top">
      <h3>🧭 Will I make it?</h3>
      <code>get_eta</code> with an event answers "when do I need to leave?", and
      <code>check_schedule_travel</code> walks through your day and flags back-to-back meetings
      you can't physically get between. Online meetings are skipped.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/map-day-dark.jpg">
        <img alt="A map of three stops in Berlin with a cycling route between two of them" src="docs/screenshots/map-day-light.jpg">
      </picture>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🌐 Tailscale first, LAN if you want</h3>
      The panel shows your <code>tailscale serve</code> HTTPS URL, which you copy with one
      click. A <b>Local network</b> switch also opens the server to your LAN; the token is
      still required.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/network-dark.png">
        <img alt="Tailscale URL and local network switch" src="docs/screenshots/network-light.png" width="340">
      </picture>
    </td>
    <td width="50%" valign="top">
      <h3>⏻ Off means off</h3>
      Switch the server off and it stays off, even after a reboot, until you switch it back on.
      <b>Rotate Token…</b> asks for confirmation, then issues a new token and restarts the
      server.
      <br><br>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/off-dark.png">
        <img alt="The panel with the server switched off" src="docs/screenshots/off-light.png" width="340">
      </picture>
    </td>
  </tr>
</table>

**And more:**

- 📍 **Location reminders.** `locationTrigger` notifies you when you arrive at or leave a place.
- 🏷️ **Real event locations.** New event locations are looked up on Apple Maps and saved with
  coordinates, so Calendar shows a map and travel time.
- 📄 **Paging.** Large results come with `total`, `truncated` and `nextOffset`, so your assistant
  never reads half a list without knowing it.
- 🔁 **Repeating events.** Edit just one occurrence (`occurrenceStart`) or it and all later ones
  (`span: "future"`).
- 🔔 **Smart reminders.** A date-only due date makes an all-day reminder; a due time also adds an
  alert.
- 📚 **Every calendar type.** iCloud, CalDAV, Exchange, subscribed and birthday calendars show
  up, each tagged with its type.
- ✉️ **Apple Mail (opt-in).** With `--mail`, your assistant can search mail (including message
  bodies), read messages, whole threads and attachments, and see what still needs a reply. With
  `--mail-write` it can save drafts and organize mail, with undo. Nothing can ever be sent.
- 🎚️ **Source switches.** The menu bar app has a switch each for Calendar, Reminders, Maps and
  Mail; turning one off restarts the server without those tools (`--no-calendar`,
  `--no-reminders`, `--no-maps`, `--no-mail`).
- 🛑 **Read-only and no-maps modes.** `--read-only` leaves out every write tool; `--no-maps`
  keeps everything on the Mac.

## 🧠 How it works

```mermaid
flowchart LR
    R["📱 MCP clients on your<br/>laptop, phone, NAS"]

    subgraph mac ["💻 Your Mac"]
        direction LR
        A["Claude / MCP client"]
        TS["tailscale serve<br/>HTTPS :443"]
        S["<b>apple-mcp</b><br/>127.0.0.1:3030"]
        EK[("EventKit<br/>Calendar & Reminders")]
        MK["MapKit"]
        BAR["Menu bar app"]
        LD["launchd agent"]
    end

    AM[("Apple Maps<br/>servers")]

    R -->|tailnet only| TS
    TS --> S
    A -->|bearer token| S
    S <--> EK
    S <--> MK
    MK -->|search, routes, tiles| AM
    BAR -->|GET /stats| S
    BAR -->|on / off| LD
    LD -->|keeps alive| S
```

### The server

- **One process.** The server uses Network.framework for a minimal HTTP/1.1 listener and speaks
  MCP Streamable HTTP (stateless, JSON responses) on `/mcp`.
- **launchd keeps it alive.** The server runs as the user agent `local.apple-mcp`, and the menu
  bar app as `local.apple-mcp-bar`. Both start at login.
- **Stats on disk.** Request counters and the last hour's chart are saved to `stats.json`
  (mode `0600`) next to the token, so restarts don't wipe the menu bar history.

### Calendar and Reminders

EventKit does the real work. Data stays in Apple's own databases, which sync through iCloud as
usual, and apple-mcp keeps no copies. Repeating events are expanded in `list_events`, and
updates can target one occurrence or it and all later ones.

### Maps

- **MapKit, no API key.** Place searches, routes and travel times come from Apple
  Maps.
- **Smart lookups.** A place can be an address, a place name ("Berlin Hauptbahnhof") or
  `"lat,lon"`. Queries without a house number are matched against places first, so "Potsdamer
  Platz, Berlin" finds the square in the capital, not a street in a nearby village called Berlin.
- **No location access.** The server never asks where you are, so routes always need a `from`.
  Your assistant will ask, or use an event's location.
- **Cached.** Apple limits how many requests an app can make, so results are cached in memory:
  places for a day, travel times for 10 minutes. When Apple does throttle, tools say to wait a
  minute.
- **Transit.** Apple Maps gives apps transit *travel times* but not step-by-step transit routes.
  Use `get_eta` with `transport: "transit"`.

## 🧰 Tools

| Tool | Arguments |
|---|---|
| `list_reminder_lists` | none |
| `list_reminders` | `lists?`, `status?` (`incomplete`\|`completed`\|`all`), `dueAfter?`, `dueBefore?`, `search?`, `limit?`, `offset?` |
| `list_calendars` | none |
| `list_events` | `start?` (default: today), `end?` (default: start + 7 days), `calendars?`, `search?`, `limit?`, `offset?` |
| `create_reminder` | `title`, `list?`, `notes?`, `due?`, `priority?` (`none`\|`low`\|`medium`\|`high`), `url?`, `locationTrigger?` |
| `update_reminder` | `id`, plus any of the create fields, `completed?` |
| `delete_reminder` | `id` |
| `create_event` | `title`, `start`, `end?`, `allDay?`, `calendar?`, `location?`, `geocodeLocation?`, `notes?`, `url?` |
| `update_event` | `id`, plus any of the create fields, `occurrenceStart?`, `span?` (`this`\|`future`) |
| `delete_event` | `id`, `occurrenceStart?`, `span?` |
| `search_places` | `query`, `near?`, `radiusKm?`, `limit?` |
| `geocode` | `address`, `limit?` |
| `reverse_geocode` | `latitude`, `longitude` |
| `get_directions` | `from`, `to` or `toEvent`, `occurrenceStart?`, `transport?` (`automobile`\|`walking`\|`cycling`), `departAt?` or `arriveBy?`, `alternatives?`, `steps?` |
| `get_eta` | `from`, `to` or `toEvent`, `occurrenceStart?`, `transport?` (adds `transit`), `departAt?` or `arriveBy?` |
| `check_schedule_travel` | `start?` (default: today), `end?`, `calendars?`, `transport?`, `origin?`, `bufferMinutes?` (default 5) |
| `list_mailboxes` | `account?` |
| `search_mail` | `query?`, `from?`, `to?`¹, `participants?`¹, `subject?`, `after?`, `before?`, `unread?`, `flagged?`, `hasAttachment?`¹, `category?`¹, `needsReply?`¹, `account?`, `mailboxes?`, `responseFormat?`, `limit?`, `offset?` |
| `get_message` | `ref`, `offset?`, `maxChars?` (default 8000), `stripQuoted?`, `extract?` (`links`, `dates`, `phones`, `addresses`, `amounts`, `tracking`, `codes`) |
| `get_thread`¹ | `ref` (thread or message), `newestFirst?`, `offset?`, `maxMessages?`, `maxCharsPerMessage?`, `stripQuoted?` |
| `get_attachment`¹ | `ref`, `mode?` (`metadata`\|`text`), `offset?`, `maxChars?` |
| `get_mail_changes`¹ | `cursor?`, `limit?` |
| `check_mail`¹ | `kind` (`reply_received`\|`message_arrived`\|`already_sent`), `ref?`, `from?`, `to?`, `subject?`, `query?`, `since?`, `waitSeconds?` |
| `get_verification_code`¹ ² | `fromDomain`, `sinceMinutes?` (max 15), `waitSeconds?` |
| `create_draft`³ | `action?` (`new`\|`reply`\|`reply_all`\|`forward`), `ref?`, `account?`, `to?`, `cc?`, `bcc?`, `subject?`, `body` |
| `update_mail`³ | `refs`, `action` (`mark_read`\|`mark_unread`\|`flag`\|`unflag`\|`archive`\|`move`\|`trash`), `mailbox?`, `dryRun?` |
| `mark_mail`³ | `read`, `refs?` or filters (`query?`, `from?`, `to?`, `subject?`, `after?`, `before?`, `flagged?`, `category?`, `account?`, `mailboxes?`), `max?` (500), `dryRun?` |
| `undo_mail_update`³ | `undoToken` |

¹ Needs Full Disk Access. ² Only with `--mail-codes`. ³ Only with `--mail-write` (and not `--read-only`).

<details>
<summary><b>Details: dates, paging, updates</b></summary>

<br>

- Dates are ISO 8601: `2026-11-29`, `2026-11-29T09:00` or `2026-11-29T09:00:00+01:00`. A value
  without a zone uses local time.
- You can give lists and calendars by name or by id.
- List results include `count` (returned), `total` (all matches) and `truncated`. When
  `truncated` is true, the response also has `nextOffset`. Pass it back as `offset` to get the
  next batch.
- In updates, `null` clears an optional field.
- For all-day events, a date-only `end` is inclusive.
- `--read-only` leaves out the six write tools.

</details>

<details>
<summary><b>Details: maps</b></summary>

<br>

- With `toEvent`, the destination is the event's location and arrival defaults to its start; the
  response includes `leaveBy`. Pair it with `create_reminder` for a leave-by reminder.
- `locationTrigger` is `{ place, on: "arrive"|"leave", radiusMeters? }`; `null` removes it.
- `geocodeLocation` (default `true`) looks an event's location up and stores its coordinates. If
  nothing is found, the plain text is kept and the response says so.
- `check_schedule_travel` marks each trip `ok`, `tight` (within the buffer), `conflict` (not
  enough time) or `overlap`, and gives `leaveBy` for the first event when you pass an `origin`.
- `--no-maps` leaves out the six maps tools and the location fields above.

</details>

<details>
<summary><b>Details: mail</b></summary>

<br>

- **Off by default.** Start the server with `--mail` (or `./install.sh --mail`). Add
  `--mail-accounts you@example.com,Work` to expose only some accounts; the others are invisible to
  every tool and never indexed.
- **Two levels of access.**
  - With only the Automation permission (macOS asks the first time), the tools script Mail.app:
    list mailboxes, search subjects and senders, read messages.
  - With **Full Disk Access** for the apple-mcp binary, they also read Mail's own database and
    message files. That adds body search, recipients, categories, needs-reply, threads,
    attachments, change cursors and checks. A full-text index of the allowed accounts is kept in
    `~/Library/Application Support/apple-mcp/mail-index.sqlite`.
- **Searching.** `query` matches subject, sender and body. Every word must appear, word beginnings
  match, and accents and case are ignored. Without `mailboxes`, Trash and Junk are skipped and
  duplicates (Gmail's All Mail) are dropped. Results are short: `ref`, `threadRef`, sender,
  subject, date, a snippet, `category` and `awaitingReplyFrom` (`me`, `them` or `none`).
- **Categories** (`security`, `invite`, `shipping`, `receipt`, `newsletter`, `notification`,
  `personal`) come from rules on headers, subjects and Mail's own signals. There's no model.
- **Reading.** Bodies are plain text, with hidden HTML text and invisible characters removed, and
  are marked as untrusted. Long bodies are cut with a `[TRUNCATED …]` marker and continue with
  `offset`; threads report `omittedCount`. Reading never marks mail as read.
- **Security mail.** Sign-in, verification and password-reset mail is searchable, but its codes
  and links are hidden unless the server runs with `--mail-codes`, which also adds
  `get_verification_code` (code only, a named sender domain, last 15 minutes).
- **Writing** (`--mail-write`). `create_draft` saves a draft in Mail and flags external and
  first-contact recipients, BCC and links; you send it yourself. `update_mail` changes up to 100
  messages and returns an `undoToken` (kept in memory until the server restarts). `mark_mail`
  marks up to 2000 messages read or unread at once, by refs or by filter ("all newsletters in
  INBOX older than a week"), touches only those not already in that state, and is undoable too. There is no
  send tool and no permanent delete.
- **Limits.** Only mail Mail.app on this Mac has downloaded is visible. Mail can't archive Gmail
  messages by script, so `archive` refuses on Gmail. Each scripted draft also leaves a hidden copy
  open inside Mail until Mail quits.

</details>

## 🌐 Network access

| Mode | Listens on | Reachable from |
|---|---|---|
| **Default** | `127.0.0.1:3030` | This Mac, plus your tailnet through `tailscale serve` (HTTPS) |
| **Local network** (menu bar switch or `--lan`) | `0.0.0.0:3030` | The above, plus your LAN over plain HTTP |

To expose the server to your tailnet only (not the public internet):

```sh
TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
$TS serve --bg --https=443 http://127.0.0.1:3030   # persists across reboots
$TS serve status
$TS serve --https=443 off                          # stop exposing it
```

Clients then use `https://<machine>.<tailnet>.ts.net/mcp` with the same bearer token.

> [!TIP]
> **Calling it from Docker?** Containers usually can't resolve MagicDNS names, even when the host
> runs Tailscale. Either add the name to `extra_hosts` (`<machine>.<tailnet>.ts.net:<100.x.y.z>`)
> or set `dns: [100.100.100.100]` for the container.

## 🔒 Security & privacy

- **Bearer token.** On first start, the server generates a random 256-bit token and stores it at
  `~/Library/Application Support/apple-mcp/token` (mode `0600`). It compares tokens in constant
  time. Requests without a valid token get `401`.
- **Rotation.** Use **Rotate Token…** in the menu bar app or run `apple-mcp --rotate-token`.
  Clients with the old token are rejected right away.
- **Masked logs.** `install.sh` prints the full token once. After that, logs and
  `install.sh status` only show `AbCd…wXyZ`.
- **No TLS on its own.** Keep the default localhost binding and let Tailscale (or a reverse
  proxy) provide HTTPS. LAN mode is plain HTTP.
- **macOS privacy.** Calendar and Reminders access goes through the normal TCC prompts and can be
  revoked in System Settings → Privacy & Security.
- **Maps lookups leave your Mac.** Unlike Calendar and Reminders, every maps call sends the places
  you ask about (searches, addresses, route endpoints, event locations being looked up) to
  Apple's map servers, the same way the Maps app does. apple-mcp never asks for your location. To
  keep everything on the Mac, use `--no-maps`.

## 🖥️ Running on a home server

apple-mcp is a good fit for an always-on Mac mini or Mac Studio.

- A launchd user agent starts once a user is logged in. Turn on **automatic login** in System
  Settings → Users & Groups (this requires FileVault to be off).
- In Energy settings, enable **Prevent automatic sleeping** and **Start up automatically after a
  power failure**.
- It can't run in Docker: EventKit needs macOS and the logged-in user's iCloud account.

> [!NOTE]
> **Subscribed calendars only show up if they're on the Mac.** Calendars you subscribed to on
> your iPhone are stored on that device unless you chose iCloud. Re-subscribe in Calendar on the
> Mac (File → New Calendar Subscription, Location: iCloud) to make them visible.

## 💻 Development

<p>
  <img alt="Swift" src="https://img.shields.io/badge/Swift-F05138?style=flat-square&logo=swift&logoColor=white">
  <img alt="SwiftUI" src="https://img.shields.io/badge/SwiftUI-0A84FF?style=flat-square&logo=swift&logoColor=white">
  <img alt="EventKit" src="https://img.shields.io/badge/EventKit-1c1917?style=flat-square&logo=apple&logoColor=white">
  <img alt="MapKit" src="https://img.shields.io/badge/MapKit-1c1917?style=flat-square&logo=apple&logoColor=white">
  <img alt="Network.framework" src="https://img.shields.io/badge/Network.framework-1c1917?style=flat-square&logo=apple&logoColor=white">
</p>

```sh
swift build -c release
.build/release/apple-mcp --port 3030          # foreground; Ctrl-C to stop
.build/release/apple-mcp-bar                  # the menu bar app
```

Server flags: `--host` (`APPLE_MCP_HOST`, default `127.0.0.1`), `--port` (`APPLE_MCP_PORT`,
default `3030`), `--read-only`, `--no-maps` and `--rotate-token`.

> [!IMPORTANT]
> macOS ties Calendar and Reminders access to the exact binary. **Every rebuild means approving
> the permission dialogs again.** When you run the server from a terminal, macOS asks for access
> on behalf of the terminal app instead.

```
Sources/
├── AppleMCP/        # the server
│   ├── HTTPServer.swift   # minimal HTTP/1.1 listener (Network.framework)
│   ├── MCP.swift          # JSON-RPC, tool definitions and dispatch
│   ├── AppleData.swift    # EventKit: calendars, events, reminders
│   ├── Maps.swift         # MapKit: places, routes, travel checks
│   ├── Stats.swift        # usage counters for the menu bar app
│   └── Token.swift        # bearer token
└── AppleMCPBar/     # the SwiftUI menu bar app
install.sh           # build + launchd install/uninstall/status
```

Screenshots in `docs/screenshots/` come in light and dark versions, and GitHub shows the one that
matches the reader's theme.

## 🤝 Contributing

Bug reports, ideas and pull requests are welcome.
[Open an issue](https://github.com/Kellojo/apple-mcp/issues/new) to report a bug or suggest a
feature. Keep it dependency-free, and test with `./install.sh` on a real Mac: EventKit behaves
differently in sandboxes and CI.

<p align="center">
  <sub>If apple-mcp keeps your day on track, consider giving it a ⭐</sub>
</p>
