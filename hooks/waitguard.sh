#!/bin/bash
# Claude Code PreToolUse hook (Bash): one wait per turn for subagents. Tool calls of one turn mostly run one after
# another, so two or three waits of under 3 minutes in one turn pass 5 minutes, the prompt cache lapses and the whole
# context is written again. A call is denied when all of these hold: it waits (`sleep`, a loop with a sleep in it, the
# builtin `wait`; a plain `sleep N` counts as N seconds, a call with any other wait as 180); an earlier tool
# call stands in the same assistant message, so the first call of a turn is never denied; and the seconds since that
# message was written plus the wait pass 240, but are not 300 yet (the cache has lapsed by then, a refusal would save
# nothing). Short sleeps and waits that run side by side pass. Only calls with an agent_id are looked at: the main
# session is never limited. A background call never waits.
# The message is found by tool_use_id in the agent's transcript, <session folder>/subagents/agent-<agent_id>.jsonl,
# read from its end. The line of a turn's first calls may not be written yet when their hook runs; those pass, and by
# the time a call has waited for an earlier one it is there. Reads stdin and that file, writes nothing. Any doubt (no
# transcript, call not found, broken line, a time in the future) allows the call: a crashing hook never blocks. Exits 0.
read -r -d '' PY <<'EOF'
import datetime, json, os, re, shlex, sys, time

LIMIT = 240          # seconds a turn may take with this wait
LAPSED = 300         # the prompt cache is gone by then: a refusal would save nothing
UNREAD = 180         # a call with a wait whose length cannot be read
NONE = (0, False)
FIRST_READ, MAX_READ = 1 << 18, 1 << 24
SAFE_ID = re.compile(r'[A-Za-z0-9_-][A-Za-z0-9_.-]{0,127}')
# Named so a worker can tell the text is the user's own hook, not a prompt injection.
SOURCE = 'One wait per turn (the waitguard-hook your user installed; it applies to this worker): '

HEREDOC = re.compile(r'(?<!<)<<(-?)[ \t]*([\'"]?)([A-Za-z_]\w*)\2(?!<)')
TOKEN = re.compile(r'''(?P<skip>[ \t\r]+|\#[^\n]*)
    |(?P<redir>\d*(?:&>>?|[<>]{1,3}&?))
    |(?P<sep>;+|&&|\|\|?&?|&|[()\n`])
    |(?P<word>(?:\\.|'[^']*'|"(?:\\.|[^"\\])*"|[^\s;&|()<>'"\\`])+)
    |(?P<bad>.)''', re.S | re.X)
ASSIGN = re.compile(r'[A-Za-z_]\w*\+?=')
DURATION = re.compile(r'(\d+\.?\d*|\.\d+)([smhd]?)')
UNIT = {'': 1, 's': 1, 'm': 60, 'h': 3600, 'd': 86400}
KEYWORDS = {'if', 'then', 'else', 'elif', 'do', '!', 'time'}
WRAPPERS = {'command', 'builtin', 'exec', 'env', 'nohup', 'nice'}
SHELLS = {'bash', 'sh', 'zsh'}


def strip_heredocs(cmd):
    """The command without the text of its heredocs (a heredoc that never ends stays)."""
    out, lines, i = [], cmd.split('\n'), 0
    while i < len(lines):
        out.append(lines[i])
        for m in HEREDOC.finditer(lines[i]):
            for j in range(i + 1, len(lines)):
                if (lines[j].lstrip('\t') if m.group(1) else lines[j]) == m.group(3):
                    i = j
                    break
        i += 1
    return '\n'.join(out)


def simple(words, depth):
    """(seconds of plain sleeps, whether a wait of unknown length is in it) for one simple command."""
    while words and (words[0] in KEYWORDS or ASSIGN.match(words[0]) or os.path.basename(words[0]) in WRAPPERS
                     or words[0].startswith('-')):
        words = words[1:]
    if not words:
        return NONE
    name, args = os.path.basename(words[0]), words[1:]
    if name in ('timeout', 'gtimeout'):
        while args and args[0].startswith('-'):
            args = args[1:]
        return simple(args[1:], depth)
    if name == 'perl' and args[:1] == ['-e'] and 'exec @ARGV' in ''.join(args[1:2]):  # the "alarm N" deadline
        return simple(args[2:], depth)
    if name in SHELLS:
        for i, a in enumerate(args[:-1]):
            if re.fullmatch(r'-[a-z]*c', a):
                return parse(''.join(shlex.split(args[i + 1])), depth + 1)
        return NONE
    if words[0] == 'wait':
        return 0, True
    if name != 'sleep':
        return NONE
    found = [DURATION.fullmatch(a.strip('\'"')) for a in args]
    if not found or not all(found):
        return 0, True
    return sum(float(m.group(1)) * UNIT[m.group(2)] for m in found), False


def add(a, b):
    return a[0] + b[0], a[1] or b[1]


def waits(cmd):
    """Seconds the command waits in the foreground: 0 when it does not wait or cannot be read."""
    plain, unread = parse(cmd, 0)
    return max(plain, UNREAD) if unread else plain


def parse(cmd, depth):
    """simple() for a whole command line."""
    if depth > 3:
        return NONE
    cmd = strip_heredocs(cmd.replace('\\\n', ' '))
    # One frame per open group: [kind, the waits that stand, those of the list being read (a "&" after it drops them),
    # the words before a "$(" or "<(", which go on after its ")"].
    stack = [['top', NONE, NONE, None]]
    words, target, last = [], False, ''

    def end():
        nonlocal words
        stack[-1][2] = add(stack[-1][2], simple(words, depth))
        words = []

    def close():
        kind, done, part, before = stack.pop()
        total = add(done, part)
        stack[-1][2] = add(stack[-1][2], (0, True) if kind == 'loop' and total != NONE else total)
        return before

    for m in TOKEN.finditer(cmd):
        kind, tok = m.lastgroup, m.group()
        if kind == 'bad':
            return NONE
        if kind == 'redir':
            target = True
        elif kind == 'word':
            if target:
                target = False
            elif all(w in KEYWORDS for w in words) and tok in ('for', 'select', 'while', 'until', '{'):
                stack.append(['{' if tok == '{' else 'loop', NONE, NONE, None])
                words = ['for'] if tok in ('for', 'select') else []
            elif not words and tok in ('done', '}'):
                if len(stack) > 1 and stack[-1][0] == ('loop' if tok == 'done' else '{'):
                    close()
                words = [tok]
            else:
                words.append(tok)
        elif tok == '(':
            inside = last.endswith('$') or last.endswith('=') or target
            before = words if inside else None
            if not inside:
                end()
            words, target = [], False
            stack.append(['(', NONE, NONE, before])
        elif kind == 'sep':
            target = False
            end()
            if tok == ')' and stack[-1][0] == '(':
                words = close() or []
            elif tok == '&':
                stack[-1][2] = NONE
            elif tok[0] in ';\n':
                stack[-1][1] = add(stack[-1][1], stack[-1][2])
                stack[-1][2] = NONE
        last = tok
    end()
    while len(stack) > 1:
        close()
    return add(stack[0][1], stack[0][2])


def turn(path, tool_use_id):
    """(the time the message holding this call was written, whether a tool call stands before it), else None."""
    want = tool_use_id.encode()
    with open(path, 'rb') as fh:
        size, span = fh.seek(0, os.SEEK_END), FIRST_READ
        while True:
            start = max(0, size - span)
            fh.seek(start)
            lines = fh.read(size - start).split(b'\n')
            if start:
                lines = lines[1:]  # cut
            found = scan(lines, want, start == 0)
            if found or start == 0 or span >= MAX_READ:
                return found
            span *= 4


def scan(lines, want, whole):
    """turn() over these last lines of the file; None when they do not reach back past the start of the message."""
    mid = first = None
    earlier = False
    for line in reversed(lines):
        if b'"assistant"' not in line or (mid is None and want not in line):
            continue
        try:
            o = json.loads(line)
        except ValueError:
            if mid is None:
                continue
            return None
        msg = o.get('message')
        if o.get('type') != 'assistant' or not isinstance(msg, dict):
            continue
        ids = [b.get('id') for b in msg.get('content') or [] if isinstance(b, dict) and b.get('type') == 'tool_use']
        if mid is None:
            if want.decode() not in ids or not msg.get('id'):
                continue
            mid = msg['id']
            earlier = ids[0] != want.decode()
        elif msg.get('id') != mid:
            return first, earlier
        else:
            earlier = earlier or any(i != want.decode() for i in ids)
        first = datetime.datetime.fromisoformat(o['timestamp'].replace('Z', '+00:00')).timestamp()
    return (first, earlier) if whole and mid else None


def refuse(seconds, earlier, elapsed):
    return seconds > 0 and earlier and 0 <= elapsed < LAPSED and elapsed + seconds > LIMIT


def main():
    data = json.load(sys.stdin)
    agent, tool_use_id, ti = data.get('agent_id'), data.get('tool_use_id'), data.get('tool_input') or {}
    if not isinstance(agent, str) or not SAFE_ID.fullmatch(agent) or not tool_use_id or data.get('tool_name') != 'Bash':
        return
    if ti.get('run_in_background'):
        return
    seconds = waits(ti['command'])
    if not seconds:
        return
    session = data['transcript_path']
    if not session.endswith('.jsonl'):
        return
    found = turn(os.path.join(session[:-len('.jsonl')], 'subagents', f'agent-{agent}.jsonl'), tool_use_id)
    if not found:
        return
    elapsed = time.time() - found[0]
    if refuse(seconds, found[1], elapsed):
        print(json.dumps({'hookSpecificOutput': {
            'hookEventName': 'PreToolUse', 'permissionDecision': 'deny', 'permissionDecisionReason': (
                f'{SOURCE}not run. This turn has already taken {int(elapsed)} s and this wait (counted as '
                f'{int(seconds)} s) would let the prompt cache lapse, so your whole context would be written again. '
                'Read what you have and send this wait as the first call of your next turn: go on now with a new '
                'message that holds this same call, where it is allowed. Do not stop or report because of this.')}}))


if __name__ == '__main__':
    try:
        main()
    except Exception:
        pass
EOF
# Kill switch: <kit state>/waitguard/OFF turns the hook off at once, in every session.
[[ -e ${KIT_STATE_DIR:-$HOME/.local/share/prosper-agentkit}/waitguard/OFF ]] && exit 0
input=$(</dev/stdin)
# Fast path: only a subagent's call carries "agent_id", and only a command with one of these words can wait.
case $input in *'"agent_id"'*) ;; *) exit 0 ;; esac
case $input in *sleep* | *wait*) ;; *) exit 0 ;; esac
out=$("${0%"${0##*/}"}../lib/python3" -c "$PY" <<<"$input" 2>/dev/null) || exit 0
[[ -z $out ]] || echo "$out"
exit 0
