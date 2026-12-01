#!/usr/bin/env python3
"""Local webhook listener: POST /trigger-apk -> runs build_and_send_cliq.sh in the background.

- Binds to 127.0.0.1 only (ngrok forwards to it).
- Requires header X-Build-Token matching BUILD_TOKEN (constant-time compare).
- One build at a time: a PID lockfile; a second trigger gets HTTP 409.
- Returns 202 immediately; the build reports to Cliq by itself.
"""
import hmac
import json
import os
import re
import shlex
import subprocess
import sys
import threading
import time
from pathlib import Path

from flask import Flask, jsonify, request

BASE = Path(__file__).resolve().parent
CONFIG_FILE = Path(os.environ.get("CONFIG_FILE", BASE / "config.env"))
SCRIPT = BASE / "build_and_send_cliq.sh"
STATE = BASE / ".state"
LOCKFILE = STATE / "build.lock"
STATE.mkdir(mode=0o700, exist_ok=True)


def load_config(path: Path) -> dict:
    cfg = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        # Parse like bash: honour quotes, drop trailing "# comments"
        parts = shlex.split(v, comments=True)
        cfg[k.strip()] = parts[0] if parts else ""
    return cfg


CFG = load_config(CONFIG_FILE)
TOKEN = CFG.get("BUILD_TOKEN", "")
if len(TOKEN) < 32:
    sys.exit("BUILD_TOKEN missing or too short (use: openssl rand -hex 32)")
ALLOWED = {e.strip().lower() for e in CFG.get("ALLOWED_EMAILS", "").split(",") if e.strip()}
_KEYWORDS = {"apk", "build"}
_STOPWORDS = {"for", "on", "from", "of", "the", "please", "pls", "me", "a", "an", "branch",
              "to", "with", "new", "latest", "debug", "an", "it"}
_BRANCH_RE = re.compile(r"^(?!-)(?!.*\.\.)(?!.*//)(?!.*@\{)(?!.*\.lock$)[A-Za-z0-9._/-]{1,200}(?<![/.])$")


def parse_branch(message: str) -> str:
    """'@BuildApk build feature/x' -> 'feature/x'; no branch named -> ''."""
    text = re.sub(r"\{@[^}]*\}", " ", message or "")          # Cliq mention markup
    tokens = [t.strip(".,;:!?`'\"()[]") for t in text.split()]
    tokens = [t for t in tokens if t and not t.startswith("@")]  # plain @mentions
    idx = max((i for i, t in enumerate(tokens) if t.lower() in _KEYWORDS), default=-1)
    for t in tokens[idx + 1:]:
        if t.lower() in _STOPWORDS or t.lower() in _KEYWORDS:
            continue
        return t if _BRANCH_RE.match(t) else "\x00invalid"
    return ""


app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 16 * 1024  # small JSON only
_guard = threading.Lock()


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def running_build():
    """Return (pid, build_id) of the active build, or None. Clears stale locks."""
    if not LOCKFILE.exists():
        return None
    try:
        data = json.loads(LOCKFILE.read_text())
        if _pid_alive(int(data["pid"])):
            return data["pid"], data.get("build_id")
    except (ValueError, KeyError, OSError):
        pass
    LOCKFILE.unlink(missing_ok=True)
    return None


def _clean(s, limit=120):
    return "".join(ch for ch in str(s or "") if ch.isprintable())[:limit]


def _reap(proc: subprocess.Popen, build_id: str):
    proc.wait()
    with _guard:
        LOCKFILE.unlink(missing_ok=True)
    app.logger.info("build %s finished with exit %s", build_id, proc.returncode)


@app.post("/trigger-apk")
def trigger_apk():
    got = request.headers.get("X-Build-Token", "")
    if not hmac.compare_digest(got, TOKEN):
        # Log only a fingerprint of what arrived, never the full token
        hint = f"len={len(got)} start={got[:4]!r} end={got[-4:]!r}" if got else "header missing"
        print(f"401 from {request.headers.get('X-Forwarded-For', request.remote_addr)}: {hint}; "
              f"headers={sorted(request.headers.keys())}", flush=True)
        return jsonify(error="unauthorized"), 401

    body = request.get_json(silent=True) or {}
    email = _clean(body.get("requester_email"), 200).lower()
    name = _clean(body.get("requester_name")) or email or "unknown"
    requested = parse_branch(_clean(body.get("message"), 500))
    if requested == "\x00invalid":
        return jsonify(error="invalid branch name"), 400
    branch = requested or CFG.get("GIT_BRANCH", "")
    chat_id = _clean(body.get("chat_id"), 64)
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", chat_id or ""):
        chat_id = ""          # unknown/odd id -> build reports to the default channel
    chat_title = _clean(body.get("chat_title"), 80)
    channel_name = _clean(body.get("channel_unique_name"), 100)
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,100}", channel_name or ""):
        channel_name = ""
    print(f"chat info: type={_clean(body.get('chat_type'),20)!r} unique={channel_name!r} "
          f"keys={_clean(body.get('chat_keys'),300)}", flush=True)
    if ALLOWED and email not in ALLOWED:
        return jsonify(error="requester not allowed"), 403

    with _guard:
        active = running_build()
        if active:
            return jsonify(status="busy", build_id=active[1], branch=branch,
                           message="A build is already running"), 409

        build_id = time.strftime("%Y%m%d-%H%M%S")
        env = dict(os.environ, REQUESTER_NAME=name, REQUESTER_EMAIL=email,
                   REQUESTED_BRANCH=requested, REPLY_CHAT_ID=chat_id, REPLY_CHAT_TITLE=chat_title, REPLY_CHANNEL=channel_name,
                   BUILD_ID=build_id, CONFIG_FILE=str(CONFIG_FILE))
        proc = subprocess.Popen(
            ["/bin/bash", str(SCRIPT)], cwd=str(BASE), env=env,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True,
        )
        LOCKFILE.write_text(json.dumps({"pid": proc.pid, "build_id": build_id,
                                        "requester": name, "started": time.time()}))
    threading.Thread(target=_reap, args=(proc, build_id), daemon=True).start()
    print(f"202 build {build_id} of {branch} for {name} via {_clean(body.get('source'),20) or 'mention'} in {chat_title or chat_id or 'default channel'}", flush=True)
    return jsonify(status="accepted", build_id=build_id, branch=branch), 202


@app.get("/health")
def health():
    active = running_build()
    return jsonify(ok=True, building=bool(active), build_id=active[1] if active else None)


if __name__ == "__main__":
    from waitress import serve
    host = CFG.get("LISTEN_HOST", "127.0.0.1")
    port = int(CFG.get("LISTEN_PORT", "5055"))
    print(f"Listening on http://{host}:{port}", flush=True)
    serve(app, host=host, port=port, threads=4)
