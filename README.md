# apple-mcp

A read-only [MCP](https://modelcontextprotocol.io) server for Apple **Reminders** and **Calendar** on macOS.
It's a single Swift binary with no dependencies, built on EventKit and Network.framework. It serves MCP Streamable HTTP and requires a bearer token.

## Build & run

```sh
swift build -c release
.build/release/apple-mcp            # http://127.0.0.1:3030/mcp
```

Or double-click `run.command` to build if needed and run it in Terminal.

Options: `--host <addr>` (`APPLE_MCP_HOST`, default `127.0.0.1`), `--port <n>` (`APPLE_MCP_PORT`, default `3030`), `--rotate-token`.

On first launch, macOS asks for Calendars and Reminders access for the app you started the server from (e.g. Terminal).
If you deny it, re-enable it in **System Settings → Privacy & Security → Calendars / Reminders**, then restart the server.

## Auth

On first start, a random 256-bit token is generated and stored at
`~/Library/Application Support/apple-mcp/token` (mode `0600`). It is printed on every startup.
Every request must send `Authorization: Bearer <token>`; otherwise the server returns `401`. To replace the token, run `--rotate-token`.

## Tools

| Tool | Arguments |
|---|---|
| `list_reminder_lists` | none |
| `list_reminders` | `lists?`, `status?` (`incomplete`\|`completed`\|`all`), `dueAfter?`, `dueBefore?`, `search?`, `limit?` |
| `list_calendars` | none |
| `list_events` | `start?` (default: today), `end?` (default: start + 7 days), `calendars?`, `search?`, `limit?` |

Dates are ISO 8601 (`2026-11-29`, `2026-11-29T09:00`, `2026-11-29T09:00:00+01:00`). A value without a zone uses local time.
Lists and calendars can be given by name or id.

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

## Remote access via Tailscale

Leave the server bound to `127.0.0.1` and let Tailscale provide HTTPS, so only your own devices can reach it:

```sh
TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
$TS serve --bg --https=443 http://127.0.0.1:3030   # survives reboots
$TS serve status
$TS serve --https=443 off                          # to stop exposing it
```

Clients then use `https://<machine>.<tailnet>.ts.net/mcp` with the same bearer token.
