#!/usr/bin/env bash
#
# Trigger an immediate VolSync backup cycle on every source PVC.
# Usage: ./volsync-backup-all.sh [--dry-run] [--yes] [--batch N] [--timeout MIN]
#
set -euo pipefail

BATCH=4
TIMEOUT_MIN=30
DRY=0
ASSUME_YES=0

usage() {
  cat <<'EOF'
Options:
  -n, --dry-run      show what would be triggered, change nothing
  -y, --yes          skip the confirmation prompt
  -b, --batch N      concurrent movers (default 4)
  -t, --timeout MIN  per-batch timeout in minutes (default 30)
  -h, --help         this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY=1 ;;
    -y|--yes) ASSUME_YES=1 ;;
    -b|--batch) BATCH="${2:?}"; shift ;;
    -t|--timeout) TIMEOUT_MIN="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }

list_sources() {
  kubectl get pvc -A -o json | python3 -c '
import json, sys
for item in json.load(sys.stdin)["items"]:
    ann = item["metadata"].get("annotations", {}) or {}
    if ann.get("volsync.backube/use-copy-trigger") != "true":
        continue
    print(item["metadata"]["namespace"] + "/" + item["metadata"]["name"])
' | sort
}

pvc_ann() {
  local ns="$1" name="$2" key="$3"
  kubectl -n "$ns" get pvc "$name" \
    -o jsonpath="{.metadata.annotations.volsync\.backube/$key}" 2>/dev/null || true
}

# DiskPressure blocks volume attach; the movers would hang silently.
if [ "$(kubectl get node -o jsonpath='{range .items[*].status.conditions[?(@.type=="DiskPressure")]}{.status}{end}')" = "True" ]; then
  echo "WARNING: node reports DiskPressure, volume attaches will fail." >&2
  if [ "$DRY" -eq 0 ]; then
    echo "Free space first (or restart the kubelet service if it is stale)." >&2
    exit 1
  fi
fi

mapfile -t ALL_SOURCES < <(list_sources)

# keep only PVCs that still have a ReplicationSource (a deleted RS leaves the PVC behind)
SOURCES=()
for item in "${ALL_SOURCES[@]}"; do
  ns="${item%%/*}"; name="${item##*/}"
  rs="$(kubectl -n "$ns" get replicationsource \
    -o jsonpath="{range .items[*]}{.metadata.name} {.spec.sourcePVC}{\"\\n\"}{end}" \
    2>/dev/null | awk -v p="$name" '$2==p{print $1; exit}')"
  if [ -z "$rs" ]; then
    echo "skip $item (no ReplicationSource)"
    continue
  fi
  SOURCES+=("$item")
done

TOTAL=${#SOURCES[@]}
[ "$TOTAL" -eq 0 ] && { echo "No PVC with use-copy-trigger=true."; exit 0; }

ID="manual-$(date -u +%Y%m%dT%H%M%SZ)"
echo "Sources: $TOTAL | trigger id: $ID | batch: $BATCH | timeout: ${TIMEOUT_MIN}m"

if [ "$DRY" -eq 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
  read -r -p "Start a backup cycle now? Applications may keep running. [y/N] " ans
  case "$ans" in [yY]) ;; *) echo "cancelled"; exit 0 ;; esac
fi

declare -A RS_NAME=() PREV_SYNC=()
OK=(); FAIL=()
i=0
while [ "$i" -lt "$TOTAL" ]; do
  BATCH_ITEMS=("${SOURCES[@]:$i:$BATCH}")

  for item in "${BATCH_ITEMS[@]}"; do
    ns="${item%%/*}"; name="${item##*/}"
    cur="$(pvc_ann "$ns" "$name" latest-copy-status)"
    if [ "$cur" = "InProgress" ]; then
      echo "  waiting: $ns/$name already syncing"
      continue
    fi
    if [ "$DRY" -eq 1 ]; then
      echo "  [dry-run] would trigger $ns/$name (status: ${cur:-none})"
      continue
    fi
    # remember the previous sync time: the PVC annotation alone can still show
    # the previous run as Completed, which makes a naive wait return too early.
    rs="$(kubectl -n "$ns" get replicationsource \
      -o jsonpath="{range .items[*]}{.metadata.name} {.spec.sourcePVC}{\"\\n\"}{end}" \
      2>/dev/null | awk -v p="$name" '$2==p{print $1; exit}')"
    RS_NAME["$ns/$name"]="$rs"
    PREV_SYNC["$ns/$name"]="$(kubectl -n "$ns" get replicationsource "$rs" \
      -o jsonpath='{.status.lastSyncTime}' 2>/dev/null || true)"
    kubectl -n "$ns" annotate pvc "$name" \
      volsync.backube/copy-trigger="$ID-$name" --overwrite >/dev/null \
      && echo "  -> $ns/$name"
  done

  [ "$DRY" -eq 1 ] && { i=$((i + BATCH)); continue; }

  # latest-copy-trigger is written when the sync STARTS, so wait for
  # latest-copy-status=Completed as well.
  deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    pending=0
    for item in "${BATCH_ITEMS[@]}"; do
      ns="${item%%/*}"; name="${item##*/}"
      st="$(pvc_ann "$ns" "$name" latest-copy-status)"
      tr="$(pvc_ann "$ns" "$name" latest-copy-trigger)"
      cur_sync="$(kubectl -n "$ns" get replicationsource "${RS_NAME[$ns/$name]}" \
        -o jsonpath='{.status.lastSyncTime}' 2>/dev/null || true)"
      { [ "$st" = "Completed" ] && [ "$tr" = "$ID-$name" ] && [ "$cur_sync" != "${PREV_SYNC[$ns/$name]}" ]; } \
        || pending=$((pending + 1))
    done
    [ "$pending" -eq 0 ] && break
    sleep 15
  done

  for item in "${BATCH_ITEMS[@]}"; do
    ns="${item%%/*}"; name="${item##*/}"
    st="$(pvc_ann "$ns" "$name" latest-copy-status)"
    tr="$(pvc_ann "$ns" "$name" latest-copy-trigger)"
    res="$(kubectl -n "$ns" get replicationsource \
      -o jsonpath="{range .items[*]}{.metadata.name} {.spec.sourcePVC} {.status.latestMoverStatus.result}{\"\n\"}{end}" \
      2>/dev/null | awk -v p="$name" '$2==p{print $3; exit}')"
    if [ "$st" = "Completed" ] && [ "$tr" = "$ID-$name" ] && [ "$res" = "Successful" ]; then
      OK+=("$item")
    else
      FAIL+=("$item (status=${st:-?} result=${res:-?})")
    fi
  done
  echo "  batch $(( i / BATCH + 1 )) done ($(date -u +%H:%M:%SZ))"
  i=$((i + BATCH))
done

echo
echo "=== Result"
echo "  ok     : ${#OK[@]}"
if [ "${#FAIL[@]}" -gt 0 ]; then
  echo "  failed : ${#FAIL[@]}"
  printf '    %s\n' "${FAIL[@]}"
  echo "Inspect mover jobs: kubectl get jobs -A | grep volsync-src"
  exit 1
fi
echo "  all Completed/Successful"
