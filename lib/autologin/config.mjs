// autologin config: a small TOML subset (strings, integers, booleans, string arrays, [table], [[targets]], comments)
// and the hours gate. The file holds every address, account and email; the kit holds none.
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
export const KINDS = ['aws-sso', 'vault-oidc'];
const KIT_AWS = fileURLToPath(new URL('../../tools/prodguard/aws', import.meta.url));

export function defaultConfigPath(env = process.env) {
  const dir = env.KIT_CONFIG || join(env.XDG_CONFIG_HOME || join(env.HOME || homedir(), '.config'), 'prosper-agentkit');
  return join(dir, 'autologin.toml');
}

function value(raw, where) {
  const s = raw.trim();
  if (s.startsWith('"')) {
    const m = s.match(/^"((?:[^"\\]|\\.)*)"$/);
    if (!m) throw new Error(`${where}: bad string`);
    return JSON.parse(`"${m[1]}"`);
  }
  if (s.startsWith('[')) {
    if (!s.endsWith(']')) throw new Error(`${where}: an array must close on its line`);
    const inner = s.slice(1, -1).trim();
    if (!inner) return [];
    return inner.split(/,(?=(?:[^"]*"[^"]*")*[^"]*$)/).map((x) => x.trim()).filter(Boolean).map((x) => value(x, where));
  }
  if (s === 'true' || s === 'false') return s === 'true';
  if (/^-?\d+$/.test(s)) return Number(s);
  throw new Error(`${where}: unsupported value ${JSON.stringify(s)}`);
}

// Parses the subset; anything else (inline tables, multi-line values, dotted keys) is an error, never a guess.
export function parseToml(text) {
  const root = {};
  let cur = root;
  text.split('\n').forEach((line, i) => {
    const where = `line ${i + 1}`;
    // a # outside a string starts a comment
    const s = line.replace(/("(?:[^"\\]|\\.)*")|#.*$/g, (m, str) => str ?? '').trim();
    if (!s) return;
    let m;
    if ((m = s.match(/^\[\[([A-Za-z0-9_-]+)\]\]$/))) {
      if (root[m[1]] !== undefined && !Array.isArray(root[m[1]])) throw new Error(`${where}: ${m[1]} is not a list`);
      (root[m[1]] ??= []).push((cur = {}));
    } else if ((m = s.match(/^\[([A-Za-z0-9_-]+)\]$/))) {
      if (root[m[1]] !== undefined) throw new Error(`${where}: [${m[1]}] given twice`);
      root[m[1]] = cur = {};
    } else if ((m = s.match(/^([A-Za-z0-9_-]+)\s*=\s*(.+)$/))) {
      if (m[1] in cur) throw new Error(`${where}: ${m[1]} given twice`);
      cur[m[1]] = value(m[2], where);
    } else throw new Error(`${where}: cannot parse`);
  });
  return root;
}

const hhmm = (s, what) => {
  const m = typeof s === 'string' && s.match(/^([01]\d|2[0-4]):([0-5]\d)$/);
  if (!m || (m[1] === '24' && m[2] !== '00')) throw new Error(`hours.${what} must be "HH:MM"`);
  return +m[1] * 60 + +m[2];
};
const expandHome = (p, env) => (p.startsWith('~/') ? join(env.HOME || homedir(), p.slice(2)) : p);
const str = (o, k, where) => {
  if (typeof o[k] !== 'string' || !o[k]) throw new Error(`${where}${k} is required (a string)`);
  return o[k];
};

// Validates and fills defaults. A missing [hours] section refuses the whole file: there is no always-on mode.
export function validate(raw, env = process.env) {
  if (!raw.hours) throw new Error('no [hours] section: autologin refuses to run without approved hours');
  const h = raw.hours;
  const timeZone = str(h, 'time_zone', 'hours.');
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone });
  } catch {
    throw new Error(`hours.time_zone: unknown time zone ${timeZone}`);
  }
  if (!Array.isArray(h.days) || !h.days.length || h.days.some((d) => !DAYS.includes(d)))
    throw new Error(`hours.days must list days from ${DAYS.join(', ')}`);
  const hours = { timeZone, days: h.days, start: hhmm(h.start, 'start'), end: hhmm(h.end, 'end') };
  if (hours.start >= hours.end) throw new Error('hours.start must be before hours.end');

  const stateDir = expandHome(
    raw.state_dir || join(env.KIT_STATE_DIR || join(env.XDG_DATA_HOME || join(env.HOME || homedir(), '.local', 'share'), 'prosper-agentkit'), 'autologin'),
    env,
  );
  const targets = raw.targets ?? [];
  if (!targets.length) throw new Error('no [[targets]]');
  const names = new Set();
  for (const [i, t] of targets.entries()) {
    const w = `targets[${i}].`;
    str(t, 'name', w);
    if (!/^[A-Za-z0-9._-]+$/.test(t.name) || names.has(t.name)) throw new Error(`${w}name must be unique, letters, digits, . _ -`);
    names.add(t.name);
    if (!KINDS.includes(t.kind)) throw new Error(`${w}kind must be one of ${KINDS.join(', ')}`);
    if (t.kind === 'aws-sso') {
      str(t, 'sso_session', w);
      str(t, 'probe_profile', w);
    } else {
      str(t, 'address', w);
      t.renew_below_minutes ??= 60;
      if (!Number.isInteger(t.renew_below_minutes) || t.renew_below_minutes < 0) throw new Error(`${w}renew_below_minutes must be a whole number`);
      if (t.config_path) t.config_path = expandHome(t.config_path, env);
    }
  }
  // the prodguard copy: $KIT_BIN/aws, else the same wrapper in this kit's tree
  const awsBin = raw.aws_bin ? expandHome(raw.aws_bin, env) : env.KIT_BIN ? join(env.KIT_BIN, 'aws') : KIT_AWS;
  const backoff = raw.backoff_minutes ?? 30;
  if (!Number.isInteger(backoff) || backoff < 1) throw new Error('backoff_minutes must be a whole number of at least 1');
  return {
    email: str(raw, 'email', ''),
    chromeProfile: expandHome(str(raw, 'chrome_profile', ''), env),
    setupUrl: raw.setup_url === undefined ? '' : str(raw, 'setup_url', ''),   // optional: --setup's first page
    playwrightCore: expandHome(str(raw, 'playwright_core', ''), env),
    awsBin,
    vaultBin: raw.vault_bin ? expandHome(raw.vault_bin, env) : 'vault',
    stateDir,
    backoffMs: backoff * 60e3,
    hours,
    targets,
  };
}

export function loadConfig(path, env = process.env) {
  let text;
  try {
    text = readFileSync(path, 'utf8');
  } catch {
    throw new Error(`no config at ${path}`);
  }
  return validate(parseToml(text), env);
}

// True when instant d falls inside the approved hours in the configured zone. The wall clock is read through Intl,
// so a DST change moves the window with the local clock and the process time zone plays no part.
export function inHours(hours, d) {
  const p = Object.fromEntries(
    new Intl.DateTimeFormat('en-GB', { timeZone: hours.timeZone, weekday: 'short', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
      .formatToParts(d)
      .map((x) => [x.type, x.value]),
  );
  const min = +p.hour * 60 + +p.minute;
  return hours.days.includes(p.weekday) && min >= hours.start && min < hours.end;
}
