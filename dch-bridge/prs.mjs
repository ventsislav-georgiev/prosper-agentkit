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
import { mkdirSync, readFileSync, realpathSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { getClaudeConfigDir, kitStateDir } from './lib/config-dir.mjs';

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

function save(sid, state) {
  if (!validSid(sid)) return;
  try {
    mkdirSync(dirname(statePath(sid)), { recursive: true });
    writeFileSync(statePath(sid), JSON.stringify(state));
  } catch { /* best effort */ }
}

/* ---------- refresh ---------- */
// Kicks off a detached `refresh` when the state is older than REFRESH_MS. The status line must never wait on the
// network, so the numbers are up to REFRESH_MS stale — which is fine, a merge is not a per-keystroke event.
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

const QUERY = 'query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){'
  + 'state title isDraft mergeable reviewDecision autoMergeRequest{enabledAt} '
  + 'commits(last:1){nodes{commit{statusCheckRollup{state}}}} comments{totalCount} latestOpinionatedReviews(first:100){nodes{state author{login}}} '
  + 'reviewThreads(first:100){totalCount nodes{isResolved comments{totalCount}}}}}}';
const GONE = /Could not resolve to a (Repository|PullRequest)/;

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
      state.open[url] = found ? { repo: pr.repo, num: pr.num, found: true } : { repo: pr.repo, num: pr.num };
    }
  }
  state.checkedAt = 0; // force the next status line run to fetch titles
  save(sid, state);
}

// `deadline` (epoch ms, the Refresh button's pass): no gh call starts after it and none outlives it; a PR left
// unread counts as a failed read. `force`: a pass with nothing to read and no failure is still a status read, so the
// button's `checked` moves for a session with no open PR.
export function refresh(sid, { deadline = Infinity, force = false } = {}) {
  const state = load(sid);
  state.open ??= {};
  state.mergedUrls ??= [];
  let reads = 0, failed = false;
  const hosts = ghHosts();
  for (const [url, pr] of Object.entries(state.open)) {
    const ref = parseUrl(url);
    if (!ref) { delete state.open[url]; continue; } // a state file edited by hand: never handed to gh
    // #2454: a host gh has no login for never answers, and its error is no GONE, so it would be retried every pass
    if (!ghCan(ref.host, hosts)) { delete state.open[url]; continue; }
    const left = deadline - Date.now();
    if (left < 1000) { failed = true; continue; } // under a second left: no call that would be cut off
    let info;
    try {
      // argv only: host, owner, name and number are separate args; parseUrl guarantees none starts with "-".
      // owner and name go as -f (raw strings): -F would turn an all-digit owner or a repo named "true" into a non-String
      const [owner, name] = ref.repo.split('/');
      const out = JSON.parse(execFileSync('gh', ['api', 'graphql', '--hostname', ref.host, '-f', `query=${QUERY}`,
        '-f', `owner=${owner}`, '-f', `name=${name}`, '-F', `number=${ref.num}`], {
        encoding: 'utf8', timeout: Math.min(15_000, left), stdio: ['ignore', 'pipe', 'pipe'],
      }));
      if (out.errors?.some((x) => GONE.test(String(x?.message)))) { delete state.open[url]; continue; }
      info = out.data?.repository?.pullRequest;
      if (info === null) { delete state.open[url]; continue; } // null pullRequest: no such PR
      if (!info) { failed = true; continue; }
    } catch (e) {
      // GitHub says the repo or PR does not exist: a bogus ref (a test fixture
      // like o/r#12), never coming back, so drop it. Anything else is network
      // down or a timeout: keep it listed, retry next cycle.
      if (GONE.test(`${e.stderr ?? ''}${e.stdout ?? ''}`)) { delete state.open[url]; continue; }
      // gh exits 1 on a partial errors[] too: use the PR it still printed, so a merge is counted
      try { info = JSON.parse(e.stdout).data?.repository?.pullRequest; } catch { /* no JSON: network or timeout */ }
      if (!info) { failed = true; continue; }
    }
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
      delete pr.found; // gh says open: listed from now on
      pr.title = clean(info.title);
      for (const k of ['ci', 'review', ...COUNTS, 'approvers', 'draft', 'mergeable', 'autoMerge']) delete pr[k];
      Object.assign(pr, statusFrom(info));
    }
  }
  state.checkedAt = Date.now(); // the attempt, success or not: it only paces the next try
  // statusAt is the last pass in which gh answered for every PR; a failed or empty pass leaves it alone, so it never overstates freshness
  if ((reads || force) && !failed) state.statusAt = Date.now();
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
