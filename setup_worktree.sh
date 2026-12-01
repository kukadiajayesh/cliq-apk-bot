#!/bin/bash
# setup_worktree.sh — create the bot-only build worktree and copy in the gitignored
# build inputs (keystore/local properties + all Amplify/AWS config files).
# Safe to re-run: it only creates the worktree if it doesn't exist yet.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$DIR/config.env"

MAIN="$SYNC_FROM_DIR"
[ -d "$MAIN/.git" ] || { echo "SYNC_FROM_DIR is not the main git checkout: $MAIN"; exit 1; }

echo "Fetching $GIT_REMOTE/$GIT_BRANCH ..."
git -C "$MAIN" fetch --no-tags "$GIT_REMOTE" "refs/heads/$GIT_BRANCH"

if [ -d "$PROJECT_DIR" ]; then
  echo "Worktree already exists: $PROJECT_DIR"
else
  git -C "$MAIN" worktree add --detach "$PROJECT_DIR" FETCH_HEAD
fi

# Mark it as the bot's, so the build script may force-switch its branch
touch "$(git -C "$PROJECT_DIR" rev-parse --absolute-git-dir)/apk-bot-owned"

missing=0
for rel in $SYNC_PATHS; do
  if [ -f "$MAIN/$rel" ]; then
    mkdir -p "$(dirname "$PROJECT_DIR/$rel")"
    cp -p "$MAIN/$rel" "$PROJECT_DIR/$rel"
    echo "  ✓ $rel"
  else
    echo "  ✗ MISSING in main checkout: $rel"; missing=1
  fi
done
[ "$missing" -eq 0 ] || { echo "Some required files are missing — fix SYNC_PATHS or the main checkout."; exit 1; }

echo
echo "Bot worktree ready: $PROJECT_DIR ($(git -C "$PROJECT_DIR" log -1 --format='%h %s' | cut -c1-70))"
echo "Next: ./install.sh restart"
