#!/usr/bin/env python3
"""axs - cross-agent session picker for claude / codex / agy / opencode / devin /
aider / goose / omp / vibe / hermes / crush / pi / gemini / cmdc.

Usage:
    axs                      list -> fzf -> resume (in original cwd)
    axs list [--json] [--agent NAME] [--limit N] [--no-cache] [--grep QUERY] [--regex]
    axs grep <query> [--agent NAME] [--limit N] [--regex]   body-search -> fzf -> resume
    axs preview <agent> <id> [--json] [--lines N]
    axs stats [--json] [--days N] [--top N]   usage stats (sessions, activity, cwd)
    axs resume <agent> <id>
    axs rm <agent> <id> [--yes] [--hard]   # delete a session (devin/codex/goose/opencode)
    axs rename <agent> <id> --name "..."   set an axs-local display title
    axs agents               show provider status, store size and count

Configuration (optional):
    ~/.config/axs/config.toml   (or $XDG_CONFIG_HOME/axs/config.toml)

Local stores only, no network. One provider failing never breaks the others.
Requires: fzf (any recent version; tested with 0.44), python3.
"""
import calendar
import hashlib
import json
import mmap
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import textwrap
import time

HOME = os.path.expanduser("~")
SELF = os.path.abspath(sys.argv[0])

ALL_AGENTS = ("claude", "codex", "agy", "opencode", "devin",
              "aider", "goose", "omp", "vibe", "hermes",
              "crush", "pi", "gemini", "cmdc",
              "qwen", "droid", "grok", "kimi", "copilot",
              "cline", "tau", "continue", "kilo", "mimo",
              "codewhale", "gptme", "jcode", "dsh")
AGENTS = ALL_AGENTS

DEFAULT_LIMIT = 300
CACHE_DIR = os.path.join(HOME, ".cache", "axs")

# axs-local display-title overrides (`axs rename`). Provider stores are never
# written to, so rename is an axs-side alias that survives across all providers.
AXS_DATA_DIR = os.path.join(HOME, ".local", "share", "axs")
TITLES_PATH = os.path.join(AXS_DATA_DIR, "titles.json")

PREVIEW_DEFAULTS = {
    "claude": 30,
    "codex": 30,
    "agy": 30,
    "opencode": 30,
    "devin": 20,
    "aider": 30,
    "goose": 30,
    "omp": 30,
    "vibe": 30,
    "hermes": 30,
    "crush": 30,
    "pi": 30,
    "gemini": 30,
    "cmdc": 30,
    "qwen": 30,
    "droid": 30,
    "grok": 30,
    "kimi": 30,
    "copilot": 30,
    "cline": 30,
    "tau": 30,
    "continue": 30,
    "kilo": 30,
    "mimo": 30,
    "codewhale": 30,
    "gptme": 30,
    "jcode": 30,
    "dsh": 30,
}


# ---------------- minimal TOML config parser ----------------
def _default_config():
    return {
        "limits": {
            "max_sessions": DEFAULT_LIMIT,
            "preview_lines": None,
            "max_sessions_per_provider": {},
            "preview_lines_per_provider": {},
        },
        "providers": {"disabled": [], "aider": {"roots": ["~"]}},
        "fzf": {"extra_args": []},
    }


def _strip_comment(line):
    quote = None
    escape = False
    out = []
    for c in line:
        if escape:
            out.append(c)
            escape = False
            continue
        if c == "\\" and quote == '"':
            out.append(c)
            escape = True
            continue
        if c == quote:
            quote = None
            out.append(c)
            continue
        if quote is None and c in ('"', "'"):
            quote = c
            out.append(c)
            continue
        if quote is None and c == "#":
            break
        out.append(c)
    return "".join(out).rstrip()


def _unescape_toml(s):
    out = []
    i = 0
    while i < len(s):
        if s[i] == "\\" and i + 1 < len(s):
            c = s[i + 1]
            if c == '"':
                out.append('"')
            elif c == "\\":
                out.append("\\")
            elif c == "n":
                out.append("\n")
            elif c == "t":
                out.append("\t")
            elif c == "r":
                out.append("\r")
            elif c == "b":
                out.append("\b")
            else:
                out.append(s[i])
                out.append(c)
            i += 2
            continue
        out.append(s[i])
        i += 1
    return "".join(out)


def _split_toml_array(s):
    parts = []
    cur = []
    quote = None
    escape = False
    for c in s:
        if escape:
            cur.append(c)
            escape = False
            continue
        if c == "\\" and quote == '"':
            cur.append(c)
            escape = True
            continue
        if quote:
            if c == quote:
                quote = None
            cur.append(c)
            continue
        if c in ('"', "'"):
            quote = c
            cur.append(c)
            continue
        if c == ",":
            parts.append("".join(cur))
            cur = []
            continue
        cur.append(c)
    parts.append("".join(cur))
    return [p.strip() for p in parts if p.strip()]


def _parse_toml_value(s):
    s = s.strip()
    if s.startswith("[") and s.endswith("]"):
        inner = s[1:-1].strip()
        if not inner:
            return []
        parts = _split_toml_array(inner)
        return [_parse_toml_value(p) for p in parts if p]
    if s.startswith('"') and s.endswith('"'):
        return _unescape_toml(s[1:-1])
    if s.startswith("'") and s.endswith("'"):
        return s[1:-1]
    if s == "true":
        return True
    if s == "false":
        return False
    if re.fullmatch(r"-?\d+", s):
        return int(s)
    # bare string / lenient fallback
    return s


def _toml_ensure_table(root, path):
    d = root
    for p in path.split("."):
        if p not in d or not isinstance(d[p], dict):
            d[p] = {}
        d = d[p]
    return d


def _parse_toml(text):
    root = {}
    current = root
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        raw = _strip_comment(lines[i])
        line = raw.strip()
        i += 1
        if not line:
            continue
        if line.startswith("["):
            end = line.find("]")
            if end == -1:
                raise ValueError(f"unclosed section: {line}")
            header = line[1:end].strip()
            current = _toml_ensure_table(root, header)
            continue
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not key:
            continue
        if val.startswith("["):
            while not val.endswith("]"):
                if i >= len(lines):
                    raise ValueError("unclosed array")
                nxt = _strip_comment(lines[i]).strip()
                i += 1
                val += " " + nxt
        current[key] = _parse_toml_value(val)
    return root


def load_config(path=None):
    if path is None:
        config_dir = os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config")
        path = os.path.join(config_dir, "axs", "config.toml")
    cfg = _default_config()
    if not os.path.exists(path):
        return cfg
    try:
        with open(path, "r", encoding="utf-8") as fh:
            raw = _parse_toml(fh.read())
    except Exception as e:
        print(f"warn: config read failed: {path}: {e}", file=sys.stderr)
        return cfg

    limits = raw.get("limits")
    if isinstance(limits, dict):
        ms = limits.get("max_sessions")
        if isinstance(ms, int) and ms > 0:
            cfg["limits"]["max_sessions"] = ms
        elif isinstance(ms, dict):
            per = {}
            for k, v in ms.items():
                if k in ALL_AGENTS and isinstance(v, int) and v > 0:
                    per[k] = v
                else:
                    print(f"warn: config invalid limits.max_sessions.{k}: {v}", file=sys.stderr)
            cfg["limits"]["max_sessions_per_provider"] = per
        elif ms is not None:
            print(f"warn: config invalid limits.max_sessions: {ms}", file=sys.stderr)

        pl = limits.get("preview_lines")
        if isinstance(pl, int) and pl > 0:
            cfg["limits"]["preview_lines"] = pl
        elif isinstance(pl, dict):
            per = {}
            for k, v in pl.items():
                if k in ALL_AGENTS and isinstance(v, int) and v > 0:
                    per[k] = v
                else:
                    print(f"warn: config invalid limits.preview_lines.{k}: {v}", file=sys.stderr)
            cfg["limits"]["preview_lines_per_provider"] = per
        elif pl is not None:
            print(f"warn: config invalid limits.preview_lines: {pl}", file=sys.stderr)
    elif limits is not None:
        print("warn: config limits is not a table", file=sys.stderr)

    providers = raw.get("providers")
    if isinstance(providers, dict):
        disabled = providers.get("disabled")
        if isinstance(disabled, list):
            valid = []
            for d in disabled:
                if isinstance(d, str) and d in ALL_AGENTS:
                    valid.append(d)
                else:
                    print(f"warn: config unknown disabled provider: {d}", file=sys.stderr)
            cfg["providers"]["disabled"] = valid
        elif disabled is not None:
            print(f"warn: config providers.disabled should be a list: {disabled}", file=sys.stderr)
        aider = providers.get("aider")
        if isinstance(aider, dict):
            roots = aider.get("roots")
            if isinstance(roots, list) and all(isinstance(r, str) for r in roots):
                cfg["providers"]["aider"]["roots"] = roots
            elif roots is not None:
                print("warn: config providers.aider.roots must be a list of strings",
                      file=sys.stderr)
    elif providers is not None:
        print("warn: config providers is not a table", file=sys.stderr)

    fzf = raw.get("fzf")
    if isinstance(fzf, dict):
        extra = fzf.get("extra_args")
        if isinstance(extra, list):
            if all(isinstance(x, str) for x in extra):
                cfg["fzf"]["extra_args"] = extra
            else:
                print("warn: config fzf.extra_args must be a list of strings", file=sys.stderr)
        elif extra is not None:
            print(f"warn: config fzf.extra_args should be a list: {extra}", file=sys.stderr)
    elif fzf is not None:
        print("warn: config fzf is not a table", file=sys.stderr)

    return cfg


def _active_agents():
    disabled = set(CONFIG["providers"]["disabled"])
    return tuple(a for a in ALL_AGENTS if a not in disabled)


def _agent_limit(agent, override):
    if override is not None:
        return override
    per = CONFIG["limits"]["max_sessions_per_provider"]
    return per.get(agent, CONFIG["limits"]["max_sessions"])


def _overall_limit(override, agents):
    if override is not None:
        return override
    return CONFIG["limits"]["max_sessions"]


def _preview_lines(agent, n=None):
    if n is not None:
        return n
    per = CONFIG["limits"]["preview_lines_per_provider"]
    if agent in per:
        return per[agent]
    global_pl = CONFIG["limits"]["preview_lines"]
    if global_pl is not None:
        return global_pl
    return PREVIEW_DEFAULTS[agent]


RESUME_CMD = {
    "claude": lambda i: (["claude", "--resume", i]),
    "codex": lambda i: (["codex", "resume", i]),
    "agy": lambda i: (["agy", "--conversation", i]),
    "opencode": lambda i: (["opencode", "-s", i]),
    "devin": lambda i: (["devin", "-r", i]),
    "aider": lambda i: (["aider", "--restore-chat-history"]),
    "goose": lambda i: (["goose", "session", "--resume", "--session-id", i]),
    "omp": lambda i: (["omp", "--resume", i]),
    "vibe": lambda i: (["vibe", "--resume", i]),
    "hermes": lambda i: (["hermes", "--resume", i]),
    "crush": lambda i: (["crush", "--session", i]),
    "pi": lambda i: (["pi", "--session", i]),
    "gemini": lambda i: (["gemini", "--resume", i]),
    "cmdc": lambda i: (["cmdc", "--session", i]),
    "qwen": lambda i: (["qwen", "--resume", i]),
    "droid": lambda i: (["droid", "resume", i]),
    "grok": lambda i: (["grok", "--resume", i]),
    "kimi": lambda i: (["kimi", "--session", i]),
    "copilot": lambda i: (["copilot", "--resume", i]),
    "cline": lambda i: (["cline", "--id", i]),
    "tau": lambda i: (["tau", "--session", i]),
    "continue": lambda i: (["cn", "--resume"]),
    "kilo": lambda i: (["kilo", "-s", i]),
    "mimo": lambda i: (["mimo", "-s", i]),
    "codewhale": lambda i: (["codewhale", "--resume", i]),
    "gptme": lambda i: (["gptme", "--name", i]),
    "jcode": lambda i: (["jcode", "--resume", i]),
    "dsh": lambda i: (["dsh", "--profile", "headless", "--session-id", i]),
}


def _epoch_from_ts(v, utc=False):
    """int/float epoch passthrough (ms normalized); 'YYYY-MM-DD[ T]HH:MM:SS'
    text -> epoch. utc=True treats naive timestamps as UTC (goose stores UTC),
    otherwise local time (aider history headers)."""
    if isinstance(v, (int, float)):
        return int(v / 1000) if v > 1e11 else int(v)
    s = re.sub(r"[TZ]", " ", str(v or "")).strip()
    m = re.match(r"(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})", s)
    if not m:
        return 0
    try:
        tt = time.strptime(f"{m.group(1)} {m.group(2)}", "%Y-%m-%d %H:%M:%S")
    except ValueError:
        return 0
    return int(calendar.timegm(tt) if utc else time.mktime(tt))


def _text_blocks(content):
    """Extract joined text from a message content field: str, or a list of
    typed blocks like [{'type': 'text', 'text': ...}] (omp/vibe/goose)."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(b.get("text", "") for b in content
                         if isinstance(b, dict) and b.get("type") == "text")
    if isinstance(content, dict):
        return _text_blocks(content.get("content"))
    return ""


def _table_cols(con, table):
    try:
        return {r[1] for r in con.execute(f"PRAGMA table_info({table})")}
    except Exception:
        return set()


def reltime(epoch):
    d = int(time.time() - epoch)
    if d < 60:
        return "just now"
    if d < 3600:
        return f"{d // 60}m ago"
    if d < 86400:
        return f"{d // 3600}h ago"
    if d < 86400 * 30:
        return f"{d // 86400}d ago"
    t = time.localtime(epoch)
    return f"{t.tm_year}-{t.tm_mon:02d}-{t.tm_mday:02d}"


def short_cwd(cwd):
    if not cwd or cwd == "?":
        return "?"
    if cwd.startswith(HOME):
        cwd = "~" + cwd[len(HOME):]
    parts = cwd.rstrip("/").split("/")
    if len(parts) > 3:
        return "/".join(parts[:2] + ["...", parts[-1]])
    return cwd


NOISE_TAGS = ("<environment_context>", "<command-name>", "<command-message>",
              "<command-args>", "<local-command-caveat>", "<<ccr:")


def clean_title(s, n=80):
    s = re.sub(r"\s+", " ", (s or "")).strip()
    for tag in NOISE_TAGS:
        if tag in s:
            return ""
    return s[:n]


def body_text(s):
    """Message body for preview: stripped, '' if it is machine noise.
    Tool-only rows like '[tool: exec]' and inline '[tools: name]' markers
    are dropped."""
    s = (s or "").strip()
    for tag in NOISE_TAGS:
        if tag in s:
            return ""
    lines = []
    for line in s.splitlines():
        if re.match(r"^\s*\[\s*tool\s*:.*\]\s*$", line, re.IGNORECASE):
            continue
        # strip inline tool-call markers (e.g. devin "[tools: exec]")
        line = re.sub(r"\s*\[tools:[^\]]+\]", "", line, flags=re.IGNORECASE)
        lines.append(line)
    return "\n".join(lines).strip()


def human_size(n):
    if n < 1024:
        return f"{n} B"
    for unit in ("kB", "MB", "GB", "TB"):
        n /= 1024.0
        if n < 1024:
            s = f"{n:.1f}".rstrip("0").rstrip(".")
            return f"{s} {unit}"
    return f"{n:.1f} PB"


# ---------------- preview formatting ----------------
def _role_label(role):
    r = (role or "").strip().lower()
    if r == "user":
        return "user"
    if r in ("assistant", "ai", "agent", "model"):
        return "ai"
    return r or "msg"


def fmt_ts(ts):
    """Best-effort 'YYYY-MM-DD HH:MM' from epoch s/ms or an ISO string."""
    if ts is None or ts == "":
        return ""
    if isinstance(ts, (int, float)):
        epoch = ts / 1000 if ts > 1e11 else ts
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(epoch))
    return str(ts).strip().replace("T", " ")[:16]


def _wrap_width():
    try:
        w = int(os.environ.get("AXS_PREVIEW_WIDTH", "0"))
    except ValueError:
        w = 0
    if w <= 0:
        w = min(shutil.get_terminal_size((80, 24)).columns, 80)
    return max(w, 20)


def wrap_body(text, width):
    """Word-wrap each line at width, preserving original newlines."""
    out = []
    for line in (text or "").split("\n"):
        if not line.strip():
            out.append("")
            continue
        out.extend(textwrap.wrap(line, width=width, break_long_words=False,
                                 break_on_hyphens=False) or [""])
    return out


_ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def _vis_len(s):
    """Visible length of a string that may contain ANSI codes."""
    return len(_ANSI_RE.sub("", s))


def _should_color():
    """Color role headers when explicitly requested, or on a terminal."""
    if os.environ.get("NO_COLOR"):
        return False
    env = os.environ.get("AXS_PREVIEW_COLOR", "").lower()
    if env in ("1", "true", "yes"):
        return True
    if env in ("0", "false", "no"):
        return False
    return sys.stdout.isatty()


_ROLE_ANSI = {"user": "\x1b[32m", "ai": "\x1b[36m", "msg": "\x1b[33m"}
_ANSI_RESET = "\x1b[0m"


def _role_color(role):
    return _ROLE_ANSI.get(role, "")


def _color_text(s, role):
    if not _should_color():
        return s
    return f"{_role_color(role)}{s}{_ANSI_RESET}"


def render_preview(agent, sid, turns, extra=(), width=0, total=None, color=None):
    """turns: [(role, text) or (role, text, ts)] -> '--- agent id' header plus
    chat-like, blank-line-separated '[role] <ts>' / wrapped-body blocks.
    Each turn has a colored role header and a left border ('│') on every
    body line, all in the role's color. Right-alignment is not used so
    long messages read naturally from the left edge."""
    width = width or _wrap_width()
    if color is None:
        color = _should_color()
    lines = [f"--- {agent} {sid} ({len(turns) if total is None else total} msgs)"]
    lines.extend(extra)
    border = "│"
    body_width = width - 4
    for t in turns:
        ts = fmt_ts(t[2]) if len(t) > 2 else ""
        role = _role_label(t[0])
        body = wrap_body(body_text(t[1]), body_width)
        if not body:
            continue
        h = _color_text(f"[{role}]" + (f" {ts}" if ts else ""), role)
        lines.append("")
        lines.append(h)
        for line in body:
            raw = f"{border} {line}" if line else border
            lines.append(_color_text(raw, role) if color else raw)
    if not any(l for l in lines[1:] if not l.startswith("---")):
        lines.append("(no messages)")
    return "\n".join(lines)


# ---------------- claude ----------------
def _claude_path(sid):
    root = os.path.join(HOME, ".claude", "projects")
    if not os.path.isdir(root):
        return None
    with os.scandir(root) as it:
        for proj in it:
            if not proj.is_dir():
                continue
            p = os.path.join(proj.path, sid + ".jsonl")
            if os.path.exists(p):
                return p
    return None


def _claude_row(path, sid):
    cwd, title = "?", ""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for i, line in enumerate(fh):
                if i > 200:
                    break
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not cwd or cwd == "?":
                    c = o.get("cwd")
                    if c:
                        cwd = c
                if not title and o.get("type") == "user":
                    msg = o.get("message", {})
                    content = msg.get("content") if isinstance(msg, dict) else None
                    if isinstance(content, str):
                        title = clean_title(content)
                    elif isinstance(content, list):
                        for b in content:
                            if isinstance(b, dict) and b.get("type") in ("text", "input_text"):
                                t = clean_title(b.get("text", ""))
                                if t:
                                    title = t
                                    break
                if cwd != "?" and title:
                    break
    except OSError:
        return None
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        return None
    return {"agent": "claude", "id": sid, "epoch": epoch,
            "cwd": cwd, "title": title or "(no preview)"}


def _lookup_claude(sid):
    path = _claude_path(sid)
    if not path:
        return None
    return _claude_row(path, sid)


def list_claude(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    root = os.path.join(HOME, ".claude", "projects")
    if not os.path.isdir(root):
        return out
    files = []
    with os.scandir(root) as it:
        for proj in it:
            if not proj.is_dir():
                continue
            try:
                with os.scandir(proj.path) as it2:
                    for f in it2:
                        if f.name.endswith(".jsonl"):
                            files.append((f.stat().st_mtime, f.path))
            except OSError:
                continue
    files.sort(reverse=True)
    for mtime, path in files[:limit]:
        row = _claude_row(path, os.path.basename(path)[:-6])
        if row is None:
            continue
        row["epoch"] = int(mtime)
        out.append(row)
    return out


def preview_claude(sid, n=None, color=None):
    n = _preview_lines("claude", n)
    path = _claude_path(sid)
    if not path:
        return f"claude session not found: {sid}"
    turns = []
    with open(path, errors="replace", encoding="utf-8") as fh:
        for line in fh:
            try:
                o = json.loads(line)
            except Exception:
                continue
            t = o.get("type")
            if t == "user":
                msg = o.get("message", {})
                c = msg.get("content") if isinstance(msg, dict) else None
                txt = c if isinstance(c, str) else "\n".join(
                    b.get("text", "") for b in c if isinstance(b, dict) and "text" in b) \
                    if isinstance(c, list) else ""
                txt = body_text(txt)
                if txt:
                    turns.append(("user", txt, o.get("timestamp")))
            elif t == "assistant":
                msg = o.get("message", {})
                c = msg.get("content") if isinstance(msg, dict) else None
                if isinstance(c, list):
                    for b in c:
                        if isinstance(b, dict) and b.get("type") == "text" and b.get("text"):
                            txt = body_text(b["text"])
                            if txt:
                                turns.append(("ai", txt, o.get("timestamp")))
                            break
    return render_preview("claude", sid, turns[-n:], total=len(turns), color=color)


# ---------------- codex ----------------
def _codex_path(sid):
    root = os.path.join(HOME, ".codex", "sessions")
    if not os.path.isdir(root):
        return None
    for dp, _, fns in os.walk(root):
        for fn in fns:
            if sid in fn and fn.endswith(".jsonl"):
                return os.path.join(dp, fn)
    return None


def _codex_row(path, mtime=None):
    sid, cwd, title = None, "?", ""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for i, line in enumerate(fh):
                if i > 120:
                    break
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                pl = o.get("payload", {}) if isinstance(o.get("payload"), dict) else {}
                if o.get("type") == "session_meta":
                    sid = pl.get("id") or sid
                    cwd = pl.get("cwd") or cwd
                elif not title and o.get("type") == "event_msg" \
                        and pl.get("type") == "user_message":
                    title = clean_title(pl.get("message", ""))
                elif not title and o.get("type") == "response_item" \
                        and pl.get("role") == "user":
                    for b in pl.get("content", []) or []:
                        if isinstance(b, dict) and b.get("type") == "input_text":
                            t = clean_title(b.get("text", ""))
                            if t:
                                title = t
                                break
                if sid and cwd != "?" and title:
                    break
    except OSError:
        return None
    if mtime is None:
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            return None
    return {"agent": "codex", "id": sid or os.path.basename(path),
            "epoch": int(mtime), "cwd": cwd, "title": title or "(no preview)"}


def _lookup_codex(sid):
    path = _codex_path(sid)
    if not path:
        return None
    row = _codex_row(path)
    if row is None or row["id"] != sid:
        return None
    return row


def list_codex(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    root = os.path.join(HOME, ".codex", "sessions")
    if not os.path.isdir(root):
        return out
    files = []
    for dp, _, fns in os.walk(root):
        for fn in fns:
            if fn.endswith(".jsonl"):
                p = os.path.join(dp, fn)
                try:
                    files.append((os.path.getmtime(p), p))
                except OSError:
                    pass
    files.sort(reverse=True)
    for mtime, path in files[:limit]:
        row = _codex_row(path, mtime)
        if row is None:
            continue
        out.append(row)
    return out


def preview_codex(sid, n=None, color=None):
    n = _preview_lines("codex", n)
    target = _codex_path(sid)
    if not target:
        return f"codex session not found: {sid}"
    turns = []
    with open(target, errors="replace", encoding="utf-8") as fh:
        for line in fh:
            try:
                o = json.loads(line)
            except Exception:
                continue
            pl = o.get("payload", {}) if isinstance(o.get("payload"), dict) else {}
            if o.get("type") == "event_msg" and pl.get("type") == "user_message":
                txt = body_text(pl.get("message", ""))
                if txt:
                    turns.append(("user", txt, o.get("timestamp")))
            elif o.get("type") == "response_item" and pl.get("type") == "message":
                role = pl.get("role", "?")
                txt = ""
                for b in pl.get("content", []) or []:
                    if isinstance(b, dict) and b.get("type") in ("output_text", "input_text"):
                        txt += b.get("text", "")
                txt = body_text(txt)
                if txt and role != "user":
                    turns.append(("ai", txt, o.get("timestamp")))
    return render_preview("codex", sid, turns[-n:], total=len(turns), color=color)


# ---------------- agy (antigravity cli) ----------------
AGY_HOME = os.path.join(HOME, ".gemini", "antigravity-cli")


def _agy_transcript(cid):
    return os.path.join(AGY_HOME, "brain", cid, ".system_generated", "logs",
                        "transcript.jsonl")


def _agy_history():
    """conversationId -> [best_title, workspace, max_ts_ms]."""
    m = {}
    p = os.path.join(AGY_HOME, "history.jsonl")
    if not os.path.exists(p):
        return m
    with open(p, errors="replace", encoding="utf-8") as fh:
        for line in fh:
            try:
                o = json.loads(line)
            except Exception:
                continue
            cid = o.get("conversationId")
            if not cid:
                continue
            disp = clean_title(re.sub(r"</?USER_REQUEST>", " ", o.get("display") or ""))
            ws = o.get("workspace", "?") or "?"
            ts = o.get("timestamp", 0) or 0
            cur = m.get(cid)
            if cur is None:
                m[cid] = [disp if not disp.startswith("/") else "", ws, ts]
            else:
                if ws != "?":
                    cur[1] = ws
                cur[2] = max(cur[2], ts)
                if disp and not disp.startswith("/") and len(disp) > len(cur[0]):
                    cur[0] = disp
    return m


def list_agy(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    conv = os.path.join(AGY_HOME, "conversations")
    if not os.path.isdir(conv):
        return out
    hist, lastmap = _agy_aux()
    dbs = []
    with os.scandir(conv) as it:
        for f in it:
            if f.name.endswith(".db"):
                try:
                    dbs.append((f.stat().st_mtime, f.path, f.name[:-3]))
                except OSError:
                    pass
    dbs.sort(reverse=True)
    for mtime, dbp, cid in dbs[:limit]:
        out.append(_agy_row(cid, mtime, hist, lastmap))
    return out


def _agy_row(cid, mtime, hist, lastmap):
    """Build one agy list-row from a conversation db (cwd/title/epoch)."""
    h = hist.get(cid, ("", "?", 0))
    title, cwd, hts = h
    epoch = int(max(mtime, (hts or 0) / 1000))
    if cwd == "?" or not cwd:
        dbp = os.path.join(AGY_HOME, "conversations", cid + ".db")
        try:
            con = sqlite3.connect(f"file:{dbp}?mode=ro", uri=True)
            row = con.execute(
                "SELECT data FROM trajectory_metadata_blob LIMIT 1").fetchone()
            con.close()
            if row and row[0]:
                m_ = re.search(rb"file://([^\x00-\x1f\"']+)", bytes(row[0]))
                if m_:
                    cwd = m_.group(1).decode("utf-8", "replace")
        except Exception:
            pass
    if (not cwd or cwd == "?") and cid in lastmap:
        cwd = lastmap[cid]
    if not title:
        title = _agy_first_input(cid)
    return {"agent": "agy", "id": cid, "epoch": epoch,
            "cwd": cwd or "?", "title": title or "(no preview)"}


def _agy_aux():
    """Shared (history, lastmap) inputs for agy rows."""
    lastmap = {}
    try:
        with open(os.path.join(AGY_HOME, "cache", "last_conversations.json"),
                  encoding="utf-8", errors="replace") as fh:
            lastmap = {v: k for k, v in json.load(fh).items()}
    except Exception:
        pass
    return _agy_history(), lastmap


def _lookup_agy(sid):
    dbp = os.path.join(AGY_HOME, "conversations", sid + ".db")
    if not os.path.exists(dbp):
        return None
    try:
        mtime = os.path.getmtime(dbp)
    except OSError:
        return None
    hist, lastmap = _agy_aux()
    return _agy_row(sid, mtime, hist, lastmap)


def _agy_first_input(cid):
    p = _agy_transcript(cid)
    if not os.path.exists(p):
        return ""
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for i, line in enumerate(fh):
                if i > 40:
                    break
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if o.get("type") == "USER_INPUT" and o.get("content"):
                    c = clean_title(re.sub(r"</?USER_REQUEST>", " ", o["content"]))
                    if c and not c.startswith("/"):
                        return c
    except OSError:
        pass
    return ""


def preview_agy(cid, n=None, color=None):
    n = _preview_lines("agy", n)
    p = _agy_transcript(cid)
    if not os.path.exists(p):
        return f"agy transcript not found: {cid}"
    turns = []
    with open(p, errors="replace", encoding="utf-8") as fh:
        for line in fh:
            try:
                o = json.loads(line)
            except Exception:
                continue
            t = o.get("type", "")
            c = o.get("content", "") or ""
            # USER_INPUT wraps the actual prompt in <USER_REQUEST>; keep the inner text.
            # If the tag is missing, treat the whole content as the prompt.
            if t == "USER_INPUT":
                m = re.search(r"<USER_REQUEST>(.*?)</USER_REQUEST>", c,
                              flags=re.DOTALL)
                if m:
                    c = m.group(1)
            # Strip metadata blocks regardless of role.
            c = re.sub(r"<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>"
                       r".*?</\1>", "", c, flags=re.DOTALL)
            c = body_text(c)
            if not c:
                continue
            if t == "USER_INPUT":
                turns.append(("user", c, o.get("timestamp")))
            elif t in ("AGENT_OUTPUT", "ASSISTANT", "MODEL_OUTPUT",
                       "PLANNER_RESPONSE"):
                turns.append(("ai", c, o.get("timestamp")))
    return render_preview("agy", cid, turns[-n:], total=len(turns), color=color)


# ---------------- opencode ----------------
def _oc_db():
    p = os.path.join(HOME, ".local", "share", "opencode", "opencode.db")
    if not os.path.exists(p):
        return None
    return sqlite3.connect(f"file:{p}?mode=ro", uri=True)


def _oc_has_v2(con):
    """True if the store has migrated to the v2 schema (session_v2 table)."""
    try:
        row = con.execute(
            "SELECT name FROM sqlite_master WHERE type='table' "
            "AND name='session_v2'").fetchone()
        return row is not None
    except sqlite3.Error:
        return False


def _oc_table_cols(con, table):
    """Column names of a store table (empty set on any error)."""
    try:
        return {r[1] for r in
                con.execute(f"PRAGMA table_info({table})").fetchall()}
    except sqlite3.Error:
        return set()


def _oc_child_ids(con):
    """IDs of fork/subagent child sessions (session_v2.parent_id set)."""
    try:
        rows = con.execute(
            "SELECT id FROM session_v2 "
            "WHERE parent_id IS NOT NULL AND parent_id <> ''").fetchall()
        return {r[0] for r in rows}
    except sqlite3.Error:
        return set()


def _source_fingerprint(path, suffixes=("", "-wal", "-shm")):
    fp = []
    for suffix in suffixes:
        p = path + suffix
        try:
            st = os.stat(p)
            fp.append([st.st_mtime_ns, st.st_size])
        except OSError:
            fp.append(None)
    return fp


def _load_list_cache(agent, limit, fingerprint):
    p = os.path.join(CACHE_DIR, f"{agent}.json")
    try:
        with open(p, "r", encoding="utf-8") as fh:
            c = json.load(fh)
    except (OSError, ValueError):
        return None
    if (c.get("version") != 1 or c.get("agent") != agent or
            c.get("limit") != limit or c.get("fingerprint") != fingerprint):
        return None
    rows = c.get("rows")
    if not isinstance(rows, list):
        return None
    return rows


def _save_list_cache(agent, limit, fingerprint, rows):
    p = os.path.join(CACHE_DIR, f"{agent}.json")
    os.makedirs(CACHE_DIR, exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        json.dump({
            "version": 1,
            "agent": agent,
            "limit": limit,
            "fingerprint": fingerprint,
            "rows": rows,
        }, fh)


def _oc_row(sid, d, title, tu):
    return {"agent": "opencode", "id": sid,
            "epoch": int((tu or 0) // 1000),
            "cwd": d or "?", "title": (title or "").strip() or "(untitled)"}


def _lookup_opencode(sid):
    """Single-row lookup by ID (mirrors list_opencode's child hiding)."""
    con = _oc_db()
    if con is None:
        return None
    try:
        if _oc_has_v2(con):
            child_ids = _oc_child_ids(con)
            if sid in child_ids:
                return None
            row = con.execute(
                "SELECT id, directory, title, time_updated FROM session_v2 "
                "WHERE id=?", (sid,)).fetchone()
            if row is None:
                if "parent_id" in _oc_table_cols(con, "session"):
                    row = con.execute(
                        "SELECT id, directory, title, time_updated FROM session "
                        "WHERE id=? AND (parent_id IS NULL OR parent_id = '')",
                        (sid,)).fetchone()
                else:
                    row = con.execute(
                        "SELECT id, directory, title, time_updated FROM session "
                        "WHERE id=?", (sid,)).fetchone()
            if row is None:
                return None
            return _oc_row(*row)
        if "parent_id" in _oc_table_cols(con, "session"):
            row = con.execute(
                "SELECT id, directory, title, time_updated FROM session "
                "WHERE id=? AND (parent_id IS NULL OR parent_id = '')",
                (sid,)).fetchone()
        else:
            row = con.execute(
                "SELECT id, directory, title, time_updated FROM session "
                "WHERE id=?", (sid,)).fetchone()
        if row is None:
            return None
        return _oc_row(*row)
    except sqlite3.Error:
        return None
    finally:
        con.close()


def list_opencode(limit=DEFAULT_LIMIT, no_cache=False):
    p = os.path.join(HOME, ".local", "share", "opencode", "opencode.db")
    if not os.path.exists(p):
        return []
    fingerprint = _source_fingerprint(p)
    if not no_cache:
        cached = _load_list_cache("opencode", limit, fingerprint)
        if cached is not None:
            return cached
    con = _oc_db()
    if con is None:
        return []
    rows = []
    try:
        if _oc_has_v2(con):
            # v2.0.x schema: session_v2 holds every session (migrated v1 rows
            # are copied there, so it is a superset). Read it, and union with
            # the legacy table in case a store still carries v1-only rows.
            # The LIMIT applies to the combined result.
            # Fork/subagent child sessions (session_v2.parent_id set) are
            # hidden from listings (#36); direct preview by ID still works.
            child_ids = _oc_child_ids(con)
            legacy_cols = _oc_table_cols(con, "session")
            legacy_parent = "parent_id" in legacy_cols
            if legacy_cols:
                for sid, d, title, tu in con.execute(
                        "SELECT id, directory, title, time_updated FROM session_v2 "
                        "WHERE id NOT IN (SELECT id FROM session) "
                        "AND (parent_id IS NULL OR parent_id = '') "
                        "ORDER BY time_updated DESC LIMIT ?", (limit,)):
                    rows.append(_oc_row(sid, d, title, tu))
            else:
                for sid, d, title, tu in con.execute(
                        "SELECT id, directory, title, time_updated FROM session_v2 "
                        "WHERE (parent_id IS NULL OR parent_id = '') "
                        "ORDER BY time_updated DESC LIMIT ?", (limit,)):
                    rows.append(_oc_row(sid, d, title, tu))
            if legacy_cols:
                if legacy_parent:
                    q = ("SELECT id, directory, title, time_updated FROM session "
                         "WHERE (parent_id IS NULL OR parent_id = '') "
                         "ORDER BY time_updated DESC LIMIT ?")
                else:
                    q = ("SELECT id, directory, title, time_updated FROM session "
                         "ORDER BY time_updated DESC LIMIT ?")
                for sid, d, title, tu in con.execute(q, (limit,)):
                    if sid in child_ids:
                        continue
                    rows.append(_oc_row(sid, d, title, tu))
            rows.sort(key=lambda r: r["epoch"], reverse=True)
            rows = rows[:limit]
        else:
            if "parent_id" in _oc_table_cols(con, "session"):
                q = ("SELECT id, directory, title, time_updated FROM session "
                     "WHERE (parent_id IS NULL OR parent_id = '') "
                     "ORDER BY time_updated DESC LIMIT ?")
            else:
                q = ("SELECT id, directory, title, time_updated FROM session "
                     "ORDER BY time_updated DESC LIMIT ?")
            for sid, d, title, tu in con.execute(q, (limit,)):
                rows.append(_oc_row(sid, d, title, tu))
    finally:
        con.close()
    _save_list_cache("opencode", limit, fingerprint, rows)
    return rows


def preview_opencode(sid, n=None, color=None):
    n = _preview_lines("opencode", n)
    try:
        con = _oc_db()
        if con is None:
            return f"opencode session not found: {sid}"
        use_v2 = _oc_has_v2(con)
        rows = []
        if use_v2:
            rows = con.execute(
                "SELECT type, data, time_created FROM session_message "
                "WHERE session_id=? AND type IN ('user','assistant') "
                "ORDER BY time_created DESC LIMIT ?",
                (sid, n)).fetchall()
        if not rows:
            try:
                rows = con.execute(
                    "SELECT p.data, p.time_created, m.data FROM part p "
                    "LEFT JOIN message m ON m.id = p.message_id "
                    "WHERE p.session_id=? ORDER BY p.time_created DESC LIMIT ?",
                    (sid, n)).fetchall()
            except sqlite3.Error:
                # older/simplified stores without a message table
                rows = [(d, None, None) for (d,) in con.execute(
                    "SELECT data FROM part WHERE session_id=? "
                    "ORDER BY time_created DESC LIMIT ?", (sid, n)).fetchall()]
            use_v2 = False
        con.close()
    except Exception as e:
        return f"opencode read error: {e}"
    turns = []
    if use_v2:
        for typ, d, ts in reversed(rows):
            try:
                o = json.loads(d) if isinstance(d, str) else d
            except Exception:
                continue
            if not isinstance(o, dict):
                continue
            role = "user" if typ == "user" else "assistant"
            if typ == "user":
                txt = body_text(o.get("text", ""))
            else:
                chunks = []
                for c in (o.get("content") or []):
                    if isinstance(c, dict) and c.get("type") == "text":
                        t = body_text(c.get("text", ""))
                        if t:
                            chunks.append(t)
                txt = "\n".join(chunks)
            if not txt:
                continue
            turns.append((_role_label(role), txt, ts))
        return render_preview("opencode", sid, turns, total=len(turns),
                              color=color)
    for d, ts, md in reversed(rows):
        try:
            o = json.loads(d) if isinstance(d, str) else d
        except Exception:
            continue
        if not (isinstance(o, dict) and o.get("type") == "text"):
            continue
        txt = body_text(o.get("text", ""))
        if not txt:
            continue
        role = "msg"
        try:
            mo = json.loads(md) if isinstance(md, str) else md
            if isinstance(mo, dict) and mo.get("role"):
                role = mo["role"]
        except Exception:
            pass
        turns.append((_role_label(role), txt, ts))
    return render_preview("opencode", sid, turns, total=len(turns), color=color)


# ---------------- devin ----------------
DEVIN_PREVIEW_PROMPT = "/_axs_preview"


def _devin_cli_dir():
    # Windows devin CLI stores under %APPDATA%\devin\cli (roaming)
    if sys.platform == "win32":
        ad = os.environ.get("APPDATA")
        if ad:
            return os.path.join(ad, "devin", "cli")
    return os.path.join(HOME, ".local", "share", "devin", "cli")


def _devin_db():
    p = os.path.join(_devin_cli_dir(), "sessions.db")
    if not os.path.exists(p):
        return None
    return sqlite3.connect(f"file:{p}?mode=ro", uri=True)


def _devin_transcript_path(sid):
    return os.path.join(_devin_cli_dir(), "transcripts", sid + ".json")


def _devin_cache_path(sid):
    return os.path.join(CACHE_DIR, "devin", sid + ".json")


def _devin_message_text(msg):
    if isinstance(msg, str):
        return clean_title(msg, 300)
    if isinstance(msg, list):
        parts = []
        for part in msg:
            if isinstance(part, dict):
                if part.get("type") in ("text", "input_text", "output_text"):
                    parts.append(part.get("text", ""))
                else:
                    parts.append(str(part))
            else:
                parts.append(str(part))
        return clean_title("".join(parts), 300)
    return ""


def _devin_step_text(step):
    if not isinstance(step, dict):
        return None
    source = step.get("source", "")
    if source in ("system", "tool"):
        return None
    if source not in ("user", "agent", "assistant"):
        return None
    label = _role_label(source)
    text = _devin_message_text(step.get("message", ""))
    if not text:
        return None
    return f"[{label}] {text}"


def _devin_trim_sentinel(steps, sentinel):
    if not steps or len(steps) < 2:
        return steps
    last = steps[-1]
    prev = steps[-2]
    if (isinstance(last, dict)
            and last.get("source") in ("agent", "assistant")
            and isinstance(last.get("message"), str)
            and last["message"].startswith("Unknown command:")):
        if (isinstance(prev, dict)
                and prev.get("source") == "user"
                and prev.get("message") == sentinel):
            return steps[:-2]
    return steps


def _devin_lines_from_steps(steps, trim_sentinel=None):
    if trim_sentinel:
        steps = _devin_trim_sentinel(steps, trim_sentinel)
    lines = []
    for s in steps:
        line = _devin_step_text(s)
        if line:
            lines.append(line)
    return lines


def _parse_devin_export(path, trim_sentinel=None):
    with open(path, errors="replace", encoding="utf-8") as fh:
        d = json.load(fh)
    steps = d.get("steps", []) if isinstance(d, dict) else []
    lines = _devin_lines_from_steps(steps, trim_sentinel)
    return d, lines


def _devin_db_messages(sid):
    con = _devin_db()
    if con is None:
        return None
    try:
        row = con.execute(
            "SELECT main_chain_id, model FROM sessions WHERE id=?", (sid,)
        ).fetchone()
        if not row:
            con.close()
            return None
        main_chain_id, model = row[0], row[1] or "?"
        rows = con.execute(
            "SELECT node_id, parent_node_id, chat_message "
            "FROM message_nodes WHERE session_id=?", (sid,)
        ).fetchall()
        con.close()
        if not rows or main_chain_id is None:
            return None
        node_map = {}
        for node_id, parent_id, raw in rows:
            try:
                msg = json.loads(raw)
            except Exception:
                msg = {}
            node_map[node_id] = (parent_id, msg)
        chain = []
        seen = set()
        cur = main_chain_id
        while cur is not None and cur not in seen:
            seen.add(cur)
            chain.append(cur)
            parent, _ = node_map.get(cur, (None, None))
            cur = parent
        chain.reverse()
        lines = []
        for node_id in chain:
            _, msg = node_map.get(node_id, (None, None))
            if not isinstance(msg, dict):
                continue
            role = msg.get("role", "")
            if role in ("system", "tool"):
                continue
            label = _role_label(role)
            text = _devin_message_text(msg.get("content"))
            if text:
                lines.append(f"[{label}] {text}")
        return lines, model
    except Exception:
        return None


def _devin_title(sid):
    con = _devin_db()
    if con is None:
        return ""
    try:
        row = con.execute("SELECT title FROM sessions WHERE id=?", (sid,)).fetchone()
        con.close()
        if row and row[0]:
            return row[0].strip()
    except Exception:
        pass
    return ""


def _devin_run_export(sid, out_path, timeout=15):
    import shutil
    devin = shutil.which("devin")
    if not devin:
        raise FileNotFoundError("devin not found")
    cmd = [devin, "-r", sid, "-p", DEVIN_PREVIEW_PROMPT, "--export", out_path,
           "--respect-workspace-trust", "false"]
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True)
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, err = proc.communicate()
        raise RuntimeError(f"devin timed out: {err}")
    if proc.returncode != 0:
        raise RuntimeError(f"devin failed ({proc.returncode}): {err}")
    if not os.path.exists(out_path):
        raise RuntimeError(f"devin did not write export: {err}")


def _devin_try_export(sid, cache_path, n=20):
    fd, tmp = tempfile.mkstemp(suffix=".json", prefix="axs-devin-")
    os.close(fd)
    try:
        _devin_run_export(sid, tmp, timeout=15)
        d, lines = _parse_devin_export(tmp, trim_sentinel=DEVIN_PREVIEW_PROMPT)
        if not lines:
            return None
        # Cache the fetched transcript for future previews.
        try:
            os.makedirs(os.path.dirname(cache_path), exist_ok=True)
            shutil.copy(tmp, cache_path)
        except Exception:
            pass
        model = d.get("agent", {}).get("model_name", "?")
        return model, len(d.get("steps", [])), lines[-n:]
    except Exception as e:
        print(f"warn: devin export failed for {sid}: {e}", file=sys.stderr)
        return None
    finally:
        try:
            os.remove(tmp)
        except Exception:
            pass


def _devin_row(sid, wd, title, la):
    return {"agent": "devin", "id": sid, "epoch": int(la or 0),
            "cwd": wd or "?", "title": (title or "").strip() or "(untitled)"}


def _lookup_devin(sid):
    con = _devin_db()
    if con is None:
        return None
    try:
        row = con.execute(
            "SELECT id, working_directory, title, last_activity_at FROM sessions "
            "WHERE id=? AND hidden=0", (sid,)).fetchone()
        con.close()
        if row is None:
            return None
        return _devin_row(*row)
    except Exception:
        return None


def list_devin(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    try:
        con = _devin_db()
        if con is None:
            return out
        for sid, wd, title, la in con.execute(
                "SELECT id, working_directory, title, last_activity_at FROM sessions "
                "WHERE hidden=0 ORDER BY last_activity_at DESC LIMIT ?", (limit,)):
            out.append(_devin_row(sid, wd, title, la))
        con.close()
    except Exception:
        pass
    return out


def _devin_lines_to_turns(lines):
    turns = []
    for line in lines or []:
        m = re.match(r"^\[([^\]]+)\]\s(.*)$", line)
        if m:
            turns.append((m.group(1), m.group(2)))
    return turns


def preview_devin(sid, n=None, color=None):
    n = _preview_lines("devin", n)
    resume = f"resume: devin -r {sid}"
    local_path = _devin_transcript_path(sid)
    cache_path = _devin_cache_path(sid)

    def _render(total, lines, model, source):
        turns = _devin_lines_to_turns(lines)
        if not turns:
            return None
        info = f"model={model} steps={total} source={source}"
        return render_preview("devin", sid, turns[-n:], total=total,
                              extra=[resume, info], color=color)

    # 1. Local ATIF transcript.
    if os.path.exists(local_path):
        try:
            d, lines = _parse_devin_export(local_path)
            out = _render(len(d.get("steps", [])), lines,
                          d.get("agent", {}).get("model_name", "?"), "local")
            if out:
                return out
        except Exception:
            pass

    # 2. Cached export from a previous fallback.
    if os.path.exists(cache_path):
        try:
            d, lines = _parse_devin_export(cache_path)
            out = _render(len(d.get("steps", [])), lines,
                          d.get("agent", {}).get("model_name", "?"), "cache")
            if out:
                return out
        except Exception:
            pass

    # 3. Try devin --export to fetch from the cloud.
    result = _devin_try_export(sid, cache_path, n=n)
    if result:
        model, steps, lines = result
        out = _render(steps, lines, model, "export")
        if out:
            return out

    # 4. Fall back to the local sessions.db message_nodes tree.
    db_result = _devin_db_messages(sid)
    if db_result:
        lines, model = db_result
        out = _render(len(lines), lines, model, "db")
        if out:
            return out

    # 5. Final fallback: show the session title if known.
    title = _devin_title(sid)
    if title:
        return f"--- devin {sid} (0 msgs)\n{resume}\ntitle={title} (no local transcript)"
    return f"--- devin {sid} (0 msgs)\n{resume}\n(no local transcript)"


# ---------------- aider ----------------
# aider has no session ids or central store: it appends to
# <repo>/.aider.chat.history.md. axs rows are history files; resume runs
# `aider --restore-chat-history` in the repo dir.
AIDER_HISTORY = ".aider.chat.history.md"
# Heavy/irrelevant dirs pruned at every level. AppData (Windows) / Library
# (macOS) are not dot-prefixed but hold hundreds of thousands of files and
# never contain a repo history, so walking them makes the HOME root scan take
# minutes instead of milliseconds.
_AIDER_SKIP_DIRS = {"node_modules", "__pycache__", "venv", "target", "dist",
                    "build", "go", "AppData", "Application Data", "Library"}
AIDER_SCAN_MAX_DEPTH = 8


def _aider_roots():
    roots = CONFIG["providers"]["aider"]["roots"]
    seen = set()
    out = []
    for r in list(roots) + [os.getcwd()]:
        if r == "~" or r.startswith("~/"):
            r = HOME + r[1:]
        p = os.path.abspath(os.path.expanduser(r))
        if p not in seen and os.path.isdir(p):
            seen.add(p)
            out.append(p)
    return out


def _aider_scan():
    """Yield .aider.chat.history.md paths under configured roots. Hidden and
    heavy dirs are pruned; depth is capped so a HOME root stays cheap."""
    for root in _aider_roots():
        root_depth = root.rstrip(os.sep).count(os.sep)
        for dp, dns, fns in os.walk(root):
            if dp.rstrip(os.sep).count(os.sep) - root_depth >= AIDER_SCAN_MAX_DEPTH:
                dns[:] = []
                continue
            dns[:] = [d for d in dns
                      if not d.startswith(".") and d not in _AIDER_SKIP_DIRS]
            if AIDER_HISTORY in fns:
                yield os.path.join(dp, AIDER_HISTORY)


_AIDER_HEADER_RE = re.compile(r"^# aider chat started at (.+)$")


def _aider_turns(path):
    """Parse a history file into [(role, text)] and block start epochs.
    `#### ` lines are user input, `> ` lines are tool output (skipped),
    bare text is assistant output; ``` fences are tracked so markers inside
    code blocks are not mistaken for roles."""
    turns, starts = [], []
    role, buf, in_fence = None, [], False

    def flush():
        nonlocal role, buf
        text = "\n".join(buf).strip()
        if role and text:
            turns.append((role, text))
        role, buf = None, []

    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh.read().splitlines():
                if line.startswith("```"):
                    in_fence = not in_fence
                if not in_fence:
                    m = _AIDER_HEADER_RE.match(line)
                    if m:
                        flush()
                        starts.append(_epoch_from_ts(m.group(1).strip()))
                        continue
                    if line.startswith("#### "):
                        if role != "user":
                            flush()
                            role = "user"
                        buf.append(line[5:])
                        continue
                    if line.startswith("> "):
                        continue
                if role is None:
                    role = "assistant"
                elif role == "user":
                    flush()
                    role = "assistant"
                buf.append(line)
        flush()
    except OSError:
        pass
    return turns, starts


def _aider_row(path):
    """Build one aider list-row from a history file (cwd/title/epoch)."""
    turns, starts = _aider_turns(path)
    epoch = starts[-1] if starts else 0
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            return None
    title = ""
    for r, t in reversed(turns):
        if r == "user":
            title = clean_title(t)
            break
    return {"agent": "aider", "id": path, "epoch": epoch,
            "cwd": os.path.dirname(path), "title": title or "(untitled)"}


def _lookup_aider(sid):
    if not os.path.exists(sid):
        return None
    return _aider_row(sid)


def list_aider(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    for path in _aider_scan():
        row = _aider_row(path)
        if row is None:
            continue
        out.append(row)
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_aider(sid, n=None, color=None):
    n = _preview_lines("aider", n)
    if not os.path.exists(sid):
        return f"aider session not found: {sid}"
    turns, starts = _aider_turns(sid)
    extra = [f"resume: cd {os.path.dirname(sid)} && aider --restore-chat-history"]
    if starts:
        extra.append(f"blocks={len(starts)}")
    return render_preview("aider", sid, turns[-n:], extra=extra,
                          total=len(turns), color=color)


# ---------------- goose ----------------
def _goose_dir():
    cands = []
    xdg = os.environ.get("XDG_DATA_HOME")
    if xdg:
        cands.append(os.path.join(xdg, "goose", "sessions"))
    cands += [os.path.join(HOME, ".local", "share", "goose", "sessions"),
              os.path.join(HOME, ".config", "goose", "sessions")]
    for d in cands:
        if os.path.isdir(d):
            return d
    return None


def _goose_db():
    d = _goose_dir()
    if not d:
        return None
    p = os.path.join(d, "sessions.db")
    if not os.path.exists(p):
        return None
    try:
        return sqlite3.connect(f"file:{p}?mode=ro", uri=True)
    except Exception as e:
        print(f"warn: goose db: {e}", file=sys.stderr)
        return None


def _goose_msg_text(content):
    try:
        o = json.loads(content) if isinstance(content, str) else content
    except Exception:
        return content if isinstance(content, str) else ""
    return _text_blocks(o)


def _goose_db_session(sid):
    """(epoch, cwd, title) for one id from sessions.db; None if absent."""
    con = _goose_db()
    if con is None:
        return None
    try:
        cols = _table_cols(con, "sessions")
        if "id" not in cols:
            return None
        sel = ["id"] + [c for c in ("working_dir", "name", "description",
                                    "created_at", "updated_at") if c in cols]
        where = " WHERE id=?"
        if "archived_at" in cols:
            where += " AND archived_at IS NULL"
        row = con.execute(
            f"SELECT {', '.join(sel)} FROM sessions{where}", (sid,)).fetchone()
        if row is None:
            return None
        r = dict(zip(sel, row))
        epoch = (_epoch_from_ts(r.get("updated_at"), utc=True)
                 or _epoch_from_ts(r.get("created_at"), utc=True))
        title = (r.get("name") or r.get("description") or "").strip()
        return (epoch, r.get("working_dir") or "?", title or "(untitled)")
    except Exception as e:
        print(f"warn: goose list: {e}", file=sys.stderr)
        return None
    finally:
        con.close()


def _goose_jsonl_session(sid):
    """(epoch, cwd, title) for one legacy *.jsonl session; None if absent."""
    d = _goose_dir()
    if not d:
        return None
    p = os.path.join(d, sid + ".jsonl")
    if not os.path.exists(p):
        return None
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            head = json.loads(fh.readline() or "{}")
        epoch = (_epoch_from_ts(head.get("updated_at"), utc=True)
                 or _epoch_from_ts(head.get("created_at"), utc=True)
                 or int(os.path.getmtime(p)))
        title = (head.get("description") or head.get("name") or "").strip()
        return (epoch, head.get("working_dir") or "?", title or "(untitled)")
    except Exception:
        return None


def _lookup_goose(sid):
    row = _goose_db_session(sid)
    if row is None:
        row = _goose_jsonl_session(sid)
    if row is None:
        return None
    epoch, cwd, title = row
    return {"agent": "goose", "id": sid, "epoch": epoch,
            "cwd": cwd, "title": title}


def _goose_db_sessions(limit):
    """[(id, epoch, cwd, title)] from sessions.db; schema columns are probed
    because they accreted across goose releases."""
    out = []
    con = _goose_db()
    if con is None:
        return out
    try:
        cols = _table_cols(con, "sessions")
        if "id" not in cols:
            return out
        sel = ["id"] + [c for c in ("working_dir", "name", "description",
                                    "created_at", "updated_at") if c in cols]
        where = " WHERE archived_at IS NULL" if "archived_at" in cols else ""
        order = " ORDER BY updated_at DESC" if "updated_at" in cols else \
            (" ORDER BY created_at DESC" if "created_at" in cols else "")
        q = f"SELECT {', '.join(sel)} FROM sessions{where}{order} LIMIT ?"
        for row in con.execute(q, (limit,)):
            r = dict(zip(sel, row))
            epoch = (_epoch_from_ts(r.get("updated_at"), utc=True)
                     or _epoch_from_ts(r.get("created_at"), utc=True))
            title = (r.get("name") or r.get("description") or "").strip()
            out.append((r["id"], epoch, r.get("working_dir") or "?",
                        title or "(untitled)"))
    except Exception as e:
        print(f"warn: goose list: {e}", file=sys.stderr)
    finally:
        con.close()
    return out


def _goose_jsonl_sessions(exclude_ids):
    """Legacy pre-1.10 *.jsonl files: line 1 is a metadata header, the rest
    are message objects {role, content:[...]}."""
    d = _goose_dir()
    out = []
    if not d:
        return out
    try:
        names = [f for f in os.listdir(d) if f.endswith(".jsonl")]
    except OSError:
        return out
    for fn in names:
        sid = fn[:-len(".jsonl")]
        if sid in exclude_ids:
            continue
        p = os.path.join(d, fn)
        try:
            with open(p, errors="replace", encoding="utf-8") as fh:
                head = json.loads(fh.readline() or "{}")
            epoch = (_epoch_from_ts(head.get("updated_at"), utc=True)
                     or _epoch_from_ts(head.get("created_at"), utc=True)
                     or int(os.path.getmtime(p)))
            title = (head.get("description") or head.get("name") or "").strip()
            out.append((sid, epoch, head.get("working_dir") or "?",
                        title or "(untitled)"))
        except Exception:
            continue
    return out


def list_goose(limit=DEFAULT_LIMIT, no_cache=False):
    rows = _goose_db_sessions(limit)
    ids = {r[0] for r in rows}
    rows += [r for r in _goose_jsonl_sessions(ids)]
    rows.sort(key=lambda r: r[1], reverse=True)
    return [{"agent": "goose", "id": sid, "epoch": epoch, "cwd": cwd,
             "title": title} for sid, epoch, cwd, title in rows[:limit]]


def _goose_db_turns(sid):
    con = _goose_db()
    if con is None:
        return None
    try:
        cols = _table_cols(con, "messages")
        ccol = "content_json" if "content_json" in cols else \
            ("content" if "content" in cols else None)
        if "session_id" not in cols or "role" not in cols or not ccol:
            return []
        rows = con.execute(
            f"SELECT role, {ccol} FROM messages WHERE session_id=?"
            " ORDER BY rowid", (sid,)).fetchall()
        return [(role, _goose_msg_text(c)) for role, c in rows
                if role in ("user", "assistant")]
    except Exception as e:
        print(f"warn: goose messages: {e}", file=sys.stderr)
        return []
    finally:
        con.close()


def _goose_jsonl_turns(sid):
    d = _goose_dir()
    if not d:
        return None
    p = os.path.join(d, f"{sid}.jsonl")
    if not os.path.exists(p):
        return None
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("role") in ("user", "assistant"):
                    turns.append((o["role"], _text_blocks(o.get("content"))))
    except OSError:
        pass
    return turns


def preview_goose(sid, n=None, color=None):
    n = _preview_lines("goose", n)
    turns = _goose_db_turns(sid)
    if not turns:
        turns = _goose_jsonl_turns(sid)
    if turns is None:
        return f"goose session not found: {sid}"
    resume = f"resume: goose session --resume --session-id {sid}"
    return render_preview("goose", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


# ---------------- omp (oh-my-pi) ----------------
# Sessions: ~/.omp/agent/sessions/<encoded-cwd>/<ts>_<sid>.jsonl
# Current files start with a fixed-width 256-byte type:"title" slot line,
# then a type:"session" header, then append-only entries.
def _omp_root():
    return os.path.join(HOME, ".omp", "agent", "sessions")


def _omp_files():
    root = _omp_root()
    out = []
    if not os.path.isdir(root):
        return out
    for bucket in os.listdir(root):
        b = os.path.join(root, bucket)
        if not os.path.isdir(b):
            continue
        try:
            for fn in os.listdir(b):
                if fn.endswith(".jsonl"):
                    out.append(os.path.join(b, fn))
        except OSError:
            continue
    return out


def _omp_header(path):
    """(header dict, slot title). The header may be line 1 (legacy) or line 2
    (after the fixed-width title slot)."""
    try:
        with open(path, "rb") as fh:
            head = fh.read(8192)
    except OSError:
        return None, ""
    slot_title = ""
    for raw in head.split(b"\n")[:3]:
        try:
            o = json.loads(raw.decode("utf-8", "replace").strip() or "{}")
        except Exception:
            continue
        if not isinstance(o, dict):
            continue
        if o.get("type") == "title":
            slot_title = o.get("title") or ""
        elif o.get("type") == "session":
            return o, slot_title
    return None, slot_title


def _omp_sid(header, path):
    sid = (header or {}).get("id")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(path)[:-len(".jsonl")]


def _omp_file(sid):
    for p in _omp_files():
        if os.path.basename(p)[:-len(".jsonl")] == sid or \
                os.path.basename(p).endswith("_" + sid + ".jsonl"):
            return p
    for p in _omp_files():
        h, _ = _omp_header(p)
        if h and h.get("id") == sid:
            return p
    return None


def _omp_text(o):
    if o.get("type") != "message":
        return ""
    msg = o.get("message") if isinstance(o.get("message"), dict) else {}
    if msg.get("role") not in ("user", "assistant"):
        return ""
    return _text_blocks(msg.get("content"))


def _omp_first_user(path, limit_bytes=65536):
    try:
        with open(path, "rb") as fh:
            for line in fh.read(limit_bytes).split(b"\n"):
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("type") == "message":
                    t = _omp_text(o)
                    if t and o["message"].get("role") == "user":
                        return t
    except OSError:
        pass
    return ""


def _omp_row(path):
    """Build one omp list-row from a session file (cwd/title/epoch)."""
    h, slot_title = _omp_header(path)
    sid = _omp_sid(h, path)
    epoch = _epoch_from_ts((h or {}).get("timestamp"), utc=True)
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            return None
    title = ((h or {}).get("title") or slot_title or "").strip()
    if not title:
        title = clean_title(_omp_first_user(path)) or "(untitled)"
    return {"agent": "omp", "id": sid, "epoch": epoch,
            "cwd": (h or {}).get("cwd") or "?", "title": title}


def _lookup_omp(sid):
    p = _omp_file(sid)
    if not p:
        return None
    row = _omp_row(p)
    if row is None or row["id"] != sid:
        return None
    return row


def list_omp(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    for p in _omp_files():
        row = _omp_row(p)
        if row is None:
            continue
        out.append(row)
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_omp(sid, n=None, color=None):
    n = _preview_lines("omp", n)
    p = _omp_file(sid)
    if not p:
        return f"omp session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("type") == "message":
                    t = _omp_text(o)
                    if t:
                        turns.append((o["message"]["role"], t,
                                      o.get("timestamp")))
    except OSError:
        pass
    resume = f"resume: omp --resume {sid}"
    return render_preview("omp", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


# ---------------- vibe (mistral) ----------------
def _vibe_conf():
    root = os.path.join(HOME, ".vibe")
    save_dir = os.path.join(root, "logs", "session")
    prefix = "session"
    cfg_path = os.path.join(root, "config.toml")
    try:
        if os.path.exists(cfg_path):
            with open(cfg_path, encoding="utf-8") as fh:
                raw = _parse_toml(fh.read())
            sl = raw.get("session_logging")
            if isinstance(sl, dict):
                if isinstance(sl.get("save_dir"), str) and sl["save_dir"]:
                    save_dir = os.path.expanduser(sl["save_dir"])
                if isinstance(sl.get("session_prefix"), str) and sl["session_prefix"]:
                    prefix = sl["session_prefix"]
    except Exception:
        pass
    return save_dir, prefix


def _vibe_dirs():
    save_dir, prefix = _vibe_conf()
    out = []
    if not os.path.isdir(save_dir):
        return out
    try:
        for name in os.listdir(save_dir):
            d = os.path.join(save_dir, name)
            if not os.path.isdir(d) or not name.startswith(prefix + "_"):
                continue
            if os.path.exists(os.path.join(d, "messages.jsonl")):
                out.append(d)
    except OSError:
        pass
    uni = os.path.join(save_dir, "unified")
    try:
        for name in os.listdir(uni):
            d = os.path.join(uni, name)
            if os.path.isdir(d) and \
                    os.path.exists(os.path.join(d, "meta.json")):
                out.append(d)
    except OSError:
        pass
    return out


def _vibe_is_unified(d):
    return not os.path.exists(os.path.join(d, "messages.jsonl")) \
        and os.path.isdir(os.path.join(d, "journal"))


def _vibe_journal_files(d):
    try:
        return [os.path.join(d, "journal", n)
                for n in sorted(os.listdir(os.path.join(d, "journal")))
                if n.endswith(".jsonl")]
    except OSError:
        return []


def _vibe_journal_entries(d):
    """Yield unified-store journal append_entry entries (role user/assistant)
    in segment order. Each is a dict with role/content[].text/id."""
    for jf in _vibe_journal_files(d):
        try:
            with open(jf, "rb") as fh:
                for line in fh:
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    p = o.get("payload") if isinstance(o, dict) else None
                    if not isinstance(p, dict):
                        continue
                    for dl in p.get("delta") or []:
                        if not isinstance(dl, dict) or \
                                dl.get("op") != "append_entry":
                            continue
                        e = dl.get("entry")
                        if isinstance(e, dict) and \
                                e.get("role") in ("user", "assistant"):
                            yield e
        except OSError:
            continue


def _vibe_unified_turns(d):
    """Ordered (role, text) turns from journal entries, deduped by entry id
    (a streaming entry is re-emitted as it completes)."""
    turns = {}
    anon = 0
    for e in _vibe_journal_entries(d):
        t = _text_blocks(e.get("content"))
        if not t:
            continue
        eid = e.get("id")
        if not isinstance(eid, str) or not eid:
            anon += 1
            eid = f"\x00anon{anon}"
        turns[eid] = (e["role"], t)
    return list(turns.values())


def _vibe_meta(d):
    try:
        with open(os.path.join(d, "meta.json"), errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _vibe_sid(d, meta):
    sid = meta.get("session_id")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(d)


def _vibe_dir(sid):
    for d in _vibe_dirs():
        meta = _vibe_meta(d)
        if _vibe_sid(d, meta) == sid or os.path.basename(d) == sid \
                or os.path.basename(d).endswith("_" + sid):
            return d
    return None


def _vibe_text(o):
    if o.get("role") not in ("user", "assistant"):
        return ""
    return _text_blocks(o.get("content"))


def _vibe_first_user(d):
    if _vibe_is_unified(d):
        for e in _vibe_journal_entries(d):
            if e.get("role") != "user":
                continue
            t = _text_blocks(e.get("content"))
            if t:
                return t
        return ""
    try:
        with open(os.path.join(d, "messages.jsonl"), "rb") as fh:
            for line in fh.read(65536).split(b"\n"):
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("role") == "user":
                    t = _vibe_text(o)
                    if t:
                        return t
    except OSError:
        pass
    return ""


def _vibe_cwd(meta):
    env = meta.get("environment") if isinstance(meta.get("environment"), dict) else {}
    return env.get("working_directory") or meta.get("origin_directory") or "?"


def _vibe_row(d):
    """Build one vibe list-row from a session dir (cwd/title/epoch)."""
    meta = _vibe_meta(d)
    epoch = 0
    files = _vibe_journal_files(d) if _vibe_is_unified(d) \
        else [os.path.join(d, "messages.jsonl")]
    if files:
        try:
            epoch = int(os.path.getmtime(files[-1]))
        except OSError:
            pass
    if not epoch:
        epoch = _epoch_from_ts(
            meta.get("bumped_at") or meta.get("end_time")
            or meta.get("start_time") or meta.get("updated_at"), utc=True)
    title = (meta.get("title") or "").strip() or \
        clean_title(_vibe_first_user(d)) or "(untitled)"
    return {"agent": "vibe", "id": _vibe_sid(d, meta), "epoch": epoch,
            "cwd": _vibe_cwd(meta), "title": title}


def _lookup_vibe(sid):
    d = _vibe_dir(sid)
    if not d:
        return None
    row = _vibe_row(d)
    if row["id"] != sid:
        return None
    return row


def list_vibe(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    for d in _vibe_dirs():
        out.append(_vibe_row(d))
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_vibe(sid, n=None, color=None):
    n = _preview_lines("vibe", n)
    d = _vibe_dir(sid)
    if not d:
        return f"vibe session not found: {sid}"
    if _vibe_is_unified(d):
        turns = _vibe_unified_turns(d)
    else:
        turns = []
        try:
            with open(os.path.join(d, "messages.jsonl"),
                      errors="replace", encoding="utf-8") as fh:
                for line in fh:
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    if isinstance(o, dict):
                        t = _vibe_text(o)
                        if t:
                            turns.append((o["role"], t))
        except OSError:
            pass
    resume = f"resume: vibe --resume {sid}"
    return render_preview("vibe", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


# ---------------- hermes ----------------
def _hermes_db():
    root = os.environ.get("HERMES_HOME") or os.path.join(HOME, ".hermes")
    p = os.path.join(root, "state.db")
    if not os.path.exists(p):
        return None
    try:
        return sqlite3.connect(f"file:{p}?mode=ro", uri=True)
    except Exception as e:
        print(f"warn: hermes db: {e}", file=sys.stderr)
        return None


_HERMES_JSON_PREFIX = "\x00json:"


def _hermes_msg_text(content):
    if isinstance(content, str) and content.startswith(_HERMES_JSON_PREFIX):
        try:
            return _text_blocks(json.loads(content[len(_HERMES_JSON_PREFIX):]))
        except Exception:
            return content[len(_HERMES_JSON_PREFIX):]
    if isinstance(content, str):
        return content
    return _text_blocks(content)


def _hermes_first_user(con, sid):
    try:
        row = con.execute(
            "SELECT content FROM messages WHERE session_id=? AND role='user'"
            " ORDER BY rowid LIMIT 1", (sid,)).fetchone()
        if row:
            return clean_title(_hermes_msg_text(row[0]))
    except Exception:
        pass
    return ""


def _hermes_sessions():
    con = _hermes_db()
    if con is None:
        return None, []
    try:
        cols = _table_cols(con, "sessions")
        if "id" not in cols:
            return con, []
        sel = ["id"] + [c for c in ("title", "cwd", "source", "started_at",
                                    "updated_at", "ended_at") if c in cols]
        order = " ORDER BY started_at DESC" if "started_at" in cols else ""
        rows = con.execute(
            f"SELECT {', '.join(sel)} FROM sessions{order}",
            ).fetchall()
        return con, [dict(zip(sel, r)) for r in rows]
    except Exception as e:
        print(f"warn: hermes list: {e}", file=sys.stderr)
        return con, []


def _hermes_row(con, r):
    epoch = _epoch_from_ts(r.get("started_at")) or \
        _epoch_from_ts(r.get("updated_at"))
    title = (r.get("title") or "").strip()
    if not title:
        title = _hermes_first_user(con, r["id"]) or "(untitled)"
    return {"agent": "hermes", "id": r["id"], "epoch": epoch,
            "cwd": r.get("cwd") or "?", "title": title}


def _hermes_session(sid):
    """(connection, row-dict) for one id; (None, None) if absent."""
    con = _hermes_db()
    if con is None:
        return None, None
    try:
        cols = _table_cols(con, "sessions")
        if "id" not in cols:
            return con, None
        sel = ["id"] + [c for c in ("title", "cwd", "source", "started_at",
                                    "updated_at", "ended_at") if c in cols]
        row = con.execute(
            f"SELECT {', '.join(sel)} FROM sessions WHERE id=?", (sid,)
            ).fetchone()
        if row is None:
            return con, None
        return con, dict(zip(sel, row))
    except Exception as e:
        print(f"warn: hermes list: {e}", file=sys.stderr)
        return con, None


def _lookup_hermes(sid):
    con, r = _hermes_session(sid)
    if con is None or r is None:
        if con is not None:
            con.close()
        return None
    try:
        return _hermes_row(con, r)
    finally:
        con.close()


def list_hermes(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    con, rows = _hermes_sessions()
    if con is None:
        return out
    try:
        for r in rows[:limit]:
            out.append(_hermes_row(con, r))
    except Exception as e:
        print(f"warn: hermes list: {e}", file=sys.stderr)
    finally:
        con.close()
    return out


def _hermes_turns(sid):
    con = _hermes_db()
    if con is None:
        return None
    try:
        cols = _table_cols(con, "messages")
        if "session_id" not in cols or "role" not in cols or "content" not in cols:
            return []
        active = " AND active=1" if "active" in cols else ""
        order = " ORDER BY id" if "id" in cols else " ORDER BY rowid"
        rows = con.execute(
            f"SELECT role, content FROM messages WHERE session_id=?{active}{order}",
            (sid,)).fetchall()
        return [(role, _hermes_msg_text(c)) for role, c in rows
                if role in ("user", "assistant")]
    except Exception as e:
        print(f"warn: hermes messages: {e}", file=sys.stderr)
        return []
    finally:
        con.close()


def preview_hermes(sid, n=None, color=None):
    n = _preview_lines("hermes", n)
    turns = _hermes_turns(sid)
    if turns is None:
        return "hermes: state.db not found"
    resume = f"resume: hermes --resume {sid}"
    return render_preview("hermes", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


# ---------------- store info ----------------
def store_info_claude():
    root = os.path.join(HOME, ".claude", "projects")
    if not os.path.isdir(root):
        return {"ok": False}
    count, size = 0, 0
    with os.scandir(root) as it:
        for proj in it:
            if not proj.is_dir():
                continue
            try:
                with os.scandir(proj.path) as it2:
                    for f in it2:
                        if f.name.endswith(".jsonl"):
                            count += 1
                            try:
                                size += f.stat().st_size
                            except OSError:
                                pass
            except OSError:
                continue
    return {"ok": True, "count": count, "size": size}


def store_info_codex():
    root = os.path.join(HOME, ".codex", "sessions")
    if not os.path.isdir(root):
        return {"ok": False}
    count, size = 0, 0
    for dp, _, fns in os.walk(root):
        for fn in fns:
            if fn.endswith(".jsonl"):
                p = os.path.join(dp, fn)
                try:
                    count += 1
                    size += os.path.getsize(p)
                except OSError:
                    pass
    return {"ok": True, "count": count, "size": size}


def store_info_agy():
    root = os.path.join(AGY_HOME, "conversations")
    if not os.path.isdir(root):
        return {"ok": False}
    count, size = 0, 0
    with os.scandir(root) as it:
        for f in it:
            if f.name.endswith(".db"):
                try:
                    count += 1
                    size += f.stat().st_size
                except OSError:
                    pass
    return {"ok": True, "count": count, "size": size}


def store_info_opencode():
    p = os.path.join(HOME, ".local", "share", "opencode", "opencode.db")
    if not os.path.exists(p):
        return {"ok": False}
    size = 0
    for suffix in ("", "-wal", "-shm"):
        try:
            size += os.path.getsize(p + suffix)
        except OSError:
            pass
    count = "?"
    try:
        con = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        try:
            tables = {r[0] for r in con.execute(
                "SELECT name FROM sqlite_master WHERE type='table'")}
            if "session" in tables:
                count = con.execute("SELECT COUNT(*) FROM session").fetchone()[0]
            elif "session_v2" in tables:
                count = con.execute(
                    "SELECT COUNT(*) FROM session_v2").fetchone()[0]
        finally:
            con.close()
    except Exception as e:
        print(f"warn: opencode: {e}", file=sys.stderr)
    return {"ok": True, "count": count, "size": size}


def store_info_devin():
    p = os.path.join(_devin_cli_dir(), "sessions.db")
    if not os.path.exists(p):
        return {"ok": False}
    size = os.path.getsize(p)
    count = "?"
    try:
        con = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        try:
            count = con.execute(
                "SELECT COUNT(*) FROM sessions WHERE hidden=0").fetchone()[0]
        finally:
            con.close()
    except Exception as e:
        print(f"warn: devin: {e}", file=sys.stderr)
    return {"ok": True, "count": count, "size": size}


def store_info_aider():
    files = list(_aider_scan())
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


def store_info_goose():
    d = _goose_dir()
    if not d:
        return {"ok": False}
    count, size = 0, 0
    dbp = os.path.join(d, "sessions.db")
    if os.path.exists(dbp):
        for suffix in ("", "-wal", "-shm"):
            try:
                size += os.path.getsize(dbp + suffix)
            except OSError:
                pass
        con = _goose_db()
        if con is not None:
            try:
                count += con.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
            except Exception:
                pass
            finally:
                con.close()
    try:
        for fn in os.listdir(d):
            if fn.endswith(".jsonl"):
                count += 1
                try:
                    size += os.path.getsize(os.path.join(d, fn))
                except OSError:
                    pass
    except OSError:
        pass
    if count == 0 and size == 0:
        return {"ok": False}
    return {"ok": True, "count": count, "size": size}


def store_info_omp():
    files = _omp_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


def store_info_vibe():
    dirs = _vibe_dirs()
    if not dirs:
        return {"ok": False}
    size = 0
    for d in dirs:
        for dp, _dns, fns in os.walk(d):
            for fn in fns:
                try:
                    size += os.path.getsize(os.path.join(dp, fn))
                except OSError:
                    pass
    return {"ok": True, "count": len(dirs), "size": size}


def store_info_hermes():
    con = _hermes_db()
    if con is None:
        return {"ok": False}
    count = "?"
    try:
        count = con.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
    except Exception as e:
        print(f"warn: hermes: {e}", file=sys.stderr)
    finally:
        con.close()
    root = os.environ.get("HERMES_HOME") or os.path.join(HOME, ".hermes")
    p = os.path.join(root, "state.db")
    size = 0
    for suffix in ("", "-wal", "-shm"):
        try:
            size += os.path.getsize(p + suffix)
        except OSError:
            pass
    return {"ok": True, "count": count, "size": size}


# ---------------- pi ----------------
def _pi_sessions_root():
    return os.path.join(HOME, ".pi", "agent", "sessions")


def _pi_session_files():
    root = _pi_sessions_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for name in os.listdir(root):
            d = os.path.join(root, name)
            if not os.path.isdir(d):
                continue
            for fn in sorted(os.listdir(d)):
                if fn.endswith(".jsonl"):
                    out.append(os.path.join(d, fn))
    except OSError:
        pass
    return out


def _pi_meta(path):
    """First-line session metadata (id / timestamp / cwd)."""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.loads(fh.readline())
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _pi_text(o):
    if o.get("type") != "message":
        return ""
    msg = o.get("message")
    if not isinstance(msg, dict) or \
            msg.get("role") not in ("user", "assistant"):
        return ""
    return _text_blocks(msg.get("content"))


def _pi_first_user(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict) or \
                        o.get("type") != "message":
                    continue
                msg = o.get("message")
                if isinstance(msg, dict) and msg.get("role") == "user":
                    t = _text_blocks(msg.get("content"))
                    if t:
                        return t
    except OSError:
        pass
    return ""


def _pi_sid(meta, path):
    sid = meta.get("id")
    if isinstance(sid, str) and sid:
        return sid
    # fallback: <timestamp>_<uuid>.jsonl
    return os.path.basename(path)[:-len(".jsonl")].rsplit("_", 1)[-1]


def _pi_row(path):
    meta = _pi_meta(path)
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        epoch = _epoch_from_ts(meta.get("timestamp"), utc=True)
    title = clean_title(_pi_first_user(path)) or "(untitled)"
    return {"agent": "pi", "id": _pi_sid(meta, path), "epoch": epoch,
            "cwd": meta.get("cwd") or "?", "title": title}


def _pi_file(sid):
    suffix = "_" + sid + ".jsonl"
    for p in _pi_session_files():
        meta = _pi_meta(p)
        if meta.get("id") == sid or \
                os.path.basename(p).endswith(suffix):
            return p
    return None


def _lookup_pi(sid):
    p = _pi_file(sid)
    if not p:
        return None
    row = _pi_row(p)
    if row["id"] != sid:
        return None
    return row


def list_pi(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_pi_row(p) for p in _pi_session_files()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_pi(sid, n=None, color=None):
    n = _preview_lines("pi", n)
    p = _pi_file(sid)
    if not p:
        return f"pi session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _pi_text(o)
                    if t:
                        turns.append((o["message"]["role"], t))
    except OSError:
        pass
    resume = f"resume: pi --session {sid}"
    return render_preview("pi", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_pi():
    files = _pi_session_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- gemini ----------------
def _gemini_tmp():
    return os.path.join(HOME, ".gemini", "tmp")


def _gemini_session_files():
    """~/.gemini/tmp/<sha256-of-cwd>/chats/session-*.json"""
    root = _gemini_tmp()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for h in os.listdir(root):
            cd = os.path.join(root, h, "chats")
            if not os.path.isdir(cd):
                continue
            for fn in sorted(os.listdir(cd)):
                if fn.startswith("session-") and fn.endswith(".json"):
                    out.append(os.path.join(cd, fn))
    except OSError:
        pass
    return out


_GEMINI_PRUNE_DIRS = {".git", "node_modules", "__pycache__", ".venv",
                      "venv", ".tox", ".mypy_cache"}


def _gemini_cwd_candidates():
    """Dirs a gemini session plausibly ran in: HOME, cwd, HOME's children
    and the whole ghq tree (bounded depth, heavy dirs pruned)."""
    cands = [HOME, os.getcwd()]
    ghq = os.path.join(HOME, "ghq")
    for root, maxd in ((HOME, 1), (ghq, 6)):
        if not os.path.isdir(root):
            continue
        base = root.rstrip(os.sep).count(os.sep)
        for dp, dns, _fns in os.walk(root):
            cands.append(dp)
            if dp.rstrip(os.sep).count(os.sep) - base >= maxd:
                dns[:] = []
            else:
                dns[:] = [d for d in dns if d not in _GEMINI_PRUNE_DIRS]
    return cands


def _gemini_resolve_cwds(hashes):
    """{projectHash: dir} — gemini names the project dir sha256(cwd), so the
    only way back to the path is hashing candidates until they match."""
    need = set(hashes)
    out = {}
    for p in _gemini_cwd_candidates():
        h = hashlib.sha256(p.encode()).hexdigest()
        if h in need:
            out[h] = p
            need.discard(h)
            if not need:
                break
    return out


def _gemini_msg_text(m):
    if not isinstance(m, dict):
        return ""
    c = m.get("content")
    return c if isinstance(c, str) else _text_blocks(c)


def _gemini_row(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            d = json.load(fh)
    except Exception:
        return None
    if not isinstance(d, dict):
        return None
    sid = d.get("sessionId")
    if not isinstance(sid, str) or not sid:
        sid = os.path.basename(path)[len("session-"):-len(".json")]
    epoch = _epoch_from_ts(d.get("lastUpdated"), utc=True)
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            epoch = 0
    title = "(untitled)"
    for m in d.get("messages") or []:
        if isinstance(m, dict) and m.get("type") == "user":
            t = _gemini_msg_text(m)
            if t:
                title = clean_title(t) or title
                break
    h = d.get("projectHash")
    if not isinstance(h, str) or not h:
        h = os.path.basename(os.path.dirname(os.path.dirname(path)))
    return {"agent": "gemini", "id": sid, "epoch": epoch,
            "cwd": "?", "title": title, "_hash": h}


def _gemini_file(sid):
    """Path of the newest file for sid — gemini keeps saving a session to
    new session-*.json files as it grows, so several files share one
    sessionId and only the latest should be read."""
    files = _gemini_session_files()
    cands = [p for p in files if sid in os.path.basename(p)]
    if not cands:
        for p in files:
            try:
                with open(p, errors="replace", encoding="utf-8") as fh:
                    d = json.load(fh)
                if isinstance(d, dict) and \
                        str(d.get("sessionId", "")).startswith(sid):
                    cands.append(p)
            except Exception:
                continue
    if not cands:
        return None
    def _mt(p):
        try:
            return os.path.getmtime(p)
        except OSError:
            return 0
    return max(cands, key=_mt)


def _lookup_gemini(sid):
    p = _gemini_file(sid)
    if not p:
        return None
    r = _gemini_row(p)
    if not r:
        return None
    h = r.pop("_hash")
    r["cwd"] = _gemini_resolve_cwds({h}).get(h, "?")
    return r


def list_gemini(limit=DEFAULT_LIMIT, no_cache=False):
    rows = {}
    for p in _gemini_session_files():
        r = _gemini_row(p)
        if not r:
            continue
        prev = rows.get(r["id"])
        if prev is None or r["epoch"] > prev["epoch"]:
            rows[r["id"]] = r
    rows = list(rows.values())
    m = _gemini_resolve_cwds({r["_hash"] for r in rows})
    for r in rows:
        r["cwd"] = m.get(r.pop("_hash"), "?")
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_gemini(sid, n=None, color=None):
    n = _preview_lines("gemini", n)
    p = _gemini_file(sid)
    if not p:
        return f"gemini session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            d = json.load(fh)
        for m in d.get("messages") or []:
            if not isinstance(m, dict):
                continue
            t = m.get("type")
            if t not in ("user", "gemini"):
                continue
            txt = _gemini_msg_text(m)
            if txt:
                turns.append(("user" if t == "user" else "assistant", txt))
    except Exception:
        pass
    resume = f"resume: gemini --resume {sid}"
    return render_preview("gemini", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_gemini():
    files = _gemini_session_files()
    if not files:
        return {"ok": False}
    ids, size = set(), 0
    for p in files:
        try:
            size += os.path.getsize(p)
            with open(p, errors="replace", encoding="utf-8") as fh:
                d = json.load(fh)
            ids.add(d.get("sessionId") if isinstance(d, dict)
                    and d.get("sessionId") else p)
        except Exception:
            ids.add(p)
    return {"ok": True, "count": len(ids), "size": size}


# ---------------- cmdc (command-code) ----------------
_CMDC_SESSION_RE = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-"
    r"[0-9a-f]{12}\.jsonl$", re.IGNORECASE)


def _cmdc_root():
    return os.path.join(HOME, ".commandcode", "projects")


def _cmdc_session_files():
    """projects/<sanitized-cwd>/<uuid>.jsonl — checkpoints/meta aux files
    are filtered out by the uuid filename regex."""
    root = _cmdc_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for name in os.listdir(root):
            d = os.path.join(root, name)
            if not os.path.isdir(d):
                continue
            for fn in sorted(os.listdir(d)):
                if _CMDC_SESSION_RE.match(fn):
                    out.append(os.path.join(d, fn))
    except OSError:
        pass
    return out


def _cmdc_meta(path):
    """First-line session metadata (id / timestamp / cwd)."""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.loads(fh.readline())
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _cmdc_text(o):
    if o.get("type") != "message":
        return ""
    msg = o.get("message")
    if not isinstance(msg, dict) or \
            msg.get("role") not in ("user", "assistant"):
        return ""
    return _text_blocks(msg.get("content"))


def _cmdc_first_user(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict) or \
                        o.get("type") != "message":
                    continue
                msg = o.get("message")
                if isinstance(msg, dict) and msg.get("role") == "user":
                    t = _text_blocks(msg.get("content"))
                    if t:
                        return t
    except OSError:
        pass
    return ""


def _cmdc_sid(meta, path):
    sid = meta.get("id")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(path)[:-len(".jsonl")]


def _cmdc_row(path):
    meta = _cmdc_meta(path)
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        epoch = _epoch_from_ts(meta.get("timestamp"), utc=True)
    title = clean_title(_cmdc_first_user(path)) or "(untitled)"
    return {"agent": "cmdc", "id": _cmdc_sid(meta, path), "epoch": epoch,
            "cwd": meta.get("cwd") or "?", "title": title}


def _cmdc_file(sid):
    """Unique-prefix aware: `cmdc --session` itself accepts a unique id
    prefix, so axs preview/grep/resume do too."""
    files = _cmdc_session_files()
    for p in files:
        if os.path.basename(p).startswith(sid):
            return p
    for p in files:
        if str(_cmdc_meta(p).get("id", "")).startswith(sid):
            return p
    return None


def _lookup_cmdc(sid):
    p = _cmdc_file(sid)
    if not p:
        return None
    row = _cmdc_row(p)
    return row


def list_cmdc(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_cmdc_row(p) for p in _cmdc_session_files()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_cmdc(sid, n=None, color=None):
    n = _preview_lines("cmdc", n)
    p = _cmdc_file(sid)
    if not p:
        return f"cmdc session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _cmdc_text(o)
                    if t:
                        turns.append((o["message"]["role"], t))
    except OSError:
        pass
    resume = f"resume: cmdc --session {sid}"
    return render_preview("cmdc", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_cmdc():
    files = _cmdc_session_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- qwen ----------------
def _qwen_root():
    return os.path.join(HOME, ".qwen", "projects")


def _qwen_session_files():
    """projects/<sanitized-cwd>/chats/<uuid>.jsonl"""
    root = _qwen_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for proj in os.listdir(root):
            chats = os.path.join(root, proj, "chats")
            if not os.path.isdir(chats):
                continue
            for fn in sorted(os.listdir(chats)):
                if fn.endswith(".jsonl"):
                    out.append(os.path.join(chats, fn))
    except OSError:
        pass
    return out


def _qwen_meta(path):
    """First-line user record carries sessionId / timestamp / cwd."""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("sessionId"):
                    return o
    except OSError:
        pass
    return {}


def _qwen_text(o):
    if o.get("type") not in ("user", "assistant"):
        return ""
    msg = o.get("message")
    if not isinstance(msg, dict):
        return ""
    return "\n".join(p.get("text", "") for p in msg.get("parts") or []
                     if isinstance(p, dict) and p.get("text"))


def _qwen_role(o):
    return "user" if o.get("type") == "user" else "assistant"


def _qwen_first_user(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict) or o.get("type") != "user":
                    continue
                t = _qwen_text(o)
                if t:
                    return t
    except OSError:
        pass
    return ""


def _qwen_sid(meta, path):
    sid = meta.get("sessionId")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(path)[:-len(".jsonl")]


def _qwen_row(path):
    meta = _qwen_meta(path)
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        epoch = _epoch_from_ts(meta.get("timestamp"), utc=True)
    title = clean_title(_qwen_first_user(path)) or "(untitled)"
    return {"agent": "qwen", "id": _qwen_sid(meta, path), "epoch": epoch,
            "cwd": meta.get("cwd") or "?", "title": title}


def _qwen_file(sid):
    for p in _qwen_session_files():
        if os.path.basename(p)[:-len(".jsonl")].startswith(sid):
            return p
    for p in _qwen_session_files():
        if str(_qwen_meta(p).get("sessionId", "")).startswith(sid):
            return p
    return None


def _lookup_qwen(sid):
    p = _qwen_file(sid)
    return _qwen_row(p) if p else None


def list_qwen(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_qwen_row(p) for p in _qwen_session_files()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_qwen(sid, n=None, color=None):
    n = _preview_lines("qwen", n)
    p = _qwen_file(sid)
    if not p:
        return f"qwen session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _qwen_text(o)
                    if t:
                        turns.append((_qwen_role(o), t))
    except OSError:
        pass
    resume = f"resume: qwen --resume {sid}"
    return render_preview("qwen", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_qwen():
    files = _qwen_session_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- droid ----------------
_DROID_SESSION_RE = re.compile(r"^[0-9a-zA-Z-]+\.jsonl$")


def _droid_root():
    return os.path.join(HOME, ".factory", "sessions")


def _droid_session_files():
    """sessions/<sanitized-cwd>/<uuid>.jsonl — .settings.json and
    .settings.json.bak aux files are excluded by the filename check."""
    root = _droid_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for name in os.listdir(root):
            d = os.path.join(root, name)
            if not os.path.isdir(d):
                continue
            for fn in sorted(os.listdir(d)):
                if fn.endswith(".jsonl"):
                    out.append(os.path.join(d, fn))
    except OSError:
        pass
    return out


def _droid_meta(path):
    """First-line session_start record (id / title / cwd)."""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.loads(fh.readline())
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _strip_reminder(t):
    """Drop <system-reminder>...</system-reminder> blocks from display text."""
    t = re.sub(r"<system-reminder>.*?</system-reminder>", " ", t,
               flags=re.S)
    return t.strip()


def _droid_text(o):
    if o.get("type") != "message":
        return ""
    msg = o.get("message")
    if not isinstance(msg, dict) or \
            msg.get("role") not in ("user", "assistant"):
        return ""
    texts = []
    for b in msg.get("content") or []:
        if isinstance(b, dict) and b.get("type") == "text":
            texts.append(_strip_reminder(b.get("text", "")))
        elif isinstance(b, str):
            texts.append(_strip_reminder(b))
    return "\n".join(t for t in texts if t)


def _droid_first_user(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict) or o.get("type") != "message":
                    continue
                msg = o.get("message")
                if isinstance(msg, dict) and msg.get("role") == "user":
                    t = _droid_text(o)
                    if t:
                        return t
    except OSError:
        pass
    return ""


def _droid_sid(meta, path):
    sid = meta.get("id")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(path)[:-len(".jsonl")]


def _droid_row(path):
    meta = _droid_meta(path)
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        epoch = _epoch_from_ts(meta.get("createdAt"), utc=True)
    title = meta.get("title") or clean_title(_droid_first_user(path)) \
        or "(untitled)"
    return {"agent": "droid", "id": _droid_sid(meta, path),
            "epoch": epoch,
            "cwd": meta.get("cwd") or "?", "title": title}


def _droid_file(sid):
    for p in _droid_session_files():
        if os.path.basename(p).startswith(sid):
            return p
    for p in _droid_session_files():
        if str(_droid_meta(p).get("id", "")).startswith(sid):
            return p
    return None


def _lookup_droid(sid):
    p = _droid_file(sid)
    return _droid_row(p) if p else None


def list_droid(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_droid_row(p) for p in _droid_session_files()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_droid(sid, n=None, color=None):
    n = _preview_lines("droid", n)
    p = _droid_file(sid)
    if not p:
        return f"droid session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _droid_text(o)
                    if t:
                        turns.append((o["message"]["role"], t))
    except OSError:
        pass
    resume = f"resume: droid resume {sid}"
    return render_preview("droid", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_droid():
    files = _droid_session_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- grok ----------------
def _grok_root():
    return os.path.join(HOME, ".grok", "sessions")


def _grok_session_dirs():
    """sessions/<URL-encoded-cwd>/<session-id>/ — each dir holds
    summary.json + chat_history.jsonl."""
    root = _grok_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for enc in os.listdir(root):
            proj = os.path.join(root, enc)
            if not os.path.isdir(proj):
                continue
            for sid in sorted(os.listdir(proj)):
                d = os.path.join(proj, sid)
                if os.path.isdir(d) and (
                        os.path.exists(
                            os.path.join(d, "summary.json")) or
                        os.path.exists(
                            os.path.join(d, "chat_history.jsonl"))):
                    out.append(d)
    except OSError:
        pass
    return out


def _grok_meta(d):
    try:
        with open(os.path.join(d, "summary.json"),
                  errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _grok_sid(meta, d):
    info = meta.get("info")
    if isinstance(info, dict) and info.get("id"):
        return str(info["id"])
    return os.path.basename(d)


def _grok_cwd(meta, d):
    info = meta.get("info")
    if isinstance(info, dict) and info.get("cwd"):
        return str(info["cwd"])
    try:
        from urllib.parse import unquote
        return unquote(os.path.basename(os.path.dirname(d)))
    except Exception:
        return "?"


_GROK_QUERY_RE = re.compile(r"<user_query>\s*(.*?)\s*</user_query>", re.S)


def _grok_text(o):
    """user turns: only <user_query> payloads count (env dumps and
    reminders are harness noise); assistant/system handled plainly."""
    t = o.get("type")
    if t not in ("user", "assistant"):
        return ""
    if t == "user":
        texts = []
        content = o.get("content")
        blocks = content if isinstance(content, list) else \
            [{"type": "text", "text": content}]
        for b in blocks:
            if not isinstance(b, dict) or b.get("type") != "text":
                continue
            txt = b.get("text") or ""
            m = _GROK_QUERY_RE.search(txt)
            if m:
                texts.append(m.group(1))
        return "\n".join(texts)
    return _text_blocks(o.get("content"))


def _grok_transcript(d):
    return os.path.join(d, "chat_history.jsonl")


def _grok_first_user(d):
    p = _grok_transcript(d)
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("type") == "user":
                    t = _grok_text(o)
                    if t:
                        return t
    except OSError:
        pass
    return ""


def _grok_row(d):
    meta = _grok_meta(d)
    try:
        epoch = int(os.path.getmtime(d))
    except OSError:
        epoch = _epoch_from_ts(meta.get("updated_at"), utc=True)
    title = meta.get("generated_title") or meta.get("session_summary") \
        or clean_title(_grok_first_user(d)) or "(untitled)"
    return {"agent": "grok", "id": _grok_sid(meta, d), "epoch": epoch,
            "cwd": _grok_cwd(meta, d), "title": title}


def _grok_dir(sid):
    for d in _grok_session_dirs():
        if os.path.basename(d).startswith(sid) or \
                _grok_sid(_grok_meta(d), d).startswith(sid):
            return d
    return None


def _lookup_grok(sid):
    d = _grok_dir(sid)
    return _grok_row(d) if d else None


def list_grok(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_grok_row(d) for d in _grok_session_dirs()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_grok(sid, n=None, color=None):
    n = _preview_lines("grok", n)
    d = _grok_dir(sid)
    if not d:
        return f"grok session not found: {sid}"
    turns = []
    try:
        with open(_grok_transcript(d), errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _grok_text(o)
                    if t:
                        turns.append((o.get("type"), t))
    except OSError:
        pass
    resume = f"resume: grok --resume {sid}"
    return render_preview("grok", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_grok():
    dirs = _grok_session_dirs()
    if not dirs:
        return {"ok": False}
    size = 0
    for d in dirs:
        for fn in os.listdir(d):
            try:
                size += os.path.getsize(os.path.join(d, fn))
            except OSError:
                pass
    return {"ok": True, "count": len(dirs), "size": size}


# ---------------- kimi ----------------
def _kimi_root():
    return os.path.join(HOME, ".kimi-code", "sessions")


def _kimi_session_dirs():
    """sessions/wd_<name>_<hash>/session_<uuid>/ — each dir holds
    state.json + agents/main/wire.jsonl."""
    root = _kimi_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for wd in os.listdir(root):
            wdir = os.path.join(root, wd)
            if not wd.startswith("wd_") or not os.path.isdir(wdir):
                continue
            for s in sorted(os.listdir(wdir)):
                d = os.path.join(wdir, s)
                if os.path.isdir(d) and \
                        os.path.exists(os.path.join(d, "state.json")):
                    out.append(d)
    except OSError:
        pass
    return out


def _kimi_state(d):
    try:
        with open(os.path.join(d, "state.json"),
                  errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _kimi_sid(state, d):
    sid = state.get("id")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(d)


def _kimi_wire(d):
    return os.path.join(d, "agents", "main", "wire.jsonl")


def _kimi_text(o):
    """Only agent.message.appended records carry conversation turns;
    origin.kind == 'user' marks real prompts (injection = noise)."""
    if o.get("type") != "agent.message.appended":
        return "", None
    env = o.get("message")
    if not isinstance(env, dict):
        return "", None
    msg = env.get("message")
    meta = env.get("meta") if isinstance(env.get("meta"), dict) else {}
    if not isinstance(msg, dict):
        return "", None
    role = msg.get("role")
    origin = meta.get("origin") if isinstance(meta.get("origin"),
                                              dict) else {}
    if role == "user" and origin.get("kind") not in (None, "user"):
        return "", None
    if role not in ("user", "assistant"):
        return "", None
    return _text_blocks(msg.get("content")), role


def _kimi_first_user(d):
    try:
        with open(_kimi_wire(d), errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict):
                    continue
                t, role = _kimi_text(o)
                if role == "user" and t:
                    return t
    except OSError:
        pass
    return ""


def _kimi_row(d):
    state = _kimi_state(d)
    epoch = int((state.get("updatedAt") or state.get("createdAt") or 0)
                / 1000)
    if not epoch:
        try:
            epoch = int(os.path.getmtime(d))
        except OSError:
            epoch = 0
    title = clean_title(_kimi_first_user(d)) or "(untitled)"
    return {"agent": "kimi", "id": _kimi_sid(state, d), "epoch": epoch,
            "cwd": state.get("cwd") or "?", "title": title}


def _kimi_dir(sid):
    for d in _kimi_session_dirs():
        if os.path.basename(d).startswith(sid) or \
                _kimi_sid(_kimi_state(d), d).startswith(sid):
            return d
    return None


def _lookup_kimi(sid):
    d = _kimi_dir(sid)
    return _kimi_row(d) if d else None


def list_kimi(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_kimi_row(d) for d in _kimi_session_dirs()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_kimi(sid, n=None, color=None):
    n = _preview_lines("kimi", n)
    d = _kimi_dir(sid)
    if not d:
        return f"kimi session not found: {sid}"
    turns = []
    try:
        with open(_kimi_wire(d), errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t, role = _kimi_text(o)
                    if t and role:
                        turns.append((role, t))
    except OSError:
        pass
    resume = f"resume: kimi --session {sid}"
    return render_preview("kimi", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_kimi():
    dirs = _kimi_session_dirs()
    if not dirs:
        return {"ok": False}
    size = 0
    for d in dirs:
        for w in os.walk(d):
            for fn in w[2]:
                try:
                    size += os.path.getsize(os.path.join(w[0], fn))
                except OSError:
                    pass
    return {"ok": True, "count": len(dirs), "size": size}


# ---------------- copilot ----------------
def _copilot_root():
    return os.path.join(HOME, ".copilot", "session-state")


def _copilot_events():
    """session-state/<uuid>/events.jsonl"""
    root = _copilot_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for sid in sorted(os.listdir(root)):
            p = os.path.join(root, sid, "events.jsonl")
            if os.path.exists(p):
                out.append(p)
    except OSError:
        pass
    return out


def _copilot_meta(path):
    """First-line session.start record (sessionId / startTime / cwd)."""
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.loads(fh.readline())
        if isinstance(o, dict) and o.get("type") == "session.start":
            d = o.get("data") or {}
            if isinstance(d, dict):
                return d
    except Exception:
        pass
    return {}


def _copilot_text(o):
    if o.get("type") not in ("user.message", "assistant.message"):
        return ""
    d = o.get("data")
    if not isinstance(d, dict):
        return ""
    c = d.get("content")
    if isinstance(c, str):
        return c
    return _text_blocks(c)


def _copilot_role(o):
    return "user" if o.get("type") == "user.message" else "assistant"


def _copilot_first_user(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict) or \
                        o.get("type") != "user.message":
                    continue
                t = _copilot_text(o)
                if t:
                    return t
    except OSError:
        pass
    return ""


def _copilot_sid(meta, path):
    sid = meta.get("sessionId")
    if isinstance(sid, str) and sid:
        return sid
    return os.path.basename(os.path.dirname(path))


def _copilot_row(path):
    meta = _copilot_meta(path)
    try:
        epoch = int(os.path.getmtime(path))
    except OSError:
        epoch = _epoch_from_ts(meta.get("startTime"), utc=True)
    title = clean_title(_copilot_first_user(path)) or "(untitled)"
    ctx = meta.get("context") if isinstance(meta.get("context"),
                                            dict) else {}
    return {"agent": "copilot", "id": _copilot_sid(meta, path),
            "epoch": epoch,
            "cwd": ctx.get("cwd") or "?", "title": title}


def _copilot_file(sid):
    for p in _copilot_events():
        if os.path.basename(os.path.dirname(p)).startswith(sid):
            return p
    for p in _copilot_events():
        if str(_copilot_meta(p).get("sessionId", "")).startswith(sid):
            return p
    return None


def _lookup_copilot(sid):
    p = _copilot_file(sid)
    return _copilot_row(p) if p else None


def list_copilot(limit=DEFAULT_LIMIT, no_cache=False):
    out = [_copilot_row(p) for p in _copilot_events()]
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def preview_copilot(sid, n=None, color=None):
    n = _preview_lines("copilot", n)
    p = _copilot_file(sid)
    if not p:
        return f"copilot session not found: {sid}"
    turns = []
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t = _copilot_text(o)
                    if t:
                        turns.append((_copilot_role(o), t))
    except OSError:
        pass
    resume = f"resume: copilot --resume {sid}"
    return render_preview("copilot", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_copilot():
    files = _copilot_events()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- cline ----------------
def _cline_db():
    p = os.path.join(HOME, ".cline", "data", "db", "sessions.db")
    if not os.path.exists(p):
        return None
    return sqlite3.connect(f"file:{p}?mode=ro", uri=True)


def _cline_sessions():
    """rows of (session_id, cwd, prompt, updated_at) from the sessions table."""
    con = _cline_db()
    if con is None:
        return []
    try:
        return con.execute(
            "SELECT session_id, cwd, prompt, updated_at FROM sessions "
            "ORDER BY updated_at DESC").fetchall()
    except sqlite3.Error:
        return []
    finally:
        con.close()


def _cline_messages(sid):
    p = os.path.join(HOME, ".cline", "data", "sessions", sid,
                     sid + ".messages.json")
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            d = json.load(fh)
    except Exception:
        return []
    return d.get("messages") or [] if isinstance(d, dict) else []


def _cline_text(o):
    role = o.get("role")
    if role not in ("user", "assistant"):
        return ""
    texts = []
    for b in o.get("content") or []:
        if not isinstance(b, dict) or b.get("type") != "text":
            continue
        t = b.get("text") or ""
        if t.lstrip().startswith("[SYSTEM]"):
            continue
        t = re.sub(r"</?user_input[^>]*>", " ", t)
        t = _strip_reminder(t)
        if t:
            texts.append(t)
    return "\n".join(texts)


def _cline_row(sid, cwd, prompt, updated):
    epoch = _epoch_from_ts(updated, utc=True) or 0
    title = clean_title(prompt or "") or "(untitled)"
    return {"agent": "cline", "id": sid, "epoch": epoch,
            "cwd": cwd or "?", "title": title}


def _cline_file(sid):
    for r in _cline_sessions():
        if r[0] == sid or r[0].startswith(sid):
            return r[0]
    return None


def _lookup_cline(sid):
    for r in _cline_sessions():
        if r[0] == sid or r[0].startswith(sid):
            return _cline_row(*r)
    return None


def list_cline(limit=DEFAULT_LIMIT, no_cache=False):
    return [_cline_row(*r) for r in _cline_sessions()[:limit]]


def preview_cline(sid, n=None, color=None):
    n = _preview_lines("cline", n)
    real = _cline_file(sid)
    if not real:
        return f"cline session not found: {sid}"
    turns = []
    for o in _cline_messages(real):
        if isinstance(o, dict):
            t = _cline_text(o)
            if t:
                turns.append((o.get("role"), t))
    resume = f"resume: cline --id {real}"
    return render_preview("cline", real, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_cline():
    rows = _cline_sessions()
    if not rows:
        return {"ok": False}
    size = 0
    base = os.path.join(HOME, ".cline", "data")
    for w in os.walk(base):
        for fn in w[2]:
            try:
                size += os.path.getsize(os.path.join(w[0], fn))
            except OSError:
                pass
    return {"ok": True, "count": len(rows), "size": size}


# ---------------- tau ----------------
def _tau_root():
    return os.path.join(HOME, ".tau", "sessions")


def _tau_index():
    """Workspace dirs each hold index.jsonl with one metadata row per
    session; the per-session .jsonl may be empty in --print mode."""
    root = _tau_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for ws in os.listdir(root):
            idx = os.path.join(root, ws, "index.jsonl")
            if not os.path.exists(idx):
                continue
            try:
                with open(idx, errors="replace", encoding="utf-8") as fh:
                    for line in fh:
                        try:
                            o = json.loads(line)
                        except Exception:
                            continue
                        if isinstance(o, dict) and o.get("id"):
                            pth = o.get("path")
                            if not (isinstance(pth, str)
                                    and os.path.exists(pth)):
                                o["path"] = os.path.join(
                                    root, ws, o["id"] + ".jsonl")
                            out.append(o)
            except OSError:
                pass
    except OSError:
        pass
    return out


def _tau_row(o):
    title = clean_title(o.get("title") or "")
    if not title:
        p = o.get("path")
        if isinstance(p, str) and os.path.exists(p):
            try:
                with open(p, errors="replace", encoding="utf-8") as fh:
                    for line in fh:
                        try:
                            e = json.loads(line)
                        except Exception:
                            continue
                        t, role = _tau_text(e) if isinstance(e, dict) \
                            else ("", None)
                        if role == "user" and t:
                            title = clean_title(t)
                            break
            except OSError:
                pass
    return {"agent": "tau", "id": o["id"],
            "epoch": _epoch_from_ts(o.get("updated_at")) or 0,
            "cwd": o.get("cwd") or "?",
            "title": title or "(untitled)"}


def _tau_meta(sid):
    for o in _tau_index():
        if o["id"] == sid or o["id"].startswith(sid):
            return o
    return None


def _tau_text(o):
    if o.get("type") != "message":
        return "", None
    m = o.get("message")
    if not isinstance(m, dict):
        return "", None
    role = m.get("role")
    if role not in ("user", "assistant"):
        return "", None
    return _text_blocks(m.get("content")), role


def _lookup_tau(sid):
    o = _tau_meta(sid)
    return _tau_row(o) if o else None


def list_tau(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_tau_row(o) for o in _tau_index()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_tau(sid, n=None, color=None):
    n = _preview_lines("tau", n)
    o = _tau_meta(sid)
    if not o:
        return f"tau session not found: {sid}"
    turns = []
    p = o.get("path")
    if isinstance(p, str) and os.path.exists(p):
        try:
            with open(p, errors="replace", encoding="utf-8") as fh:
                for line in fh:
                    try:
                        e = json.loads(line)
                    except Exception:
                        continue
                    if isinstance(e, dict):
                        t, role = _tau_text(e)
                        if t and role:
                            turns.append((role, t))
        except OSError:
            pass
    resume = f"resume: tau --session {o['id']}"
    return render_preview("tau", o["id"], turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_tau():
    rows = _tau_index()
    if not rows:
        return {"ok": False}
    size = 0
    root = _tau_root()
    for w in os.walk(root):
        for fn in w[2]:
            try:
                size += os.path.getsize(os.path.join(w[0], fn))
            except OSError:
                pass
    return {"ok": True, "count": len(rows), "size": size}


# ---------------- continue ----------------
def _continue_root():
    return os.path.join(HOME, ".continue", "sessions")


def _continue_files():
    root = _continue_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for fn in sorted(os.listdir(root)):
            if fn.endswith(".json") and fn != "sessions.json":
                out.append(os.path.join(root, fn))
    except OSError:
        pass
    return out


def _continue_session(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _continue_row(path):
    o = _continue_session(path)
    sid = o.get("sessionId") or os.path.basename(path)[:-len(".json")]
    hist = o.get("history") or []
    epoch = 0
    if hist:
        ts = (hist[0].get("message") or {}).get("timestamp") if \
            isinstance(hist[0], dict) else None
        epoch = _epoch_from_ts(ts, utc=True) if ts else 0
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            epoch = 0
    title = clean_title(o.get("title") or "") or "(untitled)"
    return {"agent": "continue", "id": sid, "epoch": epoch,
            "cwd": o.get("workspaceDirectory") or "?", "title": title}


def _continue_file(sid):
    for p in _continue_files():
        if os.path.basename(p).startswith(sid) or \
                _continue_session(p).get("sessionId") == sid:
            return p
    return None


def _lookup_continue(sid):
    p = _continue_file(sid)
    return _continue_row(p) if p else None


def list_continue(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_continue_row(p) for p in _continue_files()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_continue(sid, n=None, color=None):
    n = _preview_lines("continue", n)
    p = _continue_file(sid)
    if not p:
        return f"continue session not found: {sid}"
    o = _continue_session(p)
    turns = []
    for h in o.get("history") or []:
        m = h.get("message") if isinstance(h, dict) else None
        if not isinstance(m, dict) or m.get("role") not in ("user",
                                                            "assistant"):
            continue
        c = m.get("content")
        t = c if isinstance(c, str) else _text_blocks(c)
        if t:
            turns.append((m["role"], t))
    resume = "resume: cn --resume"
    return render_preview("continue", o.get("sessionId") or sid,
                          turns[-n:], extra=[resume], total=len(turns),
                          color=color)


def store_info_continue():
    files = _continue_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- kilo / mimo (opencode-style stores) ----------------
def _ocstyle_db_path(agent):
    if agent == "kilo":
        return os.path.join(HOME, ".local", "share", "kilo", "kilo.db")
    return os.path.join(HOME, ".local", "share", "mimocode", "mimocode.db")


def _ocstyle_connect(agent):
    p = _ocstyle_db_path(agent)
    if not os.path.exists(p):
        return None
    try:
        return sqlite3.connect(f"file:{p}?mode=ro", uri=True)
    except sqlite3.Error:
        return None


def _ocstyle_sessions(agent):
    con = _ocstyle_connect(agent)
    if con is None:
        return []
    try:
        cols = _oc_table_cols(con, "session")
        where = " WHERE (parent_id IS NULL OR parent_id = '')" \
            if "parent_id" in cols else ""
        return con.execute(
            "SELECT id, directory, title, time_updated FROM session"
            + where + " ORDER BY time_updated DESC").fetchall()
    except sqlite3.Error:
        return []
    finally:
        con.close()


def _ocstyle_row(agent, sid, d, title, tu):
    return {"agent": agent, "id": sid,
            "epoch": _epoch_from_ts(tu) or 0,
            "cwd": d or "?", "title": clean_title(title or "") or
            "(untitled)"}


def _ocstyle_turns(agent, sid, n=None):
    con = _ocstyle_connect(agent)
    if con is None:
        return []
    try:
        rows = con.execute(
            "SELECT p.data, m.data FROM part p "
            "LEFT JOIN message m ON m.id = p.message_id "
            "WHERE p.session_id=? ORDER BY p.time_created",
            (sid,)).fetchall()
    except sqlite3.Error:
        rows = []
    finally:
        con.close()
    turns = []
    for pd, md in rows:
        try:
            o = json.loads(pd) if isinstance(pd, str) else pd
        except Exception:
            continue
        if not (isinstance(o, dict) and o.get("type") == "text"):
            continue
        txt = body_text(o.get("text", ""))
        if not txt:
            continue
        role = "msg"
        try:
            mo = json.loads(md) if isinstance(md, str) else md
            if isinstance(mo, dict) and mo.get("role"):
                role = mo["role"]
        except Exception:
            pass
        turns.append((role, txt))
    return turns[-n:] if n else turns


def _ocstyle_list(agent, limit):
    rows = [_ocstyle_row(agent, *r) for r in _ocstyle_sessions(agent)]
    return rows[:limit]


def _ocstyle_lookup(agent, sid):
    for r in _ocstyle_sessions(agent):
        if r[0] == sid or r[0].startswith(sid):
            return _ocstyle_row(agent, *r)
    return None


def _ocstyle_preview(agent, sid, n, color):
    real = None
    for r in _ocstyle_sessions(agent):
        if r[0] == sid or r[0].startswith(sid):
            real = r[0]
            break
    if real is None:
        return f"{agent} session not found: {sid}"
    turns = _ocstyle_turns(agent, real, n)
    resume = f"resume: {agent} -s {real}"
    return render_preview(agent, real, turns, extra=[resume],
                          total=len(turns), color=color)


def _ocstyle_store_info(agent):
    p = _ocstyle_db_path(agent)
    rows = _ocstyle_sessions(agent)
    if not rows:
        return {"ok": False}
    try:
        size = os.path.getsize(p)
    except OSError:
        size = 0
    return {"ok": True, "count": len(rows), "size": size}


def list_kilo(limit=DEFAULT_LIMIT, no_cache=False):
    return _ocstyle_list("kilo", limit)


def preview_kilo(sid, n=None, color=None):
    return _ocstyle_preview("kilo", sid, _preview_lines("kilo", n), color)


def _lookup_kilo(sid):
    return _ocstyle_lookup("kilo", sid)


def store_info_kilo():
    return _ocstyle_store_info("kilo")


def list_mimo(limit=DEFAULT_LIMIT, no_cache=False):
    return _ocstyle_list("mimo", limit)


def preview_mimo(sid, n=None, color=None):
    return _ocstyle_preview("mimo", sid, _preview_lines("mimo", n), color)


def _lookup_mimo(sid):
    return _ocstyle_lookup("mimo", sid)


def store_info_mimo():
    return _ocstyle_store_info("mimo")


# ---------------- codewhale ----------------
def _codewhale_root():
    return os.path.join(HOME, ".codewhale", "sessions")


def _codewhale_files():
    root = _codewhale_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for fn in sorted(os.listdir(root)):
            if fn.endswith(".json") and fn != "session_boot_owners.json":
                out.append(os.path.join(root, fn))
    except OSError:
        pass
    return out


def _codewhale_session(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _codewhale_text(o):
    if o.get("role") not in ("user", "assistant"):
        return "", None
    t = _text_blocks(o.get("content"))
    return (t, o["role"]) if t else ("", None)


def _codewhale_row(path):
    o = _codewhale_session(path)
    md = o.get("metadata") if isinstance(o.get("metadata"), dict) else {}
    sid = md.get("id") or os.path.basename(path)[:-len(".json")]
    epoch = _epoch_from_ts(md.get("updated_at"), utc=True)
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            epoch = 0
    title = clean_title(md.get("title") or "") or "(untitled)"
    return {"agent": "codewhale", "id": sid, "epoch": epoch,
            "cwd": md.get("workspace") or "?", "title": title}


def _codewhale_file(sid):
    for p in _codewhale_files():
        if os.path.basename(p).startswith(sid) or \
                _codewhale_session(p).get("metadata", {}).get("id") == sid:
            return p
    return None


def _lookup_codewhale(sid):
    p = _codewhale_file(sid)
    return _codewhale_row(p) if p else None


def list_codewhale(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_codewhale_row(p) for p in _codewhale_files()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_codewhale(sid, n=None, color=None):
    n = _preview_lines("codewhale", n)
    p = _codewhale_file(sid)
    if not p:
        return f"codewhale session not found: {sid}"
    o = _codewhale_session(p)
    turns = []
    for m in o.get("messages") or []:
        if isinstance(m, dict):
            t, role = _codewhale_text(m)
            if t:
                turns.append((role, t))
    row = _codewhale_row(p)
    resume = f"resume: codewhale --resume {row['id']}"
    return render_preview("codewhale", row["id"], turns[-n:],
                          extra=[resume], total=len(turns), color=color)


def store_info_codewhale():
    files = _codewhale_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- gptme ----------------
def _gptme_root():
    return os.path.join(HOME, ".local", "share", "gptme", "logs")


def _gptme_dirs():
    root = _gptme_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for name in sorted(os.listdir(root)):
            d = os.path.join(root, name)
            if os.path.isdir(d) and os.path.exists(
                    os.path.join(d, "conversation.jsonl")):
                out.append(d)
    except OSError:
        pass
    return out


def _gptme_workspace(d):
    try:
        with open(os.path.join(d, "config.toml"), errors="replace", encoding="utf-8") as fh:
            for line in fh:
                m = re.match(r'\s*workspace\s*=\s*"([^"]*)"', line)
                if m:
                    return os.path.expanduser(m.group(1))
    except OSError:
        pass
    return "?"


def _gptme_text(o):
    if o.get("role") not in ("user", "assistant"):
        return "", None
    c = o.get("content")
    t = c if isinstance(c, str) else _text_blocks(c)
    return (t, o["role"]) if t else ("", None)


def _gptme_row(d):
    slug = os.path.basename(d)
    try:
        epoch = int(os.path.getmtime(
            os.path.join(d, "conversation.jsonl")))
    except OSError:
        epoch = 0
    title = "(untitled)"
    try:
        with open(os.path.join(d, "conversation.jsonl"),
                  errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict) and o.get("role") == "user":
                    t = _gptme_text(o)[0]
                    if t:
                        title = clean_title(t)
                        break
    except OSError:
        pass
    return {"agent": "gptme", "id": slug, "epoch": epoch,
            "cwd": _gptme_workspace(d), "title": title}


def _gptme_dir(sid):
    for d in _gptme_dirs():
        if os.path.basename(d) == sid:
            return d
    return None


def _lookup_gptme(sid):
    d = _gptme_dir(sid)
    return _gptme_row(d) if d else None


def list_gptme(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_gptme_row(d) for d in _gptme_dirs()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_gptme(sid, n=None, color=None):
    n = _preview_lines("gptme", n)
    d = _gptme_dir(sid)
    if not d:
        return f"gptme session not found: {sid}"
    turns = []
    try:
        with open(os.path.join(d, "conversation.jsonl"),
                  errors="replace", encoding="utf-8") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if isinstance(o, dict):
                    t, role = _gptme_text(o)
                    if t:
                        turns.append((role, t))
    except OSError:
        pass
    resume = f"resume: gptme --name {sid}"
    return render_preview("gptme", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_gptme():
    dirs = _gptme_dirs()
    if not dirs:
        return {"ok": False}
    size = 0
    for d in dirs:
        try:
            size += os.path.getsize(os.path.join(d, "conversation.jsonl"))
        except OSError:
            pass
    return {"ok": True, "count": len(dirs), "size": size}


# ---------------- jcode ----------------
def _jcode_root():
    return os.path.join(HOME, ".jcode", "sessions")


def _jcode_files():
    root = _jcode_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for fn in sorted(os.listdir(root)):
            if fn.endswith(".json") and fn.startswith("session_"):
                out.append(os.path.join(root, fn))
    except OSError:
        pass
    return out


def _jcode_session(path):
    try:
        with open(path, errors="replace", encoding="utf-8") as fh:
            o = json.load(fh)
        return o if isinstance(o, dict) else {}
    except Exception:
        return {}


def _jcode_text(o):
    if o.get("role") not in ("user", "assistant"):
        return "", None
    t = _text_blocks(o.get("content"))
    if not t or t.lstrip().startswith("<system-reminder>"):
        return "", None
    return t, o["role"]


def _jcode_row(path):
    o = _jcode_session(path)
    sid = o.get("id") or os.path.basename(path)[:-len(".json")]
    epoch = _epoch_from_ts(o.get("updated_at"), utc=True)
    if not epoch:
        try:
            epoch = int(os.path.getmtime(path))
        except OSError:
            epoch = 0
    title = clean_title(o.get("title") or "") or "(untitled)"
    return {"agent": "jcode", "id": sid, "epoch": epoch,
            "cwd": o.get("working_dir") or "?", "title": title}


def _jcode_file(sid):
    for p in _jcode_files():
        if os.path.basename(p).startswith(sid) or \
                _jcode_session(p).get("id") == sid:
            return p
    return None


def _lookup_jcode(sid):
    p = _jcode_file(sid)
    return _jcode_row(p) if p else None


def list_jcode(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_jcode_row(p) for p in _jcode_files()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_jcode(sid, n=None, color=None):
    n = _preview_lines("jcode", n)
    p = _jcode_file(sid)
    if not p:
        return f"jcode session not found: {sid}"
    o = _jcode_session(p)
    turns = []
    for m in o.get("messages") or []:
        if isinstance(m, dict):
            t, role = _jcode_text(m)
            if t:
                turns.append((role, t))
    row = _jcode_row(p)
    resume = f"resume: jcode --resume {row['id']}"
    return render_preview("jcode", row["id"], turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_jcode():
    files = _jcode_files()
    if not files:
        return {"ok": False}
    size = 0
    for p in files:
        try:
            size += os.path.getsize(p)
        except OSError:
            pass
    return {"ok": True, "count": len(files), "size": size}


# ---------------- dsh ----------------
def _dsh_root():
    return os.path.join(HOME, ".dsh", "sessions")


def _dsh_dirs():
    """sessions/<sanitized-cwd>/session-<uuid>/session.v4.jsonl.zstd"""
    root = _dsh_root()
    out = []
    if not os.path.isdir(root):
        return out
    try:
        for ws in os.listdir(root):
            wdir = os.path.join(root, ws)
            if not os.path.isdir(wdir):
                continue
            for s in sorted(os.listdir(wdir)):
                d = os.path.join(wdir, s)
                if os.path.isdir(d) and os.path.exists(
                        os.path.join(d, "session.v4.jsonl.zstd")):
                    out.append(d)
    except OSError:
        pass
    return out


def _dsh_lines(d):
    """Decompress the zstd transcript; needs compression.zstd (py3.14+)."""
    try:
        import compression.zstd
    except ImportError:
        return []
    p = os.path.join(d, "session.v4.jsonl.zstd")
    try:
        with open(p, "rb") as fh:
            data = compression.zstd.decompress(fh.read())
    except Exception:
        return []
    out = []
    for line in data.decode("utf-8", "replace").splitlines():
        try:
            out.append(json.loads(line))
        except Exception:
            continue
    return out


def _dsh_meta(d):
    for o in _dsh_lines(d)[:3]:
        if isinstance(o, dict) and o.get("type") == "session":
            return o
    return {}


def _dsh_text(o):
    t = o.get("type")
    data = o.get("data") if isinstance(o.get("data"), dict) else {}
    if t == "user/message":
        src = data.get("source") if isinstance(data.get("source"),
                                                dict) else {}
        if src.get("kind") not in (None, "user"):
            return "", None
        txt = _text_blocks(data.get("content"))
        return (txt, "user") if txt else ("", None)
    if t == "assistant/message":
        msg = data.get("message") if isinstance(data.get("message"),
                                                dict) else {}
        txt = _text_blocks(msg.get("content"))
        return (txt, "assistant") if txt else ("", None)
    return "", None


def _dsh_row(d):
    meta = _dsh_meta(d)
    sid = meta.get("id") or os.path.basename(d)
    epoch = _epoch_from_ts(meta.get("createdAt"))
    if not epoch:
        try:
            epoch = int(os.path.getmtime(
                os.path.join(d, "session.v4.jsonl.zstd")))
        except OSError:
            epoch = 0
    title = "(untitled)"
    for o in _dsh_lines(d):
        if isinstance(o, dict):
            t, role = _dsh_text(o)
            if role == "user" and t:
                title = clean_title(t)
                break
    return {"agent": "dsh", "id": sid, "epoch": epoch,
            "cwd": meta.get("cwd") or "?", "title": title}


def _dsh_dir(sid):
    for d in _dsh_dirs():
        if os.path.basename(d) == sid or os.path.basename(d).startswith(sid):
            return d
    return None


def _lookup_dsh(sid):
    d = _dsh_dir(sid)
    return _dsh_row(d) if d else None


def list_dsh(limit=DEFAULT_LIMIT, no_cache=False):
    rows = [_dsh_row(d) for d in _dsh_dirs()]
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    return rows[:limit]


def preview_dsh(sid, n=None, color=None):
    n = _preview_lines("dsh", n)
    d = _dsh_dir(sid)
    if not d:
        return f"dsh session not found: {sid}"
    turns = []
    for o in _dsh_lines(d):
        if isinstance(o, dict):
            t, role = _dsh_text(o)
            if t:
                turns.append((role, t))
    row = _dsh_row(d)
    resume = f"resume: dsh --profile headless --session-id {row['id']}"
    return render_preview("dsh", row["id"], turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def store_info_dsh():
    dirs = _dsh_dirs()
    if not dirs:
        return {"ok": False}
    size = 0
    for d in dirs:
        try:
            size += os.path.getsize(
                os.path.join(d, "session.v4.jsonl.zstd"))
        except OSError:
            pass
    return {"ok": True, "count": len(dirs), "size": size}


# ---------------- crush ----------------
def _crush_share():
    # Windows crush keeps projects.json in %LOCALAPPDATA%\crush
    if sys.platform == "win32":
        la = os.environ.get("LOCALAPPDATA")
        if la:
            return os.path.join(la, "crush")
    return os.path.join(HOME, ".local", "share", "crush")


def _crush_projects():
    """[(project path, data_dir)] from projects.json."""
    p = os.path.join(_crush_share(), "projects.json")
    try:
        with open(p, encoding="utf-8") as fh:
            d = json.load(fh)
    except Exception:
        return []
    out = []
    for pr in d.get("projects", []) if isinstance(d, dict) else []:
        if not isinstance(pr, dict):
            continue
        path = pr.get("path")
        if not isinstance(path, str) or not path:
            continue
        dd = pr.get("data_dir")
        if not isinstance(dd, str) or not dd:
            dd = os.path.join(path, ".crush")
        out.append((path, dd))
    return out


def _crush_db(data_dir):
    p = os.path.join(data_dir, "crush.db")
    if not os.path.exists(p):
        return None
    try:
        return sqlite3.connect(f"file:{p}?mode=ro", uri=True)
    except Exception as e:
        print(f"warn: crush db: {e}", file=sys.stderr)
        return None


def _crush_msg_text(parts):
    """Joined text from a crush parts JSON array
    ([{'type': 'text', 'data': {'text': ...}}])."""
    if not isinstance(parts, str):
        return ""
    try:
        arr = json.loads(parts)
    except Exception:
        return ""
    if not isinstance(arr, list):
        return ""
    out = []
    for b in arr:
        if not isinstance(b, dict) or b.get("type") != "text":
            continue
        data = b.get("data")
        if isinstance(data, dict) and isinstance(data.get("text"), str):
            out.append(data["text"])
    return "\n".join(out)


def _crush_sessions(con):
    try:
        rows = con.execute(
            "SELECT id, title, updated_at FROM sessions "
            "WHERE parent_session_id IS NULL "
            "ORDER BY updated_at DESC").fetchall()
    except Exception:
        return []
    return rows


def _crush_row(sid, title, updated, path):
    return {"agent": "crush", "id": sid,
            "epoch": _epoch_from_ts(updated), "cwd": path,
            "title": (title or "").strip() or "(untitled)"}


def list_crush(limit=DEFAULT_LIMIT, no_cache=False):
    out = []
    for path, dd in _crush_projects():
        con = _crush_db(dd)
        if con is None:
            continue
        try:
            for sid, title, updated in _crush_sessions(con):
                out.append(_crush_row(sid, title, updated, path))
        finally:
            con.close()
    out.sort(key=lambda r: r["epoch"], reverse=True)
    return out[:limit]


def _crush_session(sid):
    """(con, project path) for one session id; (None, None) if absent."""
    for path, dd in _crush_projects():
        con = _crush_db(dd)
        if con is None:
            continue
        try:
            row = con.execute(
                "SELECT id FROM sessions WHERE id=?", (sid,)).fetchone()
        except Exception:
            row = None
        if row:
            return con, path
        con.close()
    return None, None


def _lookup_crush(sid):
    con, path = _crush_session(sid)
    if con is None:
        return None
    try:
        row = con.execute(
            "SELECT id, title, updated_at FROM sessions WHERE id=?",
            (sid,)).fetchone()
    except Exception:
        return None
    finally:
        con.close()
    if not row:
        return None
    return _crush_row(row[0], row[1], row[2], path)


def preview_crush(sid, n=None, color=None):
    n = _preview_lines("crush", n)
    con, path = _crush_session(sid)
    if con is None:
        return f"crush session not found: {sid}"
    try:
        rows = con.execute(
            "SELECT role, parts FROM messages WHERE session_id=?"
            " ORDER BY created_at", (sid,)).fetchall()
    except Exception:
        rows = []
    finally:
        con.close()
    turns = []
    for role, parts in rows:
        t = _crush_msg_text(parts)
        if t:
            turns.append((role, t))
    resume = f"resume: crush --session {sid}"
    return render_preview("crush", sid, turns[-n:], extra=[resume],
                          total=len(turns), color=color)


def grep_crush(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    out = []
    con, _ = _crush_session(sid)
    if con is None:
        return out
    try:
        rows = con.execute(
            "SELECT parts FROM messages WHERE session_id=?",
            (sid,)).fetchall()
    except Exception:
        rows = []
    finally:
        con.close()
    for (parts,) in rows:
        t = _crush_msg_text(parts)
        if t and pat_s.search(t):
            out.append(_snippet(t, pat_s))
            if len(out) >= max_hits:
                break
    return out


def store_info_crush():
    projects = _crush_projects()
    if not projects:
        return {"ok": False}
    count = 0
    size = 0
    for _, dd in projects:
        p = os.path.join(dd, "crush.db")
        if not os.path.exists(p):
            continue
        con = _crush_db(dd)
        if con is None:
            continue
        try:
            count += con.execute(
                "SELECT COUNT(*) FROM sessions "
                "WHERE parent_session_id IS NULL").fetchone()[0]
        except Exception:
            pass
        finally:
            con.close()
        for suffix in ("", "-wal", "-shm"):
            try:
                size += os.path.getsize(p + suffix)
            except OSError:
                pass
    return {"ok": True, "count": count, "size": size}


STORE_INFO = {
    "claude": store_info_claude,
    "codex": store_info_codex,
    "agy": store_info_agy,
    "opencode": store_info_opencode,
    "devin": store_info_devin,
    "aider": store_info_aider,
    "goose": store_info_goose,
    "omp": store_info_omp,
    "vibe": store_info_vibe,
    "hermes": store_info_hermes,
    "crush": store_info_crush,
    "pi": store_info_pi,
    "gemini": store_info_gemini,
    "cmdc": store_info_cmdc,
    "qwen": store_info_qwen,
    "droid": store_info_droid,
    "grok": store_info_grok,
    "kimi": store_info_kimi,
    "copilot": store_info_copilot,
    "cline": store_info_cline,
    "tau": store_info_tau,
    "continue": store_info_continue,
    "kilo": store_info_kilo,
    "mimo": store_info_mimo,
    "codewhale": store_info_codewhale,
    "gptme": store_info_gptme,
    "jcode": store_info_jcode,
    "dsh": store_info_dsh,
}


LISTERS = {"claude": list_claude, "codex": list_codex, "agy": list_agy,
           "opencode": list_opencode, "devin": list_devin,
           "aider": list_aider, "goose": list_goose, "omp": list_omp,
           "vibe": list_vibe, "hermes": list_hermes,
           "crush": list_crush, "pi": list_pi,
           "gemini": list_gemini, "cmdc": list_cmdc,
           "qwen": list_qwen, "droid": list_droid, "grok": list_grok,
           "kimi": list_kimi, "copilot": list_copilot,
           "cline": list_cline, "tau": list_tau,
           "continue": list_continue, "kilo": list_kilo,
           "mimo": list_mimo, "codewhale": list_codewhale,
           "gptme": list_gptme, "jcode": list_jcode,
           "dsh": list_dsh}
PREVIEWERS = {"claude": preview_claude, "codex": preview_codex, "agy": preview_agy,
              "opencode": preview_opencode, "devin": preview_devin,
              "aider": preview_aider, "goose": preview_goose, "omp": preview_omp,
              "vibe": preview_vibe, "hermes": preview_hermes,
              "crush": preview_crush, "pi": preview_pi,
              "gemini": preview_gemini, "cmdc": preview_cmdc,
              "qwen": preview_qwen, "droid": preview_droid,
              "grok": preview_grok, "kimi": preview_kimi,
              "copilot": preview_copilot,
              "cline": preview_cline, "tau": preview_tau,
              "continue": preview_continue, "kilo": preview_kilo,
              "mimo": preview_mimo, "codewhale": preview_codewhale,
              "gptme": preview_gptme, "jcode": preview_jcode,
              "dsh": preview_dsh}


# ---------------- grep (body search) ----------------
def _grep_pats(query, regex=False):
    """(byte patterns for raw-line prefilter, str pattern for extracted text).

    JSONL stores non-ASCII text both raw (UTF-8) and JSON-escaped (\\uXXXX),
    so the byte prefilter checks both forms. Literal queries also add
    casefold/upper variants: bytes-level IGNORECASE only folds ASCII case,
    while the str pattern folds Unicode case, so the variants keep the
    prefilter from dropping non-ASCII case variants.

    In regex mode the prefilter uses the pattern verbatim, but only for
    ASCII-only patterns (a regex may match the \\uXXXX-escaped form in ways
    the raw byte pattern cannot express, so non-ASCII patterns skip the
    prefilter and every file is read). Anchor metacharacters are stripped
    from the prefilter pattern: removing zero-width assertions only broadens
    a match, so the prefilter never narrows the str pattern's hits.
    """
    if regex:
        pat_s = re.compile(query, re.IGNORECASE)
        pats_b = None
        if query.isascii():
            b = query.replace("^", "").replace("$", "")
            try:
                pats_b = [re.compile(b.encode("ascii"),
                                     re.IGNORECASE)]
            except re.error:
                pats_b = None
        return pats_b, pat_s
    pats_b = []
    seen = set()
    for v in (query, query.casefold(), query.upper()):
        for form in (v.encode("utf-8"),
                     json.dumps(v, ensure_ascii=True)[1:-1].encode("ascii")):
            p = re.escape(form)
            if p not in seen:
                seen.add(p)
                pats_b.append(re.compile(p, re.IGNORECASE))
    return pats_b, re.compile(re.escape(query), re.IGNORECASE)


def _like_variants(query):
    """LIKE patterns covering non-ASCII case variants.

    SQLite LIKE only folds ASCII case, so the casefold/upper forms
    (raw and JSON-escaped) are added to keep the prefilter from
    dropping non-ASCII case variants.
    """
    likes = []
    seen = set()
    for v in (query, query.casefold(), query.upper()):
        for form in (v, json.dumps(v, ensure_ascii=True)[1:-1]):
            if form not in seen:
                seen.add(form)
                likes.append(_like_esc(form))
    return likes


def _file_might_contain(path, pats_b):
    """Cheap whole-file check via mmap so large transcripts are skipped fast."""
    if pats_b is None:
        return True
    try:
        with open(path, "rb") as fh:
            try:
                mm = mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)
            except ValueError:  # empty file
                return False
            try:
                return any(p.search(mm) for p in pats_b)
            finally:
                mm.close()
    except OSError:
        return False


def _snippet(text, pat, width=140):
    t = re.sub(r"\s+", " ", text or "").strip()
    m = pat.search(t)
    if not m:
        return t[:width]
    s = max(0, m.start() - width // 2)
    e = min(len(t), s + width)
    if e - s < width:
        s = max(0, e - width)
    return ("…" if s > 0 else "") + t[s:e] + ("…" if e < len(t) else "")


def _grep_jsonl(path, pats_b, pat_s, extract, max_hits=2):
    """Return up to max_hits snippets from a JSONL transcript.

    `extract(obj)` must return the message-body text only, so metadata-only
    matches (cwd etc.) never produce a hit.
    """
    out = []
    if not path or not os.path.exists(path):
        return out
    if not _file_might_contain(path, pats_b):
        return out
    try:
        with open(path, "rb") as fh:
            for line in fh:
                if pats_b is not None and \
                        not any(p.search(line) for p in pats_b):
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                txt = extract(o)
                if txt and pat_s.search(txt):
                    out.append(_snippet(txt, pat_s))
                    if len(out) >= max_hits:
                        break
    except OSError:
        pass
    return out


def _claude_text(o):
    msg = o.get("message", {})
    c = msg.get("content") if isinstance(msg, dict) else None
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return " ".join(b.get("text", "") for b in c
                        if isinstance(b, dict) and b.get("type")
                        in ("text", "input_text", "output_text"))
    return ""


def _codex_text(o):
    pl = o.get("payload") if isinstance(o.get("payload"), dict) else {}
    if pl.get("type") == "user_message" and isinstance(pl.get("message"), str):
        return pl["message"]
    if pl.get("type") == "message":
        return " ".join(b.get("text", "") for b in pl.get("content") or []
                        if isinstance(b, dict) and b.get("type")
                        in ("text", "input_text", "output_text"))
    return ""


def _agy_text(o):
    if o.get("type") in ("USER_INPUT", "AGENT_OUTPUT", "ASSISTANT", "MODEL_OUTPUT"):
        c = o.get("content") or ""
        if isinstance(c, str):
            return re.sub(r"</?USER_REQUEST>|</?ADDITIONAL_METADATA>", " ", c)
    return ""


def grep_claude(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_claude_path(sid), pats_b, pat_s, _claude_text, max_hits)


def grep_codex(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_codex_path(sid), pats_b, pat_s, _codex_text, max_hits)


def grep_agy(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_agy_transcript(sid), pats_b, pat_s, _agy_text, max_hits)


def grep_opencode(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    out = []
    try:
        con = _oc_db()
        if con is None:
            return out
        # ESCAPE makes %_ in the query literal. LIKE only folds ASCII
        # case, so _like_variants adds the casefold/upper forms (raw
        # and JSON-escaped). In regex mode LIKE cannot express the
        # pattern: scan every row of the session and let pat_s decide.
        def _select(table, extra):
            if regex:
                return con.execute(
                    f"SELECT data FROM {table} WHERE session_id=?{extra}",
                    (sid,)).fetchall()
            likes = _like_variants(query)
            where = " OR ".join("data LIKE ? ESCAPE '\\'" for _ in likes)
            return con.execute(
                f"SELECT data FROM {table} WHERE session_id=?{extra}"
                f" AND ({where}) LIMIT ?",
                (sid, *likes, max_hits * 8)).fetchall()
        has_v2 = _oc_has_v2(con)
        rows = []
        if has_v2:
            rows = _select("session_message",
                           " AND type IN ('user','assistant')")
        if not rows:
            rows = _select("part", "")
        con.close()
    except Exception:
        return out
    for (d,) in rows:
        try:
            o = json.loads(d) if isinstance(d, str) else d
        except Exception:
            continue
        if isinstance(o, dict) and o.get("type") == "text":
            txt = o.get("text")
        elif isinstance(o, dict) and "content" in o:
            # v2 assistant rows: gather text chunks from the content array
            txt = "\n".join(c.get("text", "") for c in (o.get("content") or [])
                            if isinstance(c, dict) and c.get("type") == "text")
        elif isinstance(o, dict):
            txt = o.get("text")
        else:
            continue
        if isinstance(txt, str) and pat_s.search(txt):
            out.append(_snippet(txt, pat_s))
            if len(out) >= max_hits:
                break
    return out


def grep_devin(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    p = _devin_transcript_path(sid)
    out = []
    if not os.path.exists(p) or not _file_might_contain(p, pats_b):
        return out
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            d = json.load(fh)
    except Exception:
        return out
    steps = d.get("steps", []) if isinstance(d, dict) else []
    for s in steps:
        if not isinstance(s, dict) or s.get("source") in ("system",):
            continue
        txt = str(s.get("message", "") or "")
        if pat_s.search(txt):
            out.append(_snippet(txt, pat_s))
            if len(out) >= max_hits:
                break
    return out


def grep_aider(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    out = []
    if not os.path.exists(sid) or not _file_might_contain(sid, pats_b):
        return out
    turns, _ = _aider_turns(sid)
    for _, text in turns:
        if pat_s.search(text):
            out.append(_snippet(text, pat_s))
            if len(out) >= max_hits:
                break
    return out


def _goose_text(o):
    if o.get("role") in ("user", "assistant"):
        return _text_blocks(o.get("content"))
    return ""


def _like_esc(q):
    return "%" + re.sub(r"([%_\\])", r"\\\1", q) + "%"


def _sql_text_grep(con, table, sid_col, ccol, sid, query, decode, pat_s,
                   max_hits, extra_where="", regex=False):
    """LIKE-prefilter a text/JSON column, then decode+regex for real hits.

    In regex mode the LIKE prefilter is skipped (LIKE cannot express an
    arbitrary pattern) and every row of the session is decoded.
    """
    if regex:
        rows = con.execute(
            f"SELECT {ccol} FROM {table} WHERE {sid_col}=?{extra_where}",
            (sid,)).fetchall()
    else:
        likes = _like_variants(query)
        where = " OR ".join(f"{ccol} LIKE ? ESCAPE '\\'" for _ in likes)
        rows = con.execute(
            f"SELECT {ccol} FROM {table} WHERE {sid_col}=?{extra_where}"
            f" AND ({where}) LIMIT ?",
            (sid, *likes, max_hits * 4)).fetchall()
    out = []
    for (c,) in rows:
        t = decode(c)
        if t and pat_s.search(t):
            out.append(_snippet(t, pat_s))
            if len(out) >= max_hits:
                break
    return out


def grep_goose(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    out = []
    con = _goose_db()
    if con is not None:
        try:
            cols = _table_cols(con, "messages")
            ccol = "content_json" if "content_json" in cols else \
                ("content" if "content" in cols else None)
            if ccol and "session_id" in cols:
                rc = " AND role IN ('user','assistant')" \
                    if "role" in cols else ""
                out = _sql_text_grep(con, "messages", "session_id", ccol, sid,
                                     query, _goose_msg_text, pat_s,
                                     max_hits, extra_where=rc, regex=regex)
        except Exception:
            pass
        finally:
            con.close()
    d = _goose_dir()
    if d and len(out) < max_hits:
        p = os.path.join(d, f"{sid}.jsonl")
        if os.path.exists(p):
            out += _grep_jsonl(p, pats_b, pat_s, _goose_text,
                               max_hits - len(out))
    return out


def grep_omp(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_omp_file(sid), pats_b, pat_s, _omp_text, max_hits)


def _vibe_journal_text(o):
    """Joined user/assistant text of one unified journal record, so hits are
    on message bodies only (state deltas and metadata never match)."""
    p = o.get("payload") if isinstance(o.get("payload"), dict) else {}
    out = []
    for dl in p.get("delta") or []:
        e = dl.get("entry") if isinstance(dl, dict) else None
        if isinstance(e, dict) and e.get("role") in ("user", "assistant"):
            t = _text_blocks(e.get("content"))
            if t:
                out.append(t)
    return "\n".join(out)


def grep_vibe(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    d = _vibe_dir(sid)
    if not d:
        return []
    if _vibe_is_unified(d):
        out = []
        for jf in _vibe_journal_files(d):
            out += _grep_jsonl(jf, pats_b, pat_s, _vibe_journal_text,
                               max_hits - len(out))
            if len(out) >= max_hits:
                break
        return out
    p = os.path.join(d, "messages.jsonl")
    return _grep_jsonl(p, pats_b, pat_s, _vibe_text, max_hits)


def grep_hermes(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    """Messages can carry a NUL-prefixed JSON encoding which defeats LIKE,
    so filtering is done in Python after decoding."""
    out = []
    con = _hermes_db()
    if con is None:
        return out
    try:
        cols = _table_cols(con, "messages")
        if "content" not in cols or "session_id" not in cols:
            return out
        extra = ""
        if "active" in cols:
            extra += " AND active=1"
        if "role" in cols:
            extra += " AND role IN ('user','assistant')"
        order = " ORDER BY id" if "id" in cols else " ORDER BY rowid"
        rows = con.execute(
            f"SELECT content FROM messages WHERE session_id=?{extra}{order}",
            (sid,)).fetchall()
        for (c,) in rows:
            t = _hermes_msg_text(c)
            if t and pat_s.search(t):
                out.append(_snippet(t, pat_s))
                if len(out) >= max_hits:
                    break
    except Exception:
        pass
    finally:
        con.close()
    return out


def grep_pi(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_pi_file(sid), pats_b, pat_s, _pi_text,
                       max_hits)


def grep_gemini(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    """gemini sessions are a single JSON doc, not JSONL."""
    out = []
    p = _gemini_file(sid)
    if not p or not _file_might_contain(p, pats_b):
        return out
    try:
        with open(p, errors="replace", encoding="utf-8") as fh:
            d = json.load(fh)
    except Exception:
        return out
    for m in d.get("messages") or []:
        if not isinstance(m, dict) or \
                m.get("type") not in ("user", "gemini"):
            continue
        t = _gemini_msg_text(m)
        if t and pat_s.search(t):
            out.append(_snippet(t, pat_s))
            if len(out) >= max_hits:
                break
    return out


def grep_cmdc(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_cmdc_file(sid), pats_b, pat_s, _cmdc_text,
                       max_hits)


def grep_qwen(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_qwen_file(sid), pats_b, pat_s, _qwen_text,
                       max_hits)


def grep_droid(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_droid_file(sid), pats_b, pat_s, _droid_text,
                       max_hits)


def grep_grok(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    d = _grok_dir(sid)
    p = _grok_transcript(d) if d else None
    return _grep_jsonl(p, pats_b, pat_s, _grok_text, max_hits)


def grep_kimi(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    d = _kimi_dir(sid)
    p = _kimi_wire(d) if d else None

    def _extract(o):
        return _kimi_text(o)[0] if isinstance(o, dict) else ""
    return _grep_jsonl(p, pats_b, pat_s, _extract, max_hits)


def grep_copilot(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_jsonl(_copilot_file(sid), pats_b, pat_s, _copilot_text,
                       max_hits)


def grep_cline(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    real = _cline_file(sid)
    if not real:
        return []
    out = []
    for o in _cline_messages(real):
        if isinstance(o, dict):
            t = _cline_text(o)
            if t and pat_s.search(t):
                out.append(_snippet(t, pat_s))
                if len(out) >= max_hits:
                    break
    return out


def grep_tau(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    o = _tau_meta(sid)
    if not o:
        return []
    p = o.get("path")

    def _extract(e):
        return _tau_text(e)[0] if isinstance(e, dict) else ""
    return _grep_jsonl(p, pats_b, pat_s, _extract, max_hits)


def grep_continue(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    p = _continue_file(sid)
    if not p:
        return []
    o = _continue_session(p)
    out = []
    for h in o.get("history") or []:
        m = h.get("message") if isinstance(h, dict) else None
        if not isinstance(m, dict) or m.get("role") not in ("user",
                                                            "assistant"):
            continue
        c = m.get("content")
        t = c if isinstance(c, str) else _text_blocks(c)
        if t and pat_s.search(t):
            out.append(_snippet(t, pat_s))
            if len(out) >= max_hits:
                break
    return out


def _grep_ocstyle(agent, sid, pats_b, pat_s, max_hits):
    out = []
    for _, t in _ocstyle_turns(agent, sid):
        if pat_s.search(t):
            out.append(_snippet(t, pat_s))
            if len(out) >= max_hits:
                break
    return out


def grep_kilo(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_ocstyle("kilo", sid, pats_b, pat_s, max_hits)


def grep_mimo(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    return _grep_ocstyle("mimo", sid, pats_b, pat_s, max_hits)


def grep_codewhale(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    p = _codewhale_file(sid)
    if not p:
        return []
    out = []
    for m in _codewhale_session(p).get("messages") or []:
        if isinstance(m, dict):
            t, _ = _codewhale_text(m)
            if t and pat_s.search(t):
                out.append(_snippet(t, pat_s))
                if len(out) >= max_hits:
                    break
    return out


def grep_gptme(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    d = _gptme_dir(sid)
    p = os.path.join(d, "conversation.jsonl") if d else None

    def _extract(o):
        return _gptme_text(o)[0] if isinstance(o, dict) else ""
    return _grep_jsonl(p, pats_b, pat_s, _extract, max_hits)


def grep_jcode(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    p = _jcode_file(sid)
    if not p:
        return []
    out = []
    for m in _jcode_session(p).get("messages") or []:
        if isinstance(m, dict):
            t, _ = _jcode_text(m)
            if t and pat_s.search(t):
                out.append(_snippet(t, pat_s))
                if len(out) >= max_hits:
                    break
    return out


def grep_dsh(sid, pats_b, pat_s, query, max_hits=2, regex=False):
    d = _dsh_dir(sid)
    if not d:
        return []
    out = []
    for o in _dsh_lines(d):
        if isinstance(o, dict):
            t, _ = _dsh_text(o)
            if t and pat_s.search(t):
                out.append(_snippet(t, pat_s))
                if len(out) >= max_hits:
                    break
    return out


GREPPERS = {"claude": grep_claude, "codex": grep_codex, "agy": grep_agy,
            "opencode": grep_opencode, "devin": grep_devin,
            "aider": grep_aider, "goose": grep_goose, "omp": grep_omp,
            "vibe": grep_vibe, "hermes": grep_hermes,
            "crush": grep_crush, "pi": grep_pi,
            "gemini": grep_gemini, "cmdc": grep_cmdc,
            "qwen": grep_qwen, "droid": grep_droid, "grok": grep_grok,
            "kimi": grep_kimi, "copilot": grep_copilot,
            "cline": grep_cline, "tau": grep_tau,
            "continue": grep_continue, "kilo": grep_kilo,
            "mimo": grep_mimo, "codewhale": grep_codewhale,
            "gptme": grep_gptme, "jcode": grep_jcode,
            "dsh": grep_dsh}


def grep_sessions(query, agents, limit=400, per_session=2, max_rows=300,
                  no_cache=False, regex=False):
    """Body-search collected sessions; one row per match snippet."""
    if not query:
        return []
    try:
        pats_b, pat_s = _grep_pats(query, regex=regex)
    except re.error as e:
        if not regex:
            raise
        print(f"warn: invalid regex {query!r} ({e}); literal fallback",
              file=sys.stderr)
        pats_b, pat_s = _grep_pats(query)
    hits = []
    for r in collect(agents, limit, no_cache=no_cache):
        grep = GREPPERS.get(r["agent"])
        if grep is None:
            continue
        try:
            snippets = grep(r["id"], pats_b, pat_s, query, per_session,
                            regex=regex)
        except Exception as e:
            print(f"warn: grep {r['agent']}:{r['id']}: {e}", file=sys.stderr)
            continue
        for s in snippets:
            rr = dict(r)
            rr["match"] = s
            rr["title"] = f"{r['title']} ▸ {s}" if r["title"] else s
            hits.append(rr)
        if len(hits) >= max_rows:
            break
    return hits


# ---------------- rm / rename ----------------
def _load_titles():
    try:
        with open(TITLES_PATH, encoding="utf-8") as fh:
            d = json.load(fh)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_titles(d):
    os.makedirs(AXS_DATA_DIR, exist_ok=True)
    tmp = TITLES_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(d, fh, ensure_ascii=False, indent=1)
    os.replace(tmp, TITLES_PATH)


def collect(agents, limit, no_cache=False):
    rows = []
    for a in agents:
        try:
            agent_limit = _agent_limit(a, None) if limit is None else limit
            rows.extend(LISTERS[a](limit=agent_limit, no_cache=no_cache))
        except Exception as e:
            print(f"warn: {a}: {e}", file=sys.stderr)
    titles = _load_titles()
    if titles:
        for r in rows:
            t = titles.get(f"{r['agent']}:{r['id']}")
            if t:
                r["title"] = t
    rows.sort(key=lambda r: r["epoch"], reverse=True)
    overall = _overall_limit(limit, agents)
    return rows[:overall]


def fmt_tsv(rows):
    out = []
    for r in rows:
        out.append("\t".join([r["agent"], r["id"], str(r["epoch"]),
                               reltime(r["epoch"]), short_cwd(r["cwd"]),
                               r["cwd"], r["title"]]))
    return "\n".join(out)


def cmd_list(args):
    as_json, agents, limit, no_cache = False, list(AGENTS), None, False
    grep_q = None
    regex = False
    i = 0
    while i < len(args):
        if args[i] == "--json":
            as_json = True
        elif args[i] == "--no-cache":
            no_cache = True
        elif args[i] == "--agent" and i + 1 < len(args):
            i += 1
            agents = [args[i]] if args[i] in AGENTS else []
        elif args[i] == "--limit" and i + 1 < len(args):
            i += 1
            limit = int(args[i])
        elif args[i] == "--grep" and i + 1 < len(args):
            i += 1
            grep_q = args[i]
        elif args[i] == "--regex":
            regex = True
        i += 1
    if grep_q:
        rows = grep_sessions(grep_q, agents, _overall_limit(limit, agents),
                             no_cache=no_cache, regex=regex)
    else:
        rows = collect(agents, limit, no_cache=no_cache)
    if as_json:
        print(json.dumps(rows, ensure_ascii=False))
    elif rows:
        print(fmt_tsv(rows))


def cmd_stats(args):
    """Usage statistics across agents (session metadata only)."""
    as_json = False
    days = 14
    top = 10
    i = 0
    while i < len(args):
        if args[i] == "--json":
            as_json = True
        elif args[i] == "--days" and i + 1 < len(args):
            i += 1
            days = max(1, int(args[i]))
        elif args[i] == "--top" and i + 1 < len(args):
            i += 1
            top = max(1, int(args[i]))
        i += 1
    rows = collect(list(AGENTS), 100000)
    by_agent = {}
    for r in rows:
        a = by_agent.get(r["agent"])
        if a is None:
            a = {"agent": r["agent"], "sessions": 0,
                 "first": r["epoch"], "last": r["epoch"]}
            by_agent[r["agent"]] = a
        a["sessions"] += 1
        a["first"] = min(a["first"], r["epoch"])
        a["last"] = max(a["last"], r["epoch"])
    agents = sorted(by_agent.values(), key=lambda a: -a["sessions"])
    # UTC-day buckets over the trailing `days` days
    daily_counts = {}
    for r in rows:
        d = r["epoch"] // 86400
        daily_counts[d] = daily_counts.get(d, 0) + 1
    today = int(time.time()) // 86400
    daily = [{"date": time.strftime("%Y-%m-%d", time.gmtime(d * 86400)),
              "sessions": daily_counts.get(d, 0)}
             for d in range(today - days + 1, today + 1)]
    cwd_counts = {}
    for r in rows:
        c = r["cwd"]
        if c and c != "?":
            cwd_counts[c] = cwd_counts.get(c, 0) + 1
    top_cwd = [{"cwd": c, "sessions": n}
               for c, n in sorted(cwd_counts.items(),
                                    key=lambda kv: (-kv[1], kv[0]))[:top]]
    if as_json:
        print(json.dumps({"agents": agents, "daily": daily,
                          "top_cwd": top_cwd}, ensure_ascii=False))
        return 0
    out = ["agent\tsessions\tfirst\tlast"]
    for a in agents:
        out.append(f"{a['agent']}\t{a['sessions']}"
                   f"\t{a['first']}\t{a['last']}")
    out.append("date\tsessions")
    for d in daily:
        out.append(f"{d['date']}\t{d['sessions']}")
    out.append("cwd\tsessions")
    for c in top_cwd:
        out.append(f"{c['cwd']}\t{c['sessions']}")
    print("\n".join(out))
    return 0


def cmd_preview(args):
    as_json = "--json" in args
    lines = None
    pos = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--json":
            i += 1
        elif a == "--lines":
            if i + 1 >= len(args):
                print("usage: axs preview <agent> <id> [--json] [--lines N]",
                      file=sys.stderr)
                return 1
            i += 1
            try:
                lines = int(args[i])
            except ValueError:
                print("usage: axs preview <agent> <id> [--json] [--lines N]",
                      file=sys.stderr)
                return 1
            if lines <= 0:
                print("usage: axs preview <agent> <id> [--json] [--lines N]",
                      file=sys.stderr)
                return 1
            i += 1
        elif a.startswith("--lines="):
            try:
                lines = int(a[len("--lines="):])
            except ValueError:
                print("usage: axs preview <agent> <id> [--json] [--lines N]",
                      file=sys.stderr)
                return 1
            if lines <= 0:
                print("usage: axs preview <agent> <id> [--json] [--lines N]",
                      file=sys.stderr)
                return 1
            i += 1
        elif a.startswith("-"):
            print("usage: axs preview <agent> <id> [--json] [--lines N]",
                  file=sys.stderr)
            return 1
        else:
            pos.append(a)
            i += 1
    if len(pos) < 2:
        print("usage: axs preview <agent> <id> [--json] [--lines N]",
              file=sys.stderr)
        return 1
    agent, sid = pos[0], pos[1]
    if agent not in PREVIEWERS:
        print(f"unknown agent: {agent}", file=sys.stderr)
        return 1
    try:
        text = PREVIEWERS[agent](sid, n=lines,
                                 color=False if as_json else None)
    except Exception as e:
        text = f"preview error: {e}"
    if as_json:
        print(json.dumps({"agent": agent, "id": sid, "preview": text}, ensure_ascii=False))
    else:
        print(text)


def cmd_resume(args):
    pos = [a for a in args if not a.startswith("-")]
    if len(pos) < 2:
        print("usage: axs resume <agent> <id>", file=sys.stderr)
        return 1
    agent, sid = pos[0], pos[1]
    if agent not in RESUME_CMD:
        print(f"unknown agent: {agent}", file=sys.stderr)
        return 1
    argv = RESUME_CMD[agent](sid)
    target = _find_session(agent, sid)
    cwd = target["cwd"] if target else None
    if cwd and os.path.isdir(cwd):
        os.chdir(cwd)
    print(f"+ cd {os.getcwd()} && {' '.join(argv)}", file=sys.stderr)
    os.execvp(argv[0], argv)


def cmd_agents():
    disabled = set(CONFIG["providers"]["disabled"])
    for a in ALL_AGENTS:
        if a in disabled:
            print(f"{a}: disabled (config)")
            continue
        try:
            info = STORE_INFO[a]()
        except Exception as e:
            print(f"warn: {a}: {e}", file=sys.stderr)
            info = {"ok": False}
        if info.get("ok"):
            print(f"{a}: ok ({info['count']} sessions, {human_size(info['size'])})")
        else:
            print(f"{a}: not found")


def cmd_grep(args):
    if not shutil.which("fzf"):
        print("axs: fzf not found in PATH", file=sys.stderr)
        return 1
    agents, limit, pos = list(AGENTS), 400, []
    regex = False
    i = 0
    while i < len(args):
        if args[i] == "--agent" and i + 1 < len(args):
            i += 1
            agents = [args[i]] if args[i] in AGENTS else []
        elif args[i] == "--limit" and i + 1 < len(args):
            i += 1
            limit = int(args[i])
        elif args[i] == "--regex":
            regex = True
        elif not args[i].startswith("-"):
            pos.append(args[i])
        i += 1
    q = " ".join(pos).strip()
    if not q:
        print("usage: axs grep <query> [--agent NAME] [--limit N] [--regex]",
              file=sys.stderr)
        return 1
    if not agents:
        return 0
    rows = grep_sessions(q, agents, limit, regex=regex)
    if not rows:
        print(f"axs: no body hits for: {q}", file=sys.stderr)
        return 1
    filt = ""
    if len(agents) == 1:
        filt += f" --agent {agents[0]}"
    if limit != 400:
        filt += f" --limit {limit}"
    if regex:
        filt += " --regex"
    fzf = ["fzf", "--delimiter", "\t", "--ansi",
           "--with-nth", "1,4,5,7",
           "--preview", f"{_self_invoke()} preview {{1}} {{2}}",
           "--preview-window", "right:55%:wrap",
           "--header", f"grep: {q} | enter=resume ctrl-g=new search ctrl-a=all "
                       f"{_GREP_HEADER_SUFFIX} esc=cancel",
           "--prompt", "grep> ",
           "--bind", f'ctrl-g:become:printf "grep> " > /dev/tty; '
                     f'read q < /dev/tty; exec {_self_invoke()} grep{filt} "$q"',
           "--bind", f'ctrl-a:become:exec {_self_invoke()}',
           *_picker_delete_bind(AGENTS)]
    fzf.extend(CONFIG["fzf"]["extra_args"])
    env = os.environ.copy()
    env["AXS_PREVIEW_COLOR"] = "1"
    p = _run_fzf(fzf, fmt_tsv(rows) + "\n", env)
    sel = (p.stdout or "").strip()
    if p.returncode != 0 or not sel:
        return 0
    parts = sel.split("\t")
    return cmd_resume([parts[0], parts[1]])


def _find_session(agent, sid):
    """Single-row lookup for one session id (no full enumeration).

    Used for resume cwd resolution and rm/rename existence checks.
    Returns the session row dict, or None when the id is unknown.
    """
    lookup = _SESSION_LOOKUPS.get(agent)
    if lookup is None:
        return None
    try:
        row = lookup(sid)
    except Exception as e:
        print(f"warn: {agent}: {e}", file=sys.stderr)
        return None
    if row is None:
        return None
    titles = _load_titles()
    t = titles.get(f"{agent}:{sid}")
    if t:
        row["title"] = t
    return row


_SESSION_LOOKUPS = {"claude": _lookup_claude, "codex": _lookup_codex,
                    "gemini": _lookup_gemini, "cmdc": _lookup_cmdc,
                    "agy": _lookup_agy, "opencode": _lookup_opencode,
                    "devin": _lookup_devin, "aider": _lookup_aider,
                    "goose": _lookup_goose, "omp": _lookup_omp,
                    "vibe": _lookup_vibe, "hermes": _lookup_hermes,
                    "crush": _lookup_crush, "pi": _lookup_pi,
                    "qwen": _lookup_qwen, "droid": _lookup_droid,
                    "grok": _lookup_grok, "kimi": _lookup_kimi,
                    "copilot": _lookup_copilot,
                    "cline": _lookup_cline, "tau": _lookup_tau,
                    "continue": _lookup_continue, "kilo": _lookup_kilo,
                    "mimo": _lookup_mimo, "codewhale": _lookup_codewhale,
                    "gptme": _lookup_gptme, "jcode": _lookup_jcode,
                    "dsh": _lookup_dsh}


def _confirm(prompt, assume_yes):
    if assume_yes:
        return True
    try:
        ans = input(prompt)
    except EOFError:
        print("\nax: aborted (non-interactive stdin; pass --yes to skip)",
              file=sys.stderr)
        return False
    return ans.strip().lower() in ("y", "yes")


def _rm_argv(agent, sid, hard):
    if agent == "devin":
        return ["devin", "rm", "--force", sid]
    if agent == "codex":
        if hard:
            return ["codex", "delete", "--force", sid]
        return ["codex", "archive", sid]
    if agent == "goose":
        # goose session remove has no --yes flag; it shows an interactive
        # confirm dialog that needs a tty. _run_tty() answers it after axs's
        # own confirmation has already passed.
        return ["goose", "session", "remove", "--session-id", sid]
    if agent == "opencode":
        return ["opencode", "session", "delete", sid]
    return None


# providers whose rm CLI needs a tty (interactive confirm dialog)
_RM_TTY_AGENTS = {"goose": {"expect": r"delete these sessions", "answer": "y"}}


def _run_tty(argv, expect=None, answer="y", timeout=30):
    """Run argv under a pty; after `expect` appears in output, write `answer`.

    Returns (returncode, combined output). On timeout the child is killed
    and 124 is returned (same convention as timeout(1)).
    """
    import pty
    import select
    import signal

    master, slave = pty.openpty()
    try:
        p = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave,
                             close_fds=True, start_new_session=True)
    except OSError as e:
        os.close(master)
        os.close(slave)
        print(f"warn: {argv[0]}: {e}", file=sys.stderr)
        return 127, ""
    os.close(slave)
    buf = b""
    answered = expect is None
    deadline = time.monotonic() + timeout
    try:
        while True:
            if not answered and expect:
                m = re.search(expect, buf.decode(errors="replace", encoding="utf-8"))
                if m:
                    os.write(master, (answer + "\r").encode())
                    answered = True
            r, _, _ = select.select([master], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    chunk = b""
                if chunk:
                    buf += chunk
                elif p.poll() is not None:
                    break
            if p.poll() is not None:
                # drain remaining output
                while True:
                    r, _, _ = select.select([master], [], [], 0.1)
                    if not r:
                        break
                    try:
                        chunk = os.read(master, 65536)
                    except OSError:
                        break
                    if not chunk:
                        break
                    buf += chunk
                break
            if time.monotonic() > deadline:
                p.kill()
                p.wait()
                return 124, buf.decode(errors="replace", encoding="utf-8")
    finally:
        try:
            os.close(master)
        except OSError:
            pass
        if p.poll() is None:
            p.kill()
            p.wait()
    return (p.returncode if p.returncode is not None else 124,
            buf.decode(errors="replace", encoding="utf-8"))


def cmd_rm(args):
    yes = "--yes" in args or "-y" in args
    hard = "--hard" in args
    pos = [a for a in args if not a.startswith("-")]
    if len(pos) < 2:
        print("usage: axs rm <agent> <id> [--yes] [--hard]", file=sys.stderr)
        return 1
    agent, sid = pos[0], pos[1]
    if agent not in AGENTS:
        print(f"unknown agent: {agent}", file=sys.stderr)
        return 1
    argv = _rm_argv(agent, sid, hard)
    if argv is None:
        print(f"axs: rm not supported for {agent} "
              f"(supported: devin, codex, goose, opencode)",
              file=sys.stderr)
        return 2
    target = _find_session(agent, sid)
    if target is None:
        print(f"axs: {agent} session not found: {sid}", file=sys.stderr)
        return 1
    if not _confirm(f"axs: remove {agent} session {sid} "
                    f"\"{target['title']}\"? [y/N] ", yes):
        print("axs: aborted", file=sys.stderr)
        return 1
    if shutil.which(argv[0]) is None:
        print(f"axs: {argv[0]} not found in PATH", file=sys.stderr)
        return 1
    print(f"+ {' '.join(argv)}", file=sys.stderr)
    tty = _RM_TTY_AGENTS.get(agent)
    if tty:
        rc, _out = _run_tty(argv, expect=tty["expect"], answer=tty["answer"])
        if rc == 124:
            print(f"warn: {' '.join(argv)} timed out", file=sys.stderr)
        elif rc != 0:
            print(f"warn: {' '.join(argv)} exited {rc}", file=sys.stderr)
        return rc
    p = subprocess.run(argv)
    if p.returncode != 0:
        print(f"warn: {' '.join(argv)} exited {p.returncode}", file=sys.stderr)
    return p.returncode


def cmd_rename(args):
    name, pos, i = None, [], 0
    while i < len(args):
        if args[i] == "--name" and i + 1 < len(args):
            i += 1
            name = args[i]
        elif not args[i].startswith("-"):
            pos.append(args[i])
        i += 1
    if len(pos) < 2 or name is None:
        print('usage: axs rename <agent> <id> --name "new title" '
              '(empty name clears the alias)', file=sys.stderr)
        return 1
    agent, sid = pos[0], pos[1]
    if agent not in AGENTS:
        print(f"unknown agent: {agent}", file=sys.stderr)
        return 1
    if _find_session(agent, sid) is None:
        print(f"axs: {agent} session not found: {sid}", file=sys.stderr)
        return 1
    name = clean_title(name)
    titles = _load_titles()
    key = f"{agent}:{sid}"
    if name:
        titles[key] = name
        _save_titles(titles)
        print(f"axs: {agent} {sid} display title -> {name}")
    else:
        if titles.pop(key, None) is not None:
            _save_titles(titles)
        print(f"axs: {agent} {sid} display title cleared")
    return 0


# fzf 0.44-compatible ctrl-d binding: re-exec axs rm on the selected row.
# No --yes — axs's own confirm prompt still runs (see cmd_rm).
_PICKER_HEADER_SUFFIX = "ctrl-d=delete"
_GREP_HEADER_SUFFIX = "ctrl-d=delete"


def _picker_delete_bind(rm_agents):
    """Build the fzf `ctrl-d:become` argv piece that re-execs axs rm.

    fzf replaces {1} {2} with the selected row's agent and id columns.
    After axs rm returns, the picker restarts so the list reflects the
    deletion.
    """
    return ["--bind",
            f'ctrl-d:become:exec {_self_invoke()} rm {{1}} {{2}}; '
            f'exec {_self_invoke()}']


def _run_fzf(fzf_argv, input_text, env):
    """Run fzf with input on stdin, returning the completed process.

    Pipes default to the legacy ANSI code page on Windows (cp932 on
    Japanese systems), so any session title with a character outside it
    kills the stdin writer thread and fzf sees no rows at all. UTF-8 is
    forced on both directions; fzf treats its input/output as UTF-8.
    """
    return subprocess.run(fzf_argv, input=input_text, capture_output=False,
                          stdout=subprocess.PIPE, env=env,
                          encoding="utf-8", errors="replace")


def _self_invoke():
    """Shell fragment re-invoking axs from fzf preview/become actions.

    Windows has no shebang support, so cmd cannot execute the bare
    extension-less script; go through the Python interpreter explicitly.
    """
    if sys.platform == "win32":
        return f'"{sys.executable}" "{SELF}"'
    return f'"{SELF}"'


def cmd_picker():
    if not shutil.which("fzf"):
        print("axs: fzf not found in PATH", file=sys.stderr)
        return 1
    rows = collect(list(AGENTS), None)
    if not rows:
        print("axs: no sessions found", file=sys.stderr)
        return 1
    tsv = fmt_tsv(rows)
    # cols: 1 agent, 2 id, 3 epoch, 4 reltime, 5 short_cwd, 6 cwd, 7 title
    # fzf 0.44: `transform` is unavailable, so ctrl-g re-execs axs via become.
    fzf = ["fzf", "--delimiter", "\t", "--ansi",
           "--with-nth", "1,4,5,7",
           "--preview", f"{_self_invoke()} preview {{1}} {{2}}",
           "--preview-window", "right:55%:wrap",
           "--header", f"{'/'.join(AGENTS)} | enter=resume ctrl-g=body-search "
                       f"{_PICKER_HEADER_SUFFIX} esc=cancel",
           "--prompt", "axs> ",
           "--bind", f'ctrl-g:become:printf "grep> " > /dev/tty; '
                     f'read q < /dev/tty; exec {_self_invoke()} grep "$q"',
           *_picker_delete_bind(AGENTS)]
    fzf.extend(CONFIG["fzf"]["extra_args"])
    env = os.environ.copy()
    env["AXS_PREVIEW_COLOR"] = "1"
    p = _run_fzf(fzf, tsv + "\n", env)
    sel = (p.stdout or "").strip()
    if p.returncode != 0 or not sel:
        return 0
    agent, sid = sel.split("\t")[0], sel.split("\t")[1]
    return cmd_resume([agent, sid])


def _harden_streams():
    """Make stdout/stderr UTF-8 so Japanese/emoji payloads do not crash on
    Windows, where a piped stdout defaults to the legacy ANSI code page
    (cp932 on Japanese Windows) and raises UnicodeEncodeError."""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="backslashreplace")
        except (AttributeError, ValueError):
            pass


def main():
    _harden_streams()
    args = sys.argv[1:]
    if not args:
        return cmd_picker()
    cmd, rest = args[0], args[1:]
    if cmd == "list":
        return cmd_list(rest)
    if cmd == "grep":
        return cmd_grep(rest)
    if cmd == "preview":
        return cmd_preview(rest)
    if cmd == "stats":
        return cmd_stats(rest)
    if cmd == "resume":
        return cmd_resume(rest)
    if cmd == "rm":
        return cmd_rm(rest)
    if cmd == "rename":
        return cmd_rename(rest)
    if cmd == "agents":
        return cmd_agents()
    if cmd in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    print(f"unknown command: {cmd}\n{__doc__}", file=sys.stderr)
    return 1


CONFIG = load_config()
AGENTS = _active_agents()

if __name__ == "__main__":
    sys.exit(main() or 0)
