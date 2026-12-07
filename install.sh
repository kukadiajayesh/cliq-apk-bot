#!/bin/bash
# install.sh — set up venv + launchd agents.   Usage: ./install.sh [install|uninstall|status|restart|deluge [mention|participation]] | sudo ./install.sh [keepawake|keepawake-off]
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
AGENTS="$HOME/Library/LaunchAgents"
LOGDIR="$HOME/Library/Logs/cliq-apk-bot"   # launchd can't write under ~/Documents
LABELS="com.cliqapk.webhook com.cliqapk.ngrok"
DOMAIN_ID="gui/$(id -u)"

unload() { for l in $LABELS; do launchctl bootout "$DOMAIN_ID/$l" 2>/dev/null || true; done; }

render_deluge() {   # fill the Deluge template from config.env (token never stored in the template)
  python3 - "$DIR/config.env" "$1" <<'PY'
import shlex, sys
cfg = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if line and not line.startswith("#") and "=" in line:
        k, v = line.split("=", 1)
        parts = shlex.split(v, comments=True)
        cfg[k.strip()] = parts[0] if parts else ""
tok = cfg.get("BUILD_TOKEN", "")
if len(tok) < 32:
    sys.exit("BUILD_TOKEN missing in config.env")
emails = [e.strip() for e in cfg.get("ALLOWED_EMAILS", "").split(",") if e.strip()]
allowed = "{" + ",".join('"%s"' % e for e in emails) + "}" if emails else "List()"
out = open(sys.argv[2]).read()
for key, val in {"__BUILD_TOKEN__": tok, "__NGROK_DOMAIN__": cfg.get("NGROK_DOMAIN", ""),
                 "__BUILD_BRANCH__": cfg.get("GIT_BRANCH", ""), "__GRADLE_TASK__": cfg.get("GRADLE_TASK", ""),
                 "__ALLOWED_EMAILS__": allowed,
                 "__MENTION_USER_ID__": cfg.get("MENTION_USER_ID", ""),
                 "__MENTION_NAME__": cfg.get("MENTION_NAME", "")}.items():
    out = out.replace(key, val)
if "__" in out.split("response = Map();")[0].replace("__init__", ""):
    left = [l for l in out.splitlines() if "= \"__" in l or "= __" in l]
    if left:
        sys.exit("Unfilled placeholders (set them in config.env): " + "; ".join(left))
sys.stdout.write(out)
PY
}

KA_DIR="/Library/Application Support/cliq-apk-bot"
KA_PLIST="/Library/LaunchDaemons/com.cliqapk.keepawake.plist"

case "${1:-install}" in
  keepawake)   # root daemon: stay awake with the lid closed, but only on AC power
    [ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo ./install.sh keepawake"; exit 1; }
    # Root runs a root-owned copy, never the user-writable one in this folder
    mkdir -p "$KA_DIR"
    install -o root -g wheel -m 755 "$DIR/keepawake.sh" "$KA_DIR/keepawake.sh"
    install -o root -g wheel -m 644 "$DIR/launchd/com.cliqapk.keepawake.plist" "$KA_PLIST"
    plutil -lint "$KA_PLIST" >/dev/null
    launchctl bootout system/com.cliqapk.keepawake 2>/dev/null || true
    launchctl bootstrap system "$KA_PLIST"
    sleep 2
    echo "Keep-awake installed. Power: $(pmset -g ps | head -n 1 | sed "s/Now drawing from //; s/'//g")  SleepDisabled: $(pmset -g | awk '/SleepDisabled/ {print $2}')"
    echo "Log: /Library/Logs/cliq-apk-keepawake.log"
    exit 0 ;;
  keepawake-off)
    [ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo ./install.sh keepawake-off"; exit 1; }
    launchctl bootout system/com.cliqapk.keepawake 2>/dev/null || true
    rm -f "$KA_PLIST"; rm -rf "$KA_DIR"
    pmset -a disablesleep 0
    echo "Keep-awake removed; normal sleep restored."
    exit 0 ;;
  deluge)
    [ -f "$DIR/config.env" ] || { echo "Create config.env first"; exit 1; }
    case "${2:-mention}" in
      mention)       TPL="$DIR/deluge_bot_mention_handler.dg";       HANDLER="Mention Handler" ;;
      participation) TPL="$DIR/deluge_bot_participation_handler.dg"; HANDLER="Participation Handler" ;;
      *) echo "Usage: ./install.sh deluge [mention|participation]"; exit 1 ;;
    esac
    if command -v pbcopy >/dev/null; then
      render_deluge "$TPL" | pbcopy
      echo "$HANDLER code (with your BUILD_TOKEN from config.env) copied to the clipboard."
      echo "Paste it into Cliq: Bots & Tools -> BuildApk -> Edit Handlers -> $HANDLER -> Edit Code, then Save."
    else
      render_deluge "$TPL"
    fi
    exit 0 ;;
  uninstall)
    unload; for l in $LABELS; do rm -f "$AGENTS/$l.plist"; done
    echo "Removed launchd agents."; exit 0 ;;
  status)
    for l in $LABELS; do launchctl print "$DOMAIN_ID/$l" 2>/dev/null | grep -E '^\s*(state|pid|last exit code)' | sed "s/^/$l: /" || echo "$l: not loaded"; done
    echo "keep-awake: $(launchctl print system/com.cliqapk.keepawake >/dev/null 2>&1 && echo installed || echo 'not installed') · SleepDisabled=$(pmset -g | awk '/SleepDisabled/ {print $2}')"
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

mkdir -p "$DIR/logs" "$DIR/.state" "$AGENTS" "$LOGDIR"
chmod +x "$DIR/build_and_send_cliq.sh" "$DIR/webhook_server.py"
[ -d "$DIR/.venv" ] || python3 -m venv "$DIR/.venv"
"$DIR/.venv/bin/pip" install -q --upgrade pip
"$DIR/.venv/bin/pip" install -q -r "$DIR/requirements.txt"

unload
for l in $LABELS; do
  sed -e "s|__DIR__|$DIR|g" -e "s|__LOGDIR__|$LOGDIR|g" -e "s|__HOME__|$HOME|g" -e "s|__NGROK_BIN__|$NGROK_BIN|g" \
      -e "s|__NGROK_DOMAIN__|$NGROK_DOMAIN|g" -e "s|__PORT__|$LISTEN_PORT|g" \
      "$DIR/launchd/$l.plist" > "$AGENTS/$l.plist"
  plutil -lint "$AGENTS/$l.plist" >/dev/null
  launchctl bootstrap "$DOMAIN_ID" "$AGENTS/$l.plist"
done
sleep 3
echo "Installed. Health check:"
curl -s "http://127.0.0.1:$LISTEN_PORT/health" && echo
echo "Public URL: https://$NGROK_DOMAIN/trigger-apk"
