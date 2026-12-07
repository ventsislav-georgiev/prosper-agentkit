// #2445: the heartbeat stamp. `todo.py plan <project>` (what every heartbeat tick runs) writes
// <kit state>/heartbeat/<DCH_SESSION>.stamp; the status line shows "heartbeat <age>" when the session's stamp is stale,
// because a session-only CronCreate job can be dropped inside a running session without a trace. No stamp ever (a
// session that never ran plan) shows nothing.
import { statSync } from 'node:fs';
import { join } from 'node:path';
import { kitStateDir } from './config-dir.mjs';

export const STALE_MS = 2 * 3600_000;
// The same check as todo.py's: a dch session name, no path separators.
const SESSION = /^[0-9A-Za-z._-]{1,64}$/;
export const stampFile = (session) => join(kitStateDir(), 'heartbeat', `${session}.stamp`);

// The stamp's age in ms when it counts as stale at `now`, else null. Heartbeats run Mon-Fri 08:00-19:00 local, so
// outside that window nothing is stale, and inside it the clock starts at today's 08:00: a stamp from last night or
// Friday is not reported until the day's first ticks had 2 h to land.
export function staleAge(stampMs, now = new Date()) {
  if (!Number.isFinite(stampMs)) return null;
  const day = now.getDay(), hour = now.getHours();
  if (day === 0 || day === 6 || hour < 8 || hour >= 19) return null;
  const opened = new Date(now);
  opened.setHours(8, 0, 0, 0);
  if (now.getTime() - Math.max(stampMs, opened.getTime()) < STALE_MS) return null;
  return now.getTime() - stampMs;
}

// The session's stale age, or null: no session, a name todo.py would not stamp, no stamp file, or a fresh stamp.
export function heartbeatAge(session, now = new Date()) {
  try {
    if (typeof session !== 'string' || !SESSION.test(session)) return null;
    return staleAge(statSync(stampFile(session)).mtimeMs, now);
  } catch {
    return null;
  }
}
