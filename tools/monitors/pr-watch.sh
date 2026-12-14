#!/bin/bash
# One line per state transition of a pull request, plus self-healing for the ways a PR gets stuck
# on infrastructure rather than on its own code. Exits once the PR is merged or closed.
#
# Usage: pr-watch.sh <pr-number|url> [owner/repo] [local-repo-dir]
#        pr-watch.sh --detach <pr-number|url> [owner/repo] [local-repo-dir]
#        pr-watch.sh --follow <log | pr-number|url [owner/repo]>
#        pr-watch.sh --threads <pr-number|url> [owner/repo]
#        pr-watch.sh --audit [owner]
#        pr-watch.sh --external <pr-number|url> [owner/repo] --pid <pid>
#        pr-watch.sh --hold <pr-number|url> [owner/repo] --oq <project> <question id>
#
# Exits 0 once merged or closed, 3 when the author owes the next action (named on the last line): new review comments,
# unresolved threads at the start, a draft, a merge conflict, CI red with a failed step or after the reruns are spent
# (not while every failed run has a newer attempt queued or running: that rerun decides),
# a job GitHub cancelled (no newer run) still cancelled after the reruns, UNSTABLE with nothing pending, and, when green, a risk:medium PR with no Rollback heading. A green high-risk PR (label risk:high, or a file under a
# migration(s)/, migrate/, prod/ or production/ folder) is never merged or armed: one "ask the operator:" line
# names the checklist, merging stays off, and the watch goes on until the operator merges or closes it (exit 0).
#
# --detach starts the same watch in its own session (nohup, setsid, stdin from /dev/null), appending to
# $KIT_STATE_DIR/pr-watch/<owner>/<repo>/<n>.log, prints the pid and the log path, and exits 0. It outlives the shell,
# the Monitor and the session that started it, so a Monitor expiry never stops a merge: the session's heartbeat-watch.sh
# wakes it when the watch ends (the owner, DCH_SESSION, is in <log>.owner and ends the start line: "starting by <s>");
# without one, follow it with --follow (or a Monitor on `tail -n +1 -F <log>` for every line live). A PR that already
# has a live watcher gets none; its log path is printed. A detached one owned by another session is re-claimed for
# this one (<log>.owner rewritten, "owner now <s>" logged) only when that owner has no live heartbeat-watch.sh and
# this session is it renamed by a restart (a trailing -<k>, k >= 2, added or bumped), so a restarted session's re-detach
# makes its heartbeat follow the watches armed before the restart; otherwise it says "owned by <s>; left with it". A
# live watch with no owner (detached before owners were recorded, or with no DCH_SESSION) is claimed the same way by
# any session with a valid DCH_SESSION.
# Each detached run starts a fresh log; the previous run's is kept as
# <log>.1 (its owner file as <log>.1.owner).
#
# --follow blocks until the detached watch's log gets its end line, printing its last PR_WATCH_FOLLOW_TAIL (150) lines
# and every new one, then exits with the watch's own code (0 merged/closed, 3 the author owes the line above). It is
# for one PR outside a heartbeat (heartbeat-watch.sh follows a session's own logs). Run it as one background command: it
# notifies once, has no Monitor cap, and exits 1 when the watch died without an end line. Given a PR, it follows that
# PR's log. --threads prints every unresolved review thread of a PR once: id, path:line, opener, first line.
#
# --audit lists your open PRs (under owner, or everywhere) that are draft, CHANGES_REQUESTED, hold unresolved threads,
# are DIRTY or red, or have no live watcher (a running `pr-watch.sh <n> <owner/repo>` or `pr-watch.sh <url>`, or a live
# --external registration; a green one with nothing else owed reads "green, unmerged, no live watcher": it would stall), one line each with every reason. Exits 0
# when nothing is owed (a held PR prints but may owe nothing; see --hold), 3 otherwise, 1 when the query failed.
# Kills nothing.
#
# --external registers a watch-only watcher for a PR the session (DCH_SESSION) watches by other means (its own script):
# <log dir>/<n>.external, next to the PR's --detach log, holds the session, the pid and that pid's start time
# (`ps -o lstart=`), written whole then moved. It counts while that pid is alive with the same start time, so a dead or
# reused pid is ignored and needs no cleanup. It merges nothing. Refuses (64) without a valid DCH_SESSION or a live pid.
# heartbeat-watch.sh reads it to tell which session an --audit line belongs to.
#
# --hold marks a PR that waits on an operator question (a ledger OQ only the operator can rule), so it needs no watcher
# until then: <log dir>/<n>.hold holds the session (DCH_SESSION), the ledger project and the question id. While
# `todo.py questions <project> --status OPEN` lists it, --audit reads the PR as "held on <project> <id>" instead of
# "no live watcher", and the line counts as owed only for the author's own actions (draft, changes requested,
# unresolved threads, DIRTY), never for red or the missing watcher; the count line ends ", <h> held". Once the question is ruled, dropped or gone, or the ledger cannot be read, the hold is void and the
# PR reads as unwatched again, so its owner re-arms a watch. A live watcher outranks it. Refused unless the question is
# OPEN when written; a hold by another session is replaced (the last one wins). heartbeat-watch.sh reads its session
# as the PR's owner, after a live --external registration and before the log's owner.
#
# Passing a local repo dir enables the last-resort retrigger: an empty commit pushed with plumbing,
# which is the only retrigger that works when a provider outage killed the runs the merge gate
# reads. Without it the watcher still reruns jobs, it just cannot escalate.
#
# Needs gh, jq, curl. Kit settings ai_reviewer, ai_bounce_marker, actions_status_url (KIT_*; the unprefixed env names win).
set -uo pipefail

# "owner/repo#n pid" for each running watcher, by its argv: <n> <owner/repo>, or a PR url.
live_watchers() {
  ps -Ao pid,args 2>/dev/null | awk '{for (i = 2; i <= NF; i++) if ($i ~ /pr-watch\.sh$/) {
      a = $(i + 1); b = $(i + 2)
      if (match(a, /[^\/]+\/[^\/]+\/pull\/[0-9]+$/)) { split(substr(a, RSTART), p, "/"); print p[1] "/" p[2] "#" p[4], $1 }
      else if (a ~ /^[0-9]+$/ && b ~ /\//) print b "#" a, $1
      break }}'
}

usage() {
  echo "usage: ${0##*/} <pr-number|url> [owner/repo] [local-repo-dir] | --detach <pr> [owner/repo] [dir] | --follow <log|pr> | --threads <pr> | --audit [owner] | --external <pr> [owner/repo] --pid <pid> | --hold <pr> [owner/repo] --oq <project> <question id>"
}

# A PR is its number or its url; anything else (a mistyped option) would be watched as a PR forever.
valid_pr() { [[ "${1:-}" =~ ^[0-9]+$ || "${1:-}" =~ ^https?://[^/]+/[^/]+/[^/]+/pull/[0-9]+/?$ ]]; }

# A red whose failed run has a newer attempt queued or running is not final: the rerun's result decides. Each failed
# CI check (the job links rerun_failed reruns) needs its run's latest attempt newer than the job's and not completed; one
# failure without such a rerun keeps the red terminal, and a cancelled rerun is completed.
# 0: a rerun is pending for every failure; 1: not; 2: a job or run could not be read (the caller keeps its last verdict).
rerun_pending() {
  local repo="$1" url job run ja ra st n=0
  while IFS= read -r url; do
    [[ "$url" == */actions/runs/*/job/* ]] || return 1
    job="${url##*/job/}"
    job="${job%%[!0-9]*}"
    run="${url##*/runs/}"
    run="${run%%/*}"
    ja=$(gh api "repos/$repo/actions/jobs/$job" 2>/dev/null | jq -r '.run_attempt // empty' 2>/dev/null)
    read -r ra st < <(gh run view "$run" -R "$repo" --json attempt,status,conclusion 2>/dev/null |
      jq -r '"\(.attempt) \(.status)"' 2>/dev/null)
    [[ "$ja" =~ ^[0-9]+$ && "${ra:-}" =~ ^[0-9]+$ ]] || return 2
    [[ $ra -gt $ja && "$st" =~ ^(queued|in_progress|waiting|pending|requested)$ ]] || return 1
    n=$((n + 1))
  done < <(jq -r '.[]|select(.bucket=="fail")|select(.name|test("^(ai-)?review / ")|not)|.link // ""' <<<"$2" 2>/dev/null)
  [[ $n -gt 0 ]]
}

audit() {
  local owner="${1:-}" rows live url repo num reasons green held auth owed=0 nheld=0 total=0
  # One batched GraphQL search: every state the audit reads rides on the search nodes. Ten per page: with each node's
  # reviewThreads(first:100) and check rollup, a 50-node page answers HTTP 502 for an account with ~40 open PRs.
  rows=$(gh api graphql --paginate -f q="is:pr is:open author:@me archived:false${owner:+ user:$owner}" \
    -f query='query($q:String!,$endCursor:String){search(query:$q,type:ISSUE,first:10,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{... on PullRequest{url number isDraft mergeStateStatus reviewDecision repository{nameWithOwner} reviewThreads(first:100){nodes{isResolved}} commits(last:1){nodes{commit{statusCheckRollup{state}}}}}}}}' |
    jq -r '.data.search.nodes[] | select(.url) | [.url, .repository.nameWithOwner, (.number|tostring),
      (.mergeStateStatus == "CLEAN" and (.isDraft | not) and (.commits.nodes[0].commit.statusCheckRollup.state // "") == "SUCCESS" | tostring), ([
        (if .isDraft then "draft" else empty end),
        (if .reviewDecision == "CHANGES_REQUESTED" then "CHANGES_REQUESTED" else empty end),
        ([.reviewThreads.nodes[] | select(.isResolved | not)] | length | select(. > 0) | "\(.) unresolved thread(s)"),
        (if .mergeStateStatus == "DIRTY" then "DIRTY" else empty end),
        (if (.commits.nodes[0].commit.statusCheckRollup.state // "") | test("^(FAILURE|ERROR)$") then "red" else empty end)
      ] | join(", "))] | @tsv') || { echo "audit: the PR query failed; nothing was checked"; return 1; }
  live=$(live_watchers | awk '{print $1}')
  while IFS=$'\t' read -r url repo num green reasons; do
    [[ -n "$url" ]] || continue
    total=$((total + 1))
    # A green PR with no watcher is the one nobody merges: it sits OPEN CLEAN until someone looks. A live --external
    # registration is a watcher too.
    # A --hold on an OPEN operator question stands in for the watcher; a void one does not. A held PR prints, but only
    # the author's own actions (draft, changes requested, unresolved threads, DIRTY) make it owed: red is what the
    # operator's answer clears.
    held='' auth=''
    [[ ", $reasons," =~ ,\ (draft|CHANGES_REQUESTED|DIRTY|[0-9]+\ unresolved\ thread\(s\)), ]] && auth=1
    # A red being rerun is not owed: nothing to do but wait. Red is always the last reason.
    if [[ "$reasons" == red || "$reasons" == *", red" ]] &&
      rerun_pending "$repo" "$(gh pr checks "$num" -R "$repo" --json name,bucket,link 2>/dev/null)"; then
      reasons="${reasons%red}rerun pending"
    fi
    if ! grep -qxF "$repo#$num" <<<"$live" && [[ -z "$(ext_session "$(watch_log "$repo" "$num")")" ]]; then
      held=$(hold_on "$(watch_log "$repo" "$num")")
      if [[ -n "$held" ]]; then reasons="${reasons:+$reasons, }held on $held"
      elif [[ -z "$reasons" && "$green" == true ]]; then reasons="green, unmerged, no live watcher"
      else reasons="${reasons:+$reasons, }no live watcher"; fi
    fi
    [[ -n "$reasons" ]] || continue
    if [[ -n "$held" ]]; then
      nheld=$((nheld + 1))
      [[ -n "$auth" ]] && owed=$((owed + 1))
    elif [[ "$reasons" != "rerun pending" ]]; then
      owed=$((owed + 1))
    fi
    echo "$url  $reasons"
  done <<<"$rows"
  echo "audit: $owed of $total open PR(s) owe an action, $nheld held"
  [[ $owed -eq 0 ]] || return 3
}

# The merge decision lives in the watch, so the watch must not live in anything with a time cap: a Monitor's 30-minute
# expiry once left a green PR unmerged for 6 hours. The child's argv is `pr-watch.sh <n> <owner/repo>`, the form
# live_watchers and --audit match.
# The detached watch's log: one per owner/repo/number under the kit's state folder.
watch_log() { echo "${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/pr-watch/$1/$2.log"; }

# target <flag usage> <pr-number|url> [owner/repo]: sets num and repo (the caller's locals), or says why not (64).
target() {
  num="${2##*/}"
  repo="${3:-}"
  [[ "$2" =~ ([^/]+/[^/]+)/pull/[0-9]+$ ]] && repo="${repo:-${BASH_REMATCH[1]}}"
  [[ -n "$repo" ]] || repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)
  if [[ ! "$num" =~ ^[0-9]+$ || "$repo" != */* ]]; then
    echo "usage: ${0##*/} $1 (no PR number or owner/repo resolved)" >&2
    return 64
  fi
}

# set_owner <log>: <log>.owner names the session whose heartbeat-watch.sh follows the log (written whole, then moved).
set_owner() { printf '%s\n' "$DCH_SESSION" >"$1.owner.$$" && mv -f "$1.owner.$$" "$1.owner"; }

# log_owner <log>: its current owner: <log>.owner, else the start line's "by <session>" (a log from before .owner).
log_owner() {
  local o=
  if [[ -f "$1.owner" ]]; then
    { read -r o <"$1.owner"; } 2>/dev/null
  else
    { read -r o <"$1"; } 2>/dev/null
    [[ "$o" == *" starting by "* ]] && o=${o##* starting by } || o=
  fi
  echo "$o"
}

# ext_session <log>: the session of the PR's live --external registration (<log dir>/<n>.external: session, pid and
# that pid's start time, one per line), or nothing. Live: the pid is alive and `ps -o lstart=` still gives the
# recorded start, so a reused pid does not count. heartbeat-watch.sh reads the file the same way.
ext_session() {
  local s p st now
  { { read -r s && read -r p && read -r st; } <"${1%.log}.external"; } 2>/dev/null || return 0
  [[ "$p" =~ ^[0-9]+$ && -n "$st" ]] && kill -0 "$p" 2>/dev/null || return 0
  now=$(ps_start "$p")
  [[ "$now" == "$st" ]] && echo "$s"
  return 0
}

# ps_start <pid>: the pid's start time, `ps -o lstart=` with the padding trimmed (ps pads it with trailing spaces),
# in the C locale and UTC: ps formats it in the caller's LC_TIME and TZ, and every session must read it the same way.
ps_start() { local s=; read -r s < <(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null); echo "$s"; }

# --external <pr|url> [owner/repo] --pid <pid>: a watch-only watcher held by DCH_SESSION, for a PR the session watches
# by other means. The file is written whole, then moved.
# drop_hold <log>: a watch supersedes a hold, so arming one (--detach, a plain run, --external) removes the PR's
# <n>.hold (next to the log). Its holder is then no longer named the owner, and the file is never stale.
drop_hold() { /bin/rm -f "${1%.log}.hold"; }

external() {
  local a pr='' r='' pid='' num repo f st
  while (($#)); do
    a=$1; shift
    if [[ "$a" == --pid ]]; then pid=${1:-}; shift; elif [[ -z "$pr" ]]; then pr=$a; else r=$a; fi
  done
  if [[ ! "${DCH_SESSION:-}" =~ ^[0-9A-Za-z._-]{1,64}$ ]]; then
    echo "pr-watch: --external needs a valid DCH_SESSION (the session that holds the watch)" >&2
    return 64
  fi
  st=
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && st=$(ps_start "$pid")
  if [[ -z "$st" ]]; then
    echo "usage: ${0##*/} --external <pr-number|url> [owner/repo] --pid <pid> (the pid of a live process)" >&2
    return 64
  fi
  target "--external <pr-number|url> [owner/repo] --pid <pid>" "$pr" "$r" || return
  f=$(watch_log "$repo" "$num")
  f="${f%.log}.external"
  (umask 077 && mkdir -p "${f%/*}") || return 1
  printf '%s\n' "$DCH_SESSION" "$pid" "$st" >"$f.$$" && mv -f "$f.$$" "$f" || return 1
  drop_hold "${f%.external}.log"
  echo "pr-watch: $repo#$num watched externally by $DCH_SESSION (pid $pid)"
  echo "registration: $f"
}

# oq_open <project> <question id>: the ledger lists that question as OPEN. Read only through
# `todo.py questions <project> --status OPEN` (a JSON list of {qid, ...}); an unreadable ledger or bad JSON is not open.
oq_open() {
  local todo="${KIT_BIN:-}/todo.py"
  [[ -x "$todo" ]] || todo="$(cd "$(dirname "$0")" && pwd -P)/../ledger/todo.py"
  [[ -f "$todo" ]] || todo=todo.py
  "$todo" questions "$1" --status OPEN 2>/dev/null | jq -e --arg q "$2" 'any(.[]; .qid == $q)' >/dev/null 2>&1
}

# hold_on <log>: "<project> <question id>" of the PR's --hold (<log dir>/<n>.hold: session, project, question id, one
# per line) while that question is OPEN, else nothing: a ruled, dropped or missing question, or an unreadable ledger,
# voids it, so the PR reads as unwatched again. heartbeat-watch.sh reads the session as the PR's owner.
hold_on() {
  local s pj q
  { { read -r s && read -r pj && read -r q; } <"${1%.log}.hold"; } 2>/dev/null || return 0
  [[ -n "$s" && -n "$pj" && -n "$q" ]] && oq_open "$pj" "$q" && echo "$pj $q"
  return 0
}

# --hold <pr|url> [owner/repo] --oq <project> <question id>: the PR waits on an operator question, held by
# DCH_SESSION. Refused (64) without a valid session, project or id, and (1) unless the question is OPEN now. A hold by
# another session is replaced: the last one wins, and the line names the one it replaced.
hold() {
  local a pr='' r='' pj='' q='' num repo f s=
  while (($#)); do
    a=$1; shift
    if [[ "$a" == --oq ]]; then pj=${1:-} q=${2:-}; shift $(($# < 2 ? $# : 2))
    elif [[ -z "$pr" ]]; then pr=$a; else r=$a; fi
  done
  if [[ ! "${DCH_SESSION:-}" =~ ^[0-9A-Za-z._-]{1,64}$ ]]; then
    echo "pr-watch: --hold needs a valid DCH_SESSION (the session that holds the PR)" >&2
    return 64
  fi
  if [[ ! "$pj" =~ ^[0-9A-Za-z._-]{1,64}$ || ! "$q" =~ ^[0-9A-Za-z._-]{1,64}$ ]]; then
    echo "usage: ${0##*/} --hold <pr-number|url> [owner/repo] --oq <project> <question id>" >&2
    return 64
  fi
  target "--hold <pr-number|url> [owner/repo] --oq <project> <question id>" "$pr" "$r" || return
  if ! oq_open "$pj" "$q"; then
    echo "pr-watch: $pj $q is not an OPEN question (ruled, dropped, missing, or the ledger is unreadable); no hold written" >&2
    return 1
  fi
  f=$(watch_log "$repo" "$num")
  f="${f%.log}.hold"
  { read -r s <"$f"; } 2>/dev/null
  (umask 077 && mkdir -p "${f%/*}") || return 1
  printf '%s\n' "$DCH_SESSION" "$pj" "$q" >"$f.$$" && mv -f "$f.$$" "$f" || return 1
  echo "pr-watch: $repo#$num held by $DCH_SESSION on $pj $q${s:+ (replaces the hold by $s)}"
  echo "hold: $f"
}

# owner_heard <session>: the session has a live heartbeat-watch.sh, so it is woken when its watches end. Its pid files
# are <kit state>/heartbeat-watch/<session>.<project>.pid; one counts when, as in heartbeat-watch.sh's live_pid, its
# pid is alive and runs heartbeat-watch.sh <project> (not a reused pid).
owner_heard() {
  local f prj pid
  for f in "${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/heartbeat-watch/$1".*.pid; do
    prj=${f##*/} prj=${prj#"$1".} prj=${prj%.pid}
    pid=$(cat "$f" 2>/dev/null) || continue # also a glob that matched nothing
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill -0 "$pid" 2>/dev/null || continue
    ps -p "$pid" -o args= 2>/dev/null | awk -v p="$prj" '{for (i = 1; i < NF; i++)
      if ($i ~ /heartbeat-watch\.sh$/ && $(i + 1) == p) f = 1} END {exit !f}' && return 0
  done
  return 1
}

# renamed <old> <new>: <new> can be session <old> restarted under a new name. dch adds or bumps a trailing -<k>, k 2
# or more, when it restarts a session whose name is in use (sec-1 -> sec-1-2 -> sec-1-3): one name is the other with
# one such suffix removed, or both are equal with one removed each. A -1 is part of the name, never a suffix, so perf-1
# and perf-2 do not match; two distinct sessions such as perf-2 and perf-3 still do, and the live-heartbeat check
# (owner_heard) is what guards that case.
renamed() {
  local a=$1 b=$2
  [[ "$a" =~ -([2-9]|[1-9][0-9]+)$ ]] && a=${a%-*}
  [[ "$b" =~ -([2-9]|[1-9][0-9]+)$ ]] && b=${b%-*}
  [[ "$1" == "$b" || "$a" == "$2" || "$a" == "$b" ]]
}

detach() {
  local pr="${1:-}" repo num key dir logf live pid self by wpid o
  target "--detach <pr-number|url> [owner/repo] [local-repo-dir]" "$pr" "${2:-}" || return
  key="$repo#$num"
  logf=$(watch_log "$repo" "$num")
  dir="${logf%/*}"
  drop_hold "$logf"
  live=$(live_watchers | awk -v k="$key" '$1 == k {print $2}')
  if [[ -n "$live" ]]; then
    echo "pr-watch: $key already has a live watcher (pid ${live%%$'\n'*}); none started"
    # A restarted session (a new DCH_SESSION) re-detaches its PRs: the live detached watch becomes its own, so its
    # heartbeat-watch.sh follows it. Only the log's own watch is re-claimed, not a plain run's. Every session pushes
    # as the same user, so --audit lists other sessions' PRs too, and their re-detach must not take a watch from an
    # owner that is still woken by it: re-claimed only when the owner has no live heartbeat and this is it renamed.
    # A watch with no owner (detached by kit 0.4.34 or older, or with no valid DCH_SESSION) is claimed by any session,
    # since no heartbeat follows it. A session that still follows it with --follow then has a second notifier: one end
    # wakes both, a duplicate wake and never a missed one.
    wpid=$(sed -n 's/.* detached watch started (pid \([0-9]*\))$/\1/p' "$logf" 2>/dev/null | tail -n 1)
    o=$(log_owner "$logf")
    if [[ "${DCH_SESSION:-}" =~ ^[0-9A-Za-z._-]{1,64}$ && -n "$wpid" ]] && grep -qxF "$wpid" <<<"$live" &&
      [[ "$o" != "$DCH_SESSION" ]]; then
      if { [[ -z "$o" ]] || { ! owner_heard "$o" && renamed "$o" "$DCH_SESSION"; }; } && set_owner "$logf"; then
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) detached watch of $key: owner now $DCH_SESSION" >>"$logf"
        echo "pr-watch: $key owner now $DCH_SESSION"
      else
        echo "pr-watch: $key owned by ${o:-no session}; left with it"
      fi
    fi
    echo "log: $logf"
    return 0
  fi
  (umask 077 && mkdir -p "$dir") || return 1
  self="$(cd "$(dirname "$0")" && pwd -P)/${0##*/}"
  # A fresh log per run: a follower reads from line 1, so an old run's owed-action and "ended" lines must not be in it.
  # The old run's owner file goes with it (after the log, so no scan pairs the old owner with the new run).
  [[ -e "$logf" ]] && { mv -f "$logf" "$logf.1" || return 1; }
  [[ -e "$logf.owner" ]] && { mv -f "$logf.owner" "$logf.1.owner" || return 1; }
  # The owner (DCH_SESSION) ends the line and is kept in <log>.owner, which a re-claim rewrites: heartbeat-watch.sh
  # follows the logs its own session owns.
  by=
  [[ "${DCH_SESSION:-}" =~ ^[0-9A-Za-z._-]{1,64}$ ]] && by=" by $DCH_SESSION"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) detached watch of $key starting$by" >>"$logf"
  [[ -n "$by" ]] && set_owner "$logf"
  # nohup: no SIGHUP; setsid: its own session and process group, so nothing that kills the caller's group reaches it.
  PR_WATCH_DETACHED=1 nohup perl -e 'use POSIX (); POSIX::setsid(); exec @ARGV or die "exec: $!\n"' \
    /bin/bash "$self" "$num" "$repo" ${3:+"$3"} </dev/null >>"$logf" 2>&1 &
  pid=$!
  echo "pr-watch: $key watched detached (pid $pid)"
  echo "log: $logf"
}

# Every unresolved thread, not only the ones new since the last poll: a fix-up dispatched with only the new ids left
# an older batch open for a round. One line each: id, path:line, opener, the comment's first line. Held threads
# (PR_WATCH_HELD_THREADS) are listed and marked. Prints nothing and fails when the query fails.
# shortcut: the opener's first comment only; replies are not read.
thread_lines() {
  local out
  out=$(gh api graphql --paginate -f o="${1%%/*}" -f n="${1##*/}" -F p="$2" \
    -f query='query($o:String!,$n:String!,$p:Int!,$endCursor:String){repository(owner:$o,name:$n){pullRequest(number:$p){reviewThreads(first:100,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{id isResolved path line originalLine comments(first:1){nodes{author{login} body}}}}}}}' \
    -q '((env.PR_WATCH_HELD_THREADS // "") | split(",")) as $held
        | .data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved | not)
        | "    \(.id) \(.path // "-"):\(.line // .originalLine // 0) \(.comments.nodes[0].author.login // "-"): "
          + (((.comments.nodes[0].body // "") | split("\n") | map(select(length > 0 and (startswith("<!--") | not))))[0] // "" | .[0:160])
          + (if (.id as $i | $held | index($i)) then " (held open by agreement)" else "" end)' 2>/dev/null) || return 1
  [[ -n "$out" ]] && echo "$out"
  return 0
}

# --threads: the list once, headed by the count.
threads_once() {
  local num repo lines n
  target "--threads <pr-number|url> [owner/repo]" "${1:-}" "${2:-}" || return
  lines=$(thread_lines "$repo" "$num") || { echo "pr-watch: the threads query for $repo#$num failed"; return 1; }
  n=0; [[ -n "$lines" ]] && n=$(wc -l <<<"$lines" | tr -d ' ')
  echo "$repo#$num: $n unresolved review thread(s)"
  [[ -n "$lines" ]] && echo "$lines"
  return 0
}

# --follow: one background command per detached watch instead of a Monitor tail with its 30-minute cap, which one
# session re-armed 7 times in a day at a turn each. It prints the log (its last 150 lines when longer), then each line as it
# lands, and exits with the code on the watch's end line. A watch gone without that line (SIGKILL, a reboot) exits 1, never
# blocks forever.
ended_rc() { sed -n 's/.* detached watch ended, exit \([0-9]*\).*/\1/p' | tail -1; }

follow() {
  local arg="${1:-}" num repo logf n=0 total rc="" pid started=$SECONDS chunk
  if [[ -f "$arg" ]]; then
    logf="$arg"
  else
    target "--follow <log | pr-number|url [owner/repo]>" "$arg" "${2:-}" || return
    logf=$(watch_log "$repo" "$num")
    [[ -f "$logf" ]] || { echo "pr-watch: no detached watch log for $repo#$num ($logf); arm one with --detach"; return 1; }
  fi
  # A multi-day log is long: the first read shows only its last PR_WATCH_FOLLOW_TAIL lines (default 150), then every
  # new line streams, so the thread list and the end line still show in full.
  local cap="${PR_WATCH_FOLLOW_TAIL:-150}"
  total=$(wc -l <"$logf" 2>/dev/null | tr -d ' ')
  if [[ ${total:-0} -gt $cap ]]; then
    n=$((total - cap))
    echo "… $n earlier lines not shown; full log: $logf"
  fi
  while true; do
    total=$(wc -l <"$logf" 2>/dev/null | tr -d ' ')
    total=${total:-0}
    [[ $total -lt $n ]] && n=0   # a re-detach moved the old run's log to .1; this is a new run, read it whole
    if [[ $total -gt $n ]]; then
      chunk=$(sed -n "$((n + 1)),${total}p" "$logf")
      echo "$chunk"
      rc=$(ended_rc <<<"$chunk")
      n=$total
      [[ -n "$rc" ]] && return "$rc"
    fi
    pid=$(sed -n 's/.* detached watch started (pid \([0-9]*\))$/\1/p' "$logf" 2>/dev/null | tail -1)
    if [[ -n "$pid" ]]; then
      if ! kill -0 "$pid" 2>/dev/null || [[ " $(ps -o args= -p "$pid" 2>/dev/null) " != *pr-watch.sh* ]]; then
        # The end line is written by the watch's EXIT trap; read once more in case it landed after the count above.
        chunk=$(sed -n "$((n + 1)),\$p" "$logf")
        [[ -n "$chunk" ]] && echo "$chunk"
        rc=$(ended_rc <<<"$chunk")
        [[ -n "$rc" ]] && return "$rc"
        echo "pr-watch: the detached watch (pid $pid) is gone and its log has no end line; re-arm it with --detach"
        return 1
      fi
    elif [[ $((SECONDS - started)) -gt 60 ]]; then
      echo "pr-watch: $logf names no running watch; arm one with --detach"
      return 1
    fi
    sleep "${PR_WATCH_FOLLOW_INTERVAL:-10}"
  done
}

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
  usage
  exit 0
fi
if [[ "${1:-}" == --detach ]] && ! valid_pr "${2:-}"; then
  usage >&2
  exit 64
fi
if [[ "${1:-}" == --follow ]]; then
  shift
  follow "$@"
  exit
fi
if [[ "${1:-}" == --threads ]]; then
  shift
  threads_once "$@"
  exit
fi
if [[ "${1:-}" == --audit ]]; then
  audit "${2:-}"
  exit
fi
if [[ "${1:-}" == --detach ]]; then
  shift
  detach "$@"
  exit
fi
if [[ "${1:-}" == --external ]]; then
  shift
  external "$@"
  exit
fi
if [[ "${1:-}" == --hold ]]; then
  shift
  hold "$@"
  exit
fi

# An unknown option or a PR that is neither a number nor a url: usage, before any gh call.
# PR_WATCH_NO_LOOP (tests source the functions) skips the check: sourced bare, $1 is the caller's own argument.
if [[ $# -lt 1 ]] || { [[ -z "${PR_WATCH_NO_LOOP:-}" ]] && ! valid_pr "$1"; }; then
  usage >&2
  exit 64
fi
PR="$1"
REPO="${2:-}"
REPO_DIR="${3:-}"
R=()
[[ -n "$REPO" ]] && R=(-R "$REPO")

# Resolved once rather than left empty: infra_failure builds a `repos/$REPO/actions/jobs/` path, so an omitted repo
# argument silently turned every rerun probe into a 404 and read as "no infra failure" — the watcher healed nothing
# and said nothing.
[[ -z "$REPO" ]] && REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)
PR_NUM="${PR##*/}"

INTERVAL=${INTERVAL:-300}
AUTOMERGE=${AUTOMERGE:-1}          # 0 to only watch, never merge
MERGE_METHOD=${MERGE_METHOD:-squash}
STUCK_POLLS=${STUCK_POLLS:-6}      # ~30 min at the default interval
PR_WATCH_SETTLE=${PR_WATCH_SETTLE:-60} # seconds after the head's push (its first check suite) before any merge
[[ "$PR_WATCH_SETTLE" =~ ^[0-9]+$ ]] || PR_WATCH_SETTLE=60  # a non-number would read as 0 and drop the window
ESCALATE_AFTER=${ESCALATE_AFTER:-2} # reruns per head sha before pushing an empty commit
# The bot whose CHANGES_REQUESTED re-runs only on a push or a comment starting with `/ai-review`. A value that starts
# with ^ or ends with $ is a regex (REST logins carry "[bot]", GraphQL drops it); any other value is one exact login.
AI_REVIEWER=${AI_REVIEWER:-${KIT_AI_REVIEWER:-}}  # empty: every reviewer is treated as a human
# Text in the first line of the AI reviewer's review when it refuses a PR as too large without reviewing it.
AI_BOUNCE_MARKER=${AI_BOUNCE_MARKER:-${KIT_AI_BOUNCE_MARKER:-ai-review:too-large}}
# Status page components.json; empty: no outage hold.
STATUS_URL=${ACTIONS_STATUS_URL:-${KIT_ACTIONS_STATUS_URL:-}}

log() { echo "$(date -u +%H:%M:%SZ) PR $PR $*"; }
# #2528 step 3: a state line asks the dch-bridge's shared PR poller for a pass now. The path is
# kit/dch-bridge/lib/trigger.mjs triggerPath(): <kit state>/hud/prs-poller.trigger, the kit state folder by
# lib/config-dir.mjs kitStateDir's rule (KIT_STATE_DIR, else $XDG_DATA_HOME or ~/.local/share, then prosper-agentkit);
# a newer mtime is the request. No hud folder (no dch-bridge here): touch fails, silently.
poke_prs_poller() { touch "${KIT_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/prosper-agentkit}/hud/prs-poller.trigger" 2>/dev/null || true; }

# Watches have died with 128+16 while their processes were still alive, which reads as "nobody looked" and is the one
# failure this script exists to avoid.
trap '' URG PIPE
for _sig in TERM INT QUIT HUP; do
  # shellcheck disable=SC2064 # $_sig must expand now, at trap-installation time
  trap "ended_how='stopped by SIG$_sig, not merged'; log 'watch ending on SIG$_sig'; exit 0" "$_sig"
done
unset _sig

# A second watcher on the same PR doubles every poll and, worse, doubles the healing: two instances that both see the
# same infra failure push two empty commits.
kill_duplicate_watchers() {
  local pid args other other_pr other_repo
  for pid in $(pgrep -f 'pr-watch\.sh' 2>/dev/null); do
    [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
    args=$(ps -o args= -p "$pid" 2>/dev/null) || continue
    other=$(awk '{for(i=1;i<=NF;i++) if($i ~ /pr-watch\.sh$/){print $(i+1), $(i+2); exit}}' <<<"$args")
    other_pr="${other%% *}"
    other_repo="${other#* }"
    [[ "${other_pr##*/}" == "$PR_NUM" ]] || continue
    if [[ "$other_repo" == */* && "$other_repo" != "$REPO" ]]; then continue; fi
    kill "$pid" 2>/dev/null && log "killed duplicate watcher (pid $pid) of PR $PR_NUM"
  done
}

# gh's table prints cancelled checks in the same `fail` column as real failures, so a run its own concurrency group
# cancelled reads as dozens of failures and every one of them looks infra-shaped: a cancelled job has no failed step.
failed_urls() {
  gh pr checks "$PR" "${R[@]}" --json bucket,link 2>/dev/null |
    jq -r '.[]|select(.bucket=="fail")|.link'
}

# A cancelled job whose workflow has no newer run on the head was not superseded: GitHub stopped it at its
# timeout-minutes, or a person did, and nothing else will run it again. Read only when the board has a cancelled check.
rerunnable_cancels() {
  local cl
  cl=$(jq -r '.[]|select(.bucket=="cancel")|.link // empty' <<<"$checks" 2>/dev/null)
  [[ -n "$cl" ]] || return 0
  gh api "repos/$REPO/actions/runs?head_sha=$sha&per_page=100" 2>/dev/null |
    jq -r --arg cl "$cl" '.workflow_runs as $w | $cl | split("\n")[] | . as $u
      | (capture("/runs/(?<r>[0-9]+)").r | tonumber) as $r | ($w[] | select(.id == $r) | .workflow_id) as $wf
      | select([$w[] | select(.workflow_id == $wf and .id > $r)] | length == 0) | $u' 2>/dev/null
}

# A job that failed without a single failed step never ran its own code: the runner could not resolve an action, could
# not reach the registry, or was evicted.
infra_failure() {
  local url id
  while read -r url; do
    [[ "$url" == *"/job/"* ]] || continue
    id="${url##*/job/}"
    if [[ -z "$(gh api "repos/$REPO/actions/jobs/$id" 2>/dev/null |
      jq -r '.steps[]?|select(.conclusion=="failure")|.name')" ]]; then
      return 0
    fi
  done < <(failed_urls)
  return 1
}

rerun_failed() {
  local url run n=0
  while read -r url; do
    run="${url##*/runs/}"
    run="${run%%/*}"
    [[ -n "$run" ]] || continue
    gh run rerun "$run" --failed "${R[@]}" >/dev/null 2>&1 && n=$((n + 1))
  done < <({ failed_urls; [[ -z "${cancelled_urls:-}" ]] || echo "$cancelled_urls"; } | sed -E 's#/job/[0-9]+##' | sort -u)
  [[ $n -gt 0 ]]
}

# Reruns re-run the same workflow file against the same commit; when the outage broke checks the merge gate reads by
# name, only a new commit re-attaches them.
empty_commit() {
  local branch c head
  [[ -n "$REPO_DIR" ]] || return 1
  branch=$(gh pr view "$PR" "${R[@]}" --json headRefName -q .headRefName 2>/dev/null) || return 1
  [[ -n "$branch" ]] || return 1
  git -C "$REPO_DIR" fetch -q origin "$branch" 2>/dev/null || return 1
  head=$(git -C "$REPO_DIR" rev-parse "origin/$branch" 2>/dev/null) || return 1
  c=$(git -C "$REPO_DIR" commit-tree "$head^{tree}" -p "$head" -m "chore: retrigger CI") || return 1
  git -C "$REPO_DIR" push -q origin "$c:refs/heads/$branch" 2>/dev/null || return 1
  log "empty commit ${c:0:10} pushed to $branch"
}

# One escalation ladder for every flavour of stuck, because the cure is the same and classifying them precisely buys
# nothing: rerun what failed, then force a fresh commit, then say so out loud.
provider_down() {
  local s
  [[ -n "$STATUS_URL" ]] || return 1
  s=$(curl -fsS "$STATUS_URL" 2>/dev/null |
    jq -r '.components[]|select(.name=="Actions")|.status')
  [[ -n "$s" && "$s" != operational ]]
}

heal() {
  local reason="$1"
  if provider_down; then
    [[ "$waiting" == "1" ]] || log "$reason — GitHub Actions is not operational; holding the retrigger"
    waiting=1
    return
  fi
  if [[ "$waiting" == "1" ]]; then
    log "GitHub Actions operational again — retriggering"
    waiting=0
    reruns=0
    cooldown=0
  fi
  if [[ $reruns -lt $ESCALATE_AFTER ]] && rerun_failed; then
    reruns=$((reruns + 1))
    log "$reason — rerunning failed jobs (attempt $reruns on ${sha:0:10})"
    return
  fi
  # A provider outage lasts hours and fails every retrigger the same way, so escalation is rate limited: one new
  # commit per cooldown, not one per poll.
  if [[ $cooldown -gt 0 ]]; then
    return
  fi
  # A new commit cures only runs that never ran their code; on a real failure it moves the head, dismisses approvals
  # and restarts the review.
  # An approved PR would lose its approvals to the new head, so it is left for a human rerun.
  if [[ -n "$REPO_DIR" && "${_rest:-}" == APPROVED ]] && { [[ "${no_checks:-0}" -eq 1 ]] || infra_failure; }; then
    log "$reason — approved PR; not pushing an empty commit (it would dismiss approvals); rerun by hand"
    [[ -n "${ci_bad:-}" ]] && ci_red_exit
    owe "$reason — approved PR; rerun by hand"
  fi
  if { [[ "${no_checks:-0}" -eq 1 ]] || infra_failure; } && empty_commit; then
    reruns=0
    cooldown=$STUCK_POLLS
    return
  fi
  # A job that runs into its timeout on every rerun is the code's own slowness or hang, not the runner's.
  [[ -n "${cancelled_urls:-}" ]] &&
    owe "$reason — still cancelled after $reruns rerun(s) on ${sha:0:10}; look at the job, fix or raise its timeout, and push or rerun by hand: ${cancelled_urls//$'\n'/ }"
  log "$reason — cannot self-heal (no rerunnable jobs, no local repo dir); needs a human"
  # A red board that nothing here can clear is the author's next action; a line nobody reads left one red for 17 hours.
  [[ -n "${ci_bad:-}" ]] && ci_red_exit
}

ci_red_exit() {
  local n hint="fix and push"
  # shortcut: by name only (the checks query carries no link to tell a status from a job); when more statuses join, match on link.
  hint="edit the PR description (the check reads it) and push or re-run"
  while IFS= read -r n; do [[ "$n" == *"Required PR information" ]] || hint="fix and push"; done <<<"${ci_bad//,/$'\n'}"
  log "ending the watch: CI RED on ${sha:0:7}: $ci_bad; $hint"
  exit 3
}

# The watch ends with the next action as its last line: a caller learns only that the watch ended.
owe() {
  [[ "${unresolved:-0}" -gt 0 || -n "${owe_threads:-}" ]] && log_threads
  log "ending the watch: $*"
  exit 3
}

# Before an exit over threads: the total and every unresolved thread, so the fix-up covers all of them at once.
log_threads() {
  local lines n=0
  if lines=$(thread_lines "$REPO" "$PR_NUM"); then
    [[ -n "$lines" ]] && n=$(wc -l <<<"$lines" | tr -d ' ')
    log "$n unresolved review thread(s) in all, not only the new ones (also: ${0##*/} --threads $PR_NUM $REPO):"
    [[ -n "$lines" ]] && echo "$lines"
  else
    log "unresolved review threads: the list query failed; read them with ${0##*/} --threads $PR_NUM $REPO"
  fi
  return 0
}

# What the comments say, not how many there are.
report_comments() {
  local since="$1"
  gh api "repos/$REPO/pulls/$PR_NUM/comments" --paginate \
    --jq "[.[]|select(.id > $since)]|.[]|\"    \(.user.login) on \(.path):\(.line // .original_line // 0)\n      \" + ((.body|split(\"\n\")|map(select(length>0 and (startswith(\"<!--\")|not))))[0:2]|join(\" / \")|.[0:300])" 2>/dev/null
}

# The AI review workflow's own account of why it produced nothing.
review_missing_note() {
  local url id
  url=$(gh pr checks "$PR" "${R[@]}" --json name,bucket,link 2>/dev/null |
    jq -r '.[]|select(.bucket=="fail" and .name=="review / review-missing")|.link' | head -1)
  [[ "$url" == *"/job/"* ]] || return 1
  id="${url##*/job/}"
  gh api "repos/$REPO/check-runs/$id/annotations" 2>/dev/null |
    jq -r '[.[]|select(.annotation_level=="failure")|.message|select(startswith("Process completed")|not)]|.[0] // empty' |
    cut -c1-300
}

is_ai_reviewer() {
  [[ -n "$AI_REVIEWER" && -n "$1" && "$1" != - ]] || return 1
  if [[ "$AI_REVIEWER" == ^* || "$AI_REVIEWER" == *\$ ]]; then
    [[ "$1" =~ $AI_REVIEWER ]]
  else
    [[ "$1" == "$AI_REVIEWER" ]]
  fi
}

# The AI reviewer's own refusal of a PR as too large: a COMMENTED review whose first body line carries the marker, posted
# once and never edited. Bounced = the AI reviewer's LATEST review has it; a later one without it (/ai-review deep) clears it.
ai_bounced() {
  local who first hit=1
  [[ -n "$AI_REVIEWER" ]] || return 1   # no AI reviewer set: anyone can post the marker text (QA Rkit2048 n1)
  while IFS=$'\t' read -r who first; do
    is_ai_reviewer "$who" || continue
    [[ "$first" == *"$AI_BOUNCE_MARKER"* ]] && hit=0 || hit=1
  done < <(gh api "repos/$REPO/pulls/$PR_NUM/reviews" --paginate 2>/dev/null |
    jq -rs '[.[][]|select(.submitted_at)]|sort_by(.submitted_at)[]|[.user.login, ((.body // "")|split("\n")[0])]|@tsv' 2>/dev/null)
  return $hit
}

# What re-runs the review when the answers needed no code change.
retrigger_hint() {
  if is_ai_reviewer "${cr_author:-}"; then
    echo "post a comment starting with \`/ai-review\` (the AI reviewer re-runs only on a push or such a comment; resolving threads triggers nothing)"
  else
    echo "request a re-review from ${cr_author:-the reviewer}"
  fi
}

owes() {
  author_owes=1
  owed="$1"
}

# Every way a PR sits still looks the same from the outside — one line that stops changing — but they are owed to
# different people, and a generic "STUCK" read as "something is broken" on PRs that were merely waiting on their
# author.
stuck_report() {
  local mins=$((STUCK_POLLS * INTERVAL / 60))
  if [[ ${pending_jobs:-${pending:-0}} -gt 0 ]]; then
    log "STUCK ${mins}m: $line — holding retrigger, ${pending} check(s) still queued"
  elif [[ "$mss" == BEHIND ]]; then
    # Attempted once per head sha: a repo that refuses the update refuses it every poll, and the refusal is the thing
    # worth saying rather than repeating the attempt.
    if [[ "$updated_sha" == "$sha" ]]; then
      owes "STUCK ${mins}m: behind base and the branch update did not take — rebase or merge the base and push"
    elif gh pr update-branch "$PR" "${R[@]}" >/dev/null 2>&1; then
      updated_sha="$sha"
      log "behind base — branch updated"
    else
      updated_sha="$sha"
      owes "STUCK ${mins}m: behind base and update-branch was refused — rebase or merge the base and push"
    fi
  elif [[ "$mss" == DIRTY ]]; then
    owes "STUCK ${mins}m: merge conflict with the base branch — merge or rebase and push"
  elif [[ "${unresolved:-0}" -gt 0 ]]; then
    owe_threads=1
    owes "STUCK ${mins}m: waiting on the AUTHOR — ${_rest}, ${unresolved} unresolved thread(s); reply, resolve, then push"
  elif [[ "$_rest" == CHANGES_REQUESTED ]]; then
    # A CHANGES_REQUESTED review outlives the comments it was made of: resolving every thread does not dismiss it,
    # only a newer review from the same reviewer does.
    if [[ -n "${changes_requested_sha:-}" && "$changes_requested_sha" != "-" && "$changes_requested_sha" != "$sha" ]] &&
      is_ai_reviewer "${cr_author:-}"; then
      # The bot dismisses its own review on a new head; when that fails, nothing but a comment moves it.
      owes "STUCK ${mins}m: the AI reviewer's CHANGES_REQUESTED outlived the head it was made on; post a comment starting with \`/ai-review\`"
    elif [[ -n "${changes_requested_sha:-}" && "$changes_requested_sha" != "-" && "$changes_requested_sha" != "$sha" ]]; then
      log "STUCK ${mins}m: waiting on a REVIEWER — every thread resolved and the head moved since the review; the CHANGES_REQUESTED stands until a fresh review dismisses it"
    else
      owes "STUCK ${mins}m: waiting on the AUTHOR — CHANGES_REQUESTED with no unresolved threads left and nothing pushed since; push a change, or re-trigger without one: $(retrigger_hint)"
    fi
  elif [[ "$_rest" == REVIEW_REQUIRED ]]; then
    # Red outranks the review state here, because the two lines say opposite things about who is owed and only one of
    # them can be true.
    if [[ -n "$bad" ]]; then
      owes "STUCK ${mins}m: the board is RED — ${bad}; fix and push"
    elif ai_bounced; then
      # Before the branch below: a bounce is itself a clean-looking COMMENTED review by the bot.
      owes "STUCK ${mins}m: too large for the AI review: split the PR or post a comment starting with \`/ai-review deep\`"
    elif [[ "${last_state:-}" == COMMENTED && "${pending:-0}" -eq 0 ]] && is_ai_reviewer "${last_author:-}"; then
      # Reviewed clean yet never approved: the bot approves only PRs under its size limit.
      owes "STUCK ${mins}m: the AI review passed but did not approve — over the auto-approve size: split the PR or ask for a human approval"
    else
      log "STUCK ${mins}m: waiting on a REVIEWER — checks are clean and nothing is owed by the author"
    fi
  elif [[ -n "$bad" || $no_checks -eq 1 ]]; then
    # No checks at all is not "nothing to fix" — a throttled or dropped webhook leaves a PR with no run to rerun, and
    # only a new commit re-attaches one.
    heal "stuck ${mins}m: $line"
  elif [[ "${reviewers_pending:-0}" -gt 0 ]]; then
    # A pending CODEOWNERS "Required reviewers" check is a team's wait, never the author's (not "resolve every thread").
    log "STUCK ${mins}m: waiting on a CODEOWNERS approval${teams:+ from $teams} — not owed by the author"
  elif [[ "$mss" == BLOCKED && "$_rest" == APPROVED && -z "${PR_WATCH_HELD_THREADS:-}" ]]; then
    # Approved and green yet blocked: the branch rule wants every conversation resolved, and the thread count missed one.
    owe_threads=1
    owes "STUCK ${mins}m: BLOCKED with green checks and an approval — resolve every review thread, then restart the watcher"
  elif [[ "${draft_reviewers:-}" == true\ * ]]; then
    # mergeable_now sets draft_reviewers as a side effect on every poll, so a draft reaches here named.
    log "STUCK ${mins}m: waiting on the AUTHOR — still a draft, nothing to retrigger"
  elif [[ "$mss" == UNSTABLE ]]; then
    # pending=0 here: the first branch took a queued job and the CODEOWNERS branch a queued review. Nothing queued, nothing this watch knows how to rerun, and nothing will change by itself: a plain log here ran
    # for hours with nobody told.
    owes "STUCK ${mins}m: $line — UNSTABLE with nothing pending and nothing this watch can rerun; look at the non-green checks: $(jq -r '[.[]|select(.bucket != "pass" and .bucket != "skipping")|.link // .name]|join(" ")' <<<"${checks:-[]}" 2>/dev/null)"
  else
    log "STUCK ${mins}m: $line"
  fi
}

# A repo with no required checks and no required reviews reports CLEAN the moment the PR opens, so CLEAN alone never
# means ready — the check counts do, and at least one check must be reported.
mergeable_now() {
  [[ "$mss" == CLEAN || "${_mss:-}" == UNKNOWN ]] || return 1
  [[ -z "$bad" && "${pending:-0}" == 0 && $no_checks -eq 0 && ${nchecks:-0} -gt 0 ]] || return 1
  case "$_rest" in CHANGES_REQUESTED | REVIEW_REQUIRED) return 1 ;; esac
  draft_reviewers=$(gh pr view "$PR" "${R[@]}" --json isDraft,reviewRequests \
    -q '(.isDraft|tostring)+" "+(.reviewRequests|length|tostring)' 2>/dev/null) || return 1
  [[ "$draft_reviewers" == false\ * ]] || return 1
  head_checks_done
}

# A push moves the head between the reads: CLEAN and `gh pr checks` can describe different heads, an old head's
# list can still be served, and a fast check from another app can finish before CI has registered its own. So the
# merge also needs, in one read, the head and its own rollup: the head the state line was read on, at least one
# context on that exact commit, none pending or failed, and PR_WATCH_SETTLE seconds since GitHub received it: the
# head's LATEST check-suite created_at (a sha pushed to another branch hours earlier carries old green suites, and
# the PR's own must still register), or this watch's first sight of it while no suite exists. Read on every
# mergeable poll, so a suite registered later moves it; a restarted watch never re-waits, its suites being old.
# shortcut: the first 100 contexts only (`gh pr checks` still counts the rest as pending); page when a repo has more.
head_checks_done() {
  local age roll oid coid total pend failed pushed
  pushed=$(gh api "repos/$REPO/commits/$sha/check-suites" --paginate 2>/dev/null |
    jq -rs '[.[].check_suites[]?.created_at // empty | fromdateiso8601] | max // empty' 2>/dev/null)
  [[ "$pushed" =~ ^[0-9]+$ ]] || pushed=""
  age=$(($(date +%s) - ${pushed:-${head_seen_at:-$(date +%s)}}))
  if [[ $age -lt $PR_WATCH_SETTLE ]]; then
    if [[ -n "$pushed" ]]; then
      [[ "${settle_logged:-}" == "$sha" ]] || log "head ${sha:0:7} pushed ${age}s ago: waiting for its checks"
    else
      [[ "${settle_logged:-}" == "$sha" ]] || log "head ${sha:0:7} is ${age}s old: waiting for its checks"
    fi
    settle_logged="$sha"
    return 1
  fi
  roll=$(gh api graphql \
    -f query='query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){headRefOid commits(last:1){nodes{commit{oid statusCheckRollup{contexts(first:100){nodes{__typename ... on CheckRun{name status conclusion} ... on StatusContext{context state}}}}}}}}}}' \
    -f o="${REPO%%/*}" -f n="${REPO##*/}" -F p="$PR_NUM" \
    -q '.data.repository.pullRequest as $pr | ($pr.commits.nodes[0].commit // {}) as $c
        | [($c.statusCheckRollup.contexts.nodes // [])[]] as $x
        | "\($pr.headRefOid // "-") \($c.oid // "-") \($x|length) \([$x[]|select((.status // "COMPLETED") != "COMPLETED" or ((.state // "")|test("^(PENDING|EXPECTED)$")))]|length) \([$x[]|select((.conclusion // .state // "")|test("^(FAILURE|ERROR|TIMED_OUT|STARTUP_FAILURE|ACTION_REQUIRED)$"))]|length)"' 2>/dev/null) || return 1
  read -r oid coid total pend failed <<<"$roll"
  [[ -n "$sha" && "$oid" == "$sha" && "$coid" == "$sha" ]] || return 1
  [[ "$total" =~ ^[0-9]+$ && $total -gt 0 && "$pend" == 0 && "$failed" == 0 ]]
}

merge_now() {
  # --auto first (a repo with required checks queues); plain merge where auto-merge is off.
  if gh pr merge "$PR" "${R[@]}" "--$MERGE_METHOD" --auto >/dev/null 2>&1 ||
    gh pr merge "$PR" "${R[@]}" "--$MERGE_METHOD" >/dev/null 2>&1; then
    [[ $was_ready -eq 1 ]] || log "ready and unblocked — merge requested ($MERGE_METHOD)"
  elif [[ "${_mss:-}" == UNKNOWN ]]; then
    # A refusal while GitHub is still computing mergeability says nothing about the PR; giving up merging for the rest
    # of the watch on it would turn a transient into a human's job.
    [[ $was_ready -eq 1 ]] || log "ready but the merge was refused while mergeStateStatus is UNKNOWN — retrying every poll"
  else
    log "ready but merge was rejected — needs a human"
    AUTOMERGE=0
  fi
}

# Production-change discipline (rules/prod-change.md), read only when a merge is next, so a low-risk PR never notices
# it. risk:high, or a file on a production path, is the operator's merge: ask once, turn merging off and keep watching,
# so the PR keeps its live watcher (--audit) and the operator's merge still ends the watch with 0. risk:medium needs a
# Rollback heading (up to 3 leading spaces, as Markdown allows). A failed read holds the merge for this poll.
# shortcut: paths only (migration(s)/ incl. Flyway's db/migration, migrate/, prod/production folders), first 100 files; other triggers rely on the risk:high label.
RISK_CHECKLIST="blast radius, tests per level, a flag or revert path, a '## Rollback' section (steps or the flag to turn off, and how to tell it worked), a backup and its restore step for what a revert cannot undo, what to watch after release and for how long"
risk_clear() {
  local r rollback hit labels why
  r=$(gh pr view "$PR" "${R[@]}" --json labels,body,files -q '((.body // "")|test("(^|\n)[ ]{0,3}#+[ \t]*rollback";"i")|tostring),
      ([(.files // [])[].path|select(test("(^|/)(migrations?|migrate)/|(^|/)(prod|production)([-_][^/]*)?/";"i"))][0] // "-"),
      ([(.labels // [])[].name|ascii_downcase]|join(","))' 2>/dev/null) || return 1
  { IFS= read -r rollback; IFS= read -r hit; IFS= read -r labels; } <<<"$r"
  why="${labels:+labels $labels}"
  [[ -n "$hit" && "$hit" != - ]] && why="touches $hit${why:+; $why}"
  if [[ ",$labels," == *,risk:high,* || "$why" == touches* ]]; then
    log "ask the operator: high risk ($why); this watch never merges or arms it. Ask with todo.py ask, the PR link and its checklist: $RISK_CHECKLIST. Merging is off; the watch goes on until the operator merges or closes it"
    AUTOMERGE=0
    return 1
  fi
  if [[ ",$labels," == *,risk:medium,* ]]; then
    [[ "$rollback" == true ]] ||
      owe "risk:medium with no '## Rollback' section in the PR body: add one (and a backup plan if a revert cannot undo it), then restart the watcher; with neither it is high risk and goes to the operator"
    [[ $was_ready -eq 1 ]] || log "risk:medium: merging; keep a monitor armed through the rollout and watch what the PR names"
  fi
}

# Merging is held to a stricter bar than announcing: never merge out from under a reviewer still on the request list.
ready_step() {
  local hold="" unknown=""
  [[ "$draft_reviewers" == "false 0" ]] || hold="${draft_reviewers##false } reviewer(s) still requested"
  [[ "${_mss:-}" == UNKNOWN ]] && unknown=" (mergeStateStatus UNKNOWN — GitHub is still computing it)"
  if [[ "$AUTOMERGE" == 1 && -z "$hold" ]]; then
    risk_clear && merge_now
  elif [[ $was_ready -eq 0 ]]; then
    if [[ "$AUTOMERGE" == 1 ]]; then
      log "MERGEABLE but not merging: ${hold} — this watch never merges out from under a requested reviewer; merge by hand or drop the request${unknown}"
    else
      log "MERGEABLE: approved, every check green — GitHub would merge this now, waiting on a human${hold:+ (${hold} — does not block the merge)}${unknown}"
    fi
  fi
  was_ready=1
}

# tests/monitors.test.sh sources this file to call its functions in isolation; without a stop here the source would
# enter the poll loop and never return.
[[ -n "${PR_WATCH_NO_LOOP:-}" ]] && { return 0 2>/dev/null || exit 0; }

if [[ -n "${PR_WATCH_DETACHED:-}" ]]; then
  log "detached watch started (pid $$)"
  # The log's last line says how the watch ended; on exit 3 the line above it is the next action.
  # shellcheck disable=SC2154 # _rc is assigned inside the trap string
  # ended_how: MERGED or CLOSED from the last state read, or the signal that stopped it; a stop is not a merge.
  trap '_rc=$?; case $_rc in 0) log "detached watch ended, exit 0 (${ended_how:-merged, closed or stopped})" ;;
    3) log "detached watch ended, exit 3 (the line above is the next action)" ;; *) log "detached watch ended, exit $_rc" ;; esac' EXIT
elif [[ "$REPO" == */* ]]; then
  # A plain run (an old habit, a Monitor re-arm) must not kill the detached watch and then die at its own cap: it
  # follows the detached watch's log instead, so the merge stays with the watch that has no cap. The detached pid is
  # the last one its log names, still alive and still a pr-watch.sh of this PR.
  _log=$(watch_log "$REPO" "$PR_NUM")
  _pid=$(sed -n 's/.* detached watch started (pid \([0-9]*\))$/\1/p' "$_log" 2>/dev/null | tail -1)
  if [[ -n "$_pid" ]] && kill -0 "$_pid" 2>/dev/null &&
    [[ " $(ps -o args= -p "$_pid" 2>/dev/null) " =~ pr-watch\.sh\ $PR_NUM\  ]]; then
    log "detached watcher live (pid $_pid), following its log: $_log"
    exec tail -n +1 -F "$_log"
  fi
  unset _log _pid
fi
kill_duplicate_watchers
[[ "$REPO" == */* ]] && drop_hold "$(watch_log "$REPO" "$PR_NUM")"

prev=""
prev_comment=""
# Empty until the first poll: whatever is already on the PR when the watch starts is the baseline, not a round that
# just arrived.
seen_comment=""
sha=""
mss=""
reruns=0
stuck=0
query_fails=0
cooldown=0
waiting=0
was_ready=0
updated_sha=""
ci_red_seen=""
rerun_seen=""
review_missing_seen=""
prev_unresolved=0
cr_author="-"
polled=0
recovered=""
owe_threads=""
ended_how=""

while true; do
  s=$(gh pr view "$PR" "${R[@]}" --json state,mergeStateStatus,reviewDecision,headRefOid,isDraft \
    -q '.state+" "+.mergeStateStatus+" "+(.reviewDecision//"-")+" "+.headRefOid+" "+(.isDraft|tostring)' 2>/dev/null || true)
  if [[ -z "$s" ]]; then
    # The API being unreachable is not a PR transition.
    query_fails=$((query_fails + 1))
    [[ $((query_fails % STUCK_POLLS)) -eq 0 ]] &&
      log "unreadable for $((query_fails * INTERVAL / 60))m — check auth, network, or VPN"
    command sleep "$INTERVAL"
    continue
  fi
  # The unreadable line is said every STUCK_POLLS failed reads; once said, the first good read says so too. Without it
  # a read that came back on the same state logged nothing (the state line prints only on a change), and a watch that
  # said "unreadable for 30m" stayed silent for 3 hours after gh recovered.
  [[ $query_fails -ge $STUCK_POLLS ]] && recovered=$((query_fails * INTERVAL / 60))
  query_fails=0
  [[ $cooldown -gt 0 ]] && cooldown=$((cooldown - 1))

  is_draft="${s##* }"
  s="${s% *}"
  new_sha="${s##* }"
  s="${s% *}"

  # GitHub reports mergeStateStatus=UNKNOWN while it recomputes mergeability after a push — it is the absence of an
  # answer, not a new state.
  read -r _st _mss _rest <<<"$s"
  if [[ "$_mss" == "UNKNOWN" && -n "$mss" ]]; then
    s="$_st $mss $_rest"
  elif [[ "$_mss" != "UNKNOWN" ]]; then
    mss="$_mss"
  fi
  if [[ "$new_sha" != "$sha" ]]; then
    sha="$new_sha"
    reruns=0
    head_seen_at=$(date +%s)
  fi

  # An empty check list means "nothing attached" only when gh says so.
  checks=$(gh pr checks "$PR" "${R[@]}" --json name,bucket,description,link 2>&1 || true)
  no_checks=0
  [[ "$checks" == *"no checks reported"* ]] && no_checks=1
  bad=$(jq -r '[.[]|select(.bucket=="fail")|.name]|join(",")' <<<"$checks" 2>/dev/null)
  pending=$(jq -r '[.[]|select(.bucket=="pending")]|length' <<<"$checks" 2>/dev/null)
  # Checks actually reported, 0 on a failed query or an empty list. A PR seen in its first seconds has no checks
  # attached yet and GitHub calls it CLEAN. Merging needs at least one reported check.
  nchecks=$(jq -r 'length' <<<"$checks" 2>/dev/null || echo 0)
  nchecks=${nchecks:-0}  # jq prints nothing and exits 0 on empty input
  # Queued JOBS, which is not the same set as pending checks.
  pending_jobs=$(jq -r '[.[]|select(.bucket=="pending")|select(.name|test("Required reviewers")|not)]|length' <<<"$checks" 2>/dev/null)
  reviewers_pending=$(jq -r '[.[]|select(.bucket=="pending")|select(.name|test("Required reviewers"))]|length' <<<"$checks" 2>/dev/null)
  # CI's verdict without the AI review's own checks.
  ci_bad=$(jq -r '[.[]|select(.bucket=="fail")|select(.name|test("^(ai-)?review / ")|not)|.name]|join(",")' <<<"$checks" 2>/dev/null)
  # While jobs are still queued, a run with a cancelled job cannot be rerun yet.
  cancelled_urls=""
  [[ "${pending_jobs:-0}" -eq 0 ]] && cancelled_urls=$(rerunnable_cancels)

  # reviewDecision alone is too coarse to be the review signal. PR_WATCH_HELD_THREADS: comma-separated thread ids
  # (PRRT_...) held open by agreement; they do not count as owed by the author.
  threads=$(gh api graphql \
    -f query='query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){reviews(last:20,states:[CHANGES_REQUESTED]){nodes{commit{oid} author{login}}} latestReview:reviews(last:1){nodes{submittedAt state author{login}}} reviewThreads(last:100){nodes{id isResolved path opener:comments(first:1){nodes{databaseId author{login}}} comments(last:1){nodes{databaseId}}}}}}}' \
    -f o="${REPO%%/*}" -f n="${REPO##*/}" -F p="$PR_NUM" \
    -q '.data.repository.pullRequest as $pr
        | ((env.PR_WATCH_HELD_THREADS // "") | split(",") | map(select(length > 0))) as $held
        | [$pr.reviewThreads.nodes[]|select(.isResolved==false)|select(.id as $i|($held|index($i))|not)] as $u
        | ($u|max_by(.opener.nodes[0].databaseId // 0)) as $new
        | "\($u|length) \([$u[].comments.nodes[].databaseId]|max // 0) \($pr.reviews.nodes[-1].commit.oid // "-") \($pr.latestReview.nodes[-1].submittedAt // "-") \($pr.reviews.nodes[-1].author.login // "-") \($pr.latestReview.nodes[-1].state // "-") \($pr.latestReview.nodes[-1].author.login // "-") \($new.opener.nodes[0].author.login // "-") \($new.path // "-")"' 2>/dev/null || true)
  # A failed query is not "all threads resolved".
  # Then the latest review's state and author, and the newest unresolved thread's opener and path (which may hold spaces).
  thread_re='^[0-9]+ [0-9]+ [0-9a-f-]+ [0-9TZ:.-]+ []A-Za-z0-9_.[-]+( [A-Z_-]+ []A-Za-z0-9_.[-]+ []A-Za-z0-9_.[-]+ .+)?$'
  if [[ "$threads" =~ $thread_re ]]; then
    read -r unresolved newest_comment changes_requested_sha latest_review cr_author last_state last_author thread_author thread_path <<<"$threads"
  fi

  line="$s ${bad:+failing=$bad}${pending:+ pending=$pending}"
  [[ "${unresolved:-0}" -gt 0 ]] && line="$line unresolved=$unresolved"

  # What is compared is not what is printed: the newest comment id has to move the signature so a second round of
  # comments counts as a transition, but a bare id on the line is noise in a log whose whole point is that every line
  # is worth reading.
  sig="$line ${newest_comment:-0} ${latest_review:--}"
  # Strip both trailing fields: `${prev% *}` would leave the comment id on and never match again.
  if [[ "$sig" != "$prev" && "$line" == "${prev% * *}" && -n "$prev" ]]; then
    # Name which of the two moved.
    if [[ "${newest_comment:-0}" == "$prev_comment" ]]; then
      line="$line — new review"
    else
      line="$line — new comment"
    fi
  fi
  if [[ -n "${recovered:-}" ]]; then
    log "readable again after ${recovered}m unreadable: $line"
    prev="$sig"
    prev_comment="${newest_comment:-0}"
    stuck=0
    recovered=""
  elif [[ "$sig" != "$prev" ]]; then
    log "$line"
    poke_prs_poller
    prev="$sig"
    prev_comment="${newest_comment:-0}"
    stuck=0
  else
    stuck=$((stuck + 1))
  fi

  # MERGED or CLOSED ends the watch before anything else can: the new-comments exit below once ran first, so a PR
  # merged while the AI reviewer posted its last round logged "MERGED ... unresolved=3" and then ended with exit 3
  # (the author owes a reply), and the session read the watch as not merged. Comments that land with the merge are
  # still shown, for a follow-up.
  case "$s" in MERGED*|CLOSED*)
    ended_how="${s%% *}"
    if [[ -n "$seen_comment" && "${newest_comment:-0}" -gt "$seen_comment" ]]; then
      log "new review comment(s) on the ${ended_how} PR (a follow-up, if any, goes in a new PR):"
      report_comments "$seen_comment"
    fi
    exit 0 ;;
  esac

  # Three states the line shows but does not explain, each said once per head so the explanation lands with the
  # transition and not on every poll after it.
  if [[ -n "$ci_bad" && "$ci_bad@$sha" != "$ci_red_seen" ]]; then
    ci_red_seen="$ci_bad@$sha"
    log "CI RED on ${sha:0:10}: $ci_bad"
  fi
  # CODEOWNERS required reviewers hold a pending check; that wait is a team's, not the author's.
  teams=$(jq -r '[.[]|select(.bucket=="pending")|(.description // "")|capture("Waiting for an approval from (?<t>@[^ ]+)")|.t]|unique|join(", ")' <<<"$checks" 2>/dev/null)
  # The description is empty on the real check; the team is in the check run's output summary, fetched once per head.
  if [[ "${reviewers_pending:-0}" -gt 0 && "$sha" != "${summary_sha:-}" ]]; then
    summary_sha="$sha"
    summary_teams=$(gh api "repos/$REPO/commits/$sha/check-runs" --paginate 2>/dev/null |
      jq -rs '[.[].check_runs[]|select(.name|test("Required reviewers"))|(.output.summary // "")|capture("Waiting for an approval from (?<t>@[^ ]+)";"g")|.t]|unique|join(", ")' 2>/dev/null)
  fi
  [[ "${reviewers_pending:-0}" -gt 0 && -n "${summary_teams:-}" ]] && teams="$summary_teams"
  if [[ -n "$teams" && "$teams@$sha" != "${teams_seen:-}" ]]; then
    teams_seen="$teams@$sha"
    log "waiting on a CODEOWNERS approval from $teams — not owed by the author; still watching"
  fi
  # review-missing red means the diff was never reviewed, not that it was reviewed and found wanting.
  if [[ "$bad" == *"review / review-missing"* && "$sha" != "$review_missing_seen" ]]; then
    review_missing_seen="$sha"
    note=$(review_missing_note)
    if [[ "$note" == *skipped_auth* ]]; then
      log "AI REVIEW MISSING on ${sha:0:10}: ${note} — the reviewer's credential is broken; only the operator can fix the reviewer's login"
    else
      log "AI REVIEW MISSING on ${sha:0:10}: ${note:-no review was produced} — once the cause has cleared, post a comment starting with \`/ai-review\` to re-trigger (a push re-triggers it too)"
    fi
  fi
  # Resolving the last thread moves the state line but starts no run.
  if [[ "${prev_unresolved:-0}" -gt 0 && "${unresolved:-0}" -eq 0 && "$_rest" == CHANGES_REQUESTED && "${changes_requested_sha:-}" == "$sha" ]]; then
    log "every thread resolved with nothing pushed since the CHANGES_REQUESTED on ${sha:0:10} — if the answers needed no code change, $(retrigger_hint)"
  fi
  prev_unresolved="${unresolved:-0}"

  # A round of comments ends the watch rather than waiting out a stuck window.
  if [[ -n "$seen_comment" && "${newest_comment:-0}" -gt "$seen_comment" ]]; then
    log "new review comment(s):"
    report_comments "$seen_comment"
    seen_comment="$newest_comment"
    if [[ "${unresolved:-0}" -gt 0 ]]; then
      log_threads
      log "ending the watch: the author owes a reply. Answer the comments above, resolve the threads, push, then restart the watcher."
      exit 3
    fi
  fi
  [[ -z "$seen_comment" || "${newest_comment:-0}" -gt "$seen_comment" ]] && seen_comment="${newest_comment:-0}"

  # Owed by the author from the first sight: waiting out a stuck window on these only delayed the news.
  [[ "$is_draft" == true ]] && owe "draft; mark it ready: gh pr ready $PR_NUM -R $REPO"
  if [[ "$mss" == DIRTY ]]; then
    base=$(gh pr view "$PR" "${R[@]}" --json baseRefName -q .baseRefName 2>/dev/null)
    owe "merge conflict with ${base:-the base branch}; merge or rebase and push"
  fi
  if [[ $polled -eq 0 && "${unresolved:-0}" -gt 0 ]]; then
    owe "${unresolved} unresolved review thread(s) already open, newest by ${thread_author:--} on ${thread_path:--}; fix or answer each, resolve the threads, push, then restart the watcher"
  fi
  polled=1

  if mergeable_now; then
    ready_step
    command sleep "$INTERVAL"
    continue
  fi
  # A push or a new review round takes it out of ready, so the next green is announced again.
  was_ready=0

  # A red whose failed runs are being rerun waits for the rerun; an unreadable lookup keeps the last verdict on this red.
  rerun_wait=""
  if [[ -n "$ci_bad" ]]; then
    rerun_pending "$REPO" "$checks"
    case $? in
      0) rerun_wait=1 ;;
      2) [[ "$rerun_seen" == "$ci_bad@$sha" ]] && rerun_wait=1 ;;
      *) rerun_seen="" ;;
    esac
  fi
  if [[ -n "$rerun_wait" ]]; then
    if [[ "$rerun_seen" != "$ci_bad@$sha" ]]; then
      rerun_seen="$ci_bad@$sha"
      log "rerun pending on ${sha:0:10}: $ci_bad — a newer attempt is queued or running; still watching, its result decides"
    fi
  elif [[ -n "$bad" ]] && infra_failure; then
    heal "infrastructure failure (a job failed with no failed step)"
  elif [[ -n "$ci_bad" ]]; then
    # A failed step is the code's own failure: no rerun fixes it.
    ci_red_exit
  elif [[ -n "$cancelled_urls" ]]; then
    heal "cancelled by GitHub with no newer run on the head (a timeout or a manual cancel)"
  elif [[ $stuck -ge $STUCK_POLLS ]]; then
    stuck=0
    author_owes=0
    stuck_report
    # Nothing this watcher can do moves a PR that is waiting on its author, and the caller only ever learns a watch
    # ended — a background command notifies on exit, never on a new line of output.
    [[ "$author_owes" == "1" ]] && owe "$owed"
  fi

  command sleep "$INTERVAL"
done
