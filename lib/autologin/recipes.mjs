// autologin recipes: how to probe a login and how to start one. A probe returns one of
//   valid | renew | expired | network | unknown: <one redacted line>
// and a login hands back the URL the CLI printed, for the browser step. No token is ever printed or written here:
// a CLI's stdout is parsed, never logged, and every line that is logged goes through redact().
import { spawn, spawnSync } from 'node:child_process';
import { mkdirSync, rmSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';

// Vault service/batch/recovery tokens (hvs. hvb. hvr.), legacy s./b. tokens, AWS keys, JWTs.
export const redact = (s) =>
  String(s)
    .replace(/\bhv[sbr]\.[A-Za-z0-9_-]+/g, '[redacted]')
    .replace(/\b[sb]\.[A-Za-z0-9]{20,}/g, '[redacted]')
    .replace(/\b(AKIA|ASIA)[0-9A-Z]{16}\b/g, '[redacted]')
    .replace(/\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_.-]+/g, '[redacted]');
const lastLine = (s) => redact(String(s).trim().split('\n').filter(Boolean).pop() ?? '');

function run(cmd, args, env, timeout = 60e3) {
  const r = spawnSync(cmd, args, { env, encoding: 'utf8', timeout });
  return { status: r.error ? -1 : r.status, out: r.stdout ?? '', err: `${r.stderr ?? ''}${r.error ? r.error.message : ''}` };
}

const NETWORK = /could not connect|connect(ion)? ?timeout|timed out|EndpointConnectionError|nodename nor servname|name or service not known|no such host|connection refused|network is unreachable|i\/o timeout|dial tcp/i;

// ---- aws-sso ----

export function classifyAws({ status, err }) {
  if (status === 0) return 'valid';
  if (NETWORK.test(err)) return 'network';
  if (/sso|token/i.test(err) && /expired|invalid|refresh failed|does not exist|not found/i.test(err)) return 'expired';
  return `unknown: ${lastLine(err) || `exit ${status}`}`;
}

// sts with an empty role-credential cache, so the call goes through the SSO token. The probe HOME links the real
// config and token cache, so a token the CLI refreshes lands where every tool reads it.
export function probeAws(t, cfg, env) {
  const home = join(cfg.stateDir, 'probe-home');
  mkdirSync(join(home, '.aws'), { recursive: true });
  for (const f of ['config', 'sso']) {
    const l = join(home, '.aws', f);
    rmSync(l, { force: true });
    symlinkSync(join(env.HOME, '.aws', f), l);
  }
  rmSync(join(home, '.aws', 'cli'), { recursive: true, force: true });
  const r = run(cfg.awsBin, ['sts', 'get-caller-identity', '--profile', t.probe_profile, '--query', 'Arn', '--output', 'text'], {
    ...env,
    HOME: home,
  });
  return classifyAws(r);
}

// aws prints the authorize URL (PKCE) or a device URL with the code filled in; a bare device page needs a typed code.
export const pickAwsUrl = (out) => (out.match(/https:\/\/\S+/g) ?? []).find((u) => /\/authorize\?|user_code=/.test(u));

export const awsLoginCommand = (t, cfg) => ({ cmd: cfg.awsBin, args: ['sso', 'login', '--sso-session', t.sso_session, '--no-browser'] });

// ---- vault-oidc ----

export const vaultEnv = (t, env) => ({ ...env, VAULT_ADDR: t.address, ...(t.config_path ? { VAULT_CONFIG_PATH: t.config_path } : {}) });

// A 403 is the network (VPN off: the gateway in front of Vault refuses), never an auth failure. Vault itself
// answering "permission denied" to a token lookup, after an unauthenticated status call got through, is a dead token.
export function classifyVault(status, lookup, renewBelowSec) {
  if (status.status !== 0) {
    if (status.status === 2) return 'unknown: vault is sealed';
    if (/\b403\b/.test(status.err) || NETWORK.test(status.err)) return 'network';
    return `unknown: ${lastLine(status.err) || `status exit ${status.status}`}`;
  }
  if (lookup.status === 0) {
    let ttl;
    try {
      ttl = JSON.parse(lookup.out).data.ttl;
    } catch {
      return 'unknown: token lookup gave no ttl';
    }
    if (typeof ttl !== 'number') return 'unknown: token lookup gave no ttl';
    if (ttl === 0) return 'valid'; // a token without expiry
    return ttl < renewBelowSec ? 'renew' : 'valid';
  }
  if (NETWORK.test(lookup.err)) return 'network';
  if (/\b403\b/.test(lookup.err) && !/permission denied/i.test(lookup.err)) return 'network';
  if (/permission denied|missing client token|token.*(expired|not found|invalid)|invalid token|bad token/i.test(lookup.err)) return 'expired';
  return `unknown: ${lastLine(lookup.err) || `lookup exit ${lookup.status}`}`;
}

export function probeVault(t, cfg, env) {
  const e = vaultEnv(t, env);
  const status = run(cfg.vaultBin, ['status', '-format=json'], e, 30e3);
  const lookup = status.status === 0 ? run(cfg.vaultBin, ['token', 'lookup', '-format=json'], e, 30e3) : { status: -1, out: '', err: '' };
  return classifyVault(status, lookup, t.renew_below_minutes * 60);
}

// Renews in place; the new lease goes to the token helper, the output (which holds the token) is dropped.
export function renewVault(t, cfg, env) {
  const r = run(cfg.vaultBin, ['token', 'renew', '-format=json'], vaultEnv(t, env), 30e3);
  return r.status === 0 ? 'renewed' : `renew failed: ${lastLine(r.err) || `exit ${r.status}`}`;
}

export const pickVaultUrl = (out) => (out.match(/https:\/\/\S+/g) ?? [])[0];

export function vaultLoginCommand(t, cfg) {
  const args = ['login', '-method=oidc', '-no-print'];
  if (t.mount) args.push(`-path=${t.mount}`);
  args.push('skip_browser=true');
  if (t.role) args.push(`role=${t.role}`);
  return { cmd: cfg.vaultBin, args };
}

// ---- shared ----

export const RECIPES = {
  'aws-sso': { probe: probeAws, login: awsLoginCommand, pickUrl: pickAwsUrl, env: (t, env) => env },
  'vault-oidc': { probe: probeVault, renew: renewVault, login: vaultLoginCommand, pickUrl: pickVaultUrl, env: vaultEnv },
};

// Starts a login CLI. url: the first URL pickUrl finds in its output (rejects when it exits or stays silent for
// urlTimeoutMs). exited: its exit code. tail(): its last output line, redacted. The output itself is never logged.
export function startLogin({ cmd, args }, env, pickUrl, urlTimeoutMs = 30e3) {
  const cli = spawn(cmd, args, { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  const exited = new Promise((r) => {
    cli.on('exit', (code) => r(code ?? -1));
    cli.on('error', () => r(-1));
  });
  const url = new Promise((resolve, reject) => {
    const onData = (d) => {
      out += d;
      const u = pickUrl(out);
      if (u) resolve(u);
    };
    cli.stdout.setEncoding('utf8').on('data', onData);
    cli.stderr.setEncoding('utf8').on('data', onData);
    exited.then((code) => reject(new Error(`${cmd.split('/').pop()} exited ${code} before printing a login URL: ${lastLine(out)}`)));
    setTimeout(() => reject(new Error(`${cmd.split('/').pop()} printed no login URL in ${urlTimeoutMs / 1e3}s`)), urlTimeoutMs).unref();
  });
  url.catch(() => {});
  return { url, exited, kill: () => cli.kill(), tail: () => lastLine(out) };
}
