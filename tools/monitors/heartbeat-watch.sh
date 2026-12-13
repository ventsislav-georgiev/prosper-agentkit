#!/bin/bash
# Wake-on-change heartbeat: a shell loop, no model. Run it as a background command; its exit wakes the session.
#
# Usage: heartbeat-watch.sh <project> [owner]
#        heartbeat-watch.sh --check <project>
#
# Every HEARTBEAT_WATCH_INTERVAL (default 300 s) it runs `todo.py plan <project> --no-stamp`, and at most every
# HEARTBEAT_WATCH_AUDIT_EVERY (default 15m) `pr-watch.sh --audit [owner]`, and fingerprints only the actionable flags:
# entry id + [IDLE] / [UNBLOCKED], entry id + OPEN when it waits on nothing (new or re-opened work), schedule name +
# [SCHEDULE STALE] / [SCHEDULE CHANGED], PR url + each audit reason. Ages, counts and times are never part of it, so an
# aging flag is no change. It exits 0, printing the lines that carry a key absent at arm time, or after
# HEARTBEAT_WATCH_UNTIL (default 4h) of in-window time with one "deadline" line. A failed sweep (db locked, gh down) is
# not a change: it stays quiet. --no-stamp: only the model's own plan stamps the heartbeat, so the status line still
# goes red when the model has not run.
#
# Business hours only: outside HEARTBEAT_WATCH_DAYS (default 1-5, Mon-Fri) and HEARTBEAT_WATCH_HOURS (default 8-19,
# local, the status line's window) it pauses (no sweep, no exit, the deadline stopped) and sweeps again when the window
# opens, so a flag raised overnight wakes the session in the morning.
#
# One watcher per session (DCH_SESSION) and project: a start that finds a live one says so and follows it (waits for
# its end and prints its result), so re-arming cannot stack watchers. --check says whether one is live (0) or not (1).
#
# Exits 0 new flag(s) or deadline, 1 a followed watcher ended with no result, 2 the first plan failed (not armed),
# 64 usage.
set -uo pipefail

usage() {
  echo "usage: ${0##*/} <project> [owner] | --check <project>" >&2
  exit 64
}

# <n>, <n>s, <n>m or <n>h in seconds, or nothing.
dur() {
  [[ "$1" =~ ^([0-9]+)([smh]?)$ ]] || return 1
  case "${BASH_REMATCH[2]}" in
    h) echo $((BASH_REMATCH[1] * 3600)) ;;
    m) echo $((BASH_REMATCH[1] * 60)) ;;
    *) echo $((BASH_REMATCH[1])) ;;
  esac
}

check=
[[ "${1:-}" == --check ]] && { check=1; shift; }
project="${1:-}"
owner="${2:-}"
[[ "$project" =~ ^[0-9A-Za-z._-]{1,64}$ ]] || usage
[[ -z "$owner" || "$owner" =~ ^[A-Za-z0-9_.-]+$ ]] || usage
[[ $# -le $((check ? 1 : 2)) ]] || usage
interval=$(dur "${HEARTBEAT_WATCH_INTERVAL:-300}") && ((interval > 0)) || usage
until_s=$(dur "${HEARTBEAT_WATCH_UNTIL:-4h}") && ((until_s > 0)) || usage
audit_every=$(dur "${HEARTBEAT_WATCH_AUDIT_EVERY:-15m}") || usage
follow_every=$(dur "${HEARTBEAT_WATCH_FOLLOW_INTERVAL:-10}") && ((follow_every > 0)) || usage
# The window: ISO weekdays <first>-<last> (1 = Monday) and local hours <open>-<close> (close not included).
[[ "${HEARTBEAT_WATCH_DAYS:-1-5}" =~ ^([1-7])-([1-7])$ ]] && ((BASH_REMATCH[1] <= BASH_REMATCH[2])) || usage
day1=${BASH_REMATCH[1]} day2=${BASH_REMATCH[2]}
[[ "${HEARTBEAT_WATCH_HOURS:-8-19}" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || usage
open_s=$((10#${BASH_REMATCH[1]} * 3600)) close_s=$((10#${BASH_REMATCH[2]} * 3600))
((open_s < close_s && close_s <= 86400)) || usage

here="$(cd "$(dirname "$0")" && pwd -P)"
todo="${HEARTBEAT_WATCH_TODO:-}"
[[ -n "$todo" ]] || { [[ -x "${KIT_BIN:-}/todo.py" ]] && todo="$KIT_BIN/todo.py"; }
[[ -n "$todo" ]] || { [[ -f "$here/../ledger/todo.py" ]] && todo="$here/../ledger/todo.py"; }
[[ -n "$todo" ]] || todo=todo.py
prw="${HEARTBEAT_WATCH_PR_WATCH:-}"
[[ -n "$prw" ]] || { [[ -x "${KIT_BIN:-}/pr-watch.sh" ]] && prw="$KIT_BIN/pr-watch.sh"; }
[[ -n "$prw" ]] || prw="$here/pr-watch.sh"

session="${DCH_SESSION:-}"
[[ "$session" =~ ^[0-9A-Za-z._-]{1,64}$ ]] || session=nosession
state="${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/heartbeat-watch"
key="$session.$project"
pidf="$state/$key.pid"

# The pid in the pid file when that process is alive and is a heartbeat-watch.sh of this project (not a reused pid).
live_pid() {
  local pid
  pid=$(cat "$pidf" 2>/dev/null) && [[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  ps -p "$pid" -o args= 2>/dev/null | awk -v p="$project" '{for (i = 1; i < NF; i++)
    if ($i ~ /heartbeat-watch\.sh$/ && $(i + 1) == p) f = 1} END {exit !f}' || return 1
  echo "$pid"
}

if pid=$(live_pid); then
  if [[ -n "$check" ]]; then
    echo "heartbeat-watch: $project is watched (pid $pid)"
    exit 0
  fi
  echo "heartbeat-watch: $project already watched (pid $pid); following it, no second watcher"
  while kill -0 "$pid" 2>/dev/null; do sleep "$follow_every"; done
  if [[ -f "$state/$key.$pid.rc" ]]; then
    cat "$state/$key.$pid.out" 2>/dev/null
    exit "$(cat "$state/$key.$pid.rc")"
  fi
  echo "heartbeat-watch: the watcher (pid $pid) ended with no result; re-arm it"
  exit 1
fi
if [[ -n "$check" ]]; then
  echo "heartbeat-watch: no live watcher for $project; arm one"
  exit 1
fi

(umask 077 && mkdir -p "$state") || exit 1
rm -f "$state/$key".*.out "$state/$key".*.rc
echo $$ >"$pidf.$$" && mv -f "$pidf.$$" "$pidf" || exit 1
cleanup() { [[ "$(cat "$pidf" 2>/dev/null)" == "$$" ]] && rm -f "$pidf"; }
trap cleanup EXIT

# finish <code> <line>...: print the result, keep it for a follower, exit.
finish() {
  local code=$1
  shift
  printf '%s\n' "$@" | tee "$state/$key.$$.out"
  echo "$code" >"$state/$key.$$.rc"
  exit "$code"
}
trap 'finish 1 "heartbeat-watch: $project watcher stopped by a signal; re-arm it"' TERM INT HUP

# "key<TAB>line" per actionable flag of a plan: an entry line's flags sit before its first " | ", so a title or park
# line in brackets is not one, and the sweep footer ("-- sweep: [UNBLOCKED] ...") matches neither pattern. An OPEN
# entry that waits on nothing is work to pick up, so it is keyed too (new, re-opened or un-parked).
plan_keys() {
  awk '/^#[^ ]+ / {
      head = $0; i = index(head, " | "); if (i) head = substr(head, 1, i - 1)
      if ($2 == "OPEN" && head !~ / waits on /) print "entry " $1 " OPEN\t" $0
      if (match(head, / \[[A-Z ]+\]$/)) {
        n = split(substr(head, RSTART + 2, RLENGTH - 3), f, " ")
        for (k = 1; k <= n; k++) print "entry " $1 " " f[k] "\t" $0
      }
      next }
    /^\[SCHEDULE (STALE|CHANGED)\] / { print "schedule " $3 " " substr($2, 1, length($2) - 1) "\t" $0 }'
}

# "key<TAB>line" per reason of each audit line; a thread count is not part of the key.
audit_keys() {
  awk '/^https?:\/\// {
      r = $0; sub(/^[^ ]+ +/, "", r)
      n = split(r, a, ", ")
      for (k = 1; k <= n; k++) {
        x = a[k]; if (x ~ /^[0-9]+ unresolved thread/) x = "unresolved-threads"
        gsub(/ /, "-", x); print "pr " $1 " " x "\t" $0 } }'
}

# Lines of $2 ("key<TAB>line") whose key is not among $1's keys, each line once.
new_lines() {
  BASE="$1" CUR="$2" awk 'BEGIN { n = split(ENVIRON["BASE"], b, "\n"); for (i = 1; i <= n; i++) { split(b[i], kv, "\t"); seen[kv[1]] = 1 }
    n = split(ENVIRON["CUR"], c, "\n"); for (i = 1; i <= n; i++) { t = index(c[i], "\t"); if (!t) continue
      k = substr(c[i], 1, t - 1); l = substr(c[i], t + 1); if (!(k in seen) && !(l in out)) { out[l] = 1; print l } } }'
}

plan_runs=0 plan_fails=0 audit_runs=0 audit_fails=0
# Sets $plan to the plan's keys; fails when todo.py failed.
sweep_plan() {
  local out
  plan_runs=$((plan_runs + 1))
  if ! out=$("$todo" plan "$project" --no-stamp 2>&1); then
    plan_fails=$((plan_fails + 1))
    plan_err=$(head -n 1 <<<"$out")
    return 1
  fi
  plan=$(plan_keys <<<"$out")
}
# Sets $audit to the audit's keys; fails when the query failed (exit 1, or no count line).
sweep_audit() {
  local out rc
  audit_runs=$((audit_runs + 1))
  out=$("$prw" --audit ${owner:+"$owner"} 2>/dev/null)
  rc=$?
  if [[ $rc -ne 0 && $rc -ne 3 ]] || ! grep -q '^audit: [0-9]* of [0-9]* open PR' <<<"$out"; then
    audit_fails=$((audit_fails + 1))
    return 1
  fi
  audit=$(audit_keys <<<"$out")
}

armed=$(date -u +%H:%MZ)
plan_err=
if ! sweep_plan; then
  finish 2 "heartbeat-watch: not armed: todo.py plan $project failed: $plan_err"
fi
base_plan=$plan
# gh unreachable at arm time: the first audit that works becomes the baseline.
base_audit= have_audit=
sweep_audit && { base_audit=$audit; have_audit=1; }
last_audit=$SECONDS

# Sets $dow (1-7) and $sod (local seconds since midnight). HEARTBEAT_WATCH_CLOCK (tests) prints what date does here.
clock() {
  local h m s
  read -r dow h m s <<<"$(if [[ -n "${HEARTBEAT_WATCH_CLOCK:-}" ]]; then "$HEARTBEAT_WATCH_CLOCK"; else date '+%u %H %M %S'; fi)"
  sod=$((10#$h * 3600 + 10#$m * 60 + 10#$s))
}
# Seconds from now to the next window start (called outside the window).
to_open() {
  local d=$dow n
  if ((d >= day1 && d <= day2 && sod < open_s)); then
    echo $((open_s - sod))
    return
  fi
  n=$((86400 - sod + open_s)) d=$((d % 7 + 1))
  while ((d < day1 || d > day2)); do n=$((n + 86400)) d=$((d % 7 + 1)); done
  echo "$n"
}

# Outside the window it pauses: no sweep, no exit, and the deadline does not run. A sleep never crosses the close, and
# the deadline counts the sleeps inside the window. A paused watcher sweeps once the window opens again.
used=0 due=
while :; do
  clock
  if ((dow < day1 || dow > day2 || sod < open_s || sod >= close_s)); then
    n=$(to_open)
    sleep $((n < interval ? n : interval))
    due=1
    continue
  fi
  left=$((until_s - used))
  if ((left <= 0)); then
    finish 0 "heartbeat-watch: deadline: $project watched since $armed, no new flag (failed sweeps: plan $plan_fails of $plan_runs, audit $audit_fails of $audit_runs); sweep, then re-arm"
  fi
  if [[ -z "$due" ]]; then
    n=$((left < interval ? left : interval))
    ((n > close_s - sod)) && n=$((close_s - sod))
    sleep "$n"
    used=$((used + n)) due=1
    continue
  fi
  due=
  found=
  sweep_plan && found=$(new_lines "$base_plan" "$plan")
  if ((SECONDS - last_audit >= audit_every)); then
    last_audit=$SECONDS
    if sweep_audit; then
      if [[ -n "$have_audit" ]]; then
        a=$(new_lines "$base_audit" "$audit")
        [[ -n "$a" ]] && found="${found:+$found$'\n'}$a"
      else
        base_audit=$audit have_audit=1
      fi
    fi
  fi
  if [[ -n "$found" ]]; then
    n=$(grep -c '' <<<"$found")
    finish 0 "heartbeat-watch: $project: $n line(s) with a flag new since $armed:" "$found" \
      "heartbeat-watch: act on them, sweep, then re-arm"
  fi
done
