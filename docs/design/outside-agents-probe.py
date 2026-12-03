#!/usr/bin/env python3
"""Agents started outside Nirux: the evidence for outside-agents-probe.md.

Every claude runs in a demo HOME under <empty folder> (settings, session
records and transcripts stay there; the login keychain folder is linked in
so it is signed in), with no NIRUX_* variable. Nothing under the real
~/.claude or ~/.codex is written; the end checks it. Haiku answers about 15
short turns.

usage: outside-agents-probe.py <empty folder> <Nirux binary> <claude binary> [ABCD]
  A: what a hook event costs a session, sync and async
  B: resume a conversation still open at its prompt in another terminal
  C: the same with --fork-session
  D: async hooks in an interactive session
"""
import json, os, pty, re, select, shutil, statistics, subprocess, sys, termios, fcntl, struct, threading, time

if len(sys.argv) < 4:
    sys.exit(__doc__)
ROOT, NIRUX, CLAUDE = sys.argv[1], sys.argv[2], sys.argv[3]
PARTS = sys.argv[4] if len(sys.argv) > 4 else "ABCD"
HOME = os.path.join(ROOT, "home")
STATE = os.path.join(ROOT, "state")
REPO = os.path.join(ROOT, "repo")
REAL = os.path.expanduser("~" + os.environ.get("USER", ""))
report = {"claude": CLAUDE, "nirux": NIRUX}
pids, sessions = set(), set()

def env(**extra):
    e = {"HOME": HOME, "USER": os.environ["USER"], "LOGNAME": os.environ["USER"], "SHELL": "/bin/zsh",
         "TMPDIR": ROOT + "/", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
         "TERM": "xterm-256color", "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_NO_FLICKER": "1"}
    e.update(extra)
    return e

def log(*a):
    print(*a, flush=True)

def setup():
    os.makedirs(os.path.join(HOME, "Library"), exist_ok=True)
    keychains = os.path.join(HOME, "Library", "Keychains")
    if not os.path.islink(keychains):
        os.symlink(os.path.join(REAL, "Library", "Keychains"), keychains)
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    os.makedirs(REPO, exist_ok=True)
    hook = os.path.join(ROOT, "record-hook.sh")
    open(hook, "w").write(RECORD)
    os.chmod(hook, 0o755)
    # First-run screens and the demo folder's trust prompt, already passed.
    cfg_path = os.path.join(HOME, ".claude.json")
    cfg = json.load(open(cfg_path)) if os.path.exists(cfg_path) else {}
    cfg.update({"hasCompletedOnboarding": True, "theme": "dark", "lastReleaseNotesSeen": "9.9.9", "fullscreenUpsellSeenCount": 9})
    for p in {REPO, os.path.realpath(REPO)}:
        cfg.setdefault("projects", {})[p] = {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}
    json.dump(cfg, open(cfg_path, "w"))

# ---------- A1: what one hook event costs a session ----------

def q(path):
    return "'" + path.replace("'", "'\\''") + "'"

def guarded(path):
    # AgentHookInstaller.claudeHookCommand, as installed today.
    return 'if [ -n "$NIRUX_AGENT_UUID" ] && [ -x ' + q(path) + ' ]; then ' + q(path) + ' --hook claude; else /bin/cat >/dev/null; fi'

def payload(event="PreToolUse"):
    return json.dumps({"session_id": "00000000-0000-4000-8000-000000000000", "transcript_path": HOME + "/.claude/projects/x/s.jsonl",
                       "cwd": REPO, "permission_mode": "default", "hook_event_name": event,
                       "tool_name": "Bash", "tool_input": {"command": "ls -la", "description": "List files"}, "tool_use_id": "toolu_probe"})

def timed(cmd, e, runs=40, warm=5):
    out = []
    for i in range(runs + warm):
        t = time.perf_counter()
        r = subprocess.run(["/bin/sh", "-c", cmd], input=payload().encode(), env=e, capture_output=True)
        dt = (time.perf_counter() - t) * 1000
        if r.returncode != 0:
            return {"error": r.returncode, "stderr": r.stderr.decode()[-300:]}
        if i >= warm:
            out.append(dt)
    out.sort()
    return {"median_ms": round(statistics.median(out), 1), "p90_ms": round(out[int(len(out) * 0.9) - 1], 1), "max_ms": round(out[-1], 1)}

def part_a1():
    cases = {
        "outside Nirux, today's guarded hook": (guarded(NIRUX), env()),
        "outside Nirux, guard dropped (receiver runs)": (q(NIRUX) + " --hook claude", env(NIRUX_STATE_DIR=STATE)),
        "inside Nirux, today's guarded hook": (guarded(NIRUX), env(NIRUX_STATE_DIR=STATE, NIRUX_AGENT_UUID="probe-column")),
    }
    report["hook_cost"] = {name: timed(cmd, e) for name, (cmd, e) in cases.items()}
    events = os.path.join(STATE, "hook-events.jsonl")
    lines = open(events).read().splitlines() if os.path.exists(events) else []
    report["hook_cost_queued_events"] = len(lines)
    log("A1", json.dumps(report["hook_cost"], indent=1), "queued:", len(lines))

# ---------- A2: a real claude, a slow hook, sync vs async ----------

RECORD = r'''#!/bin/sh
# Records what an outside session's hook gets: the payload's keys, the
# Nirux variable it sees, the processes above it. Tool hooks then sleep.
f="$PROBE_DIR/hook-records.jsonl"
p=$(/bin/cat)
pp=$PPID; chain=""
for i in 1 2 3 4; do n=$(/bin/ps -o comm= -p $pp 2>/dev/null); chain="$chain $(basename "$n")"; pp=$(/bin/ps -o ppid= -p $pp 2>/dev/null | tr -d ' '); [ -z "$pp" ] && break; done
keys=$(printf '%s' "$p" | /usr/bin/python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(",".join(sorted(d)))')
ev=$(printf '%s' "$p" | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("hook_event_name",""))')
printf '{"event":"%s","keys":"%s","nirux_agent_uuid":"%s","chain":"%s","t":%s}\n' "$ev" "$keys" "$NIRUX_AGENT_UUID" "$chain" "$(/bin/date +%s)" >> "$f"
case "$ev" in PreToolUse|PostToolUse) /bin/sleep "$PROBE_SLEEP";; esac
exit 0
'''

def part_a2():
    hook = os.path.join(ROOT, "record-hook.sh")
    results = {}
    for mode in ["none", "sync", "async"]:
        rec = os.path.join(ROOT, "a2-" + mode)
        shutil.rmtree(rec, ignore_errors=True)
        os.makedirs(rec)
        entry = {"type": "command", "command": hook, "timeout": 30}
        if mode == "async":
            entry["async"] = True
        hooks = {} if mode == "none" else {ev: [{"matcher": "*", "hooks": [entry]}] if ev in ("PreToolUse", "PostToolUse") else [{"hooks": [entry]}]
                                           for ev in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]}
        settings = os.path.join(rec, "settings.json")
        json.dump({"hooks": hooks}, open(settings, "w"))
        t = time.perf_counter()
        r = subprocess.run([CLAUDE, "-p", "--model", "haiku", "--settings", settings, "--strict-mcp-config",
                            "--allowedTools", "Bash(true)", "--output-format", "json",
                            "Run the shell command true with the Bash tool three times, one call at a time. Then reply with the single word DONE."],
                           cwd=REPO, env=env(PROBE_DIR=rec, PROBE_SLEEP="1"), capture_output=True, timeout=300)
        dt = time.perf_counter() - t
        out = {}
        try:
            out = json.loads(r.stdout.decode())
        except Exception:
            pass
        sessions.add(out.get("session_id"))
        path = os.path.join(rec, "hook-records.jsonl")
        recs = [json.loads(l) for l in open(path)] if os.path.exists(path) else []
        results[mode] = {"seconds": round(dt, 1), "exit": r.returncode, "num_turns": out.get("num_turns"), "result": (out.get("result") or "")[:40],
                         "api_ms": out.get("duration_api_ms"), "hook_records": len(recs),
                         "tool_hooks": sum(1 for x in recs if x["event"] in ("PreToolUse", "PostToolUse")),
                         "events": sorted({x["event"] for x in recs}), "payload_keys": sorted({k for x in recs for k in x["keys"].split(",") if k}),
                         "nirux_agent_uuid_seen": any(x["nirux_agent_uuid"] for x in recs), "chains": sorted({x["chain"].strip() for x in recs})[:3]}
        if r.returncode != 0 and not out:
            results[mode]["stdout"] = r.stdout.decode()[-400:]
        log("A2", mode, json.dumps(results[mode]))
    report["live_hooks"] = results

# ---------- B: resume here a conversation still open at its prompt elsewhere ----------

ANSI = re.compile(rb"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[@-Z\\-_]")

class Term:
    def __init__(self, name, args, extra=None):
        self.name, self.buf = name, bytearray()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(REPO)
            os.execve(args[0], args, env(**(extra or {})))
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        pids.add(self.pid)
        self.alive = True
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while self.alive:
            try:
                r, _, _ = select.select([self.fd], [], [], 0.2)
                if r:
                    data = os.read(self.fd, 65536)
                    if not data:
                        break
                    self.buf += data
            except OSError:
                break

    def screen(self, tail=3000):
        text = ANSI.sub(b"", bytes(self.buf[-60000:])).decode(errors="ignore")
        text = re.sub(r"[ \t]+", " ", text)
        return "\n".join(l for l in text.splitlines() if l.strip())[-tail:]

    def send(self, text):
        os.write(self.fd, text.encode())
        time.sleep(0.5)
        os.write(self.fd, b"\r")

    def record(self):
        try:
            return json.load(open(os.path.join(HOME, ".claude", "sessions", "%d.json" % self.pid)))
        except Exception:
            return None

    def wait(self, what, ok, timeout=120):
        end = time.time() + timeout
        while time.time() < end:
            r = self.record()
            if r and ok(r):
                return r
            time.sleep(0.2)
        raise RuntimeError("%s: timed out waiting for %s; record=%s\nscreen:\n%s" % (self.name, what, self.record(), self.screen(1500)))

    def close(self):
        try:
            os.write(self.fd, b"/exit")
            time.sleep(0.4)
            os.write(self.fd, b"\r")
            for _ in range(40):
                p, _ = os.waitpid(self.pid, os.WNOHANG)
                if p:
                    break
                time.sleep(0.25)
            else:
                os.kill(self.pid, 15)
                for _ in range(40):
                    p, _ = os.waitpid(self.pid, os.WNOHANG)
                    if p:
                        break
                    time.sleep(0.25)
        except (OSError, ChildProcessError):
            pass
        self.alive = False

def turn(term, prompt):
    before = (term.record() or {}).get("statusUpdatedAt", 0)
    term.send(prompt)
    term.wait("its turn to end", lambda r: r.get("status") in ("idle", "waiting") and r.get("statusUpdatedAt", 0) > before, 180)
    time.sleep(1.5)

def transcript(sid):
    for d, _, files in os.walk(os.path.join(HOME, ".claude", "projects")):
        if sid and sid + ".jsonl" in files:
            return os.path.join(d, sid + ".jsonl")

def chain_report(path):
    lines = open(path).read().splitlines()
    bad, msgs = 0, []
    for l in lines:
        try:
            d = json.loads(l)
        except Exception:
            bad += 1
            continue
        if d.get("type") in ("user", "assistant") and not d.get("isMeta"):
            c = d.get("message", {}).get("content")
            text = c if isinstance(c, str) else " ".join(p.get("text", "") for p in (c or []) if isinstance(p, dict) and p.get("type") == "text")
            if text.strip():
                msgs.append({"uuid": d.get("uuid"), "parent": d.get("parentUuid"), "type": d["type"], "session": d.get("sessionId"), "text": text.strip()[:80]})
    return {"lines": len(lines), "unparsable_lines": bad, "messages": msgs}

def part_b():
    steps = {}
    report["resume_while_open"] = steps
    ask = "List, comma-separated, every word you were asked to reply with in this conversation, and nothing else."
    a = Term("A", [CLAUDE, "--model", "haiku"])
    try:
        a.wait("A's prompt", lambda r: r.get("status") == "idle", 90)
        turn(a, "Reply with exactly the word ONE and nothing else.")
        sid = a.record()["sessionId"]
        sessions.add(sid)
        steps["A_session"] = sid
        b = Term("B", [CLAUDE, "--resume", sid, "--model", "haiku"])
        try:
            b.wait("B's prompt or a dialog", lambda r: r.get("status") in ("idle", "waiting"), 90)
            time.sleep(2.5)
            rb = b.record()
            steps["B_on_resume"] = {"status": rb.get("status"), "waitingFor": rb.get("waitingFor"), "sessionId": rb.get("sessionId"),
                                    "screen": b.screen(1500)}
            sessions.add(rb.get("sessionId"))
            log("B on resume:", json.dumps({k: v for k, v in steps["B_on_resume"].items() if k != "screen"}))
            log(steps["B_on_resume"]["screen"][-900:])
            if rb.get("status") == "waiting":
                raise RuntimeError("B shows a dialog on resume: stopped there")
            turn(b, "Reply with exactly the word TWO and nothing else.")
            steps["B_session_after_turn"] = b.record().get("sessionId")
            turn(a, "Reply with exactly the word THREE and nothing else.")
            steps["A_session_after_turn"] = a.record().get("sessionId")
            turn(a, ask)
            steps["A_recall"] = a.screen(500)
            turn(b, ask)
            steps["B_recall"] = b.screen(500)
        finally:
            b.close()
    finally:
        a.close()
    for key in ("A_session", "B_session_after_turn"):
        path = transcript(steps.get(key))
        if path:
            steps[key + "_transcript"] = chain_report(path)
    r = subprocess.run([CLAUDE, "-p", "--resume", steps["A_session"], "--model", "haiku", "--output-format", "json", ask],
                       cwd=REPO, env=env(), capture_output=True, timeout=180)
    try:
        out = json.loads(r.stdout.decode())
        steps["later_resume"] = {"session": out.get("session_id"), "result": out.get("result")}
        sessions.add(out.get("session_id"))
    except Exception:
        steps["later_resume"] = {"exit": r.returncode, "stdout": r.stdout.decode()[-300:]}
    log("later resume:", json.dumps(steps["later_resume"]))

def part_c():
    steps = {}
    report["fork_while_open"] = steps
    ask = "List, comma-separated, every word you were asked to reply with in this conversation, and nothing else."
    a = Term("A", [CLAUDE, "--model", "haiku"])
    try:
        a.wait("A's prompt", lambda r: r.get("status") == "idle", 90)
        turn(a, "Reply with exactly the word ONE and nothing else.")
        sid = a.record()["sessionId"]
        sessions.add(sid)
        steps["A_session"] = sid
        live = []
        sdir = os.path.join(HOME, ".claude", "sessions")
        for f in os.listdir(sdir):
            try:
                d = json.load(open(os.path.join(sdir, f)))
                os.kill(d["pid"], 0)
                if d.get("sessionId") == sid:
                    live.append({"pid": d["pid"], "status": d.get("status"), "cwd_matches": d.get("cwd") == REPO or d.get("cwd") == os.path.realpath(REPO)})
            except Exception:
                pass
        steps["open_elsewhere_seen_in_session_records"] = live
        path = transcript(sid)
        before = open(path).read()
        r = subprocess.run([CLAUDE, "-p", "--resume", sid, "--fork-session", "--model", "haiku", "--output-format", "json",
                            "Reply with exactly the word TWO and nothing else."], cwd=REPO, env=env(), capture_output=True, timeout=180)
        out = json.loads(r.stdout.decode())
        fork = out.get("session_id")
        sessions.add(fork)
        steps["fork_session"] = fork
        steps["fork_is_new_id"] = fork != sid
        steps["open_transcript_unchanged_by_fork"] = open(path).read() == before
        turn(a, ask)
        steps["A_recall"] = a.screen(200)
        r = subprocess.run([CLAUDE, "-p", "--resume", fork, "--model", "haiku", "--output-format", "json", ask],
                           cwd=REPO, env=env(), capture_output=True, timeout=180)
        steps["fork_recall"] = json.loads(r.stdout.decode()).get("result")
    finally:
        a.close()
    log("C", json.dumps({k: v for k, v in steps.items() if k != "A_recall"}), "| A:", steps.get("A_recall", "")[-60:])

def part_d():
    # The async hooks of A2, in an interactive session that stays open.
    rec = os.path.join(ROOT, "d-async")
    shutil.rmtree(rec, ignore_errors=True)
    os.makedirs(rec)
    entry = {"type": "command", "command": os.path.join(ROOT, "record-hook.sh"), "timeout": 30, "async": True}
    hooks = {ev: [{"matcher": "*", "hooks": [entry]}] if ev in ("PreToolUse", "PostToolUse") else [{"hooks": [entry]}]
             for ev in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]}
    settings = os.path.join(rec, "settings.json")
    json.dump({"hooks": hooks}, open(settings, "w"))
    a = Term("D", [CLAUDE, "--model", "haiku", "--settings", settings], {"PROBE_DIR": rec, "PROBE_SLEEP": "1"})
    try:
        a.wait("D's prompt", lambda r: r.get("status") == "idle", 90)
        sessions.add(a.record().get("sessionId"))
        t = time.perf_counter()
        turn(a, "Reply with exactly the word ONE and nothing else.")
        turn_s = time.perf_counter() - t
        time.sleep(3)
    finally:
        a.close()
    path = os.path.join(rec, "hook-records.jsonl")
    recs = [json.loads(l) for l in open(path)] if os.path.exists(path) else []
    report["async_interactive"] = {"events": [x["event"] for x in recs], "turn_seconds": round(turn_s, 1)}
    log("D", json.dumps(report["async_interactive"]))

def check_real_home():
    real_sessions = os.path.join(REAL, ".claude", "sessions")
    leaked_pids = [p for p in pids if os.path.exists(os.path.join(real_sessions, "%d.json" % p))]
    leaked = []
    for d, _, files in os.walk(os.path.join(REAL, ".claude", "projects")):
        leaked += [f for f in files if any(s and f.startswith(s) for s in sessions)]
    cfg = os.path.join(REAL, ".claude.json")
    report["real_home_untouched"] = {"probe_pids": len(pids), "probe_sessions": len([s for s in sessions if s]),
                                     "session_records_in_real_home": leaked_pids, "transcripts_in_real_home": leaked,
                                     "real_claude_json_names_the_demo": os.path.exists(cfg) and ROOT in open(cfg, errors="ignore").read()}

try:
    setup()
    if "A" in PARTS:
        part_a1()
        part_a2()
    if "B" in PARTS:
        part_b()
    if "C" in PARTS:
        part_c()
    if "D" in PARTS:
        part_d()
finally:
    check_real_home()
    json.dump(report, open(os.path.join(ROOT, "report-%s.json" % PARTS), "w"), indent=1)
    log("REAL HOME", json.dumps(report["real_home_untouched"]))
