#!/bin/bash
# build_and_send_cliq.sh — check branch, pull, build the APK, upload to Google Drive,
# post the link to a Zoho Cliq channel. Any failure posts an alert to the channel.
# Works with macOS's default bash 3.2. Requester info arrives via env vars
# REQUESTER_NAME / REQUESTER_EMAIL (set by webhook_server.py), never via argv.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.env}"
STATE_DIR="$SCRIPT_DIR/.state"
LOG_DIR="$SCRIPT_DIR/logs"
mkdir -p "$STATE_DIR" "$LOG_DIR"

[ -f "$CONFIG_FILE" ] || { echo "Missing $CONFIG_FILE" >&2; exit 2; }
# shellcheck disable=SC1090
source "$CONFIG_FILE"

export JAVA_HOME ANDROID_HOME
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export PATH="$JAVA_HOME/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

REQUESTER_NAME="${REQUESTER_NAME:-manual run}"
BUILD_ID="${BUILD_ID:-$(date +%Y%m%d-%H%M%S)}"
LOG_FILE="$LOG_DIR/build-$BUILD_ID.log"
# Branch to build: what the requester asked for, else the default from config.env
BRANCH="${REQUESTED_BRANCH:-$GIT_BRANCH}"

exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== Build $BUILD_ID requested by $REQUESTER_NAME in ${REPLY_CHAT_TITLE:-${REPLY_CHAT_ID:-default channel}} at $(date) ==="

# ---------- helpers ----------
post_message() {   # post_message "text" -> the channel that asked, else the default channel
  local body url path
  body=$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$1")
  for path in ${REPLY_CHANNEL:+"/api/v2/channelsbyname/$REPLY_CHANNEL/message"} \
              ${REPLY_CHAT_ID:+"/api/v2/chats/$REPLY_CHAT_ID/message"}; do
    # Same host + zapikey (+ bot_unique_name) as CLIQ_WEBHOOK_URL, different target
    url=$(python3 -c 'import sys,urllib.parse as u; p=u.urlsplit(sys.argv[1]); print(u.urlunsplit((p.scheme,p.netloc,sys.argv[2],p.query,"")))' "$CLIQ_WEBHOOK_URL" "$path")
    if curl -sS --fail --max-time 30 -H "Content-Type: application/json" -d "$body" "$url" >/dev/null; then
      return 0
    fi
    echo "WARN: could not post via $path" >&2
  done
  curl -sS --fail --max-time 30 -H "Content-Type: application/json" \
    -d "$body" "$CLIQ_WEBHOOK_URL" >/dev/null || echo "WARN: could not post to Cliq" >&2
}

STEP="startup"
on_error() {
  local rc=$?
  sleep 1   # let tee flush
  local tail_log; tail_log=$(grep -v '^\s*$' "$LOG_FILE" | tail -n 20 | cut -c1-250)
  post_message "❌ APK build $BUILD_ID (${BRANCH:-?}) FAILED at: $STEP (exit $rc)
Requested by: $REQUESTER_NAME
\`\`\`
$tail_log
\`\`\`
Full log on build Mac: $LOG_FILE"
  exit "$rc"
}
trap on_error ERR

if [ -n "${WAS_QUEUED:-}" ]; then
  post_message "▶️ Starting the queued build of \`$BRANCH\` requested by $REQUESTER_NAME. The Drive link follows when it's ready."
fi

# ---------- 1. Check out the requested branch (bot-only worktree) ----------
STEP="branch check"
cd "$PROJECT_DIR"
# Safety: only ever force-switch a worktree that was set up for the bot,
# so a misconfigured PROJECT_DIR can never wipe someone's work.
OWNER_MARKER="$(git rev-parse --absolute-git-dir)/apk-bot-owned"
if [ ! -f "$OWNER_MARKER" ]; then
  echo "$PROJECT_DIR is not marked as the bot's worktree ($OWNER_MARKER missing). See README: 'Create the build worktree'."; false
fi
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "Invalid branch name: $BRANCH"; false
fi

STEP="fetch $GIT_REMOTE/$BRANCH"
if ! git fetch --no-tags "$GIT_REMOTE" "refs/heads/$BRANCH"; then
  echo "Branch '$BRANCH' was not found on $GIT_REMOTE."; false
fi
git checkout --force --detach FETCH_HEAD
COMMIT_SHA="$(git rev-parse --short HEAD)"
COMMIT_MSG="$(git log -1 --pretty=%s | cut -c1-100)"
echo "Building $BRANCH @ $COMMIT_SHA — $COMMIT_MSG"

# ---------- 2. Copy gitignored build inputs from the main checkout ----------
STEP="sync ignored files"
if [ -n "${SYNC_FROM_DIR:-}" ]; then
  for rel in $SYNC_PATHS; do
    src="$SYNC_FROM_DIR/$rel"
    if [ -d "$src" ]; then
      mkdir -p "$PROJECT_DIR/$rel"
      cp -Rp "$src/." "$PROJECT_DIR/$rel/"
    elif [ -f "$src" ]; then
      mkdir -p "$(dirname "$PROJECT_DIR/$rel")"
      cp -p "$src" "$PROJECT_DIR/$rel"
    else
      echo "Required file missing in $SYNC_FROM_DIR: $rel"; false
    fi
  done
fi
STEP="verify build inputs"
for rel in $SYNC_PATHS; do
  [ -e "$PROJECT_DIR/$rel" ] || { echo "Missing in build worktree: $rel"; false; }
done
echo "All $(echo $SYNC_PATHS | wc -w | tr -d ' ') required config paths present"

# ---------- 3. Build ----------
STEP="gradle $GRADLE_TASK"
MARKER="$STATE_DIR/build-start-marker"; touch "$MARKER"
# shellcheck disable=SC2086
./gradlew $GRADLE_TASK $GRADLE_ARGS

# ---------- 4. Find the fresh APK ----------
STEP="locate APK"
# Gradle succeeded, so the APK in the output dir is current even when every task was
# UP-TO-DATE (Gradle then leaves the file untouched, so don't require it to be newer).
APK=$(find "$PROJECT_DIR/$APK_SEARCH_DIR" -maxdepth 1 -type f -name '*.apk' -print0 2>/dev/null \
      | xargs -0 ls -t 2>/dev/null | head -n 1 || true)
[ -n "$APK" ] || { echo "No .apk found in $APK_SEARCH_DIR"; false; }
[ "$APK" -nt "$MARKER" ] && echo "Fresh APK built" || echo "Gradle was UP-TO-DATE; using existing APK"
SIZE=$(stat -f%z "$APK" 2>/dev/null || stat -c%s "$APK")
SIZE_MB=$(awk "BEGIN{printf \"%.0f\", $SIZE/1048576}")
SHORT_SHA=$(git rev-parse --short HEAD)
DRIVE_NAME="mkb-${BRANCH//\//-}-${SHORT_SHA}-${BUILD_ID}.apk"
echo "Built: $APK (${SIZE_MB} MB) -> $DRIVE_NAME"

# ---------- 5. Upload to Google Drive ----------
STEP="Google Drive upload"
DEST="$RCLONE_REMOTE:$DRIVE_FOLDER/$DRIVE_NAME"
rclone copyto "$APK" "$DEST" --drive-chunk-size 64M --retries 3 --stats-one-line --stats 30s

STEP="Google Drive link"
if [ "${DRIVE_PUBLIC_LINK:-false}" = "true" ]; then
  LINK=$(rclone link "$DEST")          # anyone with the link can download
else
  FILE_ID=$(rclone lsjson --stat "$DEST" | python3 -c 'import json,sys; print(json.load(sys.stdin)["ID"])')
  LINK="https://drive.google.com/file/d/$FILE_ID/view"   # access via the shared folder
fi
[ -n "$LINK" ] || { echo "Empty Drive link"; false; }

# ---------- 6. Tell the channel ----------
STEP="post to Cliq"
NOTE=""
if [ -n "${FALLBACK_FROM:-}" ]; then
  NOTE="
ℹ️ Couldn't find a branch for \"$FALLBACK_FROM\" on $GIT_REMOTE, so this is the default branch."
fi
post_message "✅ *APK ready* 🤖 — $GRADLE_TASK

🌿 *Branch:* $BRANCH
🔖 *Commit:* $COMMIT_SHA
💬 $COMMIT_MSG

📦 *Size:* ${SIZE_MB} MB
🙋 *Requested by:* $REQUESTER_NAME$NOTE

📥 *Download:* $LINK"

# ---------- housekeeping ----------
if [ -n "${DRIVE_RETENTION:-}" ]; then
  rclone delete "$RCLONE_REMOTE:$DRIVE_FOLDER" --min-age "$DRIVE_RETENTION" --include '*.apk' || true
fi
ls -t "$LOG_DIR"/build-*.log 2>/dev/null | tail -n +31 | while read -r f; do rm -f "$f"; done
echo "=== Done: $LINK ==="
