// The PR poller's cheap change check between passes (prosper #2528 step 5): a conditional GET /notifications through
// `gh api -i`. A 304 costs no rate limit; a notification about a tracked PR asks for a pass at once. Read-only: it never
// marks anything read (no PATCH or PUT ever goes out).
//
// Captured 2026-12-10, gh 2.106.1: a 200 is `HTTP/2.0 200 OK`, CRLF headers (Etag W/"…", Last-Modified,
// X-Poll-Interval: 60), a blank line and the JSON array; a 304 is the headers only, and gh exits 1 with `gh: HTTP 304`
// on stderr. If-Modified-Since alone was answered 200 every time, even when equal to the Last-Modified just returned,
// and each such 200 counted against the rate limit; If-None-Match with the last ETag is what gets the 304. Both go out.
//
// The state is a plain object, { on, etag, lastModified, nextAt }: `on` false turns the check off for the poller's
// lifetime (a token without the notifications scope answers 403/404, or gh fails); nextAt honours X-Poll-Interval.
import { execFileSync } from 'node:child_process';
import { parseIncluded } from '../prs.mjs';

export const POLL_DEFAULT_S = 60; // GitHub's X-Poll-Interval when a response carries none
const POLL_MAX_S = 3600;
const HEADER = /^[\x20-\x7e]{1,200}$/; // a header value echoed back: printable, no CR or LF

export const initialNotify = () => ({ on: true, etag: '', lastModified: '', nextAt: 0 });

// The gh argv for one check.
export function notifyArgs(st) {
  const args = ['api', '-i'];
  if (HEADER.test(st?.etag ?? '')) args.push('-H', `If-None-Match: ${st.etag}`);
  if (HEADER.test(st?.lastModified ?? '')) args.push('-H', `If-Modified-Since: ${st.lastModified}`);
  args.push('/notifications');
  return args;
}

// A PR's key, host/owner/repo/number lower-cased, from its web URL (<host>/o/r/pull/7) or its API URL (the API host
// api.github.com, /repos/o/r/pulls/7; an Enterprise host, /api/v3/repos/o/r/pulls/7), all https; null for anything else.
export function prKey(url) {
  let u;
  try { u = new URL(String(url)); } catch { return null; }
  if (u.protocol !== 'https:') return null;
  let m = /^\/repos\/([^/]+)\/([^/]+)\/pulls\/([0-9]+)$/.exec(u.pathname);
  let host = u.hostname;
  if (m && host === 'api.github.com') host = 'github.com';
  else if (m) return null;
  else if ((m = /^\/api\/v3\/repos\/([^/]+)\/([^/]+)\/pulls\/([0-9]+)$/.exec(u.pathname))) { /* GHE API */ }
  else if (!(m = /^\/([^/]+)\/([^/]+)\/pull\/([0-9]+)$/.exec(u.pathname))) return null;
  return `${host}/${m[1]}/${m[2]}/${Number(m[3])}`.toLowerCase();
}

// One check's answer to { st (the next state), pass (true: a tracked PR has news) }. Pure: `text` is gh's stdout,
// `tracked` the PR web URLs the last pass read, `now` epoch ms.
// - 304: nothing changed; ETag and Last-Modified kept (or refreshed), nextAt from X-Poll-Interval.
// - 200: pass when a notification updated at or after the previous Last-Modified names a tracked PR. The first 200 (no
//   previous Last-Modified) is the baseline: what it lists is older than the pass that just ran.
// - anything else (403/404 for a missing scope, 401, any other status, no status line: gh failed): off for good.
export function readNotify(text, st, tracked, now = Date.now()) {
  const r = parseIncluded(text);
  if (!st?.on || (r.status !== 200 && r.status !== 304) || (r.status === 200 && !Array.isArray(r.body))) {
    return { st: { ...initialNotify(), on: false }, pass: false };
  }
  const poll = Number(r.headers['x-poll-interval']);
  const gapS = Number.isFinite(poll) && poll > 0 ? Math.min(POLL_MAX_S, poll) : POLL_DEFAULT_S;
  const next = {
    on: true,
    etag: r.headers.etag || st.etag || '',
    lastModified: r.headers['last-modified'] || st.lastModified || '',
    nextAt: now + gapS * 1000,
  };
  if (r.status === 304) return { st: next, pass: false };
  const since = Date.parse(st.lastModified); // none yet (the first 200, the baseline): NaN, and nothing is newer
  const keys = new Set([...(tracked ?? [])].map(prKey).filter(Boolean));
  const pass = r.body.some((n) => Date.parse(n?.updated_at) >= since && keys.has(prKey(n?.subject?.url)));
  return { st: next, pass };
}

// Runs one check through gh (its default host) and reads it. Never throws.
export function checkNotify(st, tracked, { timeoutMs = 15_000 } = {}) {
  let out = '';
  try {
    out = execFileSync('gh', notifyArgs(st), { encoding: 'utf8', timeout: timeoutMs, stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 16 << 20 });
  } catch (e) {
    out = String(e?.stdout ?? ''); // gh exits 1 on a 304 and on every HTTP error, the response still on stdout
  }
  return readNotify(out, st, tracked);
}
