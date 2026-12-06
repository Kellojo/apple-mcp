<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/hero-dark.jpg">
  <img src="docs/screenshots/hero-light.jpg" alt="apple-mcp: an MCP server for Apple Calendar and Reminders, with a menu bar app" width="860">
</picture>

**Give your AI assistant your calendar, to-dos and Apple Maps, served from your own Mac.**

[Quick start](#-quick-start) · [Features](#-features) · [How it works](#-how-it-works) · [Tools](#-tools) · [Network access](#-network-access) · [Security](#-security)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111111?logo=apple&logoColor=white)
![Swift 5.10](https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white)
![No dependencies](https://img.shields.io/badge/dependencies-0-6750E8)
![MCP](https://img.shields.io/badge/MCP-Streamable%20HTTP-6750E8)
![Tailscale](https://img.shields.io/badge/Tailscale-ready-242424?logo=tailscale&logoColor=white)

</div>

---

## 👋 What is apple-mcp?

apple-mcp is a small [Model Context Protocol](https://modelcontextprotocol.io) server that runs on your Mac. It lets Claude or any other MCP client read and update **Apple Calendar** and **Reminders** through EventKit, and look things up in **Apple Maps** through MapKit. A menu bar app shows what it's doing.

<table>
<tr>
<td width="20%" valign="top">

### 🗓️ Calendar
List calendars, search events and create, move or delete them, including single occurrences of repeating events.

</td>
<td width="20%" valign="top">

### ✅ Reminders
Read lists, filter by due date or status, add to-dos with due dates, alerts or arrive/leave triggers, and tick them off.

</td>
<td width="20%" valign="top">

### 🗺️ Maps
Search places, look up addresses, get routes and travel times, check whether your day's meetings are reachable, and render map images.

</td>
<td width="20%" valign="top">

### 🔐 Private by default
Listens on localhost only. Every request needs a bearer token, and remote access goes through your own tailnet.

</td>
<td width="20%" valign="top">

### 🪶 Tiny & native
One Swift binary with zero dependencies. It runs as a login agent and keeps going after restarts.

</td>
</tr>
</table>

## 🚀 Quick start

```sh
git clone https://github.com/Kellojo/apple-mcp.git
cd apple-mcp
./install.sh
```

The installer:
- builds the server and installs it as a launchd user agent that starts at login;
- installs the menu bar app;
- prints your bearer token once.

When macOS asks for **Calendars** and **Reminders** access for *apple-mcp*, click **Allow**.

Then connect your client. For Claude Code:

```sh
claude mcp add --transport http apple http://127.0.0.1:3030/mcp \
  --header "Authorization: Bearer $(cat ~/Library/Application\ Support/apple-mcp/token)"
```

<details>
<summary><b>Other MCP clients (JSON config)</b></summary>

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

## ✨ Features

<table>
<tr>
<td width="50%" valign="top">

### Ask in plain language
"What's on this week?" or "remind me to buy wrapping paper on Friday" turns into `list_events` and `create_reminder` calls on your real calendars and lists.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/chat-dark.png">
  <img src="docs/screenshots/chat-light.png" alt="An AI assistant answering with apple-mcp tool calls">
</picture>

</td>
<td width="50%" valign="top">

### A menu bar app that shows what's going on
The menu bar app shows:
- an on/off switch;
- uptime, requests, tool calls and errors;
- a requests-per-minute chart for the last hour;
- the most used tools;
- which clients called recently (Tailscale users by name);
- Calendar and Reminders permission status.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/menubar-dark.png">
  <img src="docs/screenshots/menubar-light.png" alt="The apple-mcp menu bar panel with stats" width="340">
</picture>

</td>
</tr>
<tr>
<td width="50%" valign="top">

### Tailscale first, LAN if you want
The panel shows your `tailscale serve` HTTPS URL, which you copy with one click. A **Local network** switch also opens the server to your LAN; the token is still required.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/network-dark.png">
  <img src="docs/screenshots/network-light.png" alt="Tailscale URL and local network switch" width="340">
</picture>

</td>
<td width="50%" valign="top">

### Off means off
Switch the server off and it stays off, even after a reboot, until you switch it back on. "Rotate Token…" asks for confirmation, then issues a new token and restarts the server.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/off-dark.png">
  <img src="docs/screenshots/off-light.png" alt="The panel with the server switched off" width="340">
</picture>

</td>
</tr>
</table>

**And more:**
- 📄 **Paging.** Large results come with `total`, `truncated` and `nextOffset`, so your assistant never reads half a list without knowing it.
- 🔁 **Repeating events.** You can edit just one occurrence (`occurrenceStart`) or it and all later ones (`span: "future"`).
- 🔔 **Smart reminders.** A date-only due date makes an all-day reminder; a due time also adds an alert.
- 📚 **Every calendar type.** iCloud, CalDAV, Exchange, subscribed and birthday calendars show up, each tagged with its type.
- 🙈 **Masked logs.** The token only appears in logs as `AbCd…wXyZ`.
- 🛑 **Read-only mode.** `--read-only` leaves out every write tool.
- 🚗 **Leave-by times.** `get_eta` with `toEvent` counts back from an event's start: "when do I need to leave for my 3 pm?"
- 🧭 **Travel checks.** `check_schedule_travel` walks through a day and flags back-to-back meetings you can't physically get between. Online meetings are skipped.
- 📍 **Location reminders.** `locationTrigger` notifies you when you arrive at or leave a place.
- 🏷️ **Real event locations.** New event locations are looked up on Apple Maps and stored with coordinates, so Calendar shows a map and travel time.

## 🧠 How it works

```mermaid
flowchart LR
    subgraph clients [Your devices]
        A[Claude / MCP client<br/>on this Mac]
        B[MCP client on<br/>laptop, phone, NAS]
    end
    subgraph mac [Your Mac]
        TS[tailscale serve<br/>HTTPS :443]
        S[apple-mcp<br/>127.0.0.1:3030]
        EK[(EventKit<br/>Calendar & Reminders)]
        MK[MapKit]
        BAR[Menu bar app]
        LD[launchd agent]
    end
    A -- "Bearer token" --> S
    B -- "tailnet only" --> TS --> S
    S <--> EK
    S <--> MK -- "search, routes, tiles" --> AM[(Apple Maps<br/>servers)]
    BAR -- "GET /stats" --> S
    BAR -- "on / off" --> LD --> S
```

- **One process.** The server uses Network.framework for a minimal HTTP/1.1 listener and speaks MCP Streamable HTTP (stateless, JSON responses) on `/mcp`.
- **EventKit does the real work.** Calendar and Reminders data stays in Apple's own databases, which sync through iCloud as usual. apple-mcp keeps no copies.
- **MapKit for maps.** Place searches, routes and map images come from Apple Maps. No API key is needed. Results are cached in memory for a while (places for a day, travel times for 10 minutes), because Apple limits how many requests an app can make.
- **launchd keeps it alive.** The server runs as the user agent `local.apple-mcp`, and the menu bar app as `local.apple-mcp-bar`. Both start at login.

## 🧰 Tools

| Tool | Arguments |
|---|---|
| `list_reminder_lists` | none |
| `list_reminders` | `lists?`, `status?` (`incomplete`\|`completed`\|`all`), `dueAfter?`, `dueBefore?`, `search?`, `limit?`, `offset?` |
| `list_calendars` | none |
| `list_events` | `start?` (default: today), `end?` (default: start + 7 days), `calendars?`, `search?`, `limit?`, `offset?` |
| `create_reminder` | `title`, `list?`, `notes?`, `due?`, `priority?` (`none`\|`low`\|`medium`\|`high`), `url?` |
| `update_reminder` | `id`, plus any of the create fields, `completed?` |
| `delete_reminder` | `id` |
| `create_event` | `title`, `start`, `end?`, `allDay?`, `calendar?`, `location?`, `notes?`, `url?` |
| `update_event` | `id`, plus any of the create fields, `occurrenceStart?`, `span?` (`this`\|`future`) |
| `delete_event` | `id`, `occurrenceStart?`, `span?` |
| `search_places` | `query`, `near?`, `radiusKm?`, `limit?` |
| `geocode` | `address`, `limit?` |
| `reverse_geocode` | `latitude`, `longitude` |
| `get_directions` | `from`, `to` or `toEvent`, `occurrenceStart?`, `transport?` (`automobile`\|`walking`\|`cycling`), `departAt?` or `arriveBy?`, `alternatives?`, `steps?` |
| `get_eta` | `from`, `to` or `toEvent`, `occurrenceStart?`, `transport?` (adds `transit`), `departAt?` or `arriveBy?` |
| `check_schedule_travel` | `start?` (default: today), `end?`, `calendars?`, `transport?`, `origin?`, `bufferMinutes?` (default 5) |
| `map_snapshot` | `places?`, `center?`, `routeFrom?` + `routeTo?`, `transport?`, `spanKm?`, `width?`, `height?`, `style?` (`standard`\|`satellite`\|`hybrid`), `appearance?` |

With maps on, `create_reminder`/`update_reminder` also take `locationTrigger` (`{ place, on: "arrive"|"leave", radiusMeters? }`, `null` removes it), and `create_event`/`update_event` take `geocodeLocation?` (default `true`).

<details>
<summary><b>Details: dates, paging, updates</b></summary>

- Dates are ISO 8601: `2026-11-29`, `2026-11-29T09:00` or `2026-11-29T09:00:00+01:00`. A value without a zone uses local time.
- You can give lists and calendars by name or by id.
- List results include `count` (returned), `total` (all matches) and `truncated`. When `truncated` is true, the response also has `nextOffset`. Pass it back as `offset` to get the next batch.
- In updates, `null` clears an optional field.
- For all-day events, a date-only `end` is inclusive.
- `--read-only` leaves out the six write tools.

</details>

<details>
<summary><b>Details: maps</b></summary>

- A place can be an address, a place name ("Berlin Hauptbahnhof") or coordinates as `"lat,lon"`.
- The server can't see where you are, so routes always need a `from`. Your assistant will ask, or use an event's location.
- With `toEvent`, the destination is the event's location and arrival defaults to its start; the response includes `leaveBy`.
- Apple Maps only gives apps transit *travel times*, not step-by-step transit routes. Use `get_eta` with `transport: "transit"`.
- `map_snapshot` returns a JPEG with numbered pins (in the order of `places`) and an optional route line.
- `--no-maps` leaves out the seven maps tools and the location fields above.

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
> **Calling it from Docker?** Containers usually can't resolve MagicDNS names, even when the host runs Tailscale. Either add the name to `extra_hosts` (`<machine>.<tailnet>.ts.net:<100.x.y.z>`) or set `dns: [100.100.100.100]` for the container.

## 🔒 Security

- **Bearer token.** On first start, the server generates a random 256-bit token and stores it at `~/Library/Application Support/apple-mcp/token` (mode `0600`). It compares tokens in constant time. Requests without a valid token get `401`.
- **Rotation.** Use **Rotate Token…** in the menu bar app or run `apple-mcp --rotate-token`. Clients with the old token are rejected right away.
- **Masked logs.** `install.sh` prints the full token once. After that, logs and `install.sh status` only show `AbCd…wXyZ`.
- **No TLS on its own.** Keep the default localhost binding and let Tailscale (or a reverse proxy) provide HTTPS. LAN mode is plain HTTP.
- **macOS privacy.** Calendar and Reminders access goes through the normal TCC prompts and can be revoked in System Settings → Privacy & Security.
- **Maps lookups leave your Mac.** Unlike Calendar and Reminders, every maps call sends the places you ask about (searches, addresses, route endpoints, event locations being looked up) to Apple's map servers, the same way the Maps app does. apple-mcp never asks for your location. To keep everything on the Mac, use `--no-maps`.

## 🖥️ Running on a home server

apple-mcp is a good fit for an always-on Mac mini or Mac Studio.

- A launchd user agent starts once a user is logged in. Turn on **automatic login** in System Settings → Users & Groups (this requires FileVault to be off).
- In Energy settings, enable **Prevent automatic sleeping** and **Start up automatically after a power failure**.
- It can't run in Docker: EventKit needs macOS and the logged-in user's iCloud account.

> [!NOTE]
> **Subscribed calendars only show up if they're on the Mac.** Calendars you subscribed to on your iPhone are stored on that device unless you chose iCloud. Re-subscribe in Calendar on the Mac (File → New Calendar Subscription, Location: iCloud) to make them visible.

## 🛠️ Development

```sh
swift build -c release
.build/release/apple-mcp --port 3030          # foreground; Ctrl-C to stop
.build/release/apple-mcp-bar                  # the menu bar app
```

Server flags: `--host` (`APPLE_MCP_HOST`, default `127.0.0.1`), `--port` (`APPLE_MCP_PORT`, default `3030`), `--read-only`, `--no-maps` and `--rotate-token`.

> [!IMPORTANT]
> macOS ties Calendar and Reminders access to the exact binary. **Every rebuild means approving the permission dialogs again.** `install.sh` only replaces the installed binary when the build actually changed. When you run the server from a terminal, macOS asks for access on behalf of the terminal app instead.

```
Sources/
├── AppleMCP/        # the server: HTTP, MCP, EventKit, MapKit, token, stats
└── AppleMCPBar/     # the SwiftUI menu bar app
install.sh           # build + launchd install/uninstall/status
```

## 🤝 Contributing

Issues and pull requests are welcome. Keep it dependency-free, and test with `./install.sh` on a real Mac. EventKit behaves differently in sandboxes and CI.
