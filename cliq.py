#!/usr/bin/env python3
"""Zoho Cliq messages that can be edited later (one progress message per build).

The channel webhook key (zapikey) can post but can't return a message id or edit, so
this uses an OAuth self-client refresh token (ZOHO_CLIENT_ID / ZOHO_CLIENT_SECRET /
ZOHO_REFRESH_TOKEN in config.env). Messages are posted as the token's owner.

CLI (build_and_send_cliq.sh and setup):
  cliq.py post <channel_unique_name> <chat_id> <text>   prints "<chat_id>\t<message_id>"
  cliq.py edit <chat_id> <message_id> <text>
  cliq.py auth <grant_code>     exchange a self-client code, save ZOHO_REFRESH_TOKEN
  cliq.py test [channel]        post a test message (default channel if none) and edit it
Exit status 0 = done, 1 = failed, 3 = OAuth not configured.
"""
import fcntl
import json
import os
import re
import shlex
import sys
import time
import urllib.error
import urllib.parse as up
import urllib.request
from pathlib import Path

BASE = Path(__file__).resolve().parent
CONFIG_FILE = Path(os.environ.get("CONFIG_FILE", BASE / "config.env"))
TOKEN_CACHE = BASE / ".state" / "zoho_token.json"
MAX_TEXT = 5000


def load_config(path: Path) -> dict:
    cfg = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        parts = shlex.split(v, comments=True)
        cfg[k.strip()] = parts[0] if parts else ""
    return cfg


def _q(s: str) -> str:
    return up.quote(str(s), safe="")


class Cliq:
    def __init__(self, cfg: dict, timeout: float = 30):
        self.cfg = cfg
        self.timeout = timeout
        hook = up.urlsplit(cfg.get("CLIQ_WEBHOOK_URL", ""))
        self.api = f"{hook.scheme}://{hook.netloc}" if hook.netloc else ""
        m = re.match(r"/api/v2/channelsbyname/([^/]+)/message", hook.path)
        self.default_channel = up.unquote(m.group(1)) if m else ""
        # cliq.zoho.eu -> accounts.zoho.eu
        self.accounts = cfg.get("ZOHO_ACCOUNTS_URL") or (
            f"https://accounts.{hook.netloc.split('.', 1)[1]}" if "." in hook.netloc else "")
        self.enabled = bool(self.api and self.accounts and all(
            cfg.get(k) for k in ("ZOHO_CLIENT_ID", "ZOHO_CLIENT_SECRET", "ZOHO_REFRESH_TOKEN")))

    # ---------- OAuth ----------
    def _token(self, force=False) -> str:
        TOKEN_CACHE.parent.mkdir(mode=0o700, exist_ok=True)
        with open(TOKEN_CACHE.with_suffix(".lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)   # server and build script share the cache
            try:
                cache = json.loads(TOKEN_CACHE.read_text())
            except (OSError, ValueError):
                cache = {}
            if not force and cache.get("access_token") and cache.get("expires", 0) > time.time() + 120:
                return cache["access_token"]
            res = self._token_request({"grant_type": "refresh_token",
                                       "refresh_token": self.cfg["ZOHO_REFRESH_TOKEN"]})
            cache = {"access_token": res["access_token"],
                     "expires": time.time() + int(res.get("expires_in", 3600))}
            fd = os.open(TOKEN_CACHE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(cache, f)
            return cache["access_token"]

    def _token_request(self, params: dict) -> dict:
        params = dict(params, client_id=self.cfg.get("ZOHO_CLIENT_ID", ""),
                      client_secret=self.cfg.get("ZOHO_CLIENT_SECRET", ""))
        req = urllib.request.Request(f"{self.accounts}/oauth/v2/token",
                                     data=up.urlencode(params).encode(), method="POST")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                res = json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"Zoho token request failed: HTTP {e.code}") from None
        if "access_token" not in res:
            raise RuntimeError(f"Zoho token request failed: {res.get('error', 'no access_token')}")
        return res

    # ---------- REST ----------
    def _call(self, method: str, path: str, body=None) -> dict:
        data = json.dumps(body).encode() if body is not None else None
        for attempt in (0, 1):
            req = urllib.request.Request(self.api + path, data=data, method=method, headers={
                "Authorization": f"Zoho-oauthtoken {self._token(force=attempt == 1)}",
                "Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=self.timeout) as r:
                    raw = r.read().decode()
                return json.loads(raw) if raw.strip() else {}
            except urllib.error.HTTPError as e:
                if e.code == 401 and attempt == 0:
                    continue          # token revoked/expired early: refresh once
                raise RuntimeError(f"{method} {path} -> HTTP {e.code} {e.read().decode()[:200]}") from None
        return {}

    def post(self, text: str, channel: str = "", chat_id: str = ""):
        """Post a message; returns (chat_id, message_id) so it can be edited.

        Cliq's sync_message (which should return the id) fails with operation_failed, so the
        message is posted normally and then found among the chat's latest messages by its text.
        """
        text = text[:MAX_TEXT]
        channel = channel or ("" if chat_id else self.default_channel)
        if not chat_id:
            info = self._call("GET", f"/api/v2/channelsbyname/{_q(channel)}")
            chat_id = (info.get("data") or info).get("chat_id", "")
            if not chat_id:
                raise RuntimeError(f"no chat_id for channel {channel!r}")
        posted_ms = time.time() * 1000
        if channel:
            self._call("POST", f"/api/v2/channelsbyname/{_q(channel)}/message", {"text": text})
        else:
            self._call("POST", f"/api/v2/chats/{_q(chat_id)}/message", {"text": text})
        for delay in (0.5, 1.5, 3):
            time.sleep(delay)
            msgs = self._call("GET", f"/api/v2/chats/{_q(chat_id)}/messages?limit=15").get("data") or []
            # Newest first; ignore an identical older message (clock skew allowance: 2 min)
            for m in sorted(msgs, key=lambda m: int(m.get("time") or 0), reverse=True):
                body = m.get("content") or {}
                if (str(body.get("text", "")).strip() == text.strip()
                        and int(m.get("time") or 0) >= posted_ms - 120_000 and m.get("id")):
                    return chat_id, str(m["id"])
        raise RuntimeError("posted, but couldn't find the message among the chat's latest messages")

    def edit(self, chat_id: str, message_id: str, text: str) -> None:
        self._call("PUT", f"/api/v2/chats/{_q(chat_id)}/messages/{_q(message_id)}",
                   {"text": text[:MAX_TEXT]})


def _save_refresh_token(token: str) -> None:
    lines = CONFIG_FILE.read_text().splitlines()
    new = f'ZOHO_REFRESH_TOKEN="{token}"'
    for i, line in enumerate(lines):
        if line.strip().startswith("ZOHO_REFRESH_TOKEN="):
            lines[i] = new
            break
    else:
        lines.append(new)
    CONFIG_FILE.write_text("\n".join(lines) + "\n")
    os.chmod(CONFIG_FILE, 0o600)


def main(argv) -> int:
    cliq = Cliq(load_config(CONFIG_FILE))
    cmd = argv[1] if len(argv) > 1 else ""
    try:
        if cmd == "auth" and len(argv) == 3:
            res = cliq._token_request({"grant_type": "authorization_code", "code": argv[2]})
            if not res.get("refresh_token"):
                print("No refresh_token returned: generate a new code and try again.", file=sys.stderr)
                return 1
            _save_refresh_token(res["refresh_token"])
            TOKEN_CACHE.unlink(missing_ok=True)
            print(f"Saved ZOHO_REFRESH_TOKEN to {CONFIG_FILE}.")
            return 0
        if not cliq.enabled:
            print("Cliq OAuth not configured (ZOHO_CLIENT_ID / ZOHO_CLIENT_SECRET / ZOHO_REFRESH_TOKEN)",
                  file=sys.stderr)
            return 3
        if cmd == "post" and len(argv) == 5:
            chat_id, message_id = cliq.post(argv[4], channel=argv[2], chat_id=argv[3])
            print(f"{chat_id}\t{message_id}")
            return 0
        if cmd == "edit" and len(argv) == 5:
            cliq.edit(argv[2], argv[3], argv[4])
            return 0
        if cmd == "test" and len(argv) <= 3:
            chat_id, message_id = cliq.post("🧪 APK bot: progress message test (1/2)",
                                            channel=argv[2] if len(argv) == 3 else "")
            time.sleep(2)
            cliq.edit(chat_id, message_id, "🧪 APK bot: progress message test (2/2) — edited in place ✅")
            print(f"OK: posted and edited message {message_id} in chat {chat_id}")
            return 0
    except (RuntimeError, OSError, ValueError) as exc:
        print(f"cliq.py {cmd}: {exc}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
