#!/usr/bin/env node
// The one PR poller for the whole machine (prosper #2528 steps 1 to 5). `node poller.mjs run` is the process;
// the status line starts it (ensurePoller) and never waits on it.
//
// - Single: <kit state>/hud/prs-poller.pid (lib/trigger.mjs) is created exclusively and holds the poller's pid, then
//   its kit version on line 2; the poller refreshes its mtime every few seconds. A lock whose pid is gone, whose mtime
//   is over LOCK_STALE_MS old, or whose version is another one or missing (a poller from before a kit update still
//   runs its old code; a rollback to 0.4.55 or older does not replace a newer one, since that code reads only the pid)
//   is taken over. Every tick the poller re-reads the lock and exits once it no
//   longer names its pid, so two that raced a takeover shrink back to one, and a replaced poller leaves by itself
//   (it is never signalled, and may finish the pass it is in). The version is read once, at load: a running poller
//   keeps naming the code it runs, not a kit installed over it.
// - Watch set: the live sessions from a one-shot `dch --ls-json` (one array line, then dch exits; no long-lived child,
//   Prosper keeps its own follow). It is read before a pass when SET_REFRESH_MS has passed or a trigger stamp is newer
//   than the last read, and, while the poller sleeps, at most once per SET_REFRESH_MS; a read that finds a different
//   sid set runs a pass at once. A read that outlives LS_TIMEOUT_MS is killed (child.kill, never by a bare pid).
//   A row's `claude_session_id` is the sid of prs-<sid>.json, `name` its DCH_SESSION (shortened when
//   very long: lib/meta.mjs sameDch); a row with no claude_session_id
//   (no single Claude there) is skipped. Only those sids are read: a prs file of an ended session, or of the sid a
//   live session had before /clear, is never polled. The poller acts only when that sid set changes (rows change on
//   every activity tick). Once dch has answered, a read that times out or fails keeps the previous set. No dch on
//   PATH, or one whose first read fails or times out: nothing is live, so it exits at once, leaving its lock
//   COOLDOWN_MS.
// - One pass: every live session's open PRs, deduped by URL, read in one batched GraphQL call per host (prs.mjs
//   fetchStatuses, CHUNK PRs per call), then written back to each session's own prs-<sid>.json and pushed to that
//   session's dch meta (lib/meta.mjs), so a PR two sessions track is fetched once and lands in both.
// - Interval: nextInterval below, a pure function of the PR states, the last event and any rate limit.
// - Exit: after IDLE_EXIT_MS with no live session tracking an open PR. The next status-line render of a session
//   with open PRs starts it again.
//
// Seam for event triggers (a hook that sees a push, a /notifications check): call requestPass() (exported here and
// from lib/trigger.mjs), which stamps <kit state>/hud/prs-poller.trigger. A sleeping poller checks that stamp every
// TICK_MS and runs its next pass at once (after a fresh read of the live set) when it is newer than the last pass's start; the stamp also counts as a
// recent event, so the interval stays fast for RECENT_MS. Pair it with ensurePoller() when the caller may run with no
// poller up. A rate-limit backoff is never cut short by a trigger. The callers (step 3): prs.mjs add; the PostToolUse
// Bash hook (hooks/prs-add.py) on a `git push` or `gh pr create|merge|ready` in any session, which stamps the file
// itself and runs `poller.mjs ensure <sid>` detached; and pr-watch.sh, which touches the file on every state line.
// - Change check (step 5): while it sleeps, the poller asks GET /notifications with If-None-Match/If-Modified-Since
//   (lib/notify.mjs) at most once per X-Poll-Interval; a 304 is free, and news about a tracked PR runs a pass at once.
//   A token without the scope, or a failing gh, turns the check off until the poller exits.
// - Signals: SIGTERM, SIGINT and SIGHUP kill an in-flight dch read and release the lock before exiting.
import { spawn } from 'node:child_process';
import { closeSync, mkdirSync, openSync, readFileSync, realpathSync, statSync, unlinkSync, utimesSync, writeSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { pushMeta } from './lib/meta.mjs';
import { checkNotify, initialNotify } from './lib/notify.mjs';
import { hudDir, lastRequest, lockPath, requestPass } from './lib/trigger.mjs';
import { applyStatuses, fetchStatuses, load, refsOf, store } from './prs.mjs';

export { requestPass };

export const FAST_MS = 15_000;          // CI pending, or a PR or event in the last RECENT_MS
export const SLOW_MS = 150_000;         // everything settled
export const RECENT_MS = 5 * 60_000;
export const BACKOFF_BASE_MS = 60_000;  // first rate-limited pass; doubles per consecutive one
export const BACKOFF_MAX_MS = 15 * 60_000;
export const RETRY_AFTER_MAX_MS = 60 * 60_000; // a Retry-After or reset past an hour is capped there
export const IDLE_EXIT_MS = 10 * 60_000;
export const LOCK_STALE_MS = 60_000;
export const TICK_MS = 1_000;
export const COOLDOWN_MS = 30_000; // a poller that found no dch leaves its lock this long, so renders do not respawn it each time
export const SET_REFRESH_MS = 30_000; // the live-set read (`dch --ls-json`) runs at most this often while sleeping
export const LS_TIMEOUT_MS = 10_000;  // a dch that has not answered by then is killed, and the previous set stays
const PASS_BUDGET_MS = 40_000; // gh calls of one pass; well inside LOCK_STALE_MS, since they block the lock's refresh

const SID = /^[0-9A-Za-z-]{1,64}$/;

// The version of the kit this code came from (../extension.toml), read once: see Single above.
const KIT_VERSION = (() => {
  try { return /^version\s*=\s*"([^"]+)"/m.exec(readFileSync(new URL('../extension.toml', import.meta.url), 'utf8'))[1]; } catch { return 'unknown'; }
})();

/* ---------- interval ---------- */
// ms until the next pass. `prs`: the open PR records after the last pass (ci, changedAt); `lastEventAt`: the last
// requestPass() stamp; `rateLimit`: null, or { streak (consecutive rate-limited passes, from 1), retryAfterMs }.
export function nextInterval({ prs = [], lastEventAt = 0, now = Date.now(), rateLimit = null } = {}) {
  if (rateLimit) {
    const streak = Math.max(1, Number(rateLimit.streak) || 1);
    const backoff = Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * 2 ** (streak - 1));
    const after = Math.min(RETRY_AFTER_MAX_MS, Math.max(0, Number(rateLimit.retryAfterMs) || 0));
    return Math.max(backoff, after);
  }
  // a stamp from the future (clock change) counts as recent for at most a minute
  const recent = (t) => Number.isFinite(t) && t > 0 && now - t < RECENT_MS && t - now < 60_000;
  if (recent(lastEventAt)) return FAST_MS;
  if (prs.some((p) => p?.ci === 'pending' || recent(p?.changedAt))) return FAST_MS;
  return SLOW_MS;
}

/* ---------- live sessions ---------- */
// One `dch --ls-json` array (one line) to Map claude_session_id -> dch session name; null when the line is no array.
export function liveFromLine(line) {
  let rows;
  try { rows = JSON.parse(line); } catch { return null; }
  if (!Array.isArray(rows)) return null;
  const m = new Map();
  for (const r of rows) {
    const sid = r?.claude_session_id, name = r?.name;
    if (typeof sid === 'string' && SID.test(sid) && typeof name === 'string' && name) m.set(sid, name);
  }
  return m;
}
const sameLive = (a, b) => a.size === b.size && [...a].every(([k, v]) => b.get(k) === v);

// One `dch --ls-json` read: spawns it, takes the one array line it prints, and lets it exit. Resolves (never rejects)
//   { status: 'ok', live: Map }  an array came back;
//   { status: 'down' }           no dch, a non-zero exit, or output that is no array: no answer, the caller keeps its previous set;
//   { status: 'timeout' }        no answer after timeoutMs: killed (child.kill), the caller keeps its previous set.
// `track(child|null)` lets the caller kill an in-flight child on a signal.
export function readLive({ cmd = 'dch', args = ['--ls-json'], timeoutMs = LS_TIMEOUT_MS, track = () => {} } = {}) {
  return new Promise((resolve) => {
    let child, out = '', done = false, timer = null;
    const finish = (r) => { if (done) return; done = true; clearTimeout(timer); track(null); resolve(r); };
    try { child = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'ignore'] }); } catch { finish({ status: 'down' }); return; }
    track(child);
    child.on('error', () => finish({ status: 'down' }));
    child.stdout.on('data', (d) => { out += d; });
    child.on('close', (code) => {
      const line = out.split('\n').map((l) => l.trim()).filter(Boolean).pop();
      const live = code === 0 && line ? liveFromLine(line) : null;
      finish(live ? { status: 'ok', live } : { status: 'down' });
    });
    timer = setTimeout(() => {
      // child.kill, never process.kill(pid): 'close' waits for stdio, so the child may be reaped already (a grandchild
      // holding its stdout) and its pid reused; child.kill is a no-op once node has seen the exit
      try { child?.kill('SIGKILL'); } catch { /* gone */ }
      finish({ status: 'timeout' });
    }, timeoutMs);
    timer.unref?.();
  });
}

/* ---------- lock ---------- */
// { pid, version } of the lock; pid 0 when there is none or it is not written yet, version '' when it names none.
const readLock = () => {
  try {
    const [pid, version = ''] = readFileSync(lockPath(), 'utf8').split('\n');
    return { pid: Number.parseInt(pid, 10) || 0, version };
  } catch { return { pid: 0, version: '' }; }
};
// The pid of a running poller of this kit version holding a fresh lock, else 0.
export function lockHolder(now = Date.now()) {
  let pid = 0;
  try {
    const age = now - statSync(lockPath()).mtimeMs;
    const lock = readLock();
    pid = lock.pid;
    if (pid <= 0 || lock.version !== KIT_VERSION || age > LOCK_STALE_MS) return 0;
    process.kill(pid, 0);
    return pid;
  } catch (e) {
    return e?.code === 'EPERM' ? pid : 0; // EPERM: alive, another user's
  }
}
function acquire() {
  try { mkdirSync(hudDir(), { recursive: true }); } catch { return false; }
  for (let i = 0; i < 2; i++) {
    try {
      const fd = openSync(lockPath(), 'wx', 0o600);
      writeSync(fd, `${process.pid}\n${KIT_VERSION}\n`);
      closeSync(fd);
      return true;
    } catch (e) {
      if (e?.code !== 'EEXIST' || lockHolder()) return false;
      try { unlinkSync(lockPath()); } catch { /* another poller took it over first */ }
    }
  }
  return false;
}
const owns = () => readLock().pid === process.pid;
function touchLock() { try { const t = new Date(); utimesSync(lockPath(), t, t); } catch { /* owns() catches a lost lock */ } }
function release() { try { if (owns()) unlinkSync(lockPath()); } catch { /* gone */ } }

// Called by the status line on every render: starts the poller when the session has open PRs and no poller holds a
// fresh lock. Another kit version's lock is replaced at once, without the cooldown and by any session's render, open PRs
// or not (the sessions that have some may not render for hours); an empty one (pid 0: created, not
// written yet) keeps it, or simultaneous renders would each start a poller. Never waits. Never throws.
export function ensurePoller(state) {
  try {
    const { pid, version } = readLock();
    const otherKit = pid > 0 && version !== KIT_VERSION;
    if (!otherKit && (!state?.open || Array.isArray(state.open) || !Object.keys(state.open).length)) return;
    if (lockHolder()) return;
    try { if (!otherKit && Date.now() - statSync(lockPath()).mtimeMs < COOLDOWN_MS) return; } catch { /* no lock */ }
    const child = spawn(process.execPath, [fileURLToPath(import.meta.url), 'run'], { detached: true, stdio: 'ignore' });
    child.on('error', () => {});
    child.unref();
  } catch { /* best effort: the next render tries again */ }
}

/* ---------- one pass ---------- */
// Reads the open PRs of every live session once and writes each session's file and meta. `live`: Map sid -> dch name.
// Returns { tracked (distinct PR URLs read), prs (the open PR records after the pass), rateLimit, urls (those URLs) }.
export function pass(live, { deadline = Date.now() + PASS_BUDGET_MS, push = pushMeta } = {}) {
  const refs = new Map(), watched = [];
  for (const sid of live.keys()) {
    const state = load(sid);
    if (!Object.keys(state.open ?? {}).length) continue;
    watched.push(sid); // a session whose PRs gh cannot read is still written: applyStatuses drops them
    for (const ref of refsOf(state)) if (!refs.has(ref.url)) refs.set(ref.url, ref);
  }
  if (!watched.length) return { tracked: 0, prs: [], rateLimit: null, urls: [] };
  const { results, rateLimit } = refs.size ? fetchStatuses([...refs.values()], { deadline }) : { results: new Map(), rateLimit: null };
  const now = Date.now(), prs = [];
  for (const sid of watched) {
    const state = load(sid); // re-read: a PR added while gh ran stays (it has no result, so it counts as unread)
    const { reads, failed } = applyStatuses(state, results, now);
    state.checkedAt = now;
    if (reads && !failed) state.statusAt = now;
    store(sid, state);
    push(sid, state, live.get(sid));
    prs.push(...Object.values(state.open ?? {}));
  }
  return { tracked: refs.size, prs, rateLimit, urls: [...refs.keys()] };
}

/* ---------- the process ---------- */
const sleep = (ms) => new Promise((r) => { setTimeout(r, ms); });

// The running poller's cleanup (kill an in-flight dch read, release the lock) for the signal handlers at the end: a
// poller killed by SIGTERM, SIGINT or SIGHUP never reaches run()'s finally and would leave its lock behind.
let cleanup = null;
export function stopNow() { const c = cleanup; cleanup = null; c?.(); }

// Options are for the tests: `read` (the live-set read, default readLive on dchCmd with lsTimeoutMs), `setRefreshMs`,
// shorter idle and tick, and the between-pass change check (`notify(st, urls)` -> { st, pass }, lib/notify.mjs
// checkNotify; null: no check).
export async function run({ read = null, dchCmd = 'dch', lsTimeoutMs = LS_TIMEOUT_MS, setRefreshMs = SET_REFRESH_MS,
  idleExitMs = IDLE_EXIT_MS, tickMs = TICK_MS, notify = checkNotify } = {}) {
  if (!acquire()) return;
  let live = new Map(), answered = false, dead = false, cooldown = false, lastRead = 0, inflight = null;
  const doRead = read ?? (() => readLive({ cmd: dchCmd, timeoutMs: lsTimeoutMs, track: (c) => { inflight = c; } }));
  let nst = notify ? initialNotify() : { on: false };
  cleanup = () => { try { inflight?.kill('SIGKILL'); } catch { /* gone */ } if (!cooldown) release(); };
  // One read of the live set. Returns true when the sid -> name map changed. A timeout or a failed read keeps the
  // previous set; either one before dch has ever answered is dead (the cooldown exit).
  const refresh = async () => {
    lastRead = Date.now();
    const r = await doRead();
    if (r.status !== 'ok') { if (!answered) dead = true; return false; }
    answered = true;
    const changed = !sameLive(live, r.live);
    live = r.live;
    return changed;
  };
  // due: the window is over, or a trigger stamp is newer than the last read
  const due = () => Date.now() - lastRead >= setRefreshMs || lastRequest() > lastRead;
  try {
    await refresh();
    let idleSince = null, streak = 0;
    for (;;) {
      if (!owns()) return;
      // no dch: nothing is live and nothing will be; the lock stays COOLDOWN_MS so renders do not respawn it each time
      if (dead) { touchLock(); cooldown = true; return; }
      touchLock();
      if (due()) { await refresh(); touchLock(); if (dead) continue; } // the read can take LS_TIMEOUT_MS
      const started = Date.now();
      const r = pass(live);
      touchLock();
      if (r.tracked === 0) {
        idleSince ??= started;
        if (Date.now() - idleSince >= idleExitMs) return;
      } else idleSince = null;
      streak = r.rateLimit ? streak + 1 : 0;
      const ms = nextInterval({ prs: r.prs, lastEventAt: lastRequest(), now: Date.now(),
        rateLimit: r.rateLimit ? { streak, retryAfterMs: r.rateLimit.retryAfterMs } : null });
      for (let t = 1; Date.now() < started + ms; t++) {
        await sleep(tickMs);
        if (!owns()) return;
        if (t % 5 === 0) touchLock();
        if (idleSince !== null && Date.now() - idleSince >= idleExitMs) break; // the next pass decides the exit
        if (!r.rateLimit && lastRequest() > started) break; // a trigger: the next pass reads the set first
        // the timer read: at most once per window; a changed set runs a pass now, except during a backoff
        if (Date.now() - lastRead >= setRefreshMs) {
          const changed = await refresh();
          if (dead || (changed && !r.rateLimit)) break;
        }
        // the cheap change check: never during a rate-limit backoff, never with nothing tracked
        if (nst.on && !r.rateLimit && r.tracked > 0 && Date.now() >= nst.nextAt) {
          const c = notify(nst, r.urls);
          nst = c.st;
          if (c.pass) break;
        }
      }
    }
  } finally {
    try { inflight?.kill('SIGKILL'); } catch { /* gone */ }
    if (!cooldown) release();
  }
}

function isMain() {
  try { return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url)); } catch { return false; }
}

if (isMain() && process.argv[2] === 'run') {
  for (const sig of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(sig, () => { stopNow(); process.exit(0); });
  run().catch(() => { release(); }).finally(() => process.exit(0));
}
// `poller.mjs ensure <sid>`: the PostToolUse hook's (hooks/prs-add.py) detached call after a push, a gh pr
// create, merge or ready: ensurePoller for that session, so one with open PRs has a poller to wake.
if (isMain() && process.argv[2] === 'ensure') ensurePoller(load(process.argv[3])); // load: an invalid sid is an empty state
