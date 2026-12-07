#!/bin/zsh
# Install apple-mcp as a launchd user agent: starts at login, restarts if it stops.
#
#   ./install.sh [install] [--host 127.0.0.1] [--port 3030] [--lan|--tailscale-only] [--read-only] [--no-maps] [--mail] [--mail-accounts a,b] [--mail-write] [--mail-codes] [--no-menubar]
#                                                               build, install and (re)start
#   ./install.sh uninstall                                      stop and remove the agent
#   ./install.sh status                                         show state, token and recent log
#
set -euo pipefail

LABEL="local.apple-mcp"
REPO="${0:A:h}"
APP_DIR="$HOME/Library/Application Support/apple-mcp"
BIN="$APP_DIR/bin/apple-mcp"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/apple-mcp.log"
BAR_LABEL="local.apple-mcp-bar"
BAR_BIN="$APP_DIR/bin/apple-mcp-bar"
BAR_PLIST="$HOME/Library/LaunchAgents/$BAR_LABEL.plist"
DOMAIN="gui/$(id -u)"

cmd="install"
if [[ $# -gt 0 && "$1" != --* ]]; then cmd="$1"; shift; fi

stop_agent() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; }
stop_bar() { launchctl bootout "$DOMAIN/$BAR_LABEL" 2>/dev/null || true; }

case "$cmd" in
install)
  # Keep the current host (e.g. "Local network" switched on in the menu bar app) unless told otherwise.
  host="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$PLIST" 2>/dev/null || echo 127.0.0.1)"
  [[ "$host" == --* || -z "$host" ]] && host="127.0.0.1"
  port="3030"; extra=""; menubar=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host) host="$2"; shift 2 ;;
      --lan) host="0.0.0.0"; shift ;;
      --tailscale-only) host="127.0.0.1"; shift ;;
      --port) port="$2"; shift 2 ;;
      --read-only) extra+="    <string>--read-only</string>"$'\n'; shift ;;
      --no-maps|--no-calendar|--no-reminders|--no-mail) extra+="    <string>$1</string>"$'\n'; shift ;;
      --mail|--mail-write|--mail-codes) extra+="    <string>$1</string>"$'\n'; shift ;;
      --mail-accounts) extra+="    <string>--mail-accounts</string><string>$2</string>"$'\n'; shift 2 ;;
      --no-menubar) menubar=0; shift ;;
      *) echo "unknown option $1" >&2; exit 1 ;;
    esac
  done

  echo "==> Building"
  (cd "$REPO" && swift build -c release)

  stop_agent
  mkdir -p "${BIN:h}" "${PLIST:h}" "${LOG:h}"
  # macOS ties the Calendar/Reminders permission to the exact binary, so only replace it when
  # the build changed; every replacement means approving the permission dialogs again.
  if [[ -f "$BIN.src" ]] && cmp -s "$REPO/.build/release/apple-mcp" "$BIN.src"; then
    echo "==> Binary unchanged, keeping $BIN"
  else
    echo "==> Installing to $BIN (macOS will ask for Calendar/Reminders access again)"
    cp "$REPO/.build/release/apple-mcp" "$BIN.tmp"
    codesign --force --sign - --identifier "$LABEL" "$BIN.tmp"
    mv -f "$BIN.tmp" "$BIN"
    cp "$REPO/.build/release/apple-mcp" "$BIN.src"
  fi

  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "error: port $port is already in use (another apple-mcp running in Terminal?). Stop it and re-run." >&2
    exit 1
  fi

  echo "==> Writing $PLIST"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
    <string>--host</string><string>$host</string>
    <string>--port</string><string>$port</string>
$extra
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF

  echo "==> Starting"
  : > "$LOG"
  launchctl enable "$DOMAIN/$LABEL"   # undo a previous "off" from the menu bar app
  launchctl bootstrap "$DOMAIN" "$PLIST"
  launchctl kickstart -k "$DOMAIN/$LABEL" >/dev/null

  for _ in {1..20}; do grep -q "listening" "$LOG" 2>/dev/null && break; sleep 0.5; done
  if ! grep -q "listening" "$LOG" 2>/dev/null; then
    echo "error: server did not start; see $LOG" >&2; tail -20 "$LOG" >&2; exit 1
  fi

  stop_bar
  if (( menubar )); then
    echo "==> Installing menu bar app"
    cp "$REPO/.build/release/apple-mcp-bar" "$BAR_BIN.tmp"
    codesign --force --sign - --identifier "$BAR_LABEL" "$BAR_BIN.tmp"
    mv -f "$BAR_BIN.tmp" "$BAR_BIN"
    # KeepAlive only on crash: "Quit" in the menu keeps it closed until the next login.
    cat > "$BAR_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$BAR_LABEL</string>
  <key>ProgramArguments</key><array><string>$BAR_BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
EOF
    launchctl bootstrap "$DOMAIN" "$BAR_PLIST"
  else
    rm -f "$BAR_PLIST" "$BAR_BIN"
  fi

  echo
  echo "apple-mcp is running at http://$host:$port/mcp and will start at every login."
  echo "If macOS shows Calendar/Reminders access prompts, click Allow."
  echo "Token: $(cat "$APP_DIR/token")   (shown here only; the log masks it)"
  echo "Log:   $LOG"
  ;;

uninstall)
  stop_agent; stop_bar
  rm -f "$PLIST" "$BIN" "$BIN.src" "$BAR_PLIST" "$BAR_BIN"
  echo "Removed the agents and binaries. Token kept at $APP_DIR/token (delete it to reset)."
  ;;

status)
  if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    launchctl print "$DOMAIN/$LABEL" | grep -E "^\s+(state|pid|last exit code) =" || true
  else
    echo "not installed / not loaded"
  fi
  [[ -f "$APP_DIR/token" ]] && echo "token: $(cut -c1-4 "$APP_DIR/token")…  (full: $APP_DIR/token)"
  [[ -f "$LOG" ]] && { echo "--- $LOG (last 10 lines)"; tail -10 "$LOG"; }
  ;;

*)
  echo "usage: $0 [install|uninstall|status] [--host H] [--port P] [--lan|--tailscale-only] [--read-only] [--no-maps] [--mail] [--mail-accounts a,b] [--mail-write] [--mail-codes] [--no-menubar]" >&2; exit 1 ;;
esac
