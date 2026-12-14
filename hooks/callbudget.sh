#!/bin/bash
# Claude Code PreToolUse hook (every tool): a call budget for worker subagents. A worker's cost grows with the square
# of its length, so a long one should hand off rather than run on. Counts the tool calls of each subagent whose
# agent_type is worker-* (the agent_id and agent_type fields are present only in a subagent's calls; the main session
# is never counted or limited). From call CALLBUDGET_REMIND (default 60) each call gets an additionalContext reminder
# to write the HANDOFF to the deliverable file and report. From call CALLBUDGET_DENY (default 80) every call is denied
# except a Write or Edit of a file whose name holds "deliverable" or "handoff" (any case), a Bash call that only runs todo.py (the ledger round) and the
# report itself (SubagentHandback). Counts live in <kit state>/callbudget/<agent_id> (KIT_STATE_DIR, else
# ~/.local/share/prosper-agentkit), incremented under an exclusive lock since parallel calls run at once; files older
# than 2 days are pruned. Reads only stdin. Any parse failure allows the call: a crashing hook never blocks. Exits 0.
read -r -d '' PY <<'EOF'
import fcntl, json, os, re, shlex, sys, time

REPORT_TOOLS = {'SubagentHandback'}
EDIT_TOOLS = {'Write', 'Edit'}
SAFE_ID = re.compile(r'[A-Za-z0-9_-][A-Za-z0-9_.-]{0,127}')
CAT_SUB = re.compile(r'\$\(cat [^\s$`()\\;&|<>]+\)')
ASSIGN = re.compile(r'[A-Za-z_]\w*=\S*')
PRUNE_AGE = 2 * 86400
# Named so a worker can tell the text is the user's own hook, not a prompt injection (a probe worker ignored it unnamed).
SOURCE = 'Call budget (the callbudget-hook your user installed; it applies to this worker): '


def limit(name, default):
    try:
        v = int(os.environ.get(name, ''))
        return v if v > 0 else default
    except ValueError:
        return default


def state_dir():
    base = os.environ.get('KIT_STATE_DIR') or os.path.join(os.path.expanduser('~'), '.local/share/prosper-agentkit')
    d = os.path.join(base, 'callbudget')
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def prune(d):
    cutoff = time.time() - PRUNE_AGE
    for name in os.listdir(d):
        p = os.path.join(d, name)
        try:
            if os.path.isfile(p) and os.path.getmtime(p) < cutoff:
                os.unlink(p)
        except OSError:
            pass


def bump(d, agent):
    """The agent's call count after this call, incremented under an exclusive lock."""
    with open(os.path.join(d, agent), 'a+') as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        fh.seek(0)
        try:
            n = int(fh.read().strip() or 0)
        except ValueError:
            n = 0  # corrupt state: start over
        n += 1
        fh.seek(0)
        fh.truncate()
        fh.write(str(n))
    return n


def todo_only(cmd):
    """True when the Bash command is one simple command running todo.py (a "$(cat <file>)" argument allowed)."""
    if not isinstance(cmd, str) or '\n' in cmd:
        return False
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ''
    try:
        words = list(lex)
    except ValueError:
        return False
    if any(re.fullmatch(r'[();&|<>]+', w) for w in words):
        return False
    for w in words:
        if '`' in w or '$(' in CAT_SUB.sub('', w):
            return False
    while words and ASSIGN.fullmatch(words[0]):
        words = words[1:]
    return bool(words) and os.path.basename(words[0]) == 'todo.py'


def exempt(tool, ti):
    if tool in REPORT_TOOLS:
        return True
    if tool in EDIT_TOOLS:
        p = ti.get('file_path')
        name = os.path.basename(p).lower() if isinstance(p, str) else ''
        # shortcut: a name match also lets a spent worker write a source file named that way; upgrade to a path check if
        # it is ever abused.
        return 'deliverable' in name or 'handoff' in name
    return tool == 'Bash' and todo_only(ti.get('command'))


def main():
    data = json.load(sys.stdin)
    agent, kind = data.get('agent_id'), data.get('agent_type')
    if not isinstance(agent, str) or not isinstance(kind, str) or not SAFE_ID.fullmatch(agent):
        return
    if not kind.rsplit(':', 1)[-1].startswith('worker-'):
        return
    remind, deny = limit('CALLBUDGET_REMIND', 60), limit('CALLBUDGET_DENY', 80)
    d = state_dir()
    n = bump(d, agent)
    if n == 1:
        prune(d)
    tool, ti = data.get('tool_name'), data.get('tool_input') or {}
    out = {'hookEventName': 'PreToolUse'}
    if n >= deny and not exempt(tool, ti):
        out['permissionDecision'] = 'deny'
        out['permissionDecisionReason'] = (
            f'{SOURCE}spent. This is tool call {n}, the limit is {deny}. Now write your HANDOFF to your deliverable '
            'file (name it so its basename holds deliverable, e.g. <project>-<id>-deliverable.md; when the prompt '
            'named a file without it, use that name with -deliverable added): what is done, what remains and what you learned; record '
            'it with one todo.py command per call (get, then append with the literal version) if you have a ledger entry, then report with that path. Every other tool call is denied.')
    elif n >= remind:
        out['additionalContext'] = (
            f'{SOURCE}this is tool call {n}; the handoff size is {remind}. Write your HANDOFF to your deliverable '
            'file (name it so its basename holds deliverable, e.g. <project>-<id>-deliverable.md; when the prompt '
            'named a file without it, use that name with -deliverable added): what is done, what remains, what you learned; and report '
            f'now. From call {deny} every tool is denied except that Write or Edit, a todo.py call and the report.')
    else:
        return
    print(json.dumps({'hookSpecificOutput': out}))


try:
    main()
except Exception:
    pass
EOF
# Kill switch: <kit state>/callbudget/OFF turns the budget off at once, before any counting, in every session.
[[ -e ${KIT_STATE_DIR:-$HOME/.local/share/prosper-agentkit}/callbudget/OFF ]] && exit 0
input=$(</dev/stdin)
# Fast path: only a worker subagent's call carries "agent_type" and "worker-".
case $input in *'"agent_type"'*worker-* | *worker-*'"agent_type"'*) ;; *) exit 0 ;; esac
out=$("${0%"${0##*/}"}../lib/python3" -c "$PY" <<<"$input" 2>/dev/null) || exit 0
[[ -z $out ]] || echo "$out"
exit 0
