// The dch meta push, shared by the status line (dch-bridge.mjs), the Refresh button (refresh.mjs, through
// dch-bridge.mjs) and the PR poller (poller.mjs), which pushes a session's list as soon as its pass changes it.
// Only the status line knows the session's model and effort: noteClaude stores them and every push carries them.
import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { kitStateDir } from './config-dir.mjs';
import { prMeta } from '../prs.mjs';

/* ---------- dch session meta ----------
 * Pushes the open PRs and merged total (key `prs`) and, once a render has named
 * them, the session's model and effort (key `claude`, below) to dch, which shows them for this
 * session (`dch --meta <session> '<json>'`; dch stamps the time and clears it when the program exits).
 * Pushed at once when the content or DCH_SESSION changes, and otherwise re-pushed every
 * 30 s even when unchanged: the push is fire-and-forget, so a dch that rejected
 * or missed it, or one that cleared the meta on a respawn (`dch --restart`
 * resumes the same sid with the same content), is repaired within 30 s. dch
 * treats an identical push as a no-op that keeps its stamp. The last push is
 * `<kit state>/hud/meta-<sid>.sent` ("<DCH_SESSION>\n<json>", mtime = push time),
 * since every render is a fresh process. The render never waits on dch, and a
 * dch without --meta just fails out of sight. Never throws, never prints —
 * every session's statusline runs through here (statusLine below prints the line).
 */
const META_MAX = 16_000; // dch rejects > 16384 bytes
const META_TOKENS = 1024; // and > 1024 JSON tokens: every object, array, key and value is one
const tokens = (v) => 1 + (Array.isArray(v) ? v.reduce((n, x) => n + tokens(x), 0)
  : v && typeof v === 'object' ? Object.values(v).reduce((n, x) => n + 1 + tokens(x), 0) : 0);
const META_REPUSH_MS = 30_000;
const SID = /^[0-9A-Za-z-]{1,64}$/;

/* ---------- the session's model and effort ----------
 * `claude`: {claude_session_id, model, effort, at}, from the status line's stdin (session_id, model.id, effort.level;
 * effort left out when stdin has none). The key is claude_session_id because Prosper strips keys ending in
 * "_session_id" from the rows it hands to extensions; a plain session_id would reach them. `at` is the epoch second
 * when this set became current: it moves only when the model, the effort or the dch session changes, so an unchanged
 * render or restart keeps it. Only the latest set is kept, with its dch session, in `<kit state>/hud/claude-<sid>.json`.
 */
const MODEL_MAX = 128, EFFORT_MAX = 32;
// Capped, with control characters and lone surrogates removed (it goes into an argv); '' when nothing usable is left.
const label = (v, max) => (typeof v === 'string' ? v.slice(0, max).replace(/[\p{Cc}\p{Cs}]/gu, '').trim() : '');
const claudePath = (sid) => join(kitStateDir(), 'hud', `claude-${sid}.json`);

// True when `name` is the dch session `full`. DCH_SESSION holds the name as given, but dch lists a name too long for its
// socket path (the poller's `--ls-json` name) as its first bytes, '-' and 6 hex digits of the whole name's djb2 hash
// (dch.c canon_name); `dch --meta` takes both. How many bytes are kept depends on the socket folder, so any count matches.
function sameDch(full, name) {
  if (full === name) return true;
  const m = /^(.+)-([0-9a-f]{6})$/.exec(name);
  if (!m || !full.startsWith(m[1])) return false; // no string there: throws, and readClaude reads that as no set
  let h = 5381;
  for (const b of Buffer.from(full)) h = (h * 33 + b) % 0x1000000;
  return h.toString(16).padStart(6, '0') === m[2];
}

// The stored set as pushed, or null when there is none for this session under `dch` or any field is off.
function readClaude(sid, dch) {
  try {
    const { dch: d, claude_session_id, model, effort, at } = JSON.parse(readFileSync(claudePath(sid), 'utf8'));
    if (!sameDch(d, dch) || claude_session_id !== sid || !model || label(model, MODEL_MAX) !== model) return null;
    if (effort !== undefined && (!effort || label(effort, EFFORT_MAX) !== effort)) return null;
    if (!Number.isSafeInteger(at) || at <= 0) return null;
    return { claude_session_id, model, effort, at }; // JSON.stringify leaves an undefined effort out
  } catch { return null; }
}

// Stores the set a render's stdin names, only when it differs from the stored one. A stdin with no usable model.id, or
// for another session, changes nothing. Never throws, never prints.
export function noteClaude(sid, input) {
  let tmp;
  try {
    const dch = process.env.DCH_SESSION;
    if (!dch || typeof sid !== 'string' || !SID.test(sid) || input?.session_id !== sid) return;
    const model = label(input.model?.id, MODEL_MAX);
    if (!model) return;
    const effort = label(input.effort?.level, EFFORT_MAX) || undefined;
    const was = readClaude(sid, dch);
    if (was && was.model === model && was.effort === effort) return;
    const file = claudePath(sid);
    mkdirSync(dirname(file), { recursive: true });
    tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify({ dch, claude_session_id: sid, model, effort, at: Math.floor(Date.now() / 1000) }), { mode: 0o600 });
    renameSync(tmp, file);
    tmp = null;
  } catch {
    try { if (tmp) unlinkSync(tmp); } catch { /* nothing to clean */ }
  }
}

// `dch` and `force` are the Refresh button's (refresh.mjs): its own session argument, and a push even when the same
// content went out under 30 s ago.
export function pushMeta(sid, state, dch = process.env.DCH_SESSION, force = false) {
  let tmp;
  try {
    if (!dch || typeof sid !== 'string' || !SID.test(sid)) return;
    const body = { prs: prMeta(state) };
    const claude = readClaude(sid, dch);
    if (claude) body.claude = claude;
    let json = JSON.stringify(body);
    while ((Buffer.byteLength(json) > META_MAX || tokens(JSON.parse(json)) > META_TOKENS) && body.prs.open.length) {
      body.prs.open.pop();
      json = JSON.stringify(body);
    }
    // The dch session is part of the key: the same claude session resumed under
    // another dch session has nothing there yet.
    const sent = `${dch}\n${json}`;
    const file = join(kitStateDir(), 'hud', `meta-${sid}.sent`);
    if (!force) try {
      const age = Date.now() - statSync(file).mtimeMs;
      if (age >= 0 && age < META_REPUSH_MS && readFileSync(file, 'utf8') === sent) return;
    } catch { /* never sent */ }
    const child = spawn('dch', ['--meta', dch, json], { detached: true, stdio: 'ignore' });
    child.on('error', () => {}); // no dch on PATH: ENOENT arrives async, must not crash the render
    child.unref();
    mkdirSync(dirname(file), { recursive: true });
    tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, sent, { mode: 0o600 });
    renameSync(tmp, file);
    tmp = null;
  } catch {
    try { if (tmp) unlinkSync(tmp); } catch { /* nothing to clean */ }
  }
}
