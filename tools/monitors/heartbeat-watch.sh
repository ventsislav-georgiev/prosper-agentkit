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
# With a valid DCH_SESSION, audit lines are filtered before the fingerprint by the PR's owning session (own_flags): its
# own are kept, another live session's dropped, and an unowned one kept only by the first live heartbeat-watch.sh of
# any session in pid-file name order, so every new flag wakes a session while any heartbeat is live. The arm baseline
# is not filtered: a flag there at arm is no change, whoever holds it.
#
# It is also the session's notifier for its own detached PR watches (no `pr-watch.sh --follow` shell per PR): each
# sweep reads the new lines of the pr-watch logs this session owns (<log>.owner names DCH_SESSION; a log with no owner
# file, from before them, by its start line "starting by <DCH_SESSION>"), and exits 0 when one gets its end line (its
# last PR_WATCH_FOLLOW_TAIL (150) lines and its exit code, each line prefixed "repo#n: ") or its watch pid is gone with
# no end line ("repo#n: watch gone, re-arm"). A PR handed over to the shared process of pr-watch.sh (its <n>.waiting
# record exists) is still watched, so its log is followed on, at arm time too, until its end line or until the watch that
# comes back (the last "detached watch started (pid N)" line) is gone. Each sweep first runs `pr-watch.sh
# --waiting-ensure`, which starts that process when it died; a failure wakes nobody, but the third sweep in a row that
# fails while a followed PR waits there says once that nothing watches it (the count is in <state>/<session>.unwatched,
# removed by the first start that works, so a re-arm does not say it again).
#
# A log that had ended, or whose watch was gone, at arm time is not new, unless that happened after the session's
# previous log follower finished (the logs it still followed, those that became the session's since its last sweep
# included, "# <log>" for the ends it reported, and its finish time, are kept in <state>/<session>.exited): that is
# reported on the first sweep. A watch detached, or claimed by this session's `pr-watch.sh --detach` (after a restart renamed the session, or
# one with no owner), after arming is picked up on the next sweep; one re-claimed by another session is dropped; <log>.1
# is never read. Only the session's oldest live watcher (by pid-file age, a tie in the same second to the lower pid)
# follows the logs, so a session watching two projects is woken once per end. Each sweep checks it again: a watcher that
# is no longer the oldest stops following; when the follower exits, the next one takes the logs over on its next sweep,
# as at arm. A follower that finds a newer record re-takes the logs the same way, but a log it still followed that the
# record does not name stays news.
#
# Business hours only: outside HEARTBEAT_WATCH_DAYS (default 1-5, Mon-Fri) and HEARTBEAT_WATCH_HOURS (default 8-19,
# local, the status line's window) it pauses (no sweep, no exit, the deadline stopped) and sweeps again when the window
# opens, so a flag raised overnight wakes the session in the morning.
#
# One watcher per session (DCH_SESSION) and project: a start that finds a live one says so and follows it (waits for
# its end and prints its result), so re-arming cannot stack watchers; a lock makes two starts at the same instant one
# watcher and one follower. A signal writes its result at once. --check says whether one is live (0) or not (1).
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
[[ "${2:-}" == --check ]] && set -- --check "$1" "${@:3}" # either order: an owner named --check would start a watch
[[ "${1:-}" == --check ]] && { check=1; shift; }
project="${1:-}"
owner="${2:-}"
[[ "$project" =~ ^[0-9A-Za-z._-]{1,64}$ && "$project" != -* ]] || usage
[[ -z "$owner" || ( "$owner" =~ ^[A-Za-z0-9_.-]+$ && "$owner" != -* ) ]] || usage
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
# A session with no valid DCH_SESSION owns no pr-watch log.
owned_by=
[[ "${DCH_SESSION:-}" =~ ^[0-9A-Za-z._-]{1,64}$ ]] && owned_by=$DCH_SESSION
state="${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/heartbeat-watch"
key="$session.$project"
pidf="$state/$key.pid"
# Written when a watcher that followed the session's pr-watch logs finishes (its mtime is that time): the logs it still
# followed, one path per line. The next watcher to follow them reads it, so a watch that ended or went in the gap
# between two watchers is news, not baseline. One per session, not per project: only one watcher follows the logs.
exitf="$state/$session.exited"
# How many sweeps in a row could not start the shared PR watcher while a PR of this session waits with it. Kept on disk:
# a re-arm goes on counting, and one that was told is not told again.
alonef="$state/$session.unwatched"
scanned=

# hb_alive <pid file> <project> [repo owner]: prints the file's pid when it is alive and runs heartbeat-watch.sh
# <project> (not a reused pid). An empty project: any project the file's name ends with (".<project>.pid"). Given a
# repo owner, the watcher must also audit that owner's PRs: no owner argument, or that one (GitHub logins match in any
# case).
hb_alive() {
  local pid
  pid=$(cat "$1" 2>/dev/null) && [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  ps -p "$pid" -o args= 2>/dev/null | LC_ALL=C awk -v p="$2" -v o="${3:-}" -v f="${1##*/}" '{for (i = 1; i < NF; i++)
    if ($i ~ /heartbeat-watch\.sh$/ && (p != "" ? $(i + 1) == p : substr(f, length(f) - length($(i + 1)) - 4) == "." $(i + 1) ".pid") &&
      (o == "" || i + 2 > NF || tolower($(i + 2)) == tolower(o))) x = 1} END {exit !x}' || return 1
  echo "$pid"
}

# The pid in the pid file when that process is alive and is a heartbeat-watch.sh of this project (not a reused pid).
live_pid() {
  local pid
  pid=$(hb_alive "$pidf" "$project") && [[ "$pid" != "$$" ]] && echo "$pid"
}

# first_watcher: this watcher is the session's oldest live heartbeat-watch.sh by pid-file age, the one that follows the
# session's pr-watch logs, so a session watching two projects is woken once per end. The age has 1 s resolution: a tie
# goes to the lower pid, which every watcher computes the same way. Another project's pid file counts when, as in
# live_pid, its pid is alive and runs heartbeat-watch.sh <that project>. Checked on every sweep, so of two watchers that
# both passed at arm (the other's pid file not yet written), the loser stops following on its next sweep.
first_watcher() {
  local f best='' bpid=0 prj pid
  for f in "$state/$session".*.pid; do
    [[ -f "$f" ]] || continue
    if [[ "$f" != "$pidf" ]]; then
      prj=${f##*/} prj=${prj#"$session".} prj=${prj%.pid}
      pid=$(hb_alive "$f" "$prj") || continue
    else
      pid=$$
    fi
    if [[ -z "$best" || "$f" -ot "$best" ]] || { [[ ! "$best" -ot "$f" ]] && ((pid < bpid)); }; then
      best=$f bpid=$pid
    fi
  done
  [[ "$best" == "$pidf" ]]
}

if [[ -n "$check" ]]; then
  if pid=$(live_pid); then
    echo "heartbeat-watch: $project is watched (pid $pid)"
    exit 0
  fi
  echo "heartbeat-watch: no live watcher for $project; arm one"
  exit 1
fi

# Arming is the live-pid check plus the pid-file write; a mkdir lock makes the pair atomic, so two arms at the same
# instant leave one watcher and one follower. The section takes milliseconds: a lock older than 5 s is a crashed arm's.
(umask 077 && mkdir -p "$state") || exit 1
lock="$state/$key.lock"
tries=0
until mkdir "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  ((tries > 50)) && { rmdir "$lock" 2>/dev/null; tries=0; continue; }
  /bin/sleep 0.1
done
unlock() { rmdir "$lock" 2>/dev/null; }
if pid=$(live_pid); then
  unlock
  echo "heartbeat-watch: $project already watched (pid $pid); following it, no second watcher"
  while kill -0 "$pid" 2>/dev/null; do sleep "$follow_every"; done
  if [[ -f "$state/$key.$pid.rc" ]]; then
    cat "$state/$key.$pid.out" 2>/dev/null
    exit "$(cat "$state/$key.$pid.rc")"
  fi
  echo "heartbeat-watch: the watcher (pid $pid) ended with no result; re-arm it"
  exit 1
fi

rm -f "$state/$key".*.out "$state/$key".*.rc
if ! { echo $$ >"$pidf.$$" && mv -f "$pidf.$$" "$pidf"; }; then
  unlock
  exit 1
fi
unlock
mark="$state/$key.$$.mark"
cleanup() {
  [[ "$(cat "$pidf" 2>/dev/null)" == "$$" ]] && rm -f "$pidf"
  rm -f "$mark" "$mark.new"
}
trap cleanup EXIT

# nap <s>: a sleep the signal trap does not wait for (bash runs a trap only between foreground commands).
nap_pid=
nap() {
  sleep "$1" &
  nap_pid=$!
  wait "$nap_pid"
  nap_pid=
}

# finish <code> <line>...: print the result, keep it for a follower, exit.
finish() {
  local code=$1 i
  shift
  [[ -n "$nap_pid" ]] && kill "$nap_pid" 2>/dev/null
  if [[ -n "$scanned" ]]; then
    # A PR that became this session's since the last sweep (the shared process gives it a closed session's) is named too:
    # its end may already be written, and the next watcher would take it for the baseline.
    scan_logs
    # The logs it still followed, then "# <log>" for each end it reported (an arm baseline gets no line).
    for ((i = 0; i < ${#o_path[@]}; i++)); do
      if [[ -n "${o_on[i]}" ]]; then echo "${o_path[i]}"; elif [[ -n "${o_rep[i]}" ]]; then echo "# ${o_path[i]}"; fi
    done >"$exitf.$$" &&
      mv -f "$exitf.$$" "$exitf"
  fi
  printf '%s\n' "$@" | tee "$state/$key.$$.out"
  echo "$code" >"$state/$key.$$.rc"
  exit "$code"
}
trap 'finish 1 "heartbeat-watch: $project watcher stopped by a signal; re-arm it"' TERM INT HUP

# "key<TAB>line" per actionable flag of a plan: an entry line's flags sit before its first " | ", so a title or park
# line in brackets is not one, and the sweep footer ("-- sweep: [UNBLOCKED] ...") matches no pattern. An OPEN
# entry that waits on nothing is work to pick up, so it is keyed too (new, re-opened or un-parked). A plan with lost
# parts is keyed by its name, so a changed count alone is no news.
plan_keys() {
  awk '/^#[^ ]+ / {
      head = $0; i = index(head, " | "); if (i) head = substr(head, 1, i - 1)
      if ($2 == "OPEN" && head !~ / waits on /) print "entry " $1 " OPEN\t" $0
      if (match(head, / \[[A-Z ]+\]$/)) {
        n = split(substr(head, RSTART + 2, RLENGTH - 3), f, " ")
        for (k = 1; k <= n; k++) print "entry " $1 " " f[k] "\t" $0
      }
      next }
    /^\[PART LOST\] [^ ]+: / { print "parts " substr($3, 1, length($3) - 1) "\t" $0 }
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
  audit_all=$(audit_keys <<<"$out")
  audit=$(own_flags <<<"$audit_all")
}

# Every session pushes as the same GitHub user, so every session's audit lists every session's PRs. own_flags keeps the
# audit keys this watcher wakes on, before they are fingerprinted. A PR's owner is the session of its live
# `pr-watch.sh --external` registration, else the session of its `pr-watch.sh --hold` (<n>.hold, first line; read
# whether or not its question is still OPEN, so the holder is the one woken when the hold goes void), else the owner
# of its pr-watch log (<log>.owner or the start line, even when that watch has ended); an owner with no live heartbeat-watch.sh that audits the PR's repo owner counts as none.
# Owned by this session: kept; by another: dropped (its own heartbeat wakes on it); by none: kept only by the holder,
# the first live heartbeat-watch.sh of any session that audits that repo owner in pid-file name order (C locale, so
# every watcher picks the same one; none found keeps it), so an unowned flag wakes one session while any heartbeat is
# live. The filter picks only which keys absent at arm wake this watcher: the arm baseline holds every key unfiltered
# (all of them were seen by the sweep before the arm), so a re-arm never turns a flag that was there into news. Decided
# afresh each audit sweep, so a new flag whose owner or holder goes away mid-run wakes the next holder. Without a valid
# DCH_SESSION nothing is dropped.
own_flags() {
  local k u last='' keep='' ro rn o h holder_memo=''
  [[ -n "$owned_by" ]] || { cat; return; }
  while IFS= read -r k; do
    u=${k#pr } u=${u%% *}
    if [[ "$u" != "$last" ]]; then
      last=$u keep=1
      if [[ "$u" =~ /([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
        ro=${BASH_REMATCH[1]} rn=${BASH_REMATCH[2]}
        o=$(ext_owner "$prdir/$ro/$rn/${BASH_REMATCH[3]}.external")
        [[ -n "$o" ]] || { read -r o <"$prdir/$ro/$rn/${BASH_REMATCH[3]}.hold"; } 2>/dev/null
        if [[ -z "$o" ]]; then
          h=
          { read -r h <"$prdir/$ro/$rn/${BASH_REMATCH[3]}.log"; } 2>/dev/null
          owner_of "$prdir/$ro/$rn/${BASH_REMATCH[3]}.log" "$h"
          o=$w
        fi
        if [[ "$o" != "$owned_by" ]]; then
          if [[ -n "$o" ]] && heard "$o" "$ro"; then keep=; else holder_for "$ro" || keep=; fi
        fi
      fi
    fi
    [[ -n "$keep" ]] && printf '%s\n' "$k"
  done
  return 0
}

# ext_owner <file>: the session of a live --external registration (session, pid, `ps -o lstart=` of the pid, one per
# line; live while the pid is alive with that start time, as pr-watch.sh's ext_session reads it), or nothing.
ext_owner() {
  local s p st now=
  { { read -r s && read -r p && read -r st; } <"$1"; } 2>/dev/null || return 0
  [[ "$p" =~ ^[0-9]+$ && -n "$st" ]] && kill -0 "$p" 2>/dev/null || return 0
  read -r now < <(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$p" 2>/dev/null) # trimmed, C locale, UTC: as ps_start
  [[ "$now" == "$st" ]] && echo "$s"
  return 0
}

# heard <session> <repo owner>: the session has a live heartbeat-watch.sh whose audit lists that owner's PRs.
heard() {
  local f p
  for f in "$state/$1".*.pid; do
    p=${f##*/} p=${p#"$1".} p=${p%.pid}
    hb_alive "$f" "$p" "$2" >/dev/null && return 0
  done
  return 1
}

# holder_for <repo owner>: this watcher is the first live heartbeat-watch.sh, across sessions, whose audit lists that
# owner's PRs, in pid-file name order, or there is none (its own pid file gone). Name order, not age: a re-arm writes
# its pid file under the same name, so the holder stays put while watchers re-arm. Sorted in the C locale, so watchers
# run under different locales agree. Once per owner per audit sweep (holder_memo).
holder_for() {
  local f r=0
  case "$holder_memo" in *" $1=1 "*) return 0 ;; *" $1=0 "*) return 1 ;; esac
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    [[ "$f" == "$pidf" ]] && break # its own audit listed the PR, so it audits that owner
    hb_alive "$f" "" "$1" >/dev/null && { r=1; break; }
  done < <(printf '%s\n' "$state"/*.pid | LC_ALL=C sort)
  holder_memo="$holder_memo $1=$((1 - r)) "
  return $r
}

# The session's own detached pr-watch logs: pr-watch.sh --detach writes the owner (DCH_SESSION) to <log>.owner and ends
# the first line with "starting by <DCH_SESSION>". Kept by path in parallel arrays (macOS /bin/bash 3.2 has no
# associative ones): first line, owner, bytes read, watch pid, followed or not. Only the arm-time scan reads every log's
# first line and owner; later scans read those of a log or owner file changed since the previous scan (a new log, a
# re-detach that rotated the old run to <log>.1, never read, or a re-claim), and the followed logs only from their read
# offset on.
prdir="${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/pr-watch"
cap="${PR_WATCH_FOLLOW_TAIL:-150}"
[[ "$cap" =~ ^[0-9]+$ ]] || cap=150
drop_logs() { o_path=() o_head=() o_who=() o_off=() o_pid=() o_on=() o_rep=(); }
drop_logs

# Sets oi to the index of path $1, or -1.
o_find() {
  oi=${#o_path[@]}
  while ((--oi >= 0)); do [[ "${o_path[oi]}" == "$1" ]] && return; done
}

# watch_alive <pid>: alive and still a pr-watch.sh (not a reused pid).
watch_alive() {
  kill -0 "$1" 2>/dev/null && [[ " $(ps -o args= -p "$1" 2>/dev/null) " == *pr-watch.sh* ]]
}

# Both read log text on stdin: the pid of the last watch it names (a hand back from the shared process names a new one),
# and the code of its end line.
watch_pid() { sed -n 's/.* detached watch started (pid \([0-9]*\))$/\1/p' | tail -n 1; }
end_rc() { sed -n 's/.* detached watch ended, exit \([0-9]*\).*/\1/p' | tail -n 1; }

# lost <log> <pid> <bytes read>: the watch <pid> is gone and nobody watches the PR any more. Asked in this order, as
# pr-watch.sh's follow does: the pid, then the PR's record (it waits with the shared process: $late_held), then the log
# past the bytes read, because that process writes its line first and removes the record after. An end line there
# ($late_rc; also one the watch's EXIT trap wrote after our read) or a newer watch means it is not lost.
lost() {
  local late p
  late_rc='' late_held=''
  watch_alive "$2" && return 1
  [[ -f "${1%.log}.waiting" ]] && late_held=1
  late=$(tail -c +$(($3 + 1)) "$1" 2>/dev/null)
  late_rc=$(end_rc <<<"$late")
  # An end is an end, though its record is still there for a moment.
  [[ -z "$late_rc" ]] || { late_held=''; return 1; }
  [[ -z "$late_held" ]] || return 1
  p=$(watch_pid <<<"$late")
  [[ -z "$p" || "$p" == "$2" ]]
}

# owner_of <log> <first line>: sets w to the log's current owner: <log>.owner (pr-watch.sh --detach writes it at start
# and rewrites it when another session re-claims the live watch), else the start line's "by <session>" (older logs).
owner_of() {
  w=
  if [[ -f "$1.owner" ]]; then
    { read -r w <"$1.owner"; } 2>/dev/null
  elif [[ "$2" == *" detached watch of "*" starting by "* ]]; then
    w=${2##* starting by }
  fi
}

# scan_logs [arm]: learn the owner of each new or changed log (the log or its owner file changed since the last scan).
# At arm a log that already ended, or whose watch is gone, is the baseline and not followed. Later, a run that becomes
# this session's (new, re-detached, or re-claimed from another session) is followed from its first byte: only a live
# watch changes its owner, so its earlier lines hold no end line but one written in that same instant (the shared
# process gives a closed session's PR to this one just before it writes the end). A run
# re-claimed by another session is no longer followed.
scan_logs() {
  local arm=${1:-} f h w n last
  [[ -n "$owned_by" ]] || return 0
  touch "$mark.new" 2>/dev/null
  for f in "$prdir"/*/*/*.log; do
    [[ -f "$f" ]] || continue # no log at all: the glob stays a pattern
    [[ -n "$arm" || ! "$mark" -nt "$f" || (-f "$f.owner" && ! "$mark" -nt "$f.owner") ]] || continue
    h=
    { read -r h <"$f"; } 2>/dev/null
    owner_of "$f" "$h"
    o_find "$f"
    if ((oi >= 0)); then
      [[ "$h" == "${o_head[oi]}" && "$w" == "${o_who[oi]}" ]] && continue
    else
      [[ "$w" == "$owned_by" ]] || continue
      oi=${#o_path[@]}; o_path[oi]=$f
    fi
    o_head[oi]=$h o_who[oi]=$w o_off[oi]=0 o_pid[oi]='' o_on[oi]='' o_rep[oi]=''
    [[ "$w" == "$owned_by" ]] || continue
    o_on[oi]=1
    if [[ -n "$arm" ]]; then
      # Judged as it stands at this size; what lands after it is the first sweep's.
      n=$(wc -c <"$f" | tr -d ' ')
      last=$(head -c "$n" "$f" | tail -n 1)
      o_pid[oi]=$(watch_pid <"$f")
      if [[ "$last" == *" detached watch ended, exit "* ]] || { [[ -n "${o_pid[oi]}" ]] && lost "$f" "${o_pid[oi]}" "$n"; }; then
        # Ended or gone since the previous watcher finished (it still followed the log, or the log was written after):
        # news, reported from the first byte on the first sweep. Otherwise it is the baseline.
        # A log this watcher still followed before a re-take, and that the record does not name, is news too ($keep).
        # File times are whole seconds: written in the same second as the record is after it, unless it was reported.
        grep -qxF "$f" <<<"$keep" || { [[ -f "$exitf" ]] && { grep -qxF "$f" "$exitf" || [[ "$f" -nt "$exitf" ]] ||
          { [[ ! "$exitf" -nt "$f" ]] && ! grep -qxF "# $f" "$exitf"; }; }; } || o_on[oi]=''
      else
        o_off[oi]=$n
      fi
    fi
  done
  mv -f "$mark.new" "$mark" 2>/dev/null
}

# The last $cap lines of log $1, each prefixed with "$2: ".
log_tail() {
  local n
  n=$(wc -l <"$1" | tr -d ' ')
  ((n > cap)) && echo "$2: … $((n - cap)) earlier lines not shown; full log: $1"
  tail -n "$cap" "$1" | awk -v k="$2" '{print k ": " $0}'
}

# Sets $ended to the lines for each followed log that got its end line, or whose watch is gone without one, and $held to
# a line for each one that waits with the shared process.
check_logs() {
  local i f k p chunk rc LC_ALL=C
  ended='' held=''
  for ((i = 0; i < ${#o_path[@]}; i++)); do
    [[ -n "${o_on[i]}" ]] || continue
    f=${o_path[i]}
    k=${f#"$prdir"/} k=${k%.log} k="${k%/*}#${k##*/}"
    chunk=$(tail -c +$((o_off[i] + 1)) "$f" 2>/dev/null; echo x)
    chunk=${chunk%x}
    # Only whole lines: a line still being written is read on the next sweep.
    [[ "$chunk" == *$'\n'* ]] && chunk=${chunk%$'\n'*}$'\n' || chunk=
    o_off[i]=$((o_off[i] + ${#chunk}))
    p=$(watch_pid <<<"$chunk")
    [[ -z "$p" ]] || o_pid[i]=$p
    rc=$(end_rc <<<"$chunk")
    if [[ -z "$rc" && -n "${o_pid[i]}" ]]; then
      if lost "$f" "${o_pid[i]}" "${o_off[i]}"; then
        ended="${ended:+$ended$'\n'}$k: watch gone, re-arm"
        o_on[i]='' o_rep[i]=1
        continue
      fi
      rc=$late_rc
      [[ -z "$late_held" ]] || held="${held:+$held$'\n'}$k"
    fi
    [[ -n "$rc" ]] || continue
    ended="${ended:+$ended$'\n'}$(log_tail "$f" "$k")"$'\n'"$k: exit $rc"
    o_on[i]='' o_rep[i]=1
  done
}

# ensure_shared: the shared PR watcher is live whenever a PR waits with it. Sets ensure_failed; never a reason to stop: a
# missing or older pr-watch.sh fails here too, and matters only when a PR waits (told_alone).
ensure_shared() {
  ensure_failed=''
  "$prw" --waiting-ensure </dev/null >/dev/null 2>&1 || ensure_failed=1
}

# told_alone: true on the third sweep in a row that could not start the shared process while a followed PR waits with it:
# nothing watches that PR, so the session hears it, once.
told_alone() {
  local n=0
  if [[ -z "$ensure_failed" ]]; then
    /bin/rm -f "$alonef"
    return 1
  fi
  [[ -n "$held" ]] || return 1
  { read -r n <"$alonef"; } 2>/dev/null
  [[ "$n" =~ ^[0-9]{1,9}$ ]] || n=0
  n=$((n + 1))
  echo "$n" >"$alonef"
  ((n == 3))
}

armed=$(date -u +%H:%MZ)
plan_err=
if ! sweep_plan; then
  finish 2 "heartbeat-watch: not armed: todo.py plan $project failed: $plan_err"
fi
base_plan=$plan
# gh unreachable at arm time: the first audit that works becomes the baseline.
base_audit= have_audit=
sweep_audit && { base_audit=$audit_all; have_audit=1; }
last_audit=$SECONDS
# Only the session's first watcher follows its logs (scanned set); another one takes them over, as at arm, on the first
# sweep after the first is gone.
keep=
ensure_shared
first_watcher && { scan_logs 1; scanned=1; }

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
    nap $((n < interval ? n : interval))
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
    nap "$n"
    used=$((used + n)) due=1
    continue
  fi
  due=
  found=
  ensure_shared
  sweep_plan && found=$(new_lines "$base_plan" "$plan")
  if ((SECONDS - last_audit >= audit_every)); then
    last_audit=$SECONDS
    if sweep_audit; then
      if [[ -n "$have_audit" ]]; then
        a=$(new_lines "$base_audit" "$audit")
        [[ -n "$a" ]] && found="${found:+$found$'\n'}$a"
      else
        base_audit=$audit_all have_audit=1
      fi
    fi
  fi
  # The follower is checked on every sweep. A watcher that becomes it takes the logs over as at arm; so does a follower
  # that finds the session's record written since its previous scan (another watcher also followed the logs, reported
  # what it saw and exited), so an end that one reported is not reported twice. One that is no longer the follower
  # drops its logs (it writes no record), and takes them over again from scratch when it becomes the follower.
  if first_watcher; then
    if [[ -z "$scanned" || (-f "$exitf" && "$exitf" -nt "$mark") ]]; then
      # Its own still-followed logs that the record does not name (the exited one never knew them) stay news: an end
      # there is owed to this watcher. One the record names as known and not followed, that one reported or had as
      # baseline.
      keep=
      for ((i = 0; i < ${#o_path[@]}; i++)); do
        [[ -n "${o_on[i]}" ]] && ! grep -qxF -e "${o_path[i]}" -e "# ${o_path[i]}" "$exitf" 2>/dev/null &&
          keep+="${o_path[i]}"$'\n'
      done
      drop_logs
      scan_logs 1
      scanned=1
    else
      scan_logs
    fi
  elif [[ -n "$scanned" ]]; then
    drop_logs
    scanned=
  fi
  check_logs
  out=()
  if [[ -n "$found" ]]; then
    n=$(grep -c '' <<<"$found")
    out=("heartbeat-watch: $project: $n line(s) with a flag new since $armed:" "$found")
  fi
  [[ -n "$ended" ]] && out+=("heartbeat-watch: detached PR watch(es) of $owned_by ended or gone since $armed:" "$ended")
  told_alone && out+=("heartbeat-watch: the shared PR watcher did not start in 3 sweeps, so nothing watches these PRs of $owned_by, which wait on a person (its log: $prdir/waiting.log). Watch each one again: pr-watch.sh --detach <n> <owner/repo>" "$held")
  ((${#out[@]})) && finish 0 "${out[@]}" "heartbeat-watch: act on them, sweep, then re-arm"
done
