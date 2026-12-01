#!/bin/zsh
# Double-click to start apple-mcp in Terminal (Terminal then holds the Calendar/Reminders permission).
cd "${0:A:h}"
[[ -x .build/release/apple-mcp ]] || swift build -c release
exec .build/release/apple-mcp "$@"
