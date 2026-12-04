// #2395: the X-ray PRs tab's Refresh button, run once by `dch-bridge.mjs --refresh` (the prs-refresh tool):
//   --session <dch session>   required: the dch session the meta goes to
//   --sid <id>                the Claude Code session id; else the newest <kit state>/hud/meta-<sid>.sent whose first
//                             line (the DCH_SESSION it was pushed under) is the session
//   --transcript <path>       the session's transcript; else <claude config>/projects/*/<sid>.jsonl
// It (a) finds the PR URLs the prs-hook missed: Bash calls in the transcript and its subagents' transcripts
// (<transcript dir>/<sid>/subagents/*.jsonl) whose command holds `gh pr create` and whose result printed a pull URL
// (prs.mjs parseUrl, the hook's rule), (b) asks gh about every open PR now, whatever the state's age, and (c) pushes the
// meta at once. #2398: a `gh pr create` result with no pull URL (`| tail -2` cut it off) is resolved by its head
// branch the way the prs-hook does (target() below; `gh pr view <head> --json url,state`, open ones only) and added the same way. Bounded: the last TAIL_BYTES of each transcript, the MAX_SUBAGENTS newest subagent files, and
// BUDGET_MS in all (gh calls stop at the deadline; the PRs left unread stay as they were).
// Prints one JSON line {"found":n,"open":n}. Exit 0; 64 bad arguments; 66 no session id known for the session.
import { execFileSync } from 'node:child_process';
import { closeSync, openSync, readdirSync, readSync, statSync, readFileSync, fstatSync } from 'node:fs';
import { basename, dirname, isAbsolute, join } from 'node:path';
import { getClaudeConfigDir, kitStateDir } from './lib/config-dir.mjs';
import { add, load, parseUrl, prMeta, refresh } from './prs.mjs';

export const TAIL_BYTES = 8 << 20;
const MAX_SUBAGENTS = 100;
const BUDGET_MS = 7_000;   // QA v1216 K1: Prosper caps process.run at 10 s from the spawn; node start + push() fit in the rest
const DCH = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/; // never starts with "-": it goes into dch's argv
const SID = /^[0-9A-Za-z-]{1,64}$/;
const HEAD = /^(?!-)[A-Za-z0-9._/-]{1,200}$/;
const REPO = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const OPS = /^[();<>|&]+$/;
const MAX_MISSES = 5;

// A shell command as words and operator runs, quotes removed (shlex with punctuation_chars, as kit/hooks/prs-add.py
// reads it). null on an unclosed quote.
export function words(cmd) {
  const out = [];
  let w = null, op = '';
  const flush = () => { if (w !== null) out.push(w); if (op) out.push(op); w = null; op = ''; };
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if ('();<>|&'.includes(c)) { if (w !== null) { out.push(w); w = null; } op += c; continue; }
    if (op) { out.push(op); op = ''; }
    if (/\s/.test(c)) { flush(); continue; }
    w ??= '';
    if (c === "'") { const j = cmd.indexOf("'", i + 1); if (j < 0) return null; w += cmd.slice(i + 1, j); i = j; }
    else if (c === '"') {
      let j = i + 1;
      for (; j < cmd.length && cmd[j] !== '"'; j++) w += cmd[j] === '\\' && '\\"$`'.includes(cmd[j + 1] ?? '') ? cmd[++j] : cmd[j];
      if (j >= cmd.length) return null;
      i = j;
    } else if (c === '\\') { if (i + 1 < cmd.length) w += cmd[++i]; }
    else w += c;
  }
  flush();
  return out;
}

// {head, repo, dir} for the first `gh pr create` in a command (head '' = dir's branch), or null when it cannot be
// resolved safely: the prs-hook's target(), same rows (tests/prs-hook.test.sh, tests/dch-bridge/refresh.test.mjs).
export function target(command, cwd) {
  const t = words(command);
  if (!t) return null;
  const at = t.findIndex((x, i) => basename(x) === 'gh' && t[i + 1] === 'pr' && t[i + 2] === 'create');
  if (at < 0) return null;
  let dir = cwd;
  for (let i = 0; i < at - 2; i++) if (t[i] === 'cd' && ['&&', ';'].includes(t[i + 2])) dir = t[i + 1].startsWith('/') ? t[i + 1] : cwd;
  let head = '', repo = '';
  for (let i = at + 3; i < t.length && !OPS.test(t[i]);) {
    const x = t[i];
    let v;
    if (['--head', '-H', '--repo', '-R'].includes(x)) { v = t[i + 1] ?? ''; i += 2; }
    else if (x.startsWith('--head=') || x.startsWith('--repo=')) { v = x.slice(x.indexOf('=') + 1); i += 1; }
    else { i += 1; continue; }
    if (x.startsWith('--head') || x === '-H') {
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
    const pr = JSON.parse(execFileSync('gh', ['pr', 'view', head, ...(repo ? ['-R', repo] : []), '--json', 'url,state'], {
      cwd: dir, encoding: 'utf8', timeout: Math.min(5000, left), stdio: ['ignore', 'pipe', 'ignore'],
    }));
    return pr?.state === 'OPEN' && typeof pr.url === 'string' && parseUrl(pr.url) ? pr.url : null;
  } catch { return null; }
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

// The PR URLs a transcript's `gh pr create` Bash calls printed, in order, each once. A result whose call fell before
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
      if (b?.type === 'tool_use' && b.name === 'Bash' && String(b.input?.command ?? '').includes('gh pr create')) {
        creates.set(b.id, [String(b.input.command), o.cwd]);
      } else if (b?.type === 'tool_result' && creates.has(b.tool_use_id)) {
        const parts = typeof b.content === 'string' ? [b.content]
          : Array.isArray(b.content) ? b.content.filter((c) => c?.type === 'text').map((c) => String(c.text ?? '')) : [];
        if (typeof o.toolUseResult?.stdout === 'string') parts.push(o.toolUseResult.stdout);
        const urls = parts.join('\n').split(/\s+/).filter((tok) => parseUrl(tok));
        for (const tok of urls) if (!found.includes(tok)) found.push(tok);
        const t = !urls.length && misses && /(^|[\s;&|(/])gh\s+pr\s+create\b/.test(creates.get(b.tool_use_id)[0])
          ? target(...creates.get(b.tool_use_id)) : null;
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
  // newest first: the PRs opened last are the likeliest open, and gh reads them before the deadline
  if (found.length) add(sid, found.reverse(), true);
  refresh(sid, { deadline, force: true });
  const state = load(sid);
  push(sid, state, o.session, true);
  process.stdout.write(`${JSON.stringify({ found: found.length, open: prMeta(state).open_total })}\n`);
  return 0;
}
