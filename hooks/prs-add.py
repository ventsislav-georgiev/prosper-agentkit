#!/bin/sh
''''exec "${0%"${0##*/}"}../lib/python3" "$0" "$@" # ''' # sh runs this line (lib/python3 picks the interpreter); Python reads a string
"""PostToolUse hook for Bash: feeds the dch-bridge's pull request state.

When a `gh pr create` command finishes, each pull request URL it printed (https, a host with no user or port, then
owner, repo, `pull` and a number as the path, no query or fragment) is handed to `dch-bridge/prs.mjs add <session id>`
on stdin. Any host passes here, so GitHub Enterprise works (prs.mjs add refuses a host gh has no login for). Anything else adds
nothing. #2454: only a call that runs gh pr create as a command (runs_create, the rule below) counts: a heredoc body,
a quoted string or `rg 'gh pr create'` that prints a pull URL adds nothing. Always exits 0 and prints nothing.
#2398: a `gh pr create` whose result shows no PR URL (`| tail -2` kept a notice gh prints after it, `> file`, a wrapper
script) is resolved by its head branch instead. What is understood, and nothing more:
- the command: `gh pr create` (gh by any path) as the first word of a command, that is at the start of the text or
  after a newline, `;`, `&&`, `||`, `|`, `&` or `(`, after any leading VAR=value words. A line that only mentions it
  (`echo gh pr create`, a quoted string, a comment) and `--help`/`-h` anywhere in its words do nothing. Only unquoted,
  unescaped ( ) ; & | < > are operators: a quoted or backslash-escaped one (`echo "&&"`, `echo ")"`, `\\;`) is a word
  character, which a cd folder keeps (`cd "a(b)"`) and a head or repo refuses. Wrappers (sudo, env, time, xargs,
  bash -c, `gh -R x pr create`) and shell keywords (`then`, `do`) are not understood.
- its flags, up to the first newline, `;`, `&&`, `||`, `|`, `(` or `)`: `--head X`, `--head=X`, `-H X`, `-HX` (an
  `owner:` prefix dropped; the value is always a branch, even when all digits) and `--repo OWNER/REPO`, `--repo
  HOST/OWNER/REPO`, the `=` form, `-R X`, `-RX`, and a cluster of the booleans d f w e ending in a value letter (`-dH X`,
  `-dHX`, `-eH X`; another letter in a cluster leaves it unresolved). A value of --title/--body/--recover/... is skipped,
  never read as a flag. A redirect and its target (`> f`, `>f`, `>>`, `<`, `2>`, `&>`, `2>&1`, `>|`, `<<EOF`, `<<<`) are
  skipped; any other operator among them (`>(`) leaves it unresolved, and so does what gh itself refuses: a word that
  is neither a flag nor a flag's value (gh pr create takes no arguments), or a value flag with no word after it.
- heredocs: the lines after a line with `<<WORD`, `<<-WORD` (leading tabs stripped), `<<'WORD'` or `<<"WORD"` (several
  in order), up to the line that is WORD, are data, never commands; an unterminated one makes the rest data. The opener
  line is a command. `<<<` is a here-string, not a heredoc.
- the directory: each `cd <dir>` command (one plain argument, ended by `&&`, `;` or a subshell's `)`) before it, a
  relative <dir> taken from the event's cwd (or the previous cd); the event's cwd only when there is no cd. A cd inside
  ( ) counts up to its matching ) only; a ) with no ( leaves it unresolved. Any other cd (`cd -`, `cd a || ...`,
  `cd $X`) leaves it unresolved.
Else the branch checked out in that directory is used, and the repo is the one gh infers there. A detached child of
this script (`--resolve`) asks `gh pr view <head> --json url,state` (`gh pr list --head <head>` for an all-digit head,
which `pr view` would read as a PR number) and adds the URL if the PR is open, so the hook never waits on the network.
#2528 step 3: a command that changes a pull request, `git push` (after any -C X / -c X; not with --dry-run or -n) or
`gh pr create|merge|ready` (not with --help or -h), found by the same command-word rule as gh pr create above, asks the
shared PR poller for a pass now: the hook stamps <kit state>/hud/prs-poller.trigger itself (dch-bridge/lib/trigger.mjs
requestPass; the folder rule is lib/config-dir.mjs kitStateDir) and, inside dch (DCH_SESSION set), starts
`dch-bridge/poller.mjs ensure <session id>` detached, which starts a poller when none runs. No network, no gh, no wait.
PRS_HOOK_NODE names the command that runs prs.mjs and poller.mjs (default: node), PRS_HOOK_GH the gh (default: gh on
PATH, then /opt/homebrew/bin, /usr/local/bin); the rows are tests/prs-hook.test.sh.
"""
import json, os, re, shlex, shutil, subprocess, sys
from urllib.parse import urlsplit

PATH = re.compile(r"/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+")
SID = re.compile(r"[A-Za-z0-9-]+")
HEAD = re.compile(r"(?!-)[A-Za-z0-9._/-]{1,200}")
REPO = re.compile(r"(?!-)([A-Za-z0-9.-]+/)?[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")  # [HOST/]OWNER/REPO
OPS = set("();<>|&")
QUOTED = {c: chr(0xE000 + n) for n, c in enumerate("();<>|&")}  # a quoted or escaped operator character, in a word
UNQUOTE = str.maketrans({v: k for k, v in QUOTED.items()})
HEREDOC = re.compile(r"<<(-?)[ \t]*((?:[^\s;&|()<>'\"\\]|'[^']*'|\"[^\"]*\"|\\.)+)")  # <<WORD, <<-WORD, <<'WORD', <<"WORD"
FD = re.compile(r"[0-9]+[<>]")
REDIRECT = {"<", ">", ">>", ">|", "<>", ">&", "<&", "&>", "&>>", "<<", "<<<"}  # each takes the next word as its target
CD_END = re.compile(r"(&&|;)\(*$|\)")  # what may follow `cd <dir>`: && or ; (a subshell may open), or the subshell's end
BOOL_LETTERS, VALUE_LETTERS = set("dfwe"), set("HRBtbalmprFT")  # gh pr create's one-letter flags
SEP = set("();&|")  # a run of only these ends a command (and gh's flags); a redirect (> <) does neither
VALUE_FLAGS = {"--title", "-t", "--body", "-b", "--base", "-B", "--label", "-l", "--assignee", "-a", "--reviewer", "-r",
               "--milestone", "-m", "--project", "-p", "--body-file", "-F", "--template", "-T", "--recover"}
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def op(t, chars=OPS):
    """True for an operator run: unquoted operator characters only. An empty word ("" or '') is a word, never an op."""
    return t != "" and set(t) <= chars
PRS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "dch-bridge", "prs.mjs")
POLLER = os.path.join(os.path.dirname(PRS), "poller.mjs")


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
    if not runs_create(str(event["tool_input"].get("command", ""))):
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


def heredoc_end(command, i, docs):
    """The index of the last character of the heredoc bodies that follow the newline at i (len(command) - 1 when one is
    unterminated: the rest is data)."""
    for dash, word in docs:
        while True:
            if i + 1 >= len(command):
                return len(command) - 1
            e = command.find("\n", i + 1)
            e = len(command) if e < 0 else e
            line, i = command[i + 1:e], e
            if (line.lstrip("\t") if dash else line) == word:
                break
    return i


def words(command):
    """The command's words as shlex reads them, a newline an unquoted `;`, comments, line continuations, heredoc bodies
    and the fd number of a redirect (`2>`) dropped. A quoted or escaped ( ) ; & | < > comes out as its QUOTED
    stand-in, so only unquoted ones form operator tokens."""
    out, q, i, docs = [], "", 0, []
    while i < len(command):
        c = command[i]
        if q:
            out.append(QUOTED.get(c, c))
            if c == "\\" and q == '"' and i + 1 < len(command):
                i += 1
                out.append(QUOTED.get(command[i], command[i]))
            elif c == q:
                q = ""
        elif c in "'\"":
            q = c
            out.append(c)
        elif c == "\\" and command[i + 1:i + 2] == "\n":
            i += 1
            out.append(" ")
        elif c == "\\":
            out.append(QUOTED[command[i + 1]] if command[i + 1:i + 2] in QUOTED else command[i:i + 2])
            i += 1
        elif c == "\n":
            out.append(" ; ")
            if docs:
                i, docs = heredoc_end(command, i, docs), []
        elif command.startswith("<<<", i):
            out.append("<<<")
            i += 2
        elif command.startswith("<<", i):
            m = HEREDOC.match(command, i)
            if not m:
                raise ValueError("heredoc")
            docs.append((m.group(1) == "-", re.sub(r"['\"\\]", "", m.group(2))))
            out.append("<<")
            i += 1
        elif c.isdigit() and (not out or out[-1][-1:] in " \t;&|()") and FD.match(command, i):
            out.append(" ")  # `2>x`: the fd number is not a word (a space, so shlex keeps `&& >x` two operators)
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

RESERVED = {"if", "then", "elif", "else", "do", "while", "until", "!", "{", "time"}  # shell words before a command word


def runs_create(command):
    """True when `gh pr create` (gh by any path) is the first word of a command, after any VAR=value words, outside
    heredoc bodies, quotes and comments: target()'s rule for finding it. Unreadable quoting is False."""
    try:
        toks = words(command)
    except ValueError:
        return False
    start = True
    for i, t in enumerate(toks):
        if op(t):
            start = op(t, SEP)
        elif start and (ASSIGN.match(t) or t in RESERVED):
            pass   # VAR=value, or a reserved word (`if gh pr create`, `do gh …`, `! gh …`): the command word follows
        elif start and os.path.basename(t) == "gh" and toks[i + 1:i + 3] == ["pr", "create"]:
            return True
        else:
            start = False
    return False


def runs_event(command):
    """True when `git push` (not a dry run) or `gh pr create|merge|ready` (not --help) is the first word of a command,
    by runs_create's rule. Its words run to the next newline, `;`, `&&`, `||`, `|`, `&`, `(` or `)`."""
    try:
        toks = words(command)
    except ValueError:
        return False
    start = True
    for i, t in enumerate(toks):
        if op(t):
            start = op(t, SEP)
            continue
        if start and (ASSIGN.match(t) or t in RESERVED):
            continue
        if start:
            args = []
            for a in toks[i + 1:]:
                if op(a, SEP):
                    break
                args.append(a)
            name = os.path.basename(t)
            if name == "gh" and args[:1] == ["pr"] and args[1:2] in (["create"], ["merge"], ["ready"]):
                if not {"--help", "-h"} & set(args):
                    return True
            elif name == "git":
                k = 0
                while args[k:k + 1] in (["-C"], ["-c"]):
                    k += 2
                if args[k:k + 1] == ["push"] and not {"--dry-run", "-n", "--help", "-h"} & set(args[k + 1:]):
                    return True
        start = False
    return False


def state_dir():
    """The kit's state folder, lib/config-dir.mjs kitStateDir's rule: KIT_STATE_DIR, else the XDG data dir."""
    if os.environ.get("KIT_STATE_DIR"):
        return os.environ["KIT_STATE_DIR"]
    return os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share"),
                        "prosper-agentkit")


def poke(sid):
    """lib/trigger.mjs requestPass, then (inside dch) a detached `poller.mjs ensure <sid>`. Never waits."""
    hud = os.path.join(state_dir(), "hud")
    os.makedirs(hud, exist_ok=True)
    f = os.path.join(hud, "prs-poller.trigger")
    os.close(os.open(f, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600))
    os.utime(f, None)
    if os.environ.get("DCH_SESSION"):
        subprocess.Popen([os.environ.get("PRS_HOOK_NODE") or "node", POLLER, "ensure", sid], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)


def target(command, cwd):
    """(head or "", repo or "", dir) for the first `gh pr create` in command; None when it cannot be resolved safely.
    head "" means the branch checked out in dir."""
    try:
        toks = words(command)
    except ValueError:
        return None
    d, at, start, i, outer = cwd, None, True, 0, []
    while i < len(toks) and at is None:
        t = toks[i]
        if op(t):
            for c in t:  # a cd inside ( ) ends at its )
                if c == "(":
                    outer.append(d)
                elif c == ")":
                    if not outer:
                        return None
                    d = outer.pop()
            start = op(t, SEP)
        elif start and (ASSIGN.match(t) or t in RESERVED):
            pass   # VAR=value, or a reserved word (`if gh pr create`, `do gh …`, `! gh …`): the command word follows
        elif start and os.path.basename(t) == "gh" and toks[i + 1:i + 3] == ["pr", "create"]:
            at = i
        elif start and t == "cd":
            j = i + 1
            while j < len(toks) and not op(toks[j]):
                j += 1
            if j != i + 2 or toks[i + 1].startswith("-") or j >= len(toks) or not CD_END.match(toks[j]):
                return None
            if toks[i + 1].startswith("~") and toks[i + 1] != "~" and not toks[i + 1].startswith("~/"):
                return None  # ~user: refresh.mjs (node) cannot resolve another user's home, so both refuse it
            arg = os.path.expanduser(toks[i + 1].translate(UNQUOTE))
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
    while i < len(toks) and not op(toks[i], SEP):
        t, nxt = toks[i], (toks[i + 1] if i + 1 < len(toks) else "")
        if op(t):  # a redirect and its target are skipped; any other operator (`>(`) is not understood
            if t not in REDIRECT or not nxt or op(nxt):
                return None
            i += 2
            continue
        if t in ("--help", "-h"):
            return None
        if t in VALUE_FLAGS:
            if i + 1 >= len(toks) or op(nxt):
                return None  # `-t 2>x -H v`: the shell gives -t the word after the redirect; not understood
            i += 2
            continue
        if t in ("--head", "-H", "--repo", "-R"):
            k, v, i = t, nxt, i + 2
        elif t.startswith(("--head=", "--repo=")):
            k, v, i = t.split("=", 1)[0], t.split("=", 1)[1], i + 1
        elif len(t) > 2 and t[0] == "-" and t[1] != "-":
            # -HX, or a cluster -dH X / -dHX / -fwR X: booleans d f w, then one value letter whose value is the rest
            n = 1
            while n < len(t) and t[n] in BOOL_LETTERS:
                n += 1
            if n == len(t):
                i += 1
                continue
            if t[n] not in VALUE_LETTERS:
                return None
            if not t[n + 1:] and (i + 1 >= len(toks) or op(nxt)):
                return None  # `-dt 2>x`: as for a value flag above
            k, v = "-" + t[n], t[n + 1:] or nxt
            i += 1 if t[n + 1:] else 2
            if k not in ("-H", "-R"):
                continue
        elif not t.startswith("-") or t == "-":
            return None  # an argument: gh pr create takes none, so it fails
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
        try:
            if runs_event(command):
                poke(sid)
        except Exception:
            pass
        if found or not runs_create(command):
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
