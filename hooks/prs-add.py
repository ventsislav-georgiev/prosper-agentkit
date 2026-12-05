#!/bin/sh
''''exec "${0%"${0##*/}"}../lib/python3" "$0" "$@" # ''' # sh runs this line (lib/python3 picks the interpreter); Python reads a string
"""PostToolUse hook for Bash: feeds the dch-bridge's pull request state.

When a `gh pr create` command finishes, each pull request URL it printed (https, a host with no user or port, then
owner, repo, `pull` and a number as the path, no query or fragment) is handed to `dch-bridge/prs.mjs add <session id>`
on stdin. Any host passes, so GitHub Enterprise works. Anything else adds nothing. Always exits 0 and prints nothing.
#2398: a `gh pr create` whose result shows no PR URL (`| tail -2` kept a notice gh prints after it, `> file`, a wrapper
script) is resolved by its head branch instead. What is understood, and nothing more:
- the command: `gh pr create` (gh by any path) as the first word of a command, that is at the start of the text or
  after a newline, `;`, `&&`, `||`, `|`, `&` or `(`, after any leading VAR=value words. A line that only mentions it
  (`echo gh pr create`, a quoted string, a comment) and `--help`/`-h` anywhere in its words do nothing. Wrappers
  (sudo, env, time, xargs, bash -c, `gh -R x pr create`) and shell keywords (`then`, `do`) are not understood.
- its flags, up to the first newline, `;`, `&&`, `||`, `|` or redirect: `--head X`, `--head=X`, `-H X`, `-HX` (an
  `owner:` prefix dropped; the value is always a branch, even when all digits) and `--repo OWNER/REPO`, `--repo
  HOST/OWNER/REPO`, the `=` form, `-R X`, `-RX`. A value of --title/--body/--base/... is skipped, never read as a flag.
- the directory: each `cd <dir>` command (one plain argument, ended by `&&` or `;`) before it, a relative <dir> taken
  from the event's cwd (or the previous cd); the event's cwd only when there is no cd. A cd in ( ) counts like any
  other. Any other cd (`cd -`, `cd a || ...`, `cd $X`) leaves it unresolved.
Else the branch checked out in that directory is used, and the repo is the one gh infers there. A detached child of
this script (`--resolve`) asks `gh pr view <head> --json url,state` (`gh pr list --head <head>` for an all-digit head,
which `pr view` would read as a PR number) and adds the URL if the PR is open, so the hook never waits on the network.
PRS_HOOK_NODE names the command that runs prs.mjs (default: node), PRS_HOOK_GH the gh (default: gh on PATH, then
/opt/homebrew/bin, /usr/local/bin); the rows are tests/prs-hook.test.sh.
"""
import json, os, re, shlex, shutil, subprocess, sys
from urllib.parse import urlsplit

PATH = re.compile(r"/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+")
SID = re.compile(r"[A-Za-z0-9-]+")
HEAD = re.compile(r"(?!-)[A-Za-z0-9._/-]{1,200}")
REPO = re.compile(r"(?!-)([A-Za-z0-9.-]+/)?[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")  # [HOST/]OWNER/REPO
CREATE = re.compile(r"(^|[\s;&|(/])gh\s+pr\s+create\b")  # gh run as a command, not `rg 'gh pr create'`
OPS = set("();<>|&")
SEP = set("();&|")  # a run of only these ends a command; a redirect (> <) ends the flags but not the command
VALUE_FLAGS = {"--title", "-t", "--body", "-b", "--base", "-B", "--label", "-l", "--assignee", "-a", "--reviewer", "-r",
               "--milestone", "-m", "--project", "-p", "--body-file", "-F", "--template", "-T"}
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
PRS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "dch-bridge", "prs.mjs")


def pr_url(tok):
    try:
        u = urlsplit(tok)
        return (u.scheme == "https" and u.netloc != "" and "@" not in u.netloc and ":" not in u.netloc
                and not u.query and not u.fragment and "?" not in tok and "#" not in tok and PATH.fullmatch(u.path) is not None)
    except ValueError:
        return False


def urls(event):
    if not isinstance(event, dict) or not isinstance(event.get("tool_input"), dict):
        return []
    if "gh pr create" not in str(event["tool_input"].get("command", "")):
        return []
    r = event.get("tool_response")
    out = r.get("stdout") if isinstance(r, dict) else r
    if not isinstance(out, str):
        return []
    found = []
    for tok in out.split():
        if pr_url(tok) and tok not in found:
            found.append(tok)
    return found


def words(command):
    """The command's words as shlex reads them, a newline an unquoted `;`, comments and line continuations dropped."""
    out, q, i = [], "", 0
    while i < len(command):
        c = command[i]
        if q:
            out.append(c)
            if c == "\\" and q == '"' and i + 1 < len(command):
                i += 1
                out.append(command[i])
            elif c == q:
                q = ""
        elif c in "'\"":
            q = c
            out.append(c)
        elif c == "\\" and command[i + 1:i + 2] == "\n":
            i += 1
            out.append(" ")
        elif c == "\\":
            out.append(command[i:i + 2])
            i += 1
        elif c == "\n":
            out.append(" ; ")
        elif c == "#" and (not out or out[-1] in " \t;&|("):
            while i + 1 < len(command) and command[i + 1] != "\n":
                i += 1
        else:
            out.append(c)
        i += 1
    lex = shlex.shlex("".join(out), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


def target(command, cwd):
    """(head or "", repo or "", dir) for the first `gh pr create` in command; None when it cannot be resolved safely.
    head "" means the branch checked out in dir."""
    try:
        toks = words(command)
    except ValueError:
        return None
    d, at, start, i = cwd, None, True, 0
    while i < len(toks) and at is None:
        t = toks[i]
        if set(t) <= SEP:
            start = True
        elif set(t) <= OPS:
            start = False
        elif start and ASSIGN.match(t):
            pass
        elif start and os.path.basename(t) == "gh" and toks[i + 1:i + 3] == ["pr", "create"]:
            at = i
        elif start and t == "cd":
            j = i + 1
            while j < len(toks) and not set(toks[j]) <= OPS:
                j += 1
            if j != i + 2 or toks[i + 1].startswith("-") or j >= len(toks) or toks[j] not in ("&&", ";"):
                return None
            if toks[i + 1].startswith("~") and toks[i + 1] != "~" and not toks[i + 1].startswith("~/"):
                return None  # ~user: refresh.mjs (node) cannot resolve another user's home, so both refuse it
            arg = os.path.expanduser(toks[i + 1])
            if not os.path.isabs(arg):
                if not isinstance(d, str) or not os.path.isabs(d):
                    return None
                arg = os.path.join(d, arg)
            d, i = os.path.normpath(arg), j - 1
            start = False
        else:
            start = False
        i += 1
    if at is None:
        return None
    head = repo = ""
    i = at + 3
    while i < len(toks) and not set(toks[i]) <= OPS:
        t, nxt = toks[i], (toks[i + 1] if i + 1 < len(toks) else "")
        if t in ("--help", "-h"):
            return None
        if t in VALUE_FLAGS:
            i += 2
            continue
        if t in ("--head", "-H", "--repo", "-R"):
            k, v, i = t, nxt, i + 2
        elif t.startswith(("--head=", "--repo=")):
            k, v, i = t.split("=", 1)[0], t.split("=", 1)[1], i + 1
        elif t.startswith(("-H", "-R")) and not t.startswith("--"):
            k, v, i = t[:2], t[2:], i + 1
        else:
            i += 1
            continue
        if k in ("--head", "-H"):
            head = v.split(":", 1)[1] if ":" in v else v
            if not HEAD.fullmatch(head):
                return None
        elif not REPO.fullmatch(v):
            return None
        else:
            repo = v
    if not isinstance(d, str) or not os.path.isabs(d) or not os.path.isdir(d):
        return None
    return head, repo, d


def find(tool):
    if tool == "gh" and os.environ.get("PRS_HOOK_GH"):
        return os.environ["PRS_HOOK_GH"] if os.access(os.environ["PRS_HOOK_GH"], os.X_OK) else None
    return shutil.which(tool, path=os.environ.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin")


def add(sid, u):
    # argv list, no shell; the URL goes on stdin (the add entry reads it there), never into argv
    subprocess.run([os.environ.get("PRS_HOOK_NODE") or "node", PRS, "add", sid], input=u + "\n",
                   text=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=8)


def resolve(sid, head, repo, d):
    """The detached child: head ("" = dir's branch) -> its open PR's URL -> prs.mjs add."""
    gh = find("gh")
    if not gh or not SID.fullmatch(sid) or (repo and not REPO.fullmatch(repo)):
        return
    if not head:
        git = find("git")
        if not git:
            return
        head = subprocess.run([git, "-C", d, "branch", "--show-current"], capture_output=True, text=True, timeout=5).stdout.strip()
    if not HEAD.fullmatch(head):
        return
    # all digits: `pr view` would read a PR number, so ask the list for that head branch
    argv = ["pr", "list", "--head", head, "--state", "open", "--limit", "1"] if head.isdigit() else ["pr", "view", head]
    out = subprocess.run([gh, *argv, *(["-R", repo] if repo else []), "--json", "url,state"], cwd=d,
                         stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20).stdout
    pr = json.loads(out)
    if head.isdigit() and isinstance(pr, list):
        pr = pr[0] if pr else None
    if isinstance(pr, dict) and pr.get("state") == "OPEN" and isinstance(pr.get("url"), str) and pr_url(pr["url"]):
        add(sid, pr["url"])


def main():
    try:
        event = json.load(sys.stdin)
        sid = event.get("session_id")
        if not isinstance(sid, str) or not SID.fullmatch(sid):
            return
        found = urls(event)
        for u in found:
            add(sid, u)
        command = str((event.get("tool_input") or {}).get("command", ""))
        if found or not CREATE.search(command):
            return
        t = target(command, event.get("cwd"))
        if t is None or not find("gh"):
            return
        # detached: own session, no pipes held, so Claude Code never waits on gh or the network
        subprocess.Popen([sys.executable, "-I", "-B", os.path.abspath(__file__), "--resolve", sid, *t], cwd=t[2],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True, close_fds=True)
    except Exception:
        pass


if __name__ == "__main__":
    if sys.argv[1:2] == ["--resolve"] and len(sys.argv) == 6:
        try:
            resolve(*sys.argv[2:6])
        except Exception:
            pass
    else:
        main()
    sys.exit(0)
