// Removes the state files of sessions long idle from <kit state>/hud/: claude-<sid>.json, meta-<sid>.sent,
// prs-<sid>.json and xray-<sid>.json. Run by the detached xray refresh (xray.mjs), never by a render or the poller, at
// most once a day for the machine (the mtime of prune.stamp, set before the pass so parallel refreshers skip it).
// - A session's files go together, 60 days after the newest of them was written: claude-<sid>.json alone is rewritten
//   only when the model or effort changes, so its own age says nothing, and losing it would move `at` (meta.mjs).
// - All of them stay while prs-<sid>.json lists an open PR or cannot be read, or when one of them is no regular file.
// - prs-<sid>.json stays while the pre-kit file it was imported from exists: without it a resumed session would import
//   that old list again (prs.mjs importLegacy). That folder is only looked at, never changed.
// - What a crashed write or refresher left (<file>.<pid>.tmp, xray-<sid>.lock) goes after a day, whatever its session.
// Any other name, a directory or a symlink is left alone. A time in the future counts as new.
import { closeSync, lstatSync, openSync, readdirSync, readFileSync, unlinkSync, utimesSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { getClaudeConfigDir } from './config-dir.mjs';
import { hudDir } from './trigger.mjs';

const DAY_MS = 24 * 60 * 60_000;
const IDLE_MS = 60 * DAY_MS;
const STATE = /^(?:(?:claude|prs|xray)-([0-9A-Za-z-]{1,64})\.json|meta-([0-9A-Za-z-]{1,64})\.sent)$/;
const LEFTOVER = /^(?:(?:(?:claude|prs|xray)-[0-9A-Za-z-]{1,64}\.json|meta-[0-9A-Za-z-]{1,64}\.sent)\.[0-9]+\.tmp|xray-[0-9A-Za-z-]{1,64}\.lock)$/;

// lstat, or null when there is nothing there; any other failure throws.
function look(path) {
  try { return lstatSync(path); } catch (e) { if (e?.code === 'ENOENT') return null; throw e; }
}

const isObj = (v) => v && typeof v === 'object' && !Array.isArray(v);
function noOpenPrs(path) {
  const s = JSON.parse(readFileSync(path, 'utf8'));
  return isObj(s) && (s.open === undefined || (isObj(s.open) && !Object.keys(s.open).length));
}

const hasLegacy = (name) => [getClaudeConfigDir(), join(homedir(), '.claude')].some((d) => look(join(d, 'hud', name)));

function pruneSession(hud, names, now) {
  const stats = names.map((n) => look(join(hud, n))).filter(Boolean);
  if (!stats.length || !stats.every((s) => s.isFile())) return;
  if (!(now - Math.max(...stats.map((s) => s.mtimeMs)) > IDLE_MS)) return;
  const prs = names.find((n) => n.startsWith('prs-'));
  if (prs && !noOpenPrs(join(hud, prs))) return;
  for (const n of names) if (n !== prs || !hasLegacy(n)) unlinkSync(join(hud, n));
}

// Never throws, never prints.
export function pruneHud(now = Date.now()) {
  try {
    const hud = hudDir(), stamp = join(hud, 'prune.stamp');
    const last = look(stamp);
    if (last && (!last.isFile() || now - last.mtimeMs < DAY_MS)) return;
    closeSync(openSync(stamp, 'a', 0o600));
    utimesSync(stamp, new Date(now), new Date(now));
    const sessions = new Map();
    for (const name of readdirSync(hud)) {
      const m = STATE.exec(name);
      if (m) {
        const sid = m[1] ?? m[2];
        sessions.set(sid, [...(sessions.get(sid) ?? []), name]);
      } else if (LEFTOVER.test(name)) {
        try {
          const f = join(hud, name), s = lstatSync(f);
          if (s.isFile() && now - s.mtimeMs > DAY_MS) unlinkSync(f);
        } catch { /* gone meanwhile */ }
      }
    }
    for (const names of sessions.values()) {
      try { pruneSession(hud, names, now); } catch { /* unreadable or gone meanwhile: kept */ }
    }
  } catch { /* no state yet, or no write access */ }
}
