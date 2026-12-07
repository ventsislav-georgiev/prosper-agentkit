// #2395: the X-ray PRs tab's Refresh button, run once by `dch-bridge.mjs --refresh` (the prs-refresh tool):
//   --session <dch session>   required: the dch session the meta goes to
//   --sid <id>                the Claude Code session id; else the newest <kit state>/hud/meta-<sid>.sent whose first
//                             line (the DCH_SESSION it was pushed under) is the session
//   --transcript <path>       the session's transcript: the path as given (normalized) must be absolute
//                             <any folder>/projects/<project>/<name>.jsonl (a session with its own CLAUDE_CONFIG_DIR
//                             keeps it under that folder, which this process is not told; symlinked folders on the way
//                             are fine); if it exists it must be (symlinks followed) a regular file whose real name
//                             ends in .jsonl; if it does not exist yet (a new session) there is no transcript to scan
//                             and the open PRs' read and the push still run; else <claude config>/projects/*/<sid>.jsonl
// It (a) finds the PR URLs the prs-hook missed: Bash calls in the transcript and its subagents' transcripts
// (<transcript dir>/<sid>/subagents/*.jsonl) whose command holds `gh pr create` and whose result printed a pull URL
// (prs.mjs parseUrl, the hook's rule), (b) asks gh about every open PR now, whatever the state's age, and (c) pushes the
// meta at once. #2398: a `gh pr create` result with no pull URL (`| tail -2` cut it off) is resolved by its head
// branch the way the prs-hook does (target() below; `gh pr view <head> --json url,state`, or for an all-digit head
// `gh pr list --head <head> --state open --limit 1 --json url,state`; open ones only) and added the same way. Bounded: the last TAIL_BYTES of each transcript, the MAX_SUBAGENTS newest subagent files, and
// BUDGET_MS in all (gh calls stop at the deadline; the PRs left unread stay as they were).
// Prints one JSON line {"found":n,"open":n}. Exit 0; 64 bad arguments; 66 no session id known for the session.
import { execFileSync } from 'node:child_process';
import { closeSync, openSync, readdirSync, readSync, statSync, readFileSync, fstatSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, normalize, resolve } from 'node:path';
import { getClaudeConfigDir, kitStateDir } from './lib/config-dir.mjs';
import { add, load, parseUrl, prMeta, refresh } from './prs.mjs';

export const TAIL_BYTES = 8 << 20;
const MAX_SUBAGENTS = 100;
const BUDGET_MS = 7_000;   // QA v1216 K1: Prosper caps process.run at 10 s from the spawn; node start + push() fit in the rest
const DCH = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/; // never starts with "-": it goes into dch's argv
const SID = /^[0-9A-Za-z-]{1,64}$/;
const HEAD = /^(?!-)[A-Za-z0-9._/-]{1,200}$/;
const REPO = /^(?!-)([A-Za-z0-9.-]+\/)?[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/; // [HOST/]OWNER/REPO
const OPS = /^[();<>|&]+$/;
const OP_CHARS = '();<>|&'; // a quoted or escaped one is a word character: its stand-in U+E000 + index (prs-add.py QUOTED)
const quoted = (c) => (OP_CHARS.includes(c) ? String.fromCharCode(0xe000 + OP_CHARS.indexOf(c)) : c);
const unquote = (w) => w.replace(/[\ue000-\ue006]/g, (c) => OP_CHARS[c.charCodeAt(0) - 0xe000]);
const HEREDOC = /<<(-?)[ \t]*((?:[^\s;&|()<>'"\\]|'[^']*'|"[^"]*"|\\.)+)/y; // <<WORD, <<-WORD, <<'WORD', <<"WORD"
const FD = /[0-9]+[<>]/y;
const REDIRECT = new Set(['<', '>', '>>', '>|', '<>', '>&', '<&', '&>', '&>>', '<<', '<<<']); // each takes the next word
const CD_END = /^(?:(?:&&|;)\(*$|\))/; // what may follow `cd <dir>`: && or ; (a subshell may open), or the subshell's end
const BOOL_LETTERS = 'dfwe', VALUE_LETTERS = 'HRBtbalmprFT'; // gh pr create's one-letter flags
const SEP = /^[();&|]+$/; // a run of only these ends a command (and gh's flags); a redirect (> <) does neither
const ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*=/;
const RESERVED = new Set(['if', 'then', 'elif', 'else', 'do', 'while', 'until', '!', '{', 'time']); // shell words before a command word
const VALUE_FLAGS = new Set(['--title', '-t', '--body', '-b', '--base', '-B', '--label', '-l', '--assignee', '-a', '--reviewer',
  '-r', '--milestone', '-m', '--project', '-p', '--body-file', '-F', '--template', '-T', '--recover']);
const MAX_MISSES = 5;

// A shell command as words and operator runs, quotes removed (shlex with punctuation_chars, as kit/hooks/prs-add.py
// reads it): an unquoted newline is a `;`, a comment (# at a word's start) is dropped, a backslash-newline is a space,
// heredoc bodies and the fd number of a redirect (`2>`) are dropped. null on an unclosed quote or an unread heredoc opener.
// A quoted or escaped ( ) ; & | < > comes out as its quoted() stand-in, so only unquoted ones form operator runs.
export function words(cmd) {
  const out = [];
  let w = null, op = '', docs = [];
  const flush = () => { if (w !== null) out.push(w); if (op) out.push(op); w = null; op = ''; };
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if (cmd.startsWith('<<<', i)) { if (w !== null) { out.push(w); w = null; } op += '<<<'; i += 2; continue; }
    if (cmd.startsWith('<<', i)) {
      HEREDOC.lastIndex = i;
      const m = HEREDOC.exec(cmd);
      if (!m) return null;
      docs.push([m[1] === '-', m[2].replace(/['"\\]/g, '')]);
      if (w !== null) { out.push(w); w = null; }
      op += '<<'; i += 1; continue;
    }
    if ('();<>|&'.includes(c)) { if (w !== null) { out.push(w); w = null; } op += c; continue; }
    if (c === '#' && w === null && !/[<>]$/.test(op)) { while (i + 1 < cmd.length && cmd[i + 1] !== '\n') i++; continue; }
    if (op) { out.push(op); op = ''; }
    if (/[0-9]/.test(c) && w === null && (i === 0 || /[ \t\n;&|()]/.test(cmd[i - 1])) && (FD.lastIndex = i, FD.test(cmd))) continue; // `2>x`: the fd number is not a word
    if (c === '\n') {
      flush(); out.push(';');
      for (const [dash, word] of docs) { // the heredoc bodies after this line are data; unterminated: the rest is
        for (;;) {
          if (i + 1 >= cmd.length) { i = cmd.length - 1; break; }
          let e = cmd.indexOf('\n', i + 1);
          if (e < 0) e = cmd.length;
          const line = cmd.slice(i + 1, e);
          i = e;
          if ((dash ? line.replace(/^\t+/, '') : line) === word) break;
        }
      }
      docs = [];
      continue;
    }
    if (c === '\\' && cmd[i + 1] === '\n') { flush(); i++; continue; }
    if (/\s/.test(c)) { flush(); continue; }
    w ??= '';
    if (c === "'") { const j = cmd.indexOf("'", i + 1); if (j < 0) return null; w += [...cmd.slice(i + 1, j)].map(quoted).join(''); i = j; }
    else if (c === '"') {
      let j = i + 1;
      for (; j < cmd.length && cmd[j] !== '"'; j++) w += cmd[j] === '\\' && '\\"$`'.includes(cmd[j + 1] ?? '') ? cmd[++j] : quoted(cmd[j]);
      if (j >= cmd.length) return null;
      i = j;
    } else if (c === '\\') { if (i + 1 < cmd.length) w += quoted(cmd[++i]); }
    else w += c;
  }
  flush();
  return out;
}

// True when `gh pr create` (gh by any path) is the first word of a command, after any VAR=value words, outside heredoc
// bodies, quotes and comments: target()'s rule for finding it (prs-add.py runs_create). #2454: a call that only mentions
// it (a heredoc body, `echo 'gh pr create'`, `rg 'gh pr create' f`) is no create, whatever its output prints.
export function runsCreate(command) {
  const t = words(command);
  if (!t) return false;
  let start = true;
  for (let i = 0; i < t.length; i++) {
    const x = t[i];
    if (OPS.test(x)) start = SEP.test(x);
    else if (start && (ASSIGN.test(x) || RESERVED.has(x))) { /* VAR=value or a reserved word (if, do, !): the command word follows */ }
    else if (start && basename(x) === 'gh' && t[i + 1] === 'pr' && t[i + 2] === 'create') return true;
    else start = false;
  }
  return false;
}

// {head, repo, dir} for the first `gh pr create` in a command (head '' = dir's branch), or null when it cannot be
// resolved safely: the prs-hook's target(), same rules (its docstring; rows in tests/prs-hook.test.sh and
// tests/dch-bridge/refresh.test.mjs). What is understood, and nothing more:
// - the command: `gh pr create` (gh by any path) as the first word of a command, that is at the start of the text or
//   after a newline, `;`, `&&`, `||`, `|`, `&` or `(`, after any leading VAR=value words. A line that only mentions it
//   (`echo gh pr create`, a quoted string, a comment) and `--help`/`-h` among its flags give null. Wrappers (sudo, env,
//   time, xargs, bash -c, `gh -R x pr create`) and shell keywords (`then`, `do`) are not understood. Only unquoted,
//   unescaped ( ) ; & | < > are operators: a quoted or backslash-escaped one (`echo "&&"`, `echo ")"`, `\;`) is a word
//   character, which a cd folder keeps (`cd "a(b)"`) and a head or repo refuses.
// - its flags, up to the first newline, `;`, `&&`, `||`, `|`, `(` or `)`: `--head X`, `--head=X`, `-H X`, `-HX` (an
//   `owner:` prefix dropped; the value is always a branch, even when all digits) and `--repo OWNER/REPO`, `--repo
//   HOST/OWNER/REPO`, the `=` form, `-R X`, `-RX`, and a cluster of the booleans d f w e ending in a value letter (`-dH X`,
//   `-dHX`, `-eH X`; another letter in a cluster gives null). A value of --title/--body/--recover/... is skipped, never
//   read as a flag. A redirect and its target (`> f`, `>f`, `>>`, `<`, `2>`, `&>`, `2>&1`, `>|`, `<<EOF`, `<<<`) are
//   skipped; any other operator among them (`>(`) gives null, and so does what gh itself refuses: a word that is
//   neither a flag nor a flag's value (gh pr create takes no arguments), or a value flag with no word after it.
// - heredocs: the lines after a line with `<<WORD`, `<<-WORD` (leading tabs stripped), `<<'WORD'` or `<<"WORD"` (several
//   in order), up to the line that is WORD, are data, never commands; an unterminated one makes the rest data. The
//   opener line is a command. `<<<` is a here-string, not a heredoc.
// - the directory: each `cd <dir>` command (one plain argument, ended by `&&`, `;` or a subshell's `)`) before it, a
//   relative <dir> taken from cwd (or the previous cd); cwd only when there is no cd. A cd inside ( ) counts up to its
//   matching ) only; a ) with no ( gives null. Any other cd (`cd -`, `cd a || ...`, `cd $X`) gives null.
export function target(command, cwd) {
  const t = words(command);
  if (!t) return null;
  let dir = cwd, at = -1, start = true;
  const outer = [];
  for (let i = 0; i < t.length && at < 0; i++) {
    const x = t[i];
    if (OPS.test(x)) {
      for (const c of x) { // a cd inside ( ) ends at its )
        if (c === '(') outer.push(dir);
        else if (c === ')') { if (!outer.length) return null; dir = outer.pop(); }
      }
      start = SEP.test(x);
    }
    else if (start && (ASSIGN.test(x) || RESERVED.has(x))) { /* VAR=value or a reserved word (if, do, !): the command word follows */ }
    else if (start && basename(x) === 'gh' && t[i + 1] === 'pr' && t[i + 2] === 'create') at = i;
    else if (start && x === 'cd') {
      let j = i + 1;
      while (j < t.length && !OPS.test(t[j])) j++;
      if (j !== i + 2 || t[i + 1].startsWith('-') || j >= t.length || !CD_END.test(t[j])) return null;
      let arg = unquote(t[i + 1]);
      if (arg === '~' || arg.startsWith('~/')) arg = homedir() + arg.slice(1);
      else if (arg.startsWith('~')) return null; // ~user: node has no other user's home; prs-add.py refuses it too
      if (!isAbsolute(arg)) {
        if (typeof dir !== 'string' || !isAbsolute(dir)) return null;
        arg = resolve(dir, arg);
      }
      dir = normalize(arg);
      i = j - 1;
      start = false;
    } else start = false;
  }
  if (at < 0) return null;
  let head = '', repo = '';
  for (let i = at + 3; i < t.length && !SEP.test(t[i]);) {
    const x = t[i];
    if (OPS.test(x)) { // a redirect and its target are skipped; any other operator (`>(`) is not understood
      if (!REDIRECT.has(x) || t[i + 1] === undefined || t[i + 1] === '' || OPS.test(t[i + 1])) return null; // `> ""`: as prs-add.py
      i += 2; continue;
    }
    if (x === '--help' || x === '-h') return null;
    if (VALUE_FLAGS.has(x)) { if (t[i + 1] === undefined || OPS.test(t[i + 1])) return null; i += 2; continue; } // `-t 2>x -H v`: not understood
    let k, v;
    if (['--head', '-H', '--repo', '-R'].includes(x)) { k = x; v = t[i + 1] ?? ''; i += 2; }
    else if (x.startsWith('--head=') || x.startsWith('--repo=')) { k = x.slice(0, x.indexOf('=')); v = x.slice(x.indexOf('=') + 1); i += 1; }
    else if (x.length > 2 && x[0] === '-' && x[1] !== '-') {
      // -HX, or a cluster -dH X / -dHX / -fwR X: booleans d f w, then one value letter whose value is the rest
      let n = 1;
      while (n < x.length && BOOL_LETTERS.includes(x[n])) n++;
      if (n === x.length) { i += 1; continue; }
      if (!VALUE_LETTERS.includes(x[n])) return null;
      if (n + 1 === x.length && (t[i + 1] === undefined || OPS.test(t[i + 1]))) return null; // `-dt 2>x`: as above
      k = '-' + x[n]; v = x.slice(n + 1) || (t[i + 1] ?? ''); i += x.slice(n + 1) ? 1 : 2;
      if (k !== '-H' && k !== '-R') continue;
    } else if (!x.startsWith('-') || x === '-') return null; // an argument: gh pr create takes none, so it fails
    else { i += 1; continue; }
    if (k === '--head' || k === '-H') {
      head = v.includes(':') ? v.slice(v.indexOf(':') + 1) : v;
      if (!HEAD.test(head)) return null;
    } else if (!REPO.test(v)) return null;
    else repo = v;
  }
  try { if (typeof dir !== 'string' || !isAbsolute(dir) || !statSync(dir).isDirectory()) return null; } catch { return null; }
  return { head, repo, dir };
}

// The open PR's URL for a target, or null. `left`: ms this may take at most.
function resolveHead({ head, repo, dir }, left) {
  try {
    if (!head) head = execFileSync('git', ['-C', dir, 'branch', '--show-current'], { encoding: 'utf8', timeout: Math.min(3000, left), stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    if (!HEAD.test(head)) return null;
    // all digits: `pr view` would read a PR number, so ask the list for that head branch (its first entry)
    const digits = /^[0-9]+$/.test(head);
    const ask = digits ? ['pr', 'list', '--head', head, '--state', 'open', '--limit', '1'] : ['pr', 'view', head];
    let pr = JSON.parse(execFileSync('gh', [...ask, ...(repo ? ['-R', repo] : []), '--json', 'url,state'], {
      cwd: dir, encoding: 'utf8', timeout: Math.min(5000, left), stdio: ['ignore', 'pipe', 'ignore'],
    }));
    if (digits && Array.isArray(pr)) pr = pr[0];
    return pr?.state === 'OPEN' && typeof pr.url === 'string' && parseUrl(pr.url) ? pr.url : null;
  } catch { return null; }
}

// null unless the path as given (normalized) is absolute …/projects/<project>/<name>.jsonl (Claude Code's transcript
// layout under any config folder; symlinked folders on the way are fine) with no "..". Then: the real path when it
// exists as (symlinks followed) a regular file whose real name ends in .jsonl; the normalized path when it does not
// exist (ENOENT: a new session's transcript, not written yet; tail() then fails and the scan skips it); else null.
export function confined(p) {
  const n = normalize(p);
  const name = basename(n);
  if (!isAbsolute(n) || n.split('/').includes('..') || name.length <= 6 || !name.endsWith('.jsonl')
      || basename(dirname(dirname(n))) !== 'projects') return null;
  try {
    const r = realpathSync(n);
    return r.endsWith('.jsonl') && statSync(r).isFile() ? r : null;
  } catch (e) { return e?.code === 'ENOENT' ? n : null; }
}

// The last `max` bytes of a file as text, from the first whole line in them.
export function tail(path, max = TAIL_BYTES) {
  const fd = openSync(path, 'r');
  try {
    const size = fstatSync(fd).size;
    const start = Math.max(0, size - max);
    const buf = Buffer.alloc(size - start);
    let n = 0;
    while (n < buf.length) {
      const r = readSync(fd, buf, n, buf.length - n, start + n);
      if (r <= 0) break;
      n += r;
    }
    const text = buf.subarray(0, n).toString('utf8');
    return start > 0 ? text.slice(text.indexOf('\n') + 1) : text;
  } finally { closeSync(fd); }
}

// The PR URLs a transcript's `gh pr create` Bash calls (runsCreate) printed, in order, each once. A result whose call fell before
// the tail is skipped. `misses` (optional) gets the target() of each create whose result printed no pull URL.
export function prUrls(text, misses) {
  const creates = new Map(), found = [];
  for (const line of text.split('\n')) {
    if (!line.includes('"tool_use"') && !line.includes('"tool_result"')) continue; // most lines: no parse
    let o;
    try { o = JSON.parse(line); } catch { continue; }
    const content = o?.message?.content;
    if (!Array.isArray(content)) continue;
    for (const b of content) {
      if (b?.type === 'tool_use' && b.name === 'Bash' && runsCreate(String(b.input?.command ?? ''))) {
        creates.set(b.id, [String(b.input.command), o.cwd]);
      } else if (b?.type === 'tool_result' && creates.has(b.tool_use_id)) {
        const parts = typeof b.content === 'string' ? [b.content]
          : Array.isArray(b.content) ? b.content.filter((c) => c?.type === 'text').map((c) => String(c.text ?? '')) : [];
        if (typeof o.toolUseResult?.stdout === 'string') parts.push(o.toolUseResult.stdout);
        const urls = parts.join('\n').split(/\s+/).filter((tok) => parseUrl(tok));
        for (const tok of urls) if (!found.includes(tok)) found.push(tok);
        const t = !urls.length && misses ? target(...creates.get(b.tool_use_id)) : null;
        if (t && !misses.some((m) => m.head === t.head && m.repo === t.repo && m.dir === t.dir)) misses.push(t);
      }
    }
  }
  return found;
}

// The transcript and its subagents' transcripts (newest MAX_SUBAGENTS), the main one first.
export function transcripts(main) {
  const dir = join(dirname(main), basename(main, '.jsonl'), 'subagents');
  let subs = [];
  try {
    subs = readdirSync(dir).filter((f) => f.endsWith('.jsonl')).map((f) => join(dir, f))
      .map((p) => { try { return [p, statSync(p).mtimeMs]; } catch { return null; } })
      .filter(Boolean).sort((a, b) => b[1] - a[1]).slice(0, MAX_SUBAGENTS).map(([p]) => p);
  } catch { /* no subagents */ }
  return [main, ...subs];
}

// The session id last pushed under the dch session `dch` (the newest meta-<sid>.sent naming it).
export function sidOf(dch) {
  const hud = join(kitStateDir(), 'hud');
  let best = null, at = -1;
  try {
    for (const f of readdirSync(hud)) {
      const m = /^meta-([0-9A-Za-z-]{1,64})\.sent$/.exec(f);
      if (!m) continue;
      try {
        const p = join(hud, f), t = statSync(p).mtimeMs;
        if (t > at && readFileSync(p, 'utf8').split('\n', 1)[0] === dch) { best = m[1]; at = t; }
      } catch { /* gone meanwhile */ }
    }
  } catch { /* no state yet */ }
  return best;
}

function transcriptOf(sid) {
  const root = join(getClaudeConfigDir(), 'projects');
  try {
    for (const d of readdirSync(root)) {
      const p = join(root, d, `${sid}.jsonl`);
      try { if (statSync(p).isFile()) return p; } catch { /* not this project */ }
    }
  } catch { /* no projects */ }
  return null;
}

function args(argv) {
  const o = {};
  for (let i = 0; i < argv.length; i += 2) {
    const k = { '--session': 'session', '--sid': 'sid', '--transcript': 'transcript' }[argv[i]];
    if (!k || typeof argv[i + 1] !== 'string' || k in o) return null;
    o[k] = argv[i + 1];
  }
  return o;
}

// `push(sid, state, dch, force)` is dch-bridge.mjs's pushMeta. Returns the exit code.
export function main(argv, push) {
  const deadline = Date.now() + BUDGET_MS;
  const o = args(argv);
  if (!o || !DCH.test(o.session ?? '') || (o.sid !== undefined && !SID.test(o.sid))
      || (o.transcript !== undefined && (!isAbsolute(o.transcript) || !o.transcript.endsWith('.jsonl')))) {
    process.stderr.write('usage: dch-bridge.mjs --refresh --session <dch session> [--sid <id>] [--transcript </abs/path.jsonl>]\n');
    return 64;
  }
  if (o.transcript !== undefined) {
    o.transcript = confined(o.transcript);
    if (!o.transcript) { process.stderr.write('transcript is not /<abs>/projects/<project>/<name>.jsonl, or it exists and is not a regular .jsonl file\n'); return 64; }
  }
  const sid = o.sid ?? sidOf(o.session);
  if (!sid) { process.stderr.write(`no Claude Code session known for ${o.session}\n`); return 66; }
  const found = [], misses = [];
  const main = o.transcript ?? transcriptOf(sid);
  if (main) {
    for (const p of transcripts(main)) {
      if (Date.now() > deadline - 5_000) break; // half the budget at most: gh needs the rest
      try { for (const u of prUrls(tail(p), misses)) if (!found.includes(u)) found.push(u); } catch { /* unreadable: skip */ }
    }
  }
  // the newest misses, while gh keeps at least 3 s for the open PRs' read below
  for (const m of misses.slice(-MAX_MISSES)) {
    const left = deadline - Date.now() - 3_000;
    if (left < 1_000) break;
    const u = resolveHead(m, left);
    if (u && !found.includes(u)) found.push(u);
  }
  // reversed: the head-resolved PRs (found last) go in first, then the transcripts' PRs, each group newest first, so the
  // PRs opened last (the likeliest open) are the ones gh reads before the deadline (refresh() reads in insertion order)
  if (found.length) add(sid, found.reverse(), true);
  refresh(sid, { deadline, force: true });
  const state = load(sid);
  push(sid, state, o.session, true);
  process.stdout.write(`${JSON.stringify({ found: found.length, open: prMeta(state).open_total })}\n`);
  return 0;
}
