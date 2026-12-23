#!/usr/bin/env node
// The status line's open questions and schedules counts, from `dch --xray <DCH_SESSION> --questions --json` and
// `--schedules --json`. Each read takes about half a second, so the render never runs them: it reads the cache
// `<kit state>/hud/xray-<sid>.json` ({"dch":"<DCH_SESSION>","questions":N,"schedules":N}, a count left out when its read
// failed; mtime = the last refresh) and, when that is older than 30 s or names another dch session, starts one detached
// `xray.mjs refresh <sid> <DCH_SESSION>`. The lock `xray-<sid>.lock` (created exclusively, ignored once 30 s old) keeps
// concurrent renders from starting several. Once a day the refresher also removes old files from hud/ (lib/prune.mjs).
import { execFileSync, spawn } from 'node:child_process';
import {
  closeSync, mkdirSync, openSync, readFileSync, realpathSync, renameSync, statSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { kitStateDir } from './lib/config-dir.mjs';
import { pruneHud } from './lib/prune.mjs';

const STALE_MS = 30_000;
const SID = /^[0-9A-Za-z-]{1,64}$/;
// A dch session name goes to dch as an argument: never empty, never a flag, no control bytes.
const DCH = /^[^-\x00-\x1f\x7f][^\x00-\x1f\x7f]{0,127}$/;
const hud = () => join(kitStateDir(), 'hud');
const cachePath = (sid) => join(hud(), `xray-${sid}.json`);
const lockPath = (sid) => join(hud(), `xray-${sid}.lock`);
const count = (v) => (Number.isSafeInteger(v) && v >= 0 ? v : undefined);

// The counts to draw now ({} when none are known), starting a refresh when the cache is stale. Never throws, never waits.
export function xrayCounts(sid, dch) {
  if (typeof sid !== 'string' || !SID.test(sid) || typeof dch !== 'string' || !DCH.test(dch)) return {};
  let out = {}, fresh = false;
  try {
    const file = cachePath(sid);
    const c = JSON.parse(readFileSync(file, 'utf8'));
    if (c?.dch === dch) {
      out = { questions: count(c.questions), schedules: count(c.schedules) };
      const age = Date.now() - statSync(file).mtimeMs;
      fresh = age >= 0 && age < STALE_MS;
    }
  } catch { /* no cache yet, or unreadable: counts unknown */ }
  if (!fresh) startRefresh(sid, dch);
  return out;
}

function startRefresh(sid, dch) {
  try {
    mkdirSync(hud(), { recursive: true });
    const lock = lockPath(sid);
    try {
      closeSync(openSync(lock, 'wx', 0o600));
    } catch (e) {
      if (e?.code !== 'EEXIST') return;
      const age = Date.now() - statSync(lock).mtimeMs;
      if (age >= 0 && age < STALE_MS) return; // a refresh is running (or just ran and failed to clear it)
      writeFileSync(lock, '', { mode: 0o600 }); // a stuck lock: take it over
    }
    const child = spawn(process.execPath, [fileURLToPath(import.meta.url), 'refresh', sid, dch], { detached: true, stdio: 'ignore' });
    child.on('error', () => {});
    child.unref();
  } catch { /* best effort: the next render tries again */ }
}

// One `dch --xray` read as JSON objects, one per line; null when dch is missing, fails or times out.
function read(dch, what) {
  try {
    const out = execFileSync('dch', ['--xray', dch, `--${what}`, '--json'], {
      encoding: 'utf8', timeout: 10_000, maxBuffer: 16 << 20, stdio: ['ignore', 'pipe', 'ignore'],
    });
    return out.split('\n').flatMap((l) => { try { const o = JSON.parse(l); return o && typeof o === 'object' ? [o] : []; } catch { return []; } });
  } catch { return null; }
}

// Prosper's Questions tab "Open" group: In progress and Pending, where a status it does not know reads as pending
// (XrayTasks: Status(rawValue:) ?? .pending), so every question row but done and dropped.
export function openQuestions(lines) {
  return lines.filter((o) => o.question && typeof o.question === 'object' && !['done', 'dropped'].includes(o.question.status)).length;
}

// Prosper's Schedules tab count (XraySchedules.shown): rows of a known kind with an id whose status is pending, where a
// header with live:false ends the non-durable ones and a recurring row past its expiry reads expired.
export function pendingSchedules(lines, now = Date.now()) {
  const header = lines.find((o) => Number.isInteger(o.schema) && !o.schedule);
  const live = header?.live ?? true;
  return lines.filter(({ schedule: s }) => {
    if (!s || typeof s !== 'object' || typeof s.id !== 'string' || !['cron', 'wakeup', 'heartbeat'].includes(s.kind)) return false;
    if (s.status !== 'pending' || (!live && s.durable !== true)) return false;
    const exp = typeof s.expires === 'string' ? Date.parse(s.expires) : NaN;
    return !(s.recurring === true && exp <= now);
  }).length;
}

function refresh(sid, dch) {
  let tmp;
  try {
    const q = read(dch, 'questions'), s = read(dch, 'schedules');
    const c = { dch };
    if (q) c.questions = openQuestions(q);
    if (s) c.schedules = pendingSchedules(s);
    mkdirSync(hud(), { recursive: true });
    tmp = `${cachePath(sid)}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(c), { mode: 0o600 });
    renameSync(tmp, cachePath(sid)); // a failed read still writes the cache, so a missing dch is retried every 30 s, not every render
    tmp = null;
  } catch {
    try { if (tmp) unlinkSync(tmp); } catch { /* nothing to clean */ }
  } finally {
    try { unlinkSync(lockPath(sid)); } catch { /* already gone */ }
  }
}

function isMain() {
  try { return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url)); } catch { return false; }
}

if (isMain()) {
  const [, , cmd, sid, dch] = process.argv;
  if (cmd === 'refresh' && SID.test(sid ?? '') && DCH.test(dch ?? '')) {
    refresh(sid, dch);
    pruneHud();
  }
}
