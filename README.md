# Cliq → local APK build bot (macOS, no GitHub Actions)

```
@bot build ─► Cliq Deluge handler ─HTTPS─► ngrok static domain ─► 127.0.0.1:5055 webhook_server.py
                                                  (token check · queue, one build at a time · replies 202)
   build_and_send_cliq.sh:
   check branch → pull → copy gitignored files → ./gradlew :android:mkb-app:assembleApkDebug
   → rclone upload to Google Drive → post the link to Cliq   (any failure → ❌ alert in Cliq)
```

| File | Purpose |
|---|---|
| `config.env.example` | Settings template (copy to `config.env`, never commit it) |
| `build_and_send_cliq.sh` | The build + upload + notify pipeline |
| `webhook_server.py` | `POST /trigger-apk`, `GET /health` |
| `cliq.py` | Posts the build's progress message and edits it in place (Cliq OAuth) |
| `deluge_bot_participation_handler.dg` | Template for the Participation Handler: builds when someone mentions `MENTION_NAME` with “send/generate/build apk”, or mentions `@BuildApk` (needed for users not subscribed to the bot) |
| `deluge_bot_mention_handler.dg` | Template for the Cliq bot's Mention Handler (no secrets; `./install.sh deluge` fills it) |
| `setup_worktree.sh` | Creates the bot-only worktree and copies the AWS/keystore files |
| `keepawake.sh` | Root helper: stay awake with the lid closed only while on AC power |
| `install.sh` | `install` · `status` · `restart` · `uninstall` (launchd) · `deluge` (copy filled-in bot code) |

## 1. Create the build worktree
The bot builds in its own worktree and switches it to whatever branch is requested, so your working checkouts are never touched.
```bash
cd ~/Documents/Workspace/cliq-apk-bot && ./setup_worktree.sh
```
It creates `PROJECT_DIR` (detached at `origin/GIT_BRANCH`), marks it as the bot's, and copies the gitignored build inputs listed in `SYNC_PATHS` from your main checkout (`SYNC_FROM_DIR`): `keystore.properties`, `local.properties` and all six Amplify/AWS config files. The build re-copies them before every build and stops with an error if any is missing. The build script refuses to touch a worktree that wasn't created by this script.

## 2. Google Drive (rclone)
```bash
brew install rclone
rclone config
```
In the `rclone config` prompts:
- choose **n** (new remote) and name it `gdrive`
- set storage to **drive** and leave client_id/secret blank
- choose scope **drive.file**, so rclone only sees files it created
- answer the remaining prompts with the defaults and let the browser sign-in finish

Then run `rclone mkdir gdrive:MKB-APK-Builds` and test with `rclone lsd gdrive:`.
In Google Drive, **share the `MKB-APK-Builds` folder with your team**. The links posted in Cliq only open for people the folder is shared with. Set `DRIVE_PUBLIC_LINK="true"` if you'd rather have "anyone with the link" access. APKs older than `DRIVE_RETENTION` are moved to Drive trash.

## 3. Cliq incoming webhook
In the channel, go to **Connectors → Incoming Webhook** and generate a `zapikey`. Set `CLIQ_WEBHOOK_URL` to the full URL. Use `cliq.zoho.in` if your Zoho account is on the India data centre.

## 3b. Progress in one message (optional)
With this set up, each build gets **one** Cliq message that is edited as it goes: 📋 queued (position kept up to date) → 🔨 checklist (fetch branch → copy config files → Gradle build with elapsed minutes → upload) → ✅ link or ❌ error. Without it, the bot posts separate messages as before.

The webhook key can't edit messages, so this uses a Zoho OAuth token. Messages are posted as your account, the same as the webhook does now.
1. Open the API console for your data centre (`https://api-console.zoho.eu` for `cliq.zoho.eu`), then go to **Add Client → Self Client**. Put the Client ID and Client Secret in `config.env` as `ZOHO_CLIENT_ID` / `ZOHO_CLIENT_SECRET`.
2. Under **Generate Code**, enter the scope `ZohoCliq.Webhooks.CREATE,ZohoCliq.Messages.READ,ZohoCliq.Messages.UPDATE,ZohoCliq.Channels.READ`, choose 10 minutes, and copy the code.
3. Run `python3 cliq.py auth <code>`. It saves `ZOHO_REFRESH_TOKEN` to `config.env`.
4. Run `python3 cliq.py test`. It posts a test message to the default channel and edits it.
5. Run `./install.sh restart`, then re-paste both Deluge handlers (`./install.sh deluge` and `./install.sh deluge participation`) so they stay quiet when the progress message is already posted.

The final ✅/❌ is an edit, so Cliq doesn't send a new notification for it.

## 4. Test the build on its own
```bash
cd ~/Documents/Workspace/cliq-apk-bot && chmod +x *.sh
REQUESTER_NAME="manual test" ./build_and_send_cliq.sh
```

## 5. ngrok + background services
```bash
brew install ngrok
ngrok config add-authtoken <token>     # dashboard.ngrok.com
```
Claim a free static domain at **Domains** in the ngrok dashboard and put it in `NGROK_DOMAIN`. Then:
```bash
./install.sh            # venv + 2 LaunchAgents (webhook + ngrok) that start at login and restart on crash
./install.sh status
curl -i -X POST https://<NGROK_DOMAIN>/trigger-apk -H "X-Build-Token: <BUILD_TOKEN>" \
     -H "Content-Type: application/json" -d '{"requester_name":"curl test"}'
# 202 started · 409 already building · 401 wrong token
```

## 6. Cliq bot
Run `./install.sh deluge`: it fills the template with `BUILD_TOKEN`, `NGROK_DOMAIN`, `GIT_BRANCH` and `ALLOWED_EMAILS` from `config.env` and copies the result to your clipboard. In Cliq, go to **Bots & Tools → your bot → Edit Handlers → Mention Handler → Edit Code**, paste and save. The token only ever lives in `config.env` (and in Cliq). Add the bot to each channel and type `@BuildApk build`.

**Mentioning a person instead of the bot:** with the Participation Handler, `@Jayesh K do new APK` (or *send apk*, *generate apk*, *build apk*, *share apk*…) in any channel the bot belongs to starts a build too; a branch can follow the phrase (`@Jayesh K build apk for develop`). Setup: in **Edit Bot → Channel participation**, tick **Listen to messages** (and **Send messages**), save; set `MENTION_USER_ID` (Cliq profile → User Id) and `MENTION_NAME` in `config.env`; run `./install.sh deluge participation` and paste into **Edit Handlers → Participation Handler → Edit Code**.

**Users not subscribed to the bot:** Cliq only runs the Mention Handler for users subscribed to the bot, so `@BuildApk build` from anyone else is picked up by the Participation Handler instead. When both handlers fire for one message, the webhook answers the second with 200 (same person and chat, other handler, within 30 s) and that handler posts nothing. Install both handlers.

**Queue:** while a build is running, new requests wait in line (up to 10) and run one after another. The bot replies 📋 with the number of builds ahead, posts ▶️ in the channel when a queued build starts, then the ✅ link. With [progress in one message](#3b-progress-in-one-message-optional), all of this happens in that single edited message. Asking again for the same branch in the same channel while it's waiting doesn't add a duplicate. The queue survives `./install.sh restart` (`.state/queue.json`); `/health` lists it.

**Choosing a branch:** `@BuildApk build` builds `GIT_BRANCH` (the default). `@BuildApk do new APK feature/login-fix` (or `@BuildApk build feature/login-fix`) builds that branch. If the word picked as the branch doesn't exist on `origin` (e.g. "do new APK for Reginald") or isn't a valid branch name, the default branch is built instead and the ✅ message says so. The ✅/❌ message names the branch and commit.

## macOS gotchas
- **Documents folder access:** the worktree and your main checkout are under `~/Documents`, which macOS protects. LaunchAgents can't read it without permission. Go to **System Settings → Privacy & Security → Full Disk Access** and add `/bin/bash`, Homebrew's `Python.app` (`/opt/homebrew/Cellar/python@3.x/<version>/Frameworks/Python.framework/Versions/3.x/Resources/Python.app`; add it again after a Python upgrade) and the `ngrok` binary (⌘⇧G in the file picker to paste a path). launchd itself still can't open files under `~/Documents`, so the webhook job starts `/bin/bash` from outside it, and launchd's own logs go to `~/Library/Logs/cliq-apk-bot/`.
- **SSH for git:** `origin` uses SSH, so your SSH key must work without a prompt. Use `ssh-add --apple-use-keychain ~/.ssh/id_ed25519` once.
- **Sleep / lid closed:** a sleeping Mac can't build, and the bot replies 😴 (ngrok answers 503). Install the keep-awake helper once:
  ```bash
  sudo ./install.sh keepawake       # awake with the lid closed while charging; normal sleep on battery
  sudo ./install.sh keepawake-off   # remove it and restore normal sleep
  ```
  It checks the power source every 30 s and toggles `pmset disablesleep`. Changes are logged to `/Library/Logs/cliq-apk-keepawake.log`. Root runs a root-owned copy in `/Library/Application Support/cliq-apk-bot/`, so re-run `sudo ./install.sh keepawake` after editing `keepawake.sh`.
- **Logs:** builds write to `logs/build-*.log`, the webhook server writes to `logs/webhook.*.log`, and ngrok and launchd startup errors go to `~/Library/Logs/cliq-apk-bot/`.
