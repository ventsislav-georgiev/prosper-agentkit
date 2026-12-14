#!/bin/bash
# Claude Code PreToolUse hook (Bash): arms stuckguard on a build or test command, so a hang is ended.
# The command becomes `<stuckguard> --arm --deadline <d> [--dir <cd target>]; <original>` via updatedInput, with no
# permission decision. Claude Code judges each statement of a compound command, so <original> still meets the
# user's own rules, and the arm statement needs one rule (the stuckguard-allow piece ships it for the kit's path).
# <stuckguard> is written as ~/<path> when it lies under the home folder, the form that rule names.
# <d> is always 4h, a backstop, not the call's timeout: a foreground call past its timeout moves to the background and
# finishes there, and a long build must not be killed for it. Real hangs end by the quiet detector (15m with no CPU
# time, output or file writes). <cd target> is the folder of a leading `cd <path> &&`, left out when it holds `$` or a
# backtick (the arm statement would run that substitution a second time). A command already naming stuckguard, or a
# monitor (*-watch.sh, tail -f/-F), passes unchanged. Reads only stdin; arguments are ignored.
# Any parse failure allows the call unchanged: a crashing hook must never block calls. Always exits 0.
read -r -d '' PY <<'EOF'
import json, os, re, shlex, sys

# The build and test commands, the one list: each must sit at a command position (start, after ; & | ( or $( or a
# backtick, past prefixes like env, time, timeout 600, NAME=value). The fast path below must stay a superset.
BUILD = [
    r'(?:\S*/)?gradlew\b', r'(?:\S*/)?gradle\b', r'(?:\S*/)?xcodebuild\b', r'swift\s+test\b',
    r'node\b[^;&|\n]*\s--test(?=\s|$|[;&|)])', r'(?:npm|pnpm|yarn)\s+(?:run\s+)?test\b',
    r'(?:\S*/)?pytest\b', r'python3?\s+-m\s+pytest\b', r'cargo\s+test\b', r'go\s+test\b',
    r'make\b[^;&|\n]*\stest(?=\s|$|[;&|)])', r'(?:\S*/)?mvnw?\b[^;&|\n]*\stest(?=\s|$|[;&|)])',
]
POS = r'(?:^|[;&|(`\n]|\$\()\s*(?:(?:sudo|nohup|exec|env|command|time|nice|timeout(?:\s+-\S+)*\s+[0-9.]+[smhd]?|[A-Za-z_]\w*=\S*)\s+)*'
RUN = re.compile(POS + '(?:' + '|'.join(BUILD) + ')')
MONITOR = re.compile(r'-watch\.sh\b|\btail\b[^;&|\n]*\s(?:-[A-Za-z0-9]*[fF]|--follow)\b')
WRAPPED = re.compile(r'\bstuckguard\b')
SAFE = re.compile(r'[A-Za-z0-9._+/-]+')  # a ~/ path needing no quotes
LEAD_CD = re.compile(r'^\s*cd\s+(?:--\s+)?("[^"]*"|\'[^\']*\'|[^\s;&|()<>`"\']+)\s*&&')


def main():
    data = json.load(sys.stdin)
    ti = data.get('tool_input')
    cmd = ti.get('command')
    if not isinstance(cmd, str) or WRAPPED.search(cmd) or MONITOR.search(cmd) or not RUN.search(cmd):
        return
    sg, home = sys.argv[1], os.environ.get('HOME', '').rstrip('/')
    rest = sg[len(home) + 1:] if home and sg.startswith(home + '/') else ''
    args = ['~/' + rest if SAFE.fullmatch(rest) else shlex.quote(sg), '--arm', '--deadline', '4h']
    m = LEAD_CD.match(cmd)
    if m and not re.search(r'[$`]', m.group(1)):
        args += ['--dir', m.group(1)]  # as written: run before the cd, the shell expands it the way the cd would
    new = dict(ti, command=' '.join(args) + '; ' + cmd)
    print(json.dumps({'hookSpecificOutput': {'hookEventName': 'PreToolUse', 'updatedInput': new}}))


main()
EOF
input=$(</dev/stdin)
# Fast path: a superset of the BUILD list above (every entry holds gradle, xcodebuild or test).
case $input in *gradle* | *xcodebuild* | *test*) ;; *) exit 0 ;; esac
# Under the kit, stuckguard is the KIT_BIN shim; run standalone, it is the kit copy next to this hook.
sg=${KIT_BIN:+$KIT_BIN/stuckguard}
sg=${sg:-$(cd "${0%"${0##*/}"}../tools/stuckguard" 2>/dev/null && pwd)/stuckguard}
out=$("${0%"${0##*/}"}../lib/python3" -c "$PY" "$sg" <<<"$input" 2>/dev/null) || exit 0
[[ -z $out ]] || echo "$out"
exit 0
