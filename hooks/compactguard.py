#!/bin/sh
''''exec "${0%"${0##*/}"}../lib/python3" "$0" "$@" # ''' # sh runs this line (lib/python3 picks the interpreter); Python reads a string
"""PreCompact and SessionStart hook: keeps a session's compaction summary from growing without bound.

A summary is copied forward on every compaction, so anything it restates is paid for again each
time (output tokens to write it, then input tokens on every call). When the previous summary is
over BUDGET characters this hook saves it to an archive directory next to the transcript and prints
instructions, which Claude Code appends to the summary prompt: keep what binds unfinished work,
point at the archive for the rest. Under the budget it prints nothing and compaction is untouched.

Standing rules are the part that is retyped unchanged, so the session keeps them in a file beside the
archive (this hook only reads it). While the file holds text, PreCompact tells every summary to leave
the rules out, and SessionStart after a compaction loads them again, in two parts because Claude Code
caps each hook's output: this script prints part 1, compactguard-part2.sh (`--part2`) prints part 2.

Always exits 0: exit 2 would block the compaction. `compactguard.py --test` runs the self-check.
"""
import json, os, sys, time

BUDGET = 50_000   # characters; above this the previous summary is archived and the next one is capped
TARGET = 35_000
RULES_TARGET = 25_000   # the cap while the standing rules are in their file
# Claude Code 2.1.358 shows a hook's output up to 10,000 UTF-16 units, counted live: 10,000 two-byte letters pass,
# 6,000 emoji (two units each) do not. Over it the session gets a 2,000-character preview.
PART = 9_799
LIMIT = 18_500   # what both parts hold for any sane path length; named to the session


def last_summary(path):
    text = None
    with open(path, errors="replace") as f:
        for line in f:
            if "isCompactSummary" not in line or line.startswith('{"type":"api-request'):
                continue
            try:
                o = json.loads(line)
            except ValueError:
                continue
            if o.get("isCompactSummary"):
                c = (o.get("message") or {}).get("content")
                text = c if isinstance(c, str) else "".join(b.get("text", "") for b in c or [] if isinstance(b, dict))
    return text


def warn(e):
    print(f"compactguard: {e}", file=sys.stderr)


def rules_path(path):
    return os.path.join(os.path.splitext(path)[0], "standing-rules.md")


def read_rules(path):
    """The standing rules, or "" when there is no file, it is blank, or it cannot be read."""
    try:
        with open(rules_path(path), encoding="utf-8", errors="replace", newline="") as f:
            text = f.read()
        return text if text.strip() else ""
    except FileNotFoundError:
        return ""
    except OSError as e:
        warn(e)
        return ""


def archive(path, now=None):
    """Saves the last summary when it is over the budget: (its length, the archive folder, the saved file) or None."""
    text = last_summary(path)
    if not text or len(text) <= BUDGET:
        return None
    arch = os.path.join(os.path.splitext(path)[0], "compact-archive")
    os.makedirs(arch, mode=0o700, exist_ok=True)  # the transcripts beside it are 0600
    saved = os.path.join(arch, time.strftime("summary-%Y%m%dT%H%M%SZ.md", time.gmtime(now)))
    with os.fdopen(os.open(saved, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(text)
    return len(text), arch, saved


def over_budget(n, arch, saved):
    return f"The previous summary of this conversation was {n:,} characters, over the {BUDGET:,} budget. A summary is copied forward on every compaction, so its length is paid for again each time. Its full text is saved at {saved}; earlier ones are in {arch}.\n"


def drop_finished(arch):
    return f"""- Do not restate rules, history or detail that concern only finished or closed work. Write this one line instead: "Rules and history of finished work are archived in {arch}; search it (rg '<entry id or keyword>' {arch}) before reopening or re-dispatching anything this summary does not describe."\n"""


def instructions(path, now=None, agent=False):
    if not agent and read_rules(path):
        try:
            old = archive(path, now)
        except Exception as e:  # noqa: BLE001  the rules are still loaded again, so the summary must still hear it
            warn(e)
            old = None
        return f"""{over_budget(*old) if old else ""}The session's standing rules are in {rules_path(path)} and are loaded again right after this compaction.
Write this summary in at most {RULES_TARGET:,} characters in all:
- Begin it with this line: "The standing rules are in {rules_path(path)}. If they are not in front of you, read that file; if it is gone, tell the user."
- Do not restate or paraphrase any rule that is in that file.
- Put only what changed since under the heading "Changes to the standing rules": additions with the user's words verbatim, and what no longer holds. Leave the heading out when nothing changed.
- Keep in full: every rule that binds open or in-progress work and is not in that file, the pending tasks, the state of every entry or task that is still open or in progress, the current work and the next step.
{drop_finished(old[1]) if old else ""}- Go over the limit rather than lose something about unfinished work."""
    old = archive(path, now)
    if not old:
        return ""
    return f"""{over_budget(*old)}Write this summary in at most {TARGET:,} characters:
- Keep in full: the session's role, the user's standing instructions that apply to all work, every rule that binds an entry or task that is still open or in progress, the pending tasks, the current work and the next step.
{drop_finished(old[1])}- Quote a standing instruction of the user verbatim, but once.
- Never shorten what concerns unfinished work to meet the budget: drop finished work first, and go over the budget if that is still not enough."""


def units(s):
    return len(s.encode("utf-16-le")) // 2


def fit(s, room):
    """How many characters of s fit in room UTF-16 units; never half of a pair."""
    return len(s.encode("utf-16-le")[:2 * room].decode("utf-16-le", "ignore"))


def at_line_end(s, room):
    n = fit(s, room)
    return s.rfind("\n", 0, n) + 1 or n   # a line longer than the part is cut inside


def load(path, part):
    """What SessionStart prints after a compaction: this part of the rules, or the ask to make the file."""
    text, file = read_rules(path), rules_path(path)
    if not text and os.path.exists(file) and not os.access(file, os.R_OK):   # the summary may have left its rules out
        return "" if part == 2 else f"The standing rules of this session in {file} cannot be read. Make the file readable and read it now: the summary may not repeat those rules.\n"
    if not text:
        # The new summary is not in the transcript yet (seen live, 2.1.358): this reads the size of the one before it.
        if part == 2 or len(last_summary(path) or "") <= BUDGET:
            return ""
        return f"""Compaction summaries of this session have passed {BUDGET:,} characters, and much of that is standing rules retyped each time. Copy the standing rules that still bind (the session's role, the user's standing instructions, gates, constraints) from the summary, word for word, into {file} now: file mode 0600, at most {LIMIT:,} characters, no secrets, no project work state. From then on they are loaded after each compaction and summaries leave them out.\n"""
    head = "Standing rules of this session{}, loaded again after the compaction from " + file + """. They bind as before.
If the summary lists "Changes to the standing rules", apply them to that file now.\n"""
    one = head.format("")
    if units(one + text) <= PART:
        return one + text if part == 1 else ""
    one, two = head.format(", part 1 of 2"), "Standing rules of this session, part 2 of 2.\n"
    room1, room2 = PART - units(one), PART - units(two)
    n, most = at_line_end(text, room1), fit(text, room1)
    if units(text[n:]) > room2 >= units(text[most:]):
        n = most   # a border inside a line, when only that shows the whole file
    if part == 1:
        return one + text[:n]
    rest = text[n:]
    if units(rest) <= room2:
        return two + rest

    def missing(k):
        return f"\n{k:,} characters of the standing rules are not shown. Read {file} with the Read tool now, then trim it under {LIMIT:,} characters."
    n = at_line_end(rest, room2 - units(missing(len(rest))))
    return two + rest[:n] + missing(len(rest) - n)


def self_check():
    import shutil, tempfile
    d = tempfile.mkdtemp()
    p = os.path.join(d, "s.jsonl")

    def write(n):
        with open(p, "w") as f:
            f.write(json.dumps({"type": "user", "isCompactSummary": True, "message": {"content": "old"}}) + "\n")
            f.write(json.dumps({"type": "user", "isCompactSummary": True, "message": {"content": [{"type": "text", "text": "x" * n}]}}) + "\n")
    try:
        write(BUDGET)
        assert instructions(p) == "" and not os.path.exists(os.path.join(d, "s", "compact-archive"))
        write(BUDGET + 1)
        out = instructions(p, 0)
        saved = os.path.join(d, "s", "compact-archive", "summary-19700101T000000Z.md")
        assert saved in out and open(saved).read() == "x" * (BUDGET + 1)
        assert os.stat(saved).st_mode & 0o777 == 0o600 and os.stat(os.path.dirname(saved)).st_mode & 0o777 == 0o700
        # a missing transcript raises; the hook's main catches it and still exits 0
        try:
            instructions(os.path.join(d, "missing.jsonl"))
            raise AssertionError("missing transcript did not raise")
        except FileNotFoundError:
            pass
    finally:
        shutil.rmtree(d, ignore_errors=True)
    print("compactguard: all checks passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--test"]:
        self_check()
        sys.exit(0)
    try:
        d = json.load(sys.stdin)
        path, agent = d.get("transcript_path") or "", bool(d.get("agent_id"))
        if not path:
            raise ValueError("no transcript_path")
        if d.get("hook_event_name") != "SessionStart":
            out = instructions(path, agent=agent)
            out += "\n" if out else ""
        elif d.get("source") == "compact" and not agent:
            out = load(path, 2 if sys.argv[1:] == ["--part2"] else 1)
        else:
            out = ""
        sys.stdout.buffer.write(out.encode("utf-8", "replace"))
    except Exception as e:  # noqa: BLE001  a broken hook must never block or fail a compaction
        warn(e)
    sys.exit(0)
