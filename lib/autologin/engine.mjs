// autologin engine: one tick. Outside the approved hours it does nothing. Inside, it walks the targets one at a time
// (the OIDC callback port 8250 and the Chrome profile are shared, so nothing runs in parallel): probe, renew a vault
// token that is close to its end, and log in through the browser step when the login is gone.
// Prints only actions and probe-state changes, so a quiet log means nothing happened.
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { inHours } from './config.mjs';
import { RECIPES, redact, startLogin } from './recipes.mjs';

const ATTEMPTS = 3; // tries on Google's transient error page

const readStamp = (f) => {
  try {
    return +readFileSync(f, 'utf8') || 0;
  } catch {
    return 0;
  }
};
const readText = (f) => {
  try {
    return readFileSync(f, 'utf8');
  } catch {
    return '';
  }
};

// deps: env, now() -> Date, driver (see browser.mjs), notify(msg), log(msg), sleep(ms)
// opts: only (target name), force (log in without the probe and the backoff), probeOnly (print each state, change nothing)
// Returns { ran, failures }.
export async function runOnce(cfg, deps, opts = {}) {
  const { env, now, driver, notify, log, sleep } = deps;
  const targets = cfg.targets.filter((t) => !opts.only || t.name === opts.only);
  if (opts.only && !targets.length) throw new Error(`no target named ${opts.only}`);
  if (!opts.probeOnly && !inHours(cfg.hours, now())) return { ran: false, failures: 0 };
  mkdirSync(cfg.stateDir, { recursive: true, mode: 0o700 });
  const signedOut = join(cfg.stateDir, 'signed-out');
  let failures = 0;

  for (const t of targets) {
    const r = RECIPES[t.kind];
    const probeFile = join(cfg.stateDir, `${t.name}.probe`);
    const failFile = join(cfg.stateDir, `${t.name}.failed`);
    if (opts.probeOnly) {
      log(`${t.name}: ${r.probe(t, cfg, env)}`);
      continue;
    }
    let state = 'expired';
    if (!opts.force) {
      state = r.probe(t, cfg, env);
      if (state !== readText(probeFile)) log(`${t.name}: probe ${state}`);
      writeFileSync(probeFile, state);
      if (state === 'renew') {
        const res = r.renew(t, cfg, env);
        log(`${t.name}: ${res}`);
        if (res === 'renewed') continue;
        state = 'expired';
      }
      if (state !== 'expired') continue; // valid, network (no login while the network is down), unknown
      const t0 = now().getTime();
      if (readStamp(failFile) > t0 - cfg.backoffMs || readStamp(signedOut) > t0 - cfg.backoffMs) continue;
    }

    log(`${t.name}: logging in`);
    try {
      for (let attempt = 1; ; attempt++) {
        const l = startLogin(r.login(t, cfg), r.env(t, env), r.pickUrl);
        try {
          const url = await l.url;
          await driver.authorize(url, l.exited);
          const code = await l.exited;
          if (code !== 0) throw new Error(`login exited ${code}: ${l.tail()}`);
          break;
        } catch (e) {
          l.kill();
          if (e.kind !== 'transient' || attempt === ATTEMPTS) throw e;
          log(`${t.name}: ${redact(e.message)}, retrying in 30s`);
          await sleep(30e3);
        }
      }
      log(`${t.name}: logged in`);
      rmSync(failFile, { force: true });
      rmSync(signedOut, { force: true });
      rmSync(probeFile, { force: true });
    } catch (e) {
      failures++;
      const msg = redact(e.message);
      log(`${t.name}: login failed: ${msg}`);
      if (e.kind === 'signed-out') {
        // every later login would hit the same sign-in page: stop the run, never type a password
        writeFileSync(signedOut, String(now().getTime()));
        notify(`${msg}. Logins are paused.`);
        break;
      }
      writeFileSync(failFile, String(now().getTime()));
      notify(`${t.name}: login failed: ${msg}`);
    }
  }
  return { ran: true, failures };
}
