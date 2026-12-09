#!/usr/bin/env python3
"""Local webhook listener: POST /trigger-apk -> runs build_and_send_cliq.sh in the background.

- Binds to 127.0.0.1 only (ngrok forwards to it).
- Requires header X-Build-Token matching BUILD_TOKEN (constant-time compare).
- One build at a time. Further requests wait in a FIFO queue (persisted in
  .state/queue.json, so a restart keeps them) and run one after another.
- Returns 202 with the queue position. With Cliq OAuth configured (see cliq.py) it posts one
  progress message per build, keeps its queue position current, and the build edits that same
  message as it goes; the Deluge handler then stays silent. Otherwise the handler replies.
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

from cliq import Cliq

BASE = Path(__file__).resolve().parent
CONFIG_FILE = Path(os.environ.get("CONFIG_FILE", BASE / "config.env"))
SCRIPT = BASE / "build_and_send_cliq.sh"
STATE = BASE / ".state"
LOCKFILE = STATE / "build.lock"
QUEUEFILE = STATE / "queue.json"
MAX_QUEUE = 10
DEDUP_SECONDS = 30    # Mention + Participation handlers can both fire for one message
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
CLIQ = Cliq(CFG, timeout=6)   # short: the Deluge handler is waiting for our reply
_refresh_lock = threading.Lock()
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


def branch_exists(branch: str):
    """True/False if origin has the branch; None if that couldn't be checked."""
    try:
        r = subprocess.run(
            ["git", "-C", CFG.get("PROJECT_DIR", ""), "ls-remote", "--exit-code", "--heads",
             CFG.get("GIT_REMOTE", "origin"), f"refs/heads/{branch}"],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=20,
            env=dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_SSH_COMMAND="ssh -o BatchMode=yes"))
    except (OSError, subprocess.TimeoutExpired):
        return None
    return {0: True, 2: False}.get(r.returncode)


app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 16 * 1024  # small JSON only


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


# ---------------- build queue ----------------
_queue_cv = threading.Condition()
_queue = []          # list of job dicts, oldest first
_current = None      # job dict being built, or None
_recent = {}         # (requester, chat) -> (time, source) of the last request


def _save_queue():
    tmp = QUEUEFILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(_queue))
    os.replace(tmp, QUEUEFILE)


def _load_queue():
    global _queue
    try:
        _queue = [j for j in json.loads(QUEUEFILE.read_text()) if isinstance(j, dict)][:MAX_QUEUE]
    except (OSError, ValueError):
        _queue = []


def _queued_text(job, ahead):
    note = (f"\nℹ️ No branch \"{job['fallback_from']}\" on {CFG.get('GIT_REMOTE', 'origin')}, "
            "so this will be the default branch.") if job.get("fallback_from") else ""
    if ahead <= 0:
        return f"🚀 Building `{job['branch']}` for {job['name']}… this message updates as it goes.{note}"
    builds = "build" if ahead == 1 else "builds"
    return (f"📋 Queued `{job['branch']}` for {job['name']}: {ahead} {builds} ahead. "
            f"This message updates when it starts.{note}")


def _announce(job, ahead):
    """Post the build's progress message; the build script edits it later."""
    if not CLIQ.enabled:
        return
    try:
        job["progress_chat"], job["progress_msg"] = CLIQ.post(
            _queued_text(job, ahead), channel=job["channel"], chat_id=job["chat_id"])
    except Exception as exc:  # fall back to the Deluge handler's reply
        print(f"could not post progress message: {exc}", flush=True)


def _refresh_queued_messages():
    """Builds moved up the queue: update the position shown in their messages."""
    with _refresh_lock:   # one refresh at a time, so positions can't land out of order
        for build_id in [j["build_id"] for j in list(_queue) if j.get("progress_msg")]:
            with _queue_cv:   # re-check: a build that has started owns its message now
                idx = next((i for i, j in enumerate(_queue) if j["build_id"] == build_id), -1)
                if idx < 0:
                    continue
                job = _queue[idx]
                busy = _current is not None or running_build() is not None
                text = _queued_text(job, idx + (1 if busy else 0))
            try:
                CLIQ.edit(job["progress_chat"], job["progress_msg"], text)
            except Exception as exc:
                print(f"could not update queued message: {exc}", flush=True)


def _run_job(job):
    env = dict(os.environ, REQUESTER_NAME=job["name"], REQUESTER_EMAIL=job["email"],
               REQUESTED_BRANCH=job["requested"], REPLY_CHAT_ID=job["chat_id"],
               REPLY_CHAT_TITLE=job["chat_title"], REPLY_CHANNEL=job["channel"],
               BUILD_ID=job["build_id"], WAS_QUEUED="1" if job.get("waited") else "",
               FALLBACK_FROM=job.get("fallback_from", ""),
               PROGRESS_CHAT_ID=job.get("progress_chat", ""),
               PROGRESS_MSG_ID=job.get("progress_msg", ""),
               CONFIG_FILE=str(CONFIG_FILE))
    proc = subprocess.Popen(
        ["/bin/bash", str(SCRIPT)], cwd=str(BASE), env=env,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        start_new_session=True, close_fds=True,
    )
    LOCKFILE.write_text(json.dumps({"pid": proc.pid, "build_id": job["build_id"],
                                    "branch": job["branch"], "requester": job["name"],
                                    "started": time.time()}))
    print(f"start build {job['build_id']} of {job['branch']} for {job['name']}", flush=True)
    proc.wait()
    LOCKFILE.unlink(missing_ok=True)
    print(f"end build {job['build_id']} exit {proc.returncode}", flush=True)


def _worker():
    global _current
    while True:
        # A build started before a server restart may still be running: wait for it
        while running_build():
            time.sleep(5)
        with _queue_cv:
            while not _queue:
                _queue_cv.wait()
            _current = _queue.pop(0)
            _save_queue()
        if _queue and CLIQ.enabled:
            threading.Thread(target=_refresh_queued_messages, daemon=True).start()
        try:
            _run_job(_current)
        except Exception as exc:  # never let the worker die
            print(f"build {_current.get('build_id')} crashed: {exc!r}", flush=True)
            LOCKFILE.unlink(missing_ok=True)
        finally:
            with _queue_cv:
                _current = None


def enqueue(job):
    """Add a job; returns (position, job, is_new). position 0 = starts now.
    The same branch requested again for the same channel while it is still
    waiting is not queued twice."""
    with _queue_cv:
        busy = _current is not None or running_build() is not None
        for i, j in enumerate(_queue):
            if j["branch"] == job["branch"] and j["channel"] == job["channel"] and j["chat_id"] == job["chat_id"]:
                return i + (1 if busy else 0), j, False
        if len(_queue) >= MAX_QUEUE:
            return -1, None, False
        predicted = len(_queue) + (1 if busy else 0)
    # Post the progress message before the worker can pick the job up (network: outside the lock)
    _announce(job, predicted)
    with _queue_cv:
        busy = _current is not None or running_build() is not None
        job["waited"] = busy or bool(_queue)
        _queue.append(job)
        _save_queue()
        _queue_cv.notify()
        position = len(_queue) - 1 + (1 if busy else 0)
    if position != predicted and job.get("progress_msg") and position > 0:
        threading.Thread(target=_refresh_queued_messages, daemon=True).start()
    return position, job, True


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
    # The Mention and Participation handlers can both fire for one Cliq message: the second
    # one (other source, same person and chat, within DEDUP_SECONDS) gets 200 and stays silent,
    # whatever the first one's outcome. A repeat from the same source is a real new request.
    source = _clean(body.get("source"), 20) or "mention"
    key = (_clean(body.get("requester_id"), 40) or email or name, _clean(body.get("chat_id"), 64))
    now = time.time()
    with _queue_cv:
        for k, (t, _) in list(_recent.items()):
            if now - t > DEDUP_SECONDS:
                del _recent[k]
        prev = _recent.get(key)
        if prev and prev[1] != source:
            print(f"200 duplicate {source} request for {name} ignored (already handled via {prev[1]})", flush=True)
            return jsonify(status="duplicate"), 200
        _recent[key] = (now, source)
    # A branch we can't use (bad name, or not on origin) falls back to the default branch
    requested = parse_branch(_clean(body.get("message"), 500))
    fallback_from = ""
    if requested == "\x00invalid":
        requested, fallback_from = "", "an invalid branch name"
    elif requested and requested != CFG.get("GIT_BRANCH", "") and branch_exists(requested) is False:
        requested, fallback_from = "", requested
    if fallback_from:
        print(f"branch {fallback_from!r} not usable; using default {CFG.get('GIT_BRANCH', '')!r}", flush=True)
    branch = requested or CFG.get("GIT_BRANCH", "")
    chat_id = _clean(body.get("chat_id"), 64)
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", chat_id or ""):
        chat_id = ""          # unknown/odd id -> build reports to the default channel
    chat_title = _clean(body.get("chat_title"), 80)
    channel_name = _clean(body.get("channel_unique_name"), 100)
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,100}", channel_name or ""):
        channel_name = ""
    print(f"request from name={name!r} id={_clean(body.get('requester_id'),40)!r} "
          f"source={_clean(body.get('source'),20) or 'mention'!r} text={_clean(body.get('message'),200)!r}", flush=True)
    print(f"chat info: type={_clean(body.get('chat_type'),20)!r} unique={channel_name!r} "
          f"keys={_clean(body.get('chat_keys'),300)}", flush=True)
    if ALLOWED and email not in ALLOWED:
        return jsonify(error="requester not allowed"), 403

    job = {"build_id": time.strftime("%Y%m%d-%H%M%S") + f"-{int(time.time()*1000)%1000:03d}",
           "branch": branch, "requested": requested, "name": name, "email": email,
           "chat_id": chat_id, "chat_title": chat_title, "channel": channel_name,
           "fallback_from": fallback_from, "queued_at": time.time()}
    position, job, is_new = enqueue(job)
    if position < 0:
        return jsonify(status="queue_full", branch=branch,
                       message=f"{MAX_QUEUE} builds are already waiting"), 429
    print(f"202 build {job['build_id']} of {branch} for {name} via "
          f"{_clean(body.get('source'),20) or 'mention'} in {chat_title or chat_id or 'default channel'}"
          f" — position {position}", flush=True)
    # progress_message "yes": the progress message is already in the chat, so the handler stays quiet
    return jsonify(status="accepted" if position == 0 else "queued", build_id=job["build_id"],
                   branch=branch, position=position, fallback_from=fallback_from,
                   progress_message="yes" if is_new and job.get("progress_msg") else "no"), 202


@app.get("/health")
def health():
    active = running_build()
    with _queue_cv:
        waiting = [{"branch": j["branch"], "requester": j["name"]} for j in _queue]
    return jsonify(ok=True, building=bool(active), build_id=active[1] if active else None,
                   queue=waiting)


if __name__ == "__main__":
    from waitress import serve
    host = CFG.get("LISTEN_HOST", "127.0.0.1")
    port = int(CFG.get("LISTEN_PORT", "5055"))
    _load_queue()
    threading.Thread(target=_worker, daemon=True).start()
    print(f"Listening on http://{host}:{port} ({len(_queue)} queued build(s) restored)", flush=True)
    serve(app, host=host, port=port, threads=4)
