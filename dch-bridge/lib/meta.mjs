// The dch meta push, shared by the status line (dch-bridge.mjs), the Refresh button (refresh.mjs, through
// dch-bridge.mjs) and the PR poller (poller.mjs), which pushes a session's list as soon as its pass changes it.
import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { kitStateDir } from './config-dir.mjs';
import { prMeta } from '../prs.mjs';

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
export function pushMeta(sid, state, dch = process.env.DCH_SESSION, force = false) {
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
