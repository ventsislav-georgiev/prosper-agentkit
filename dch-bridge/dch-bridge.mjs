#!/usr/bin/env node
// The Prosper Agent Kit's `dch-bridge` piece: Claude Code's status line. Claude Code runs it through the kit runner, so
// KIT_STATE_DIR names the kit's state folder. It prints one line: the model and effort as text, then an icon and a
// number each for the session's open PRs, open questions and schedules (statusLine below). It runs as the status line
// also because that is what Claude Code re-runs on every render of every session: each run pushes the session's PRs to
// dch and keeps their state fresh (prs.mjs).
// `dch-bridge.mjs --refresh --session <dch session> [--sid <id>] [--transcript <path>]` is the other entry: the X-ray
// PRs tab's Refresh button (kit command prs.refresh, through the prs-refresh tool). It runs once and exits (refresh.mjs).
import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { isatty } from 'node:tty';
import { kitStateDir } from './lib/config-dir.mjs';
import { heartbeatAge } from './lib/heartbeat.mjs';
import { load, prMeta, refreshIfStale } from './prs.mjs';
import { xrayCounts } from './xray.mjs';

/* ---------- dch session meta ----------
 * Pushes the open PRs and merged total to dch, which shows them for this
 * session (`dch --meta <session> '<json>'`, standard key `prs`; dch stamps the time and clears it when the program exits). Pushed at
 * once when the content or DCH_SESSION changes, and otherwise re-pushed every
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
// `dch` and `force` are the Refresh button's (refresh.mjs): its own session argument, and a push even when the same
// content went out under 30 s ago.
function pushMeta(sid, state, dch = process.env.DCH_SESSION, force = false) {
  let tmp;
  try {
    if (!dch || typeof sid !== 'string' || !/^[0-9A-Za-z-]{1,64}$/.test(sid)) return;
    const body = { prs: prMeta(state) };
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

/* ---------- the line ----------
 * "<model> <effort>" as dim text, then for open PRs, open questions and schedules a coloured Nerd Font glyph and the
 * number, in that order, no labels; a count of 0 or unknown is left out. The glyphs stand in for Prosper's SF Symbols
 * (arrow.triangle.pull, questionmark.bubble, clock.arrow.circlepath) and the colours are Prosper's default theme blue
 * (#21CCFF), the questions orange (#FF9433) and indigo (#5D81FF). Last, only when the session's heartbeat stamp is
 * stale (lib/heartbeat.mjs), "heartbeat <age>" in red (#FF453A): hours, or days from 48 h. Every part ends with an SGR
 * reset.
 */
const DIM = '\x1b[2m', RESET = '\x1b[0m';
const fg = (r, g, b) => `\x1b[38;2;${r};${g};${b}m`;
const COUNTS = [
  ['prs', '\u{f407}', fg(33, 204, 255)], // nf-oct-git_pull_request
  ['questions', '\u{f0186}', fg(255, 148, 51)], // nf-md-comment_question_outline: Prosper's questionmark.bubble
  ['schedules', '\u{f1da}', fg(93, 129, 255)], // nf-fa-history (clock with a circling arrow)
];
const text = (v) => (typeof v === 'string' ? v.replace(/[\x00-\x1f\x7f-\x9f]/g, '').trim().slice(0, 60) : '');
const ago = (ms) => (ms < 48 * 3600_000 ? `${Math.floor(ms / 3600_000)}h` : `${Math.floor(ms / 86_400_000)}d`);
function statusLine(input, counts, staleMs = null) {
  const words = [text(input?.model?.display_name), text(input?.effort?.level)].filter(Boolean).join(' ');
  const parts = words ? [`${DIM}${words}${RESET}`] : [];
  for (const [k, glyph, colour] of COUNTS) {
    if (Number.isSafeInteger(counts[k]) && counts[k] > 0) parts.push(`${colour}${glyph} ${counts[k]}${RESET}`);
  }
  if (Number.isFinite(staleMs) && staleMs > 0) parts.push(`${fg(255, 69, 58)}heartbeat ${ago(staleMs)}${RESET}`);
  return parts.join(' ');
}

if (process.argv[2] === '--refresh') {
  const { main } = await import('./refresh.mjs');
  process.exitCode = main(process.argv.slice(3), pushMeta);
} else {
  // Claude Code's stdin payload (model, effort, session_id). A TTY means a person ran this by hand, so stdin is not read.
  let input = {};
  try { if (!isatty(0)) input = JSON.parse(readFileSync(0, 'utf8')) ?? {}; } catch { /* empty or not JSON */ }
  // The session id: the env var is this process's own; the stdin payload is the fallback for one that does not set it.
  const sid = process.env.CLAUDE_CODE_SESSION_ID || input?.session_id;
  // One state read serves both jobs; load() returns an empty state for a missing or invalid sid.
  const state = load(sid);
  pushMeta(sid, state);
  refreshIfStale(sid, state);
  try {
    const counts = { prs: prMeta(state).open_total, ...xrayCounts(sid, process.env.DCH_SESSION) };
    const line = statusLine(input, counts, heartbeatAge(process.env.DCH_SESSION));
    if (line) process.stdout.write(`${line}\n`);
  } catch { /* never an error on the status line */ }
}
