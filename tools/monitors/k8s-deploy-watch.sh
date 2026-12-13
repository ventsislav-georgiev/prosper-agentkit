#!/bin/bash
# A Deployment's readiness, image and pods, one line per transition.
#
# Usage: k8s-deploy-watch.sh <kube-context> <namespace> <deployment>
#
# Unreachable: silent until the recovery line. Not found: loud (exit 2 at arm time, a line mid-watch).
# Pods: sorted <pod>@<12 hex of the imageID>#<pod-template-hash>; the imageID shows a restart onto a re-pushed
# mutable tag, the hash which ReplicaSet the pod belongs to.
# K8S_DEPLOY_WATCH_INTERVAL overrides the poll interval in seconds (default 300).
# Settled: observedGeneration >= generation (the controller has seen the current spec), then ready == updated ==
# replicas and every pod runs one imageID (none pending) on one pod-template-hash, or 0 replicas and no pods. A pod's
# imageID is that of the container named like spec containers[0], so an injected sidecar cannot stand in for the app.
# A pod with no pod-template-hash label (a debug pod the selector matches) is shown but left out of the settle and arm
# checks, its imageID too. So is a finished pod, shown with a !Failed or !Succeeded marker: an evicted pod of an old
# ReplicaSet keeps its hash until pod GC.
# Exit 0 (one line) needs a rollout seen: the settled hash is not the one hash every pod carried at arm time (the
# first pods read that succeeded). A resize or a pod restart keeps the hash; a template change, `kubectl rollout
# restart` included, mints a new one. Any read with two or more hashes (a rollout in progress, at arm or later) is a
# rollout seen: the next one-hash settle exits 0, a rollback to the old hash included.
# Scaled to zero counts as seen when pods were running at arm. Otherwise (armed before the apply, the old rollout
# still in place) it exits 5 "already settled at arm", naming the hash.
# K8S_DEPLOY_WATCH_UNTIL: deadline in seconds of poll sleeps (default 14400, 4 h; 0 = off), outages included: exit 4.
# Exits 0 settled, 2 not found at arm time, 4 deadline, 5 already settled at arm, 64 usage.
set -uo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $(basename "$0") <kube-context> <namespace> <deployment>" >&2
  exit 64
fi

CTX="$1"
NS="$2"
DEPLOY="$3"
INTERVAL="${K8S_DEPLOY_WATCH_INTERVAL:-300}"
# A non-number would turn the watch into a tight kubectl loop.
if [[ ! "$INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  echo "K8S_DEPLOY_WATCH_INTERVAL must be a positive integer (seconds), got '$INTERVAL'" >&2
  exit 64
fi
UNTIL="${K8S_DEPLOY_WATCH_UNTIL:-14400}"
if [[ ! "$UNTIL" =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "K8S_DEPLOY_WATCH_UNTIL must be a whole number of seconds (0 = no deadline), got '$UNTIL'" >&2
  exit 64
fi

# --ignore-not-found tells gone (exit 0, empty) from unreachable (nonzero).
probe() {
  kubectl --context "$CTX" -n "$NS" get deploy "$DEPLOY" \
    --request-timeout=15s --ignore-not-found "$@" 2>/dev/null
}

# Arm-time check: refuse a watch that cannot report.
armed=$(probe -o name)
rc=$?
# The arm-time hashes come from the first pods read that succeeds, normally the first loop read, which runs with no
# sleep before it: "pending" until then. A failed read (unreachable at arm, a transient error) only defers it, and no
# settle is judged before it. Treating any settled hash as seen instead would let the old rollout, settled once the
# cluster answers, pass as the deploy done: the false exit 0 this check exists to stop.
arm="pending"
arm_hashes=""
arm_pods=""
# Set by any read with two or more hashes: a rollout seen.
rolled=0
if [[ $rc -ne 0 ]]; then
  # Not fatal: usually the VPN is not up yet.
  echo "$(date -u +%H:%M:%SZ) cannot reach $CTX yet — arming anyway; the first reachable read reports"
elif [[ -z "$armed" ]]; then
  echo "$(date -u +%H:%M:%SZ) FATAL: no deployment $NS/$DEPLOY in $CTX." >&2
  echo "         Nothing to watch, and a watcher armed on a name that does not exist is worse than" >&2
  echo "         none: it stays silent, and silence here means 'nothing changed'. Check the" >&2
  echo "         namespace and the name — kubectl --context $CTX -n $NS get deploy" >&2
  exit 2
fi

prev=""
blind=1
selector=""
pods_prev=""
used=0
while true; do
  line=$(probe -o jsonpath='{.status.readyReplicas}/{.status.replicas} {.status.updatedReplicas} {.metadata.generation} {.status.observedGeneration} {.spec.template.spec.containers[0].name} {.spec.template.spec.containers[0].image}')
  rc=$?
  pods=""
  updated=""
  gen=""
  obs=""
  cname=""
  if [[ -n "$line" ]]; then
    ready="${line%% *}"
    rest="${line#* }"
    updated="${rest%% *}"
    rest="${rest#* }"
    gen="${rest%% *}"
    rest="${rest#* }"
    obs="${rest%% *}"
    rest="${rest#* }"
    cname="${rest%% *}"
    image="${rest#* }"
    # Both fields are absent on a Deployment scaled to zero; the jsonpath renders "/".
    [[ "$ready" == /* ]] && ready="0$ready"
    [[ "$ready" == */ ]] && ready="${ready}0"
    # Image name plus 12 hex of the digest (or the tag): what tells one build from the next.
    image=$(sed -E 's#.*/##; s#@sha256:([0-9a-f]{12})[0-9a-f]*#@\1#' <<<"$image")
    line="$ready $image"
  fi
  if [[ $rc -ne 0 ]]; then
    blind=1
  elif [[ -z "$line" ]]; then
    # Deleted while being watched.
    if [[ "$prev" != "GONE" ]]; then
      echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY no longer exists in $CTX (was $prev)"
      prev="GONE"
      blind=0
    fi
  elif [[ $blind -eq 1 ]]; then
    echo "$(date -u +%H:%M:%SZ) cluster reachable again — $NS/$DEPLOY $line"
    blind=0
    prev="$line"
  elif [[ "$line" != "$prev" ]]; then
    echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY $prev -> $line"
    prev="$line"
  fi
  # Pods only after a read that found the Deployment.
  if [[ $rc -eq 0 && -n "$line" ]]; then
    if [[ -z "$selector" ]]; then
      # shellcheck disable=SC2016
      selector=$(probe -o go-template='{{range $k,$v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}')
      selector="${selector%,}"
    fi
    # The app container's status, by spec containers[0]'s name: containerStatuses[0] can be an injected sidecar, the
    # same image in old and new pods. Only a valid container name goes into the jsonpath; any other falls back to [0].
    status='containerStatuses[0]'
    [[ "$cname" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] && status="containerStatuses[?(@.name==\"$cname\")]"
    # <pod>@<imageID>#<pod-template-hash>!<phase>, one pod per line.
    each="{.metadata.name}@{.status.$status.imageID}#{.metadata.labels.pod-template-hash}!{.status.phase}{\"\\n\"}"
    if [[ -n "$selector" ]] && raw=$(kubectl --context "$CTX" -n "$NS" get pods -l "$selector" \
        --request-timeout=15s 2>/dev/null -o jsonpath="{range .items[*]}$each{end}"); then
      # imageID is <repo>@sha256:<64 hex>: keep 12 hex; empty between the @ and the # is pending. The phase stays
      # only as a !Failed or !Succeeded marker: a finished pod (evicted, or run to completion) that lingers until pod
      # GC.
      pods=$(sed -E '/^$/d; s|@.*sha256:([0-9a-f]{12})[0-9a-f]*#|@\1#|; s|@#|@pending#|' <<<"$raw" \
        | sed -E '/!(Failed|Succeeded)$/!s/![^!]*$//' | sort | paste -sd, -)
      [[ -z "$pods" ]] && pods="none"
      if [[ -z "$pods_prev" ]]; then
        echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY pods $pods"
        pods_prev="$pods"
      elif [[ "$pods" != "$pods_prev" ]]; then
        echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY pods $pods_prev -> $pods"
        pods_prev="$pods"
      fi
    fi
    # Observed: the controller has seen the current spec. Until then the status is the previous rollout's and can
    # look settled on the old image. A missing observedGeneration is not observed.
    observed=0
    # Whole numbers only reach the arithmetic; expanded, so an unguarded empty value is an error, not a silent 0.
    # shellcheck disable=SC2004
    [[ "$obs $gen" =~ ^[0-9]+\ [0-9]+$ ]] && (( $obs >= $gen )) && observed=1
    # The Deployment's own pods: those with a hash that have not finished. A pod with no hash (a debug pod the
    # selector matches) is ignored, its imageID too, and so is a Failed or Succeeded one: an old ReplicaSet's evicted
    # pod keeps its hash until pod GC, and counted it would hold the settle back or pass for a rollout at arm.
    # "none" when no own pod is left, empty when the pods read failed.
    own=""
    if [[ -n "$pods" ]]; then
      own=$(tr , '\n' <<<"$pods" | sed -E '/#$/d; /!(Failed|Succeeded)$/d' | paste -sd, -)
      [[ -z "$own" ]] && own="none"
    fi
    # Each pod is <pod>@<id>#<hash>; "none" has neither.
    ids=$(tr , '\n' <<<"$own" | sed -E 's/.*@//; s/#.*//' | sort -u)
    hashes=$(tr , '\n' <<<"$own" | sed -E 's/.*#//' | sort -u)
    # The first pods read that succeeded is the arm-time state, so no settle is judged without one.
    if [[ "$arm" == pending && -n "$own" ]]; then
      arm="set"
      arm_pods="$own"
      arm_hashes="$hashes"
    fi
    # Two or more hashes, at arm (armed right after the apply) or later: a rollout in progress. Its end, on any one
    # hash, a rollback to the old one included, is the rollout seen.
    [[ "$hashes" == *$'\n'* ]] && rolled=1
    how=""
    seen=0
    if [[ $observed -eq 1 && "${ready#*/}" == 0 ]]; then
      # Scaled to zero: settled once no pods are left (terminating ones still list). No hash: seen when pods ran at arm.
      if [[ "$own" == none ]]; then
        how="scaled to zero with no pods"
        [[ "$arm_pods" != none ]] && seen=1
      fi
    elif [[ $observed -eq 1 && -n "$own" && "$own" != none && "$ids" != *$'\n'* && "$ids" != pending \
        && "$hashes" != *$'\n'* && "${ready%/*}" == "${ready#*/}" && "${updated:-0}" == "${ready#*/}" ]]; then
      # Settled: ready == updated == replicas, and the pods share one imageID, none pending, on one hash.
      how="every pod on @$ids, hash $hashes"
      # Seen: a rollout in progress was read, or a hash no pod carried at arm. A resize or a restarted pod keeps the
      # old one.
      [[ $rolled -eq 1 || $'\n'"$arm_hashes"$'\n' != *$'\n'"$hashes"$'\n'* ]] && seen=1
    fi
    if [[ -n "$how" ]]; then
      if [[ $seen -eq 1 ]]; then
        echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY settled: $line, $how — watch done"
        exit 0
      fi
      echo "$(date -u +%H:%M:%SZ) already settled at arm: $NS/$DEPLOY $line, $how; no rollout seen, already so at" \
        "arm (pods: $arm_pods). If that is the new image the deploy is done; otherwise re-arm after the apply"
      exit 5
    fi
  fi
  # The deadline counts the sleeps, outages included.
  if [[ $UNTIL -gt 0 && $used -ge $UNTIL ]]; then
    echo "$(date -u +%H:%M:%SZ) deadline: $NS/$DEPLOY not settled after K8S_DEPLOY_WATCH_UNTIL=${UNTIL}s" \
      "(last: ${prev:-no read}); re-arm to keep watching, K8S_DEPLOY_WATCH_UNTIL=0 for no deadline"
    exit 4
  fi
  nap=$INTERVAL
  [[ $UNTIL -gt 0 && $((UNTIL - used)) -lt $nap ]] && nap=$((UNTIL - used))
  command sleep "$nap"
  used=$((used + nap))
done
