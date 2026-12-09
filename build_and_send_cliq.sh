#!/bin/bash
# build_and_send_cliq.sh — check branch, pull, build the APK, upload to Google Drive,
# post the link to a Zoho Cliq channel. Any failure posts an alert to the channel.
# With Cliq OAuth set up (cliq.py), one message shows the progress and is edited in place.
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

# ---------- progress message (one Cliq message, edited at each stage) ----------
CLIQ_PY="$SCRIPT_DIR/cliq.py"
PROGRESS_CHAT_ID="${PROGRESS_CHAT_ID:-}"
PROGRESS_MSG_ID="${PROGRESS_MSG_ID:-}"
STAGES=("Fetch branch" "Copy config files" "Gradle build" "Upload to Google Drive")
STAGE_NOTES=("" "" "" "")
CUR_STAGE=-1
TICKER_PID=""

progress_text() {   # progress_text <current stage> [failed]  -> checklist text
  local i mark note out="🔨 *APK build* · \`$BRANCH\` · for $REQUESTER_NAME"
  for i in 0 1 2 3; do
    if [ "$i" -lt "$1" ]; then mark="✅"
    elif [ "$i" -eq "$1" ]; then mark="${2:+❌}"; mark="${mark:-⏳}"
    else mark="▫️"; fi
    note="${STAGE_NOTES[$i]}"
    out="$out
$mark ${STAGES[$i]}${note:+ — $note}"
  done
  printf '%s' "$out"
}

edit_progress() {   # edit_progress "text" -> 0 if the progress message was updated
  [ -n "$PROGRESS_MSG_ID" ] || return 1
  python3 "$CLIQ_PY" edit "$PROGRESS_CHAT_ID" "$PROGRESS_MSG_ID" "$1" || return 1
}

stage() {   # stage <index>: mark earlier stages done, this one in progress
  CUR_STAGE=$1
  edit_progress "$(progress_text "$CUR_STAGE")" || true
}

stop_ticker() {
  # Kill its in-flight edit too, so a stale "Gradle build" update can't land after a later one
  if [ -n "$TICKER_PID" ]; then
    pkill -P "$TICKER_PID" 2>/dev/null || true
    kill "$TICKER_PID" 2>/dev/null || true
    wait "$TICKER_PID" 2>/dev/null || true
    TICKER_PID=""
  fi
}

finish_message() {   # final ✅/❌ text: replaces the progress message, else a new post
  stop_ticker
  edit_progress "$1" || post_message "$1"
}

# No message from the webhook server (manual run, or its post failed): try to post one now
if [ -z "$PROGRESS_MSG_ID" ] && [ -f "$CLIQ_PY" ]; then
  if ids=$(python3 "$CLIQ_PY" post "${REPLY_CHANNEL:-}" "${REPLY_CHAT_ID:-}" "$(progress_text 0)" 2>/dev/null); then
    IFS=$'\t' read -r PROGRESS_CHAT_ID PROGRESS_MSG_ID <<<"$ids"
  fi
fi

STEP="startup"
on_error() {
  local rc=$?
  trap - ERR
  stop_ticker
  sleep 1   # let tee flush
  local tail_log; tail_log=$(grep -v '^\s*$' "$LOG_FILE" | tail -n 20 | cut -c1-200)
  local checklist=""
  if [ -n "$PROGRESS_MSG_ID" ] && [ "$CUR_STAGE" -ge 0 ]; then
    checklist="$(progress_text "$CUR_STAGE" failed)
"
  fi
  finish_message "${checklist}❌ APK build $BUILD_ID (${BRANCH:-?}) FAILED at: $STEP (exit $rc)
Requested by: $REQUESTER_NAME
\`\`\`
$tail_log
\`\`\`
Full log on build Mac: $LOG_FILE"
  exit "$rc"
}
trap on_error ERR
trap stop_ticker EXIT

if [ -n "$PROGRESS_MSG_ID" ]; then
  stage 0
elif [ -n "${WAS_QUEUED:-}" ]; then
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
STAGE_NOTES[0]="$COMMIT_SHA"

# ---------- 2. Copy gitignored build inputs from the main checkout ----------
STEP="sync ignored files"
stage 1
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
stage 2
MARKER="$STATE_DIR/build-start-marker"; touch "$MARKER"
GRADLE_START=$(date +%s)
if [ -n "$PROGRESS_MSG_ID" ]; then   # show the elapsed time while Gradle runs
  ( trap - ERR
    while sleep 60 && kill -0 $$ 2>/dev/null; do   # stop if the build script is gone
      STAGE_NOTES[2]="$(( ($(date +%s) - GRADLE_START) / 60 )) min"
      edit_progress "$(progress_text 2)" >/dev/null 2>&1 || true
    done ) &
  TICKER_PID=$!
fi
# shellcheck disable=SC2086
./gradlew $GRADLE_TASK $GRADLE_ARGS
stop_ticker
STAGE_NOTES[2]="$(( ($(date +%s) - GRADLE_START) / 60 )) min"

# ---------- 4. Find the fresh APK ----------
STEP="locate APK"
stage 3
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
STAGE_NOTES[3]="${SIZE_MB} MB"
stage 3   # refresh the note with the size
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
finish_message "✅ *APK ready* 🤖 — $GRADLE_TASK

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
