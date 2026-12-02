// autologin browser step: a headless Chrome on a dedicated persistent profile, driven through playwright-core loaded
// from the module path in the config (the kit cannot npm install). It clicks only two things: the configured account
// in Google's account chooser, and a consent button. It never types: a sign-in prompt stops it.
//
// The driver interface the engine calls (tests pass a fake):
//   authorize(url, exited) -> resolves when `exited` (the login CLI's exit code) settles; throws an Error with
//   .kind = 'signed-out' (Google wants a sign-in), 'transient' (Google's error page) or 'timeout'.
import { createRequire } from 'node:module';
import { join } from 'node:path';

const CONSENT = /^(allow|allow access|confirm and continue|continue)$/i;
const fail = (kind, msg) => Object.assign(new Error(msg), { kind });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function loadPlaywright(modulePath) {
  try {
    return createRequire(join(modulePath, 'package.json'))(modulePath);
  } catch (e) {
    throw fail('setup', `cannot load playwright-core from playwright_core (${modulePath}): ${e.code ?? e.message}`);
  }
}

function launch(cfg, headless) {
  const { chromium } = loadPlaywright(cfg.playwrightCore);
  return chromium.launchPersistentContext(cfg.chromeProfile, {
    channel: 'chrome',
    headless,
    // the real keychain, so the cookies of the setup sign-in decrypt; and no automation flag for Google to see
    ignoreDefaultArgs: ['--use-mock-keychain', '--enable-automation'],
    args: ['--disable-blink-features=AutomationControlled'],
  });
}

export function playwrightDriver(cfg, { headed = false, timeoutMs = 120e3, screenshot } = {}) {
  return {
    async authorize(url, exited) {
      const ctx = await launch(cfg, !headed);
      const page = ctx.pages()[0] ?? (await ctx.newPage());
      try {
        await page.goto(url);
        const deadline = Date.now() + timeoutMs;
        const clickable = [page.locator(`[data-identifier="${cfg.email}"]`), page.getByRole('button', { name: CONSENT })];
        let done = false;
        exited.then(() => (done = true));
        while (!done) {
          await sleep(1000);
          if (done) break;
          if (Date.now() > deadline) throw fail('timeout', `timed out on ${new URL(page.url()).host}`);
          // password, email, or the "Verify it's you" re-auth of the session-length policy
          if (await page.locator('input[type=password], #identifierId, :text-matches("Verify it.s you")').first().isVisible().catch(() => false))
            throw fail('signed-out', 'the Chrome profile is signed out of Google; run autologin --setup');
          // Google's transient 5xx page never moves on by itself
          if (await page.getByText(/That.s an error/).first().isVisible().catch(() => false))
            throw fail('transient', `Google error page on ${new URL(page.url()).host}`);
          for (const c of clickable) {
            if (await c.first().isVisible().catch(() => false)) {
              await c.first().click().catch(() => {});
              break;
            }
          }
        }
      } catch (e) {
        if (screenshot) await page.screenshot({ path: screenshot }).catch(() => {});
        throw e;
      } finally {
        await ctx.close();
      }
    },
    // One-time: a visible Chrome on the profile; sign in to Google there and close the window.
    async setup() {
      const ctx = await launch(cfg, false);
      await new Promise((r) => ctx.on('close', r));
    },
  };
}
