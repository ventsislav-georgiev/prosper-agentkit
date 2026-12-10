#!/usr/bin/env node
// PRs opened in this session: the open ones listed, the merged ones counted.
//
// Three entry points, one file:
//   `prs.mjs add <sid>`      — URLs on stdin, for a hook of your own that sees a PR opened
//   `prs.mjs refresh <sid>`  — asks gh for each open PR's state, moves merged
//                              ones into the counter; spawned detached by the status line
//   import { load, prMeta, refreshIfStale } — the dch meta push and the refresh trigger, never block
//   import { add, refresh } — the Refresh button's pass (refresh.mjs), which adds the PRs it found in the transcripts
//
// State never leaves <kit state>/hud/prs-<sid>.json, so it is per session by
// construction — no shared-file race like the OMC stdin cache has.
import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync, readFileSync, realpathSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { getClaudeConfigDir, kitStateDir } from './lib/config-dir.mjs';
import { requestPass } from './lib/trigger.mjs';

const REFRESH_MS = 60_000;

// Terminal-bound text: C0 and C1 controls (ESC, BEL, CSI ...) must never reach the screen from a gh title or a state file.
const clean = (s) => String(s ?? '').replace(/[\x00-\x1f\x7f-\x9f]/g, '');

const statePath = (sid) => join(kitStateDir(), 'hud', `prs-${sid}.json`);

// Same rule as prs-add.py and the meta push: a sid outside it is no session, so it never becomes a path.
const SID = /^[0-9A-Za-z-]{1,64}$/;
const validSid = (sid) => typeof sid === 'string' && SID.test(sid);

export function load(sid) {
  if (!validSid(sid)) return { open: {}, merged: 0 };
  try {
    const s = JSON.parse(readFileSync(statePath(sid), 'utf8'));
    const isObj = (v) => v && typeof v === 'object' && !Array.isArray(v);
    if (!isObj(s)) return { open: {}, merged: 0 }; // a file holding null or a list
    if (!isObj(s.open)) s.open = {}; // a hand-edited open: add and refresh index into it
    return s;
  } catch (e) {
    return e?.code === 'ENOENT' ? importLegacy(sid) : { open: {}, merged: 0 };
  }
}

// Pre-kit HUD file, read once when the kit has no state yet; never written or removed.
function importLegacy(sid) {
  const none = { open: {}, merged: 0 };
  try {
    const old = JSON.parse(readFileSync(join(getClaudeConfigDir(), 'hud', `prs-${sid}.json`), 'utf8'));
    const isObj = (v) => v && typeof v === 'object' && !Array.isArray(v);
    if (!isObj(old) || !isObj(old.open)) return none;
    const open = {};
    for (const [url, pr] of Object.entries(old.open)) {
      if (parseUrl(url) && isObj(pr) && typeof pr.repo === 'string' && Number.isInteger(pr.num) && pr.num > 0) open[url] = { repo: pr.repo, num: pr.num };
    }
    const merged = Number.isSafeInteger(old.merged) && old.merged >= 0 ? old.merged : 0;
    if (!Object.keys(open).length && !merged) return none;
    const state = { open, merged, checkedAt: 0 };
    save(sid, state);
    return state;
  } catch { return none; }
}

// tmp + rename: the poller writes while renders read, and a reader must never see half a file.
function save(sid, state) {
  if (!validSid(sid)) return;
  let tmp;
  try {
    mkdirSync(dirname(statePath(sid)), { recursive: true });
    tmp = `${statePath(sid)}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(state));
    renameSync(tmp, statePath(sid));
  } catch {
    try { if (tmp) unlinkSync(tmp); } catch { /* nothing to clean */ }
  }
}
export { save as store };

/* ---------- refresh ---------- */
// For a session outside dch only (no DCH_SESSION: the poller cannot see it, poller.mjs): kicks off a detached
// `refresh` when the state is older than REFRESH_MS. The status line must never wait on the network.
export function refreshIfStale(sid, state) {
  if (!validSid(sid) || (!Object.keys(state.open ?? {}).length && !state.merged)) return;
  try {
    if (Date.now() - (state.checkedAt ?? 0) > REFRESH_MS) {
      spawn(process.execPath, [fileURLToPath(import.meta.url), 'refresh', sid], {
        detached: true, stdio: 'ignore',
      }).unref();
    }
  } catch { /* best effort */ }
}

// Per-PR status keys, each present only when known. Anything outside these keys and values is dropped, so a
// hand-edited state file cannot widen the push.
const CI = { SUCCESS: 'pass', FAILURE: 'fail', ERROR: 'fail', PENDING: 'pending', EXPECTED: 'pending' };
const REVIEW = { APPROVED: 'approved', CHANGES_REQUESTED: 'changes_requested', REVIEW_REQUIRED: 'required' };
const CI_VALUES = new Set(Object.values(CI)), REVIEW_VALUES = new Set(Object.values(REVIEW));
const COUNTS = ['threads', 'threads_total', 'approvals', 'comments']; // non-negative integers, absent when unknown
const LOGIN = /^(?=[A-Za-z0-9-]{1,39}(\[bot\])?$)[A-Za-z0-9]+(-[A-Za-z0-9]+)*(\[bot\])?$/; // GitHub login: 1-39 alphanumerics, single inner hyphens; an App adds [bot]
const MAX_APPROVERS = 20;
function statusOf(pr) {
  const o = {};
  if (CI_VALUES.has(pr?.ci)) o.ci = pr.ci;
  if (REVIEW_VALUES.has(pr?.review)) o.review = pr.review;
  for (const k of COUNTS) if (Number.isInteger(pr?.[k]) && pr[k] >= 0) o[k] = pr[k];
  // logins of the approving reviewers; an empty list is left out (unknown or none, `approvals` tells which)
  if (Array.isArray(pr?.approvers)) {
    const a = pr.approvers.filter((l) => typeof l === 'string' && LOGIN.test(l)).slice(0, MAX_APPROVERS);
    if (a.length) o.approvers = a;
  }
  if (pr?.draft === true) o.draft = true;
  if (pr?.mergeable === 'conflict') o.mergeable = 'conflict';
  if (pr?.autoMerge === true) o.autoMerge = true;
  return o;
}

// GraphQL PullRequest node to the stored status keys (the same ones statusOf lets through).
function statusFrom(p) {
  const o = {};
  const ci = CI[p.commits?.nodes?.[0]?.commit?.statusCheckRollup?.state];
  if (ci) o.ci = ci;
  if (REVIEW[p.reviewDecision]) o.review = REVIEW[p.reviewDecision];
  // shortcut: only the first 100 threads are fetched, so past 100 `threads` is left out (unknown), upgrade to paging to count them
  const tt = p.reviewThreads?.totalCount;
  const tn = p.reviewThreads?.nodes;
  if (Array.isArray(tn) && Number.isInteger(tt) && tt <= 100 && tn.length === tt) o.threads = tn.filter((t) => t?.isResolved === false).length;
  if (Number.isInteger(tt)) o.threads_total = tt;
  const rev = p.latestOpinionatedReviews?.nodes; // already the latest per reviewer
  if (Array.isArray(rev)) {
    const ok = rev.filter((r) => r?.state === 'APPROVED');
    o.approvals = ok.length; // counts every approval, even those whose login is skipped below
    const a = statusOf({ approvers: ok.map((r) => r.author?.login) }).approvers; // a missing author (ghost) or bad login is skipped
    if (a) o.approvers = a;
  }
  // conversation + review comments; left out when a thread count is missing or past the first 100 (it would undercount)
  const conv = p.comments?.totalCount, th = p.reviewThreads?.nodes;
  if (Number.isInteger(conv) && Number.isInteger(tt) && tt <= 100 && Array.isArray(th) && th.every((t) => Number.isInteger(t?.comments?.totalCount))) {
    o.comments = conv + th.reduce((n, t) => n + t.comments.totalCount, 0);
  }
  if (p.isDraft === true) o.draft = true;
  if (p.mergeable === 'CONFLICTING') o.mergeable = 'conflict';
  if (p.autoMergeRequest) o.autoMerge = true;
  return o;
}

// Open PRs and the merged count for the status line's dch meta push, open in
// insertion order, capped at 50 with titles trimmed so the payload stays small. Old state
// files carry `open: []`, which means none. Consumers render these as links, so
// only exact PR URLs pass (parseUrl, any plain host), and repo and num come from the URL itself.
export function prMeta(state) {
  const open = (state.open && !Array.isArray(state.open) ? Object.entries(state.open) : [])
    .map(([url, pr]) => [parseUrl(url), url, pr])
    .filter(([m, , pr]) => m && pr?.found !== true); // #2395: a found PR shows once gh said it is open
  return {
    open_total: open.length, // every open PR, while the list is capped at 50 and trimmed to dch's size caps
    // epoch seconds of the last successful gh status read; left out when there never was one
    ...(Number(state.statusAt) > 0 ? { checked: Math.floor(Number(state.statusAt) / 1000) } : {}),
    open: open
      .slice(0, 50)
      .map(([m, url, pr]) => ({ url, repo: m.repo, num: m.num, title: clean(pr?.title).slice(0, 120), ...statusOf(pr) })),
    merged: Number(state.merged) || 0,
  };
}

/* ---------- cli ---------- */
// The same shape the prs-add hook passes: https, a plain host (no user, port, query or fragment), /<owner>/<repo>/pull/<n>.
// Any host, so GitHub Enterprise works. The host starts alphanumeric, so nothing parsed can start with "-".
const PR_URL = /^https:\/\/([A-Za-z0-9][A-Za-z0-9.-]*)\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\/pull\/([0-9]{1,9})$/;
export function parseUrl(url) {
  const m = PR_URL.exec(String(url));
  return m ? { host: m[1], repo: `${m[2]}/${m[3]}`, num: Number(m[4]) } : null;
}

// #2454: the hosts gh has a login for, the top-level keys of its hosts.yml (gh's own lookup: GH_CONFIG_DIR, else
// $XDG_CONFIG_HOME/gh, else ~/.config/gh). null when the file is unreadable or names no host: then nothing is known and
// every host passes, as before (gh may run on GH_TOKEN alone, or hosts.yml may be mid-write). Only the keys are read.
function ghHosts() {
  const dir = process.env.GH_CONFIG_DIR || join(process.env.XDG_CONFIG_HOME || join(homedir(), '.config'), 'gh');
  try {
    const hosts = new Set([...readFileSync(join(dir, 'hosts.yml'), 'utf8').matchAll(/^([A-Za-z0-9][A-Za-z0-9.-]*):[ \t]*$/gm)]
      .map((m) => m[1].toLowerCase()));
    return hosts.size ? hosts : null;
  } catch { return null; }
}
// gh can read a PR on this host: github.com, GH_HOST, or a host in hosts.yml (any host when hosts.yml is unknown). A
// fixture URL like https://example.com/o/r/pull/12 is not: gh would fail on it every pass and the PR would stay listed.
const ghCan = (host, hosts) => hosts === null || hosts.has(host.toLowerCase()) || host.toLowerCase() === 'github.com'
  || host.toLowerCase() === String(process.env.GH_HOST ?? '').toLowerCase();

// `found`: the URLs come from a transcript scan (refresh.mjs), not a hook that saw the PR opened just now. A found PR
// is hidden (prMeta) until gh says it is open, and a found one that is merged or closed is never counted: it may be
// an old PR counted before mergedUrls existed, so counting it could double the total.
export function add(sid, urls, found = false) {
  const state = load(sid);
  state.open ??= {};
  const hosts = ghHosts();
  for (const url of urls) {
    const pr = parseUrl(url); // anything but a PR URL is refused: no flag, no escape reaches gh or the state
    // Already tracked, or already counted as merged (or a found one already seen closed) — re-adding would double it.
    // A host gh has no login for is refused (#2454).
    if (pr && ghCan(pr.host, hosts) && !state.open[url] && !(state.mergedUrls ?? []).includes(url)) {
      // changedAt: a new PR is a change, so the poller reads fast for a few minutes (poller.mjs nextInterval)
      state.open[url] = found ? { repo: pr.repo, num: pr.num, found: true, changedAt: Date.now() } : { repo: pr.repo, num: pr.num, changedAt: Date.now() };
    }
  }
  state.checkedAt = 0; // force the next status line run to fetch titles
  save(sid, state);
  requestPass(); // the running poller reads the new PRs now instead of at its next interval
}

// The PullRequest fields every pass reads (statusFrom maps them).
const FIELDS = 'state title isDraft mergeable reviewDecision autoMergeRequest{enabledAt} '
  + 'commits(last:1){nodes{commit{statusCheckRollup{state}}}} comments{totalCount} latestOpinionatedReviews(first:100){nodes{state author{login}}} '
  + 'reviewThreads(first:100){totalCount nodes{isResolved comments{totalCount}}}';
const GONE = /Could not resolve to a (Repository|PullRequest)/;
export const CHUNK = 50; // PRs per GraphQL request: 50 x (100 reviews + 100 threads) stays well inside GitHub's node limit

/* ---------- batched read ----------
 * One `gh api graphql` per host per pass (per CHUNK PRs past 50): every PR is an aliased
 * `pN:repository(owner:"o",name:"r"){pullRequest(number:n){FIELDS}}`. Owner and name pass PR_URL's
 * [A-Za-z0-9_.-]+, so JSON.stringify is a valid GraphQL string literal and nothing can break out of it. `-i` adds the
 * HTTP status line and headers before the body (a real sample: `HTTP/2.0 200 OK`, `Retry-After`/`X-Ratelimit-*` headers,
 * a blank line, the JSON), so a rate limit's Retry-After is readable. */
export function buildQueries(refs, chunk = CHUNK) {
  const byHost = new Map();
  for (const r of refs) {
    const h = r.host.toLowerCase();
    if (!byHost.has(h)) byHost.set(h, []);
    byHost.get(h).push(r);
  }
  const out = [];
  for (const [host, list] of byHost) {
    for (let i = 0; i < list.length; i += chunk) {
      const part = list.slice(i, i + chunk), aliases = {};
      const body = part.map((r, j) => {
        const [owner, name] = r.repo.split('/');
        aliases[`p${j}`] = r.url;
        return `p${j}:repository(owner:${JSON.stringify(owner)},name:${JSON.stringify(name)}){pullRequest(number:${r.num}){${FIELDS}}}`;
      });
      out.push({ host, aliases, query: `query{${body.join(' ')}}` });
    }
  }
  return out;
}

// `gh api -i` output to { status, headers (lower-cased names), body (parsed JSON or null) }.
export function parseIncluded(text) {
  const s = String(text ?? '');
  const m = /^HTTP\/[0-9.]+ ([0-9]{3})[^\n]*\n([\s\S]*?)\r?\n\r?\n/.exec(s);
  const headers = {};
  let status = null, rest = s;
  if (m) {
    status = Number(m[1]);
    for (const l of m[2].split(/\r?\n/)) {
      const i = l.indexOf(':');
      if (i > 0) headers[l.slice(0, i).trim().toLowerCase()] = l.slice(i + 1).trim();
    }
    rest = s.slice(m[0].length);
  }
  let body = null;
  try { body = JSON.parse(rest); } catch { /* no JSON: network, timeout, HTML error page */ }
  return { status, headers, body };
}

// A rate limit in one response: HTTP 429, a 403 that says so (GitHub's secondary limits) or carries Retry-After, or a
// GraphQL RATE_LIMITED error. retryAfterMs from Retry-After (seconds), else the X-Ratelimit-Reset epoch when
// X-Ratelimit-Remaining is 0; 0 when neither says.
export function rateLimitOf({ status, headers = {}, body }, stderr = '', now = Date.now()) {
  const errs = Array.isArray(body?.errors) ? body.errors : [];
  const limited = status === 429
    || (status === 403 && (/rate limit/i.test(`${body?.message ?? ''} ${stderr}`) || headers['retry-after'] !== undefined))
    || errs.some((e) => e?.type === 'RATE_LIMITED')
    || (status === null && /rate limit/i.test(stderr));
  if (!limited) return null;
  const ra = Number(headers['retry-after']);
  if (Number.isFinite(ra) && ra >= 0) return { retryAfterMs: ra * 1000 };
  const reset = Number(headers['x-ratelimit-reset']);
  if (headers['x-ratelimit-remaining'] === '0' && Number.isFinite(reset)) return { retryAfterMs: Math.max(0, reset * 1000 - now) };
  return { retryAfterMs: 0 };
}

// One batch's response to url -> { info } (an open/merged/closed PR node), 'gone' (GitHub says the repo or PR does not
// exist: dropped) or 'failed' (kept, retried next pass). Each alias stands alone: one PR's error never blanks another.
export function parseBatch(body, aliases) {
  const res = new Map();
  const errs = Array.isArray(body?.errors) ? body.errors : [];
  for (const [alias, url] of Object.entries(aliases)) {
    const mine = errs.filter((e) => Array.isArray(e?.path) && e.path[0] === alias);
    const node = body?.data?.[alias];
    if (mine.some((e) => GONE.test(String(e?.message)))) res.set(url, 'gone');
    else if (node?.pullRequest && typeof node.pullRequest === 'object') res.set(url, { info: node.pullRequest });
    else if (node && node.pullRequest === null && !mine.length) res.set(url, 'gone'); // null pullRequest, no error: no such PR
    else res.set(url, 'failed');
  }
  return res;
}

// Reads every ref ({url, host, repo, num}), one gh call per buildQueries batch. `deadline` (epoch ms): no call starts
// with under a second left and none outlives it. A rate limit stops the pass: the rest count as failed.
// Returns { results: Map url -> {info}|'gone'|'failed', rateLimit: null | { retryAfterMs } }.
export function fetchStatuses(refs, { deadline = Infinity } = {}) {
  const results = new Map();
  let rateLimit = null;
  for (const b of buildQueries(refs)) {
    const left = deadline - Date.now();
    if (rateLimit || left < 1000) { for (const u of Object.values(b.aliases)) results.set(u, 'failed'); continue; }
    let out = '', err = '';
    try {
      // argv only: the host passed PR_URL (starts alphanumeric, so never a flag), the query is one -f value
      out = execFileSync('gh', ['api', 'graphql', '-i', '--hostname', b.host, '-f', `query=${b.query}`], {
        encoding: 'utf8', timeout: Math.min(30_000, left), stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 << 20,
      });
    } catch (e) {
      // gh exits 1 on a partial errors[] (and on HTTP errors) and still prints the response on stdout
      out = String(e?.stdout ?? ''); err = String(e?.stderr ?? '');
    }
    const r = parseIncluded(out);
    rateLimit = rateLimitOf(r, err);
    if (rateLimit) { for (const u of Object.values(b.aliases)) results.set(u, 'failed'); continue; }
    for (const [u, v] of parseBatch(r.body, b.aliases)) results.set(u, v);
  }
  return { results, rateLimit };
}

// The fields a pass replaces; `changedAt` (epoch ms) moves when any of them or the title changes, and feeds the
// poller's interval (poller.mjs nextInterval).
const STATUS_KEYS = ['ci', 'review', ...COUNTS, 'approvers', 'draft', 'mergeable', 'autoMerge'];
const fingerprint = (pr) => JSON.stringify([pr?.title ?? null, statusOf(pr)]);

// Applies fetchStatuses results to one session's state, in place. A URL with no result (added after the read began)
// counts as unread. Returns { reads, failed }.
export function applyStatuses(state, results, now = Date.now()) {
  state.open ??= {};
  state.mergedUrls ??= [];
  let reads = 0, failed = false;
  const hosts = ghHosts();
  for (const [url, pr] of Object.entries(state.open)) {
    const ref = parseUrl(url);
    if (!ref) { delete state.open[url]; continue; } // a state file edited by hand: never handed to gh
    // #2454: a host gh has no login for never answers, and its error is no GONE, so it would be retried every pass
    if (!ghCan(ref.host, hosts)) { delete state.open[url]; continue; }
    const r = results.get(url);
    if (r === 'gone') { delete state.open[url]; continue; }
    if (!r || r === 'failed') { failed = true; continue; }
    const info = r.info;
    reads++;
    if (pr?.found === true && (info.state === 'MERGED' || info.state === 'CLOSED')) {
      state.mergedUrls.push(url); // never counted (see add), and never added again by the next scan
      delete state.open[url];
    } else if (info.state === 'MERGED') {
      state.merged = (state.merged ?? 0) + 1;
      state.mergedUrls.push(url);
      delete state.open[url];
    } else if (info.state === 'CLOSED') {
      delete state.open[url]; // closed unmerged is not an achievement, just drop it
    } else {
      const was = fingerprint(pr);
      delete pr.found; // gh says open: listed from now on
      pr.title = clean(info.title);
      for (const k of STATUS_KEYS) delete pr[k];
      Object.assign(pr, statusFrom(info));
      if (fingerprint(pr) !== was) pr.changedAt = now;
    }
  }
  return { reads, failed };
}

// The open, readable refs of one state ({url, host, repo, num}), insertion order.
export function refsOf(state, hosts = ghHosts()) {
  const out = [];
  for (const url of Object.keys(state.open ?? {})) {
    const p = parseUrl(url);
    if (p && ghCan(p.host, hosts)) out.push({ url, ...p });
  }
  return out;
}

// `deadline` (epoch ms, the Refresh button's pass): no gh call starts after it and none outlives it; a PR left
// unread counts as a failed read. `force`: a pass with nothing to read and no failure is still a status read, so the
// button's `checked` moves for a session with no open PR. One session only; the poller (poller.mjs) reads every live
// session's PRs in one pass.
export function refresh(sid, { deadline = Infinity, force = false } = {}) {
  const state = load(sid);
  const { results } = fetchStatuses(refsOf(state), { deadline });
  const now = Date.now();
  const { reads, failed } = applyStatuses(state, results, now);
  state.checkedAt = now; // the attempt, success or not: it only paces the next try
  // statusAt is the last pass in which gh answered for every PR; a failed or empty pass leaves it alone, so it never overstates freshness
  if ((reads || force) && !failed) state.statusAt = now;
  save(sid, state);
}

// Realpaths: a kit reached through a symlinked path must still count as the entry script.
function isMain() {
  try { return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url)); } catch { return false; }
}

if (isMain()) {
  const [, , cmd, sid] = process.argv;
  if (!sid) process.exit(0);
  if (!validSid(sid)) process.exit(1);
  if (cmd === 'add') {
    const urls = readFileSync(0, 'utf8').split('\n').map((l) => l.trim()).filter(Boolean);
    if (urls.length) add(sid, urls);
  } else if (cmd === 'refresh') {
    // Two renders can race here; the stamp makes the loser a no-op.
    try { if (Date.now() - statSync(statePath(sid)).mtimeMs < 2000 && load(sid).checkedAt) process.exit(0); } catch { /* no state yet */ }
    refresh(sid);
  }
}
