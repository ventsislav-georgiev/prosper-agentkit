#!/usr/bin/env node
// The Prosper Agent Kit's `dch-bridge` piece: Claude Code's status line. Claude Code runs it through the kit runner, so
// KIT_STATE_DIR names the kit's state folder. It prints one line: the model and effort as text, then an icon and a
// number each for the session's open PRs, open questions and schedules (statusLine below). It runs as the status line
// also because that is what Claude Code re-runs on every render of every session: each run pushes the session's PRs,
// model and effort to dch (lib/meta.mjs). It never reads gh: for a session inside dch it only makes sure the one shared
// PR poller runs (poller.mjs ensurePoller); outside dch it starts a detached one-session read when the state is a
// minute old (prs.mjs).
// `dch-bridge.mjs --refresh --session <dch session> [--sid <id>] [--transcript <path>]` is the other entry: the X-ray
// PRs tab's Refresh button (kit command prs.refresh, through the prs-refresh tool). It runs once and exits (refresh.mjs).
import { readFileSync } from 'node:fs';
import { isatty } from 'node:tty';
import { heartbeatAge } from './lib/heartbeat.mjs';
import { noteClaude, pushMeta } from './lib/meta.mjs';
import { ensurePoller } from './poller.mjs';
import { load, prMeta, refreshIfStale } from './prs.mjs';
import { xrayCounts } from './xray.mjs';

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
  noteClaude(sid, input); // before the push, which carries what it stored
  pushMeta(sid, state);
  // inside dch the shared poller reads the PRs (it sees the session through dch --ls-json); outside, nothing would
  if (process.env.DCH_SESSION) ensurePoller(state); else refreshIfStale(sid, state);
  try {
    const counts = { prs: prMeta(state).open_total, ...xrayCounts(sid, process.env.DCH_SESSION) };
    const line = statusLine(input, counts, heartbeatAge(process.env.DCH_SESSION));
    if (line) process.stdout.write(`${line}\n`);
  } catch { /* never an error on the status line */ }
}
