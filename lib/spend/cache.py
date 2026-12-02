"""Classify every API call's cache behaviour: why was context written instead of read?"""
import json, os
from datetime import datetime

# Claude Code transcripts: $CLAUDE_CONFIG_DIR/projects, else ~/.claude/projects
ROOT = os.path.join(os.path.expanduser(os.environ.get("CLAUDE_CONFIG_DIR", "").strip() or "~/.claude"), "projects")


def ts(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def compacted(prev_ctx, ctx):
    """compact.py's compaction rule: the context fell below 60% of a call over 100k just before it."""
    return prev_ctx > 100000 and ctx < 0.6 * prev_ctx


def add_call(calls, line, side):
    """Fold one transcript line into calls {message id: [t, in, cw, cw1, cr, out, model, sidechain, tool names]}; a
    message logged in several lines keeps the largest counts."""
    if '"type":"assistant"' not in line or '"usage"' not in line:
        return
    try:
        o = json.loads(line)
    except Exception:
        return
    m = o.get("message") or {}
    u = m.get("usage") or {}
    t = ts(o.get("timestamp", ""))
    mid = m.get("id")
    if not mid or t is None or m.get("model", "").startswith("<"):
        return
    cc = u.get("cache_creation") or {}
    e = calls.get(mid)
    row = [t, u.get("input_tokens") or 0, u.get("cache_creation_input_tokens") or 0,
           cc.get("ephemeral_1h_input_tokens") or 0, u.get("cache_read_input_tokens") or 0,
           u.get("output_tokens") or 0, m.get("model", "?"), side or bool(o.get("isSidechain")), {b.get("name") for b in (m.get("content") or []) if isinstance(b, dict) and b.get("type") == "tool_use"}]
    if e is None:
        calls[mid] = row
    else:
        for i in (1, 2, 3, 4, 5):
            e[i] = max(e[i], row[i])
        e[8] |= row[8]


def scan(path):
    calls = {}
    side = "/subagents/" in path
    try:
        f = open(path, "r", errors="replace")
    except OSError:
        return path, side, []
    for line in f:
        add_call(calls, line, side)
    return path, side, [(k, *v) for k, v in calls.items()]

