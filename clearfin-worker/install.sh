#!/bin/bash
# Sets up the Clearfin scan worker to run in the background on this Mac,
# starting at login and restarting if it ever stops.
set -euo pipefail
cd "$(dirname "$0")"
DIR="$(pwd)"

if ! command -v uv >/dev/null; then brew install uv; fi
[ -d .venv ] || uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python mlx-whisper requests

# Reads picture subtitles (Blu-ray) using Apple's built-in text recognition.
swiftc -O ocr/ocr.swift -o ocr/ocr

PLIST="$HOME/Library/LaunchAgents/com.clearfin.worker.plist"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.clearfin.worker</string>
  <key>ProgramArguments</key><array><string>$DIR/.venv/bin/python</string><string>$DIR/worker.py</string></array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/worker.log</string>
  <key>StandardErrorPath</key><string>$DIR/worker.log</string>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLISTEOF

launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed. Log: $DIR/worker.log"
