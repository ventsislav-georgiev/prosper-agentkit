#!/bin/bash
# A Deployment's readiness, image and pods, one line per transition.
#
# Usage: k8s-deploy-watch.sh <kube-context> <namespace> <deployment>
#
# Unreachable: silent until the recovery line. Not found: loud (exit 2 at arm time, a line mid-watch).
# Pods: sorted <pod>@<12 hex of the imageID>, which shows a restart onto a re-pushed mutable tag.
# K8S_DEPLOY_WATCH_INTERVAL overrides the poll interval in seconds (default 300).
# Settled (exit 0, one line): observedGeneration >= generation (the controller has seen the current spec), then
# ready == updated == replicas and every pod runs one imageID (none pending), or 0 replicas and no pods. A pod's
# imageID is that of the container named like spec containers[0], so an injected sidecar cannot stand in for the app.
# Exit 0 needs a rollout seen: a settle after a read that was not settled, or at a generation above the arm-time one.
# A settle with neither (armed before the apply, the old rollout still in place) exits 5 "already settled at arm".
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

# Arm-time check: refuse a watch that cannot report. The generation it reads is the arm-time one.
armed=$(probe -o jsonpath='{.metadata.generation}')
rc=$?
# Only a whole number reaches the arithmetic below; anything else (or no read) means no arm-time generation.
arm_gen=""
[[ "$armed" =~ ^[0-9]+$ ]] && arm_gen="$armed"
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
unsettled=0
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
    if [[ -n "$selector" ]] && raw=$(kubectl --context "$CTX" -n "$NS" get pods -l "$selector" \
        --request-timeout=15s 2>/dev/null \
        -o jsonpath="{range .items[*]}{.metadata.name}@{.status.$status.imageID}{\"\\n\"}{end}"); then
      # imageID is <repo>@sha256:<64 hex>: keep 12 hex; empty after the @ is pending.
      pods=$(sed -E '/^$/d; s#@.*sha256:([0-9a-f]{12})[0-9a-f]*$#@\1#; s#@$#@pending#' <<<"$raw" \
        | sort | paste -sd, -)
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
    ids=$(tr , '\n' <<<"$pods" | sed 's#.*@##' | sort -u)
    how=""
    if [[ $observed -eq 1 && "${ready#*/}" == 0 ]]; then
      # Scaled to zero: settled once no pods are left (terminating ones still list).
      [[ "$pods" == none ]] && how="scaled to zero with no pods"
    elif [[ $observed -eq 1 && -n "$pods" && "$pods" != none && "$ids" != *$'\n'* && "$ids" != pending \
        && "${ready%/*}" == "${ready#*/}" && "${updated:-0}" == "${ready#*/}" ]]; then
      # Settled: ready == updated == replicas, and the pods share one imageID with none pending.
      how="every pod on @$ids"
    fi
    if [[ -n "$how" ]]; then
      # A settle counts only after a rollout was seen: a read that was not settled, or a generation above the
      # arm-time one (a rollout can begin and finish between two polls). Otherwise it is the state at arm time: armed
      # before the apply, this is the previous rollout.
      newer=0
      [[ -n "$arm_gen" ]] && (( gen > arm_gen )) && newer=1
      if [[ $unsettled -eq 1 || $newer -eq 1 ]]; then
        echo "$(date -u +%H:%M:%SZ) $NS/$DEPLOY settled: $line, $how — watch done"
        exit 0
      fi
      echo "$(date -u +%H:%M:%SZ) already settled at arm: $NS/$DEPLOY $line, generation $gen, $how; no rollout seen." \
        "If that is the new image the deploy is done; otherwise re-arm after the apply"
      exit 5
    fi
    # Not settled. A read whose pods could not be listed proves nothing, so it does not count.
    [[ -n "$pods" ]] && unsettled=1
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
