#!/bin/bash
# install.sh — set up venv + launchd agents.   Usage: ./install.sh [install|uninstall|status|restart]
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
AGENTS="$HOME/Library/LaunchAgents"
LABELS="com.cliqapk.webhook com.cliqapk.ngrok"
DOMAIN_ID="gui/$(id -u)"

unload() { for l in $LABELS; do launchctl bootout "$DOMAIN_ID/$l" 2>/dev/null || true; done; }

case "${1:-install}" in
  uninstall)
    unload; for l in $LABELS; do rm -f "$AGENTS/$l.plist"; done
    echo "Removed launchd agents."; exit 0 ;;
  status)
    for l in $LABELS; do launchctl print "$DOMAIN_ID/$l" 2>/dev/null | grep -E '^\s*(state|pid|last exit code)' | sed "s/^/$l: /" || echo "$l: not loaded"; done
    curl -s "http://127.0.0.1:$(grep '^LISTEN_PORT=' "$DIR/config.env" | cut -d'"' -f2)/health"; echo; exit 0 ;;
  restart)
    for l in $LABELS; do launchctl kickstart -k "$DOMAIN_ID/$l"; done; echo "Restarted."; exit 0 ;;
esac

[ -f "$DIR/config.env" ] || { echo "Create config.env first: cp config.env.example config.env"; exit 1; }
chmod 600 "$DIR/config.env"
# shellcheck disable=SC1091
source "$DIR/config.env"
[ ${#BUILD_TOKEN} -ge 32 ] || { echo "Set BUILD_TOKEN in config.env (openssl rand -hex 32)"; exit 1; }
NGROK_BIN="$(command -v ngrok || true)"
[ -n "$NGROK_BIN" ] || { echo "ngrok not found: brew install ngrok"; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found: brew install python"; exit 1; }
command -v rclone >/dev/null || { echo "rclone not found: brew install rclone, then rclone config (see README)"; exit 1; }
[ -n "$CLIQ_WEBHOOK_URL" ] || { echo "Set CLIQ_WEBHOOK_URL in config.env"; exit 1; }

mkdir -p "$DIR/logs" "$DIR/.state" "$AGENTS"
chmod +x "$DIR/build_and_send_cliq.sh" "$DIR/webhook_server.py"
[ -d "$DIR/.venv" ] || python3 -m venv "$DIR/.venv"
"$DIR/.venv/bin/pip" install -q --upgrade pip
"$DIR/.venv/bin/pip" install -q -r "$DIR/requirements.txt"

unload
for l in $LABELS; do
  sed -e "s|__DIR__|$DIR|g" -e "s|__HOME__|$HOME|g" -e "s|__NGROK_BIN__|$NGROK_BIN|g" \
      -e "s|__NGROK_DOMAIN__|$NGROK_DOMAIN|g" -e "s|__PORT__|$LISTEN_PORT|g" \
      "$DIR/launchd/$l.plist" > "$AGENTS/$l.plist"
  plutil -lint "$AGENTS/$l.plist" >/dev/null
  launchctl bootstrap "$DOMAIN_ID" "$AGENTS/$l.plist"
done
sleep 3
echo "Installed. Health check:"
curl -s "http://127.0.0.1:$LISTEN_PORT/health" && echo
echo "Public URL: https://$NGROK_DOMAIN/trigger-apk"
