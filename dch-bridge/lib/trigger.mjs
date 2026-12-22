// The PR poller's files in <kit state>/hud/ (poller.mjs has the whole design):
//   prs-poller.pid      the single poller's lock: its pid, then its kit version on line 2 (another version's lock is taken
//                       over); mtime refreshed every few seconds while it runs
//   prs-poller.trigger  the wake-up seam: requestPass() stamps it, and a sleeping poller whose last pass started before
//                       that stamp runs the next pass at once (rate-limit backoff still wins)
// Kept apart from poller.mjs so prs.mjs (which the poller imports) can request a pass without a circular import.
import { closeSync, mkdirSync, openSync, statSync, utimesSync } from 'node:fs';
import { join } from 'node:path';
import { kitStateDir } from './config-dir.mjs';

export const hudDir = () => join(kitStateDir(), 'hud');
export const lockPath = () => join(hudDir(), 'prs-poller.pid');
export const triggerPath = () => join(hudDir(), 'prs-poller.trigger');

// Ask the running poller for a pass now. Never throws, never waits; with no poller running it only leaves the stamp,
// which the next poller reads as a recent event (a faster first interval). Starting one is ensurePoller's job.
export function requestPass(now = Date.now()) {
  try {
    mkdirSync(hudDir(), { recursive: true });
    const f = triggerPath();
    closeSync(openSync(f, 'a', 0o600));
    const t = new Date(now);
    utimesSync(f, t, t);
  } catch { /* best effort */ }
}

// The last requestPass() time in epoch ms, 0 when never.
export function lastRequest() {
  try { return statSync(triggerPath()).mtimeMs; } catch { return 0; }
}
