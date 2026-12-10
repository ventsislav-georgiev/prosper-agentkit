#!/bin/bash
# Claude Code PreToolUse hook (Bash): denies a top-level cd or pushd to any folder other than the session's start folder.
# Claude Code carries a successful top-level cd into every later Bash call, so one `cd <worktree> && make` moves the
# whole session. A cd inside ( ... ), $( ... ), backticks, a quoted string (bash -c '...'), a heredoc body, a pipeline
# element before the last (zsh runs the last one in the current shell) or a backgrounded command does not persist and
# passes; so do cd back to the start folder and any target the hook cannot resolve.
# The start folder is CLAUDE_PROJECT_DIR, else the input's workspace or cwd. Reads only stdin; arguments are ignored.
# Any parse failure allows the command: a crashing hook must not block every call.
read -r -d '' PY <<'EOF'
import json, os, re, sys

HOME = os.environ.get('HOME', '').rstrip('/')
SKIP = {'{', '!', 'then', 'do', 'else', 'if', 'while', 'until', 'elif', 'builtin', 'command', 'time', 'eval', 'noglob', 'nocorrect'}
NAME = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*$')


def match_paren(s, i):
    """Index of the ')' closing the '(' at s[i]; quotes inside are skipped. len(s) when unclosed."""
    depth, j = 0, i
    while j < len(s):
        c = s[j]
        if c == '\\':
            j += 2
            continue
        if c == "'":
            k = s.find("'", j + 1)
            j = (k if k >= 0 else len(s)) + 1
            continue
        if c == '"':
            j = dq_end(s, j) + 1
            continue
        if c == '`':
            k = s.find('`', j + 1)
            j = (k if k >= 0 else len(s)) + 1
            continue
        if c == '(':
            depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0:
                return j
        j += 1
    return len(s)


def dq_end(s, i):
    j = i + 1
    while j < len(s):
        c = s[j]
        if c == '\\':
            j += 2
            continue
        if c == '"':
            return j
        if c == '$' and s[j + 1:j + 2] == '(':
            j = match_paren(s, j + 1) + 1
            continue
        if c == '`':
            k = s.find('`', j + 1)
            j = (k if k >= 0 else len(s)) + 1
            continue
        j += 1
    return len(s)


def top_commands(s):
    """Top-level simple commands as (words, piped) pairs. Words keep their quotes; subshells, substitutions,
    quoted strings and heredoc bodies are stepped over, never split into commands."""
    out, words, cur, have = [], [], [], False
    heredocs = []  # (delimiter, strip_tabs) waiting for the next newline
    i, n = 0, len(s)

    def endword():
        nonlocal cur, have
        if have:
            words.append(''.join(cur))
        cur, have = [], False

    def endcmd(sep):
        nonlocal words
        endword()
        if words:
            out.append((words, sep in ('|', '&')))
        words = []

    while i < n:
        c = s[i]
        if c == '\\':
            if s[i + 1:i + 2] == '\n':
                endword()
            else:
                cur.append(s[i:i + 2]); have = True
            i += 2
        elif c in ' \t':
            endword(); i += 1
        elif c == '#' and not have:
            k = s.find('\n', i); i = n if k < 0 else k
        elif c == "'" or c == '`':
            k = s.find(c, i + 1); k = n if k < 0 else k
            cur.append(s[i:k + 1]); have = True; i = k + 1
        elif c == '"':
            k = dq_end(s, i)
            cur.append(s[i:k + 1]); have = True; i = k + 1
        elif c == '$' and s[i + 1:i + 2] == '(':
            k = match_paren(s, i + 1)
            cur.append(s[i:k + 1]); have = True; i = k + 1
        elif c == '$' and s[i + 1:i + 2] == '{':
            k = s.find('}', i); k = n if k < 0 else k
            cur.append(s[i:k + 1]); have = True; i = k + 1
        elif c == '(':
            # A subshell, a process substitution <( ), or an array value a=( ): nothing in it moves this shell.
            k = match_paren(s, i)
            if have:
                cur.append(s[i:k + 1])
            else:
                words.append('(...)')
            i = k + 1
        elif c == '<' and s[i:i + 3] != '<<<' and s[i:i + 2] == '<<':
            endword()
            i += 2
            strip = s[i:i + 1] == '-'
            if strip:
                i += 1
            while i < n and s[i] in ' \t':
                i += 1
            j = i
            while j < n and s[j] not in ' \t\n;&|<>()':
                if s[j] in '"\'':
                    k = s.find(s[j], j + 1); j = n if k < 0 else k + 1
                else:
                    j += 1
            delim = re.sub(r'\\(.)', r'\1', s[i:j].replace('"', '').replace("'", ''))
            if delim:
                heredocs.append((delim, strip))
            i = j
        elif c in '<>':
            if have and ''.join(cur).isdigit():
                cur, have = [], False  # the fd number of 2>file
            endword()
            while i < n and s[i] in '<>&|':
                i += 1
            while i < n and s[i] in ' \t':
                i += 1
            if s[i:i + 1] == '(':  # >( ... )
                i = match_paren(s, i) + 1
                continue
            # the redirection target word is not an argument
            while i < n and s[i] not in ' \t\n;&|<>()':
                if s[i] in '"\'':
                    k = s.find(s[i], i + 1); i = n if k < 0 else k + 1
                else:
                    i += 1
        elif c == '\n':
            endcmd(';'); i += 1
            for delim, strip in heredocs:
                while i < n:
                    k = s.find('\n', i); k = n if k < 0 else k
                    line = s[i:k]
                    i = k + 1
                    if (line.lstrip('\t') if strip else line) == delim:
                        break
            heredocs = []
        elif c in ';&|':
            if s[i:i + 2] in ('&&', '||', ';;'):
                endcmd(s[i:i + 2]); i += 2
            elif c == '|' and s[i:i + 2] == '|&':
                endcmd('|'); i += 2
            else:
                endcmd(c); i += 1
        elif c == ')':
            endcmd(';'); i += 1
        else:
            cur.append(c); have = True; i += 1
    endcmd(';')
    return out


def plain(w):
    """w with its quotes removed, or None when it holds a substitution or a glob the hook cannot resolve."""
    if '`' in w or '$(' in w:
        return None
    out, i = [], 0
    while i < len(w):
        c = w[i]
        if c == '\\':
            out.append(w[i + 1:i + 2]); i += 2
        elif c == "'":
            k = w.find("'", i + 1); k = len(w) if k < 0 else k
            out.append(w[i + 1:k]); i = k + 1
        elif c == '"':
            i += 1
        elif c in '*?[':
            return None
        else:
            out.append(c); i += 1
    return ''.join(out)


def expand(w, env):
    p = plain(w)
    if p is None:
        return None

    def var(m):
        name = m.group(1) or m.group(2)
        if name not in env:
            raise KeyError(name)
        return env[name]
    try:
        p = re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)', var, p)
    except KeyError:
        return None
    if '$' in p:
        return None
    if p == '~' or p.startswith('~/'):
        p = HOME + p[1:]
    elif p.startswith('~'):
        return None
    return p


def real(p):
    return os.path.realpath(p).rstrip('/') or '/'


def main():
    data = json.load(sys.stdin)
    cmd = (data.get('tool_input') or {}).get('command') or ''
    ws = data.get('workspace') or {}
    cwd = data.get('cwd') or ws.get('current_dir') or ''
    start = os.environ.get('CLAUDE_PROJECT_DIR') or ws.get('project_dir') or cwd
    if not start or not cwd:
        return
    start = real(start)
    env = {'HOME': HOME, 'CLAUDE_PROJECT_DIR': start, 'PWD': cwd}
    for words, piped in top_commands(cmd):
        i = 0
        while i < len(words):
            w = words[i]
            m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)=(.*)$', w, re.S)
            if m:
                # NAME=value on its own sets a shell variable a later cd may use; a prefix to cd sets nothing for it.
                v = expand(m.group(2), env) if m.group(2) else ''
                if i == len(words) - 1:
                    if v is None:
                        env.pop(m.group(1), None)
                    else:
                        env[m.group(1)] = v
                i += 1
            elif w in SKIP:
                i += 1
            else:
                break
        if i >= len(words) or words[i] not in ('cd', 'pushd') or piped:
            continue
        args = words[i + 1:]
        while args and re.fullmatch(r'-[LPe@]+', args[0]):
            args = args[1:]
        if args and args[0] == '--':
            args = args[1:]
        if len(args) > 1 or (words[i] == 'pushd' and not args):
            continue  # a stack rotation or an odd form: not sure, so allow
        if not args:
            target = HOME
        else:
            target = expand(args[0], env)
            if target is None or target == '-' or re.fullmatch(r'[+-][0-9]+', target):
                continue
        target = real(os.path.join(cwd, target))
        if target == start:
            cwd = start
            continue
        print(json.dumps({'hookSpecificOutput': {
            'hookEventName': 'PreToolUse', 'permissionDecision': 'deny',
            'permissionDecisionReason': 'cdguard: top-level %s moves this session to %s for every later call (start folder: %s): '
            'use ( cd %s && ... ), git -C %s, or absolute paths.' % (words[i], target, start, args[0] if args else '~',
                                                                     args[0] if args else '~')}}))
        return


main()
EOF
input=$(</dev/stdin)
# A subagent call passes: Claude Code puts agent_id in the input only inside a subagent, and a subagent's Bash keeps no
# cd between calls, so a deny there costs a retry and protects nothing. A raw match, no jq: an "agent_id" key with a
# non-empty value (inside the command text its quotes are escaped, so they do not match).
re='"agent_id"[[:space:]]*:[[:space:]]*"[^"]'
[[ $input =~ $re ]] && exit 0
# jq when it is on PATH; without it the raw input feeds the same fast filter (a superset), and python parses it.
cmd=$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null) || cmd=$input
case $cmd in *cd* | *pushd*) ;; *) exit 0 ;; esac
out=$("${0%"${0##*/}"}../lib/python3" -c "$PY" <<<"$input" 2>/dev/null) || exit 0
[[ -z $out ]] || echo "$out"
exit 0
