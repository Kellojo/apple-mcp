<img src="assets/logo.svg" width="64" alt="">

# apple-mcp

An [MCP](https://modelcontextprotocol.io) server to read and write Apple **Reminders** and **Calendar** on macOS.
It's a single Swift binary with no dependencies, built on EventKit and Network.framework. It serves MCP Streamable HTTP and requires a bearer token.

## Install as a background service

```sh
./install.sh                 # build, install, start now and at every login (+ menu bar app)
./install.sh status          # state, token, recent log
./install.sh uninstall
```

`install.sh` installs the binary to `~/Library/Application Support/apple-mcp/bin/`. It runs as a launchd user agent (`local.apple-mcp`) that starts at login and restarts if it stops. The log is at `~/Library/Logs/apple-mcp.log`.
You can pass `--lan` / `--tailscale-only`, `--host`, `--port`, `--read-only` and `--no-menubar` to `install.sh`. Re-running it keeps the current network mode unless you pass one of these.

On first start, macOS asks for Calendars and Reminders access for **apple-mcp**; click Allow.
macOS ties that permission to the exact binary, so **every update to the code means approving the dialogs again**. Re-running `install.sh` without code changes keeps the existing binary and doesn't ask.
Until you answer the dialogs, tools return a "waiting for permission" error.

**Starting at boot:** a user agent runs once a user is logged in. For a headless server, enable automatic login (System Settings → Users & Groups; requires FileVault to be off). Also turn on "Prevent automatic sleeping" and "Start up automatically after a power failure" in the Energy settings.

## Menu bar app

`install.sh` also installs a small menu bar app (`apple-mcp-bar`, also started at login). The icon shows a check mark while the server runs and is dimmed when it's off. Click it for:

- **An on/off switch.** Off stops the background service and keeps it off after restarts until you switch it back on (or re-run `install.sh`).
- **Stats since the server started:** requests, tool calls, errors (failed calls and rejected tokens), a requests-per-minute chart for the last hour, the most used tools, permission status and recent clients. Tailscale callers are shown by name.
- **Shortcuts:** copy the local or Tailscale URL, copy the bearer token, open the log.
- **Rotate Token…:** after a confirmation, writes a new token, restarts the server and copies the new token to the clipboard. Clients using the old token are rejected until you update them.

"Quit" closes only the menu bar app; the server keeps running. The app reads the stats from `GET /stats` on the server, which needs the same bearer token.

## Run in the foreground

```sh
swift build -c release
.build/release/apple-mcp            # http://127.0.0.1:3030/mcp
```

Options: `--host <addr>` (`APPLE_MCP_HOST`, default `127.0.0.1`), `--port <n>` (`APPLE_MCP_PORT`, default `3030`), `--read-only`, `--rotate-token`.
When run from a terminal, the permission dialogs are shown for the terminal app instead.

## Auth

On first start, a random 256-bit token is generated and stored at
`~/Library/Application Support/apple-mcp/token` (mode `0600`). `install.sh` prints it once. The server log only shows a masked version (e.g. `AbCd…wXyZ`), and the menu bar app has a "Copy Token" button.
Every request must send `Authorization: Bearer <token>`; otherwise the server returns `401`. To replace the token, run `--rotate-token`.

## Tools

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

The write tools are left out when the server runs with `--read-only`.

Dates are ISO 8601 (`2026-11-29`, `2026-11-29T09:00`, `2026-11-29T09:00:00+01:00`). A value without a zone uses local time.
Lists and calendars can be given by name or id.

List results include `count` (returned), `total` (all matches) and `truncated`. When `truncated` is true, the response also has `nextOffset`; pass it as `offset` to get the next batch, or narrow the query.

Writing:
- A `due` date without a time makes an all-day reminder. With a time, the reminder also gets an alert at that time.
- In updates, passing `null` clears an optional field.
- For repeating events, `occurrenceStart` (the event's `start` from `list_events`) selects which occurrence to change. `span: "future"` also changes the later ones.
- For all-day events, a date-only `end` is inclusive.

## Client config

Claude Code:

```sh
claude mcp add --transport http apple http://127.0.0.1:3030/mcp --header "Authorization: Bearer $(cat ~/Library/Application\ Support/apple-mcp/token)"
```

Generic JSON config:

```json
{ "mcpServers": { "apple": { "type": "http", "url": "http://127.0.0.1:3030/mcp",
  "headers": { "Authorization": "Bearer <token>" } } } }
```

There is no TLS. If you bind to a non-loopback address, put the server behind something that terminates HTTPS (e.g. Tailscale or a reverse proxy).

## Network access

By default the server only listens on `127.0.0.1`. From other devices, the only way in is HTTPS through `tailscale serve` (see below), so it's reachable from this Mac and your tailnet only.

To also allow your local network, switch on **Local network** in the menu bar app, or run `./install.sh --lan`. The server then listens on all interfaces over plain HTTP (`http://<lan-ip>:3030/mcp`), and the bearer token is still required. Switch it off again, or run `./install.sh --tailscale-only`.

## Remote access via Tailscale

Leave the server bound to `127.0.0.1` and let Tailscale provide HTTPS, so only your own devices can reach it:

```sh
TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
$TS serve --bg --https=443 http://127.0.0.1:3030   # survives reboots
$TS serve status
$TS serve --https=443 off                          # to stop exposing it
```

Clients then use `https://<machine>.<tailnet>.ts.net/mcp` with the same bearer token.
