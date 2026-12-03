#!/usr/bin/env bash
#
# Take a recovery point and (optionally) a full backup on every CNPG cluster.
#
# For each cluster:
#   1. record a precise point in time we can restore to (timestamp + position in
#      the write-ahead log, the sequential log PostgreSQL appends before writing
#      data files)
#   2. ask PostgreSQL to close the current log segment so it gets uploaded to B2
#   3. wait until pg_stat_archiver reports a segment archived after that point
#   4. unless --no-base-backup: create a full backup (barman plugin) and wait
#
# Usage: ./cnpg-backup-all.sh [--dry-run] [--no-base-backup] [--no-wal-flush] [--yes] [--timeout MIN]
#
set -euo pipefail

DRY=0
NO_BASE=0
NO_FLUSH=0
ASSUME_YES=0
TIMEOUT_MIN=20

usage() {
  cat <<'EOF'
Options:
  -n, --dry-run         show the plan, change nothing
      --no-base-backup  record the recovery point only (fast, no full backup)
      --no-wal-flush    don't force a log segment switch, just report archive state
  -y, --yes             skip the confirmation prompt
  -t, --timeout MIN     timeout per cluster for the full backup (default 20)
  -h, --help            this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY=1 ;;
    --no-base-backup) NO_BASE=1 ;;
    --no-wal-flush) NO_FLUSH=1 ;;
    -y|--yes) ASSUME_YES=1 ;;
    -t|--timeout) TIMEOUT_MIN="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }

psql_exec() {
  local ns="$1" pod="$2" db="$3" sql="$4"
  kubectl -n "$ns" exec "$pod" -c postgres -- \
    psql -X -U postgres -d "$db" -tAc "$sql" 2>/dev/null | tr -d '\r'
}

mapfile -t CLUSTERS < <(kubectl get cluster.postgresql.cnpg.io -A \
  -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | sort)

TOTAL=${#CLUSTERS[@]}
[ "$TOTAL" -eq 0 ] && { echo "No CNPG cluster found."; exit 0; }

echo "Clusters: $TOTAL | full backup: $([ "$NO_BASE" -eq 1 ] && echo no || echo yes) | wal flush: $([ "$NO_FLUSH" -eq 1 ] && echo no || echo yes)"
if [ "$DRY" -eq 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
  read -r -p "Proceed? [y/N] " ans
  case "$ans" in [yY]) ;; *) echo "cancelled"; exit 0 ;; esac
fi

OK=(); FAIL=()

for item in "${CLUSTERS[@]}"; do
  ns="${item%%/*}"; cluster="${item##*/}"
  echo
  echo "=== $ns/$cluster"

  primary="$(kubectl -n "$ns" get cluster "$cluster" -o jsonpath='{.status.currentPrimary}' 2>/dev/null || true)"
  plugin="$(kubectl -n "$ns" get cluster "$cluster" -o jsonpath='{.spec.plugins[0].name}' 2>/dev/null || true)"
  if [ -z "$primary" ]; then
    echo "  ! no primary instance"; FAIL+=("$item: no primary"); continue
  fi
  echo "  primary: $primary"

  if [ "$DRY" -eq 1 ]; then
    echo "  [dry-run] record recovery point$([ "$NO_FLUSH" -eq 0 ] && echo ' + flush log segment') + check archive"
    [ "$NO_BASE" -eq 0 ] && [ -n "$plugin" ] && echo "  [dry-run] create full backup (plugin $plugin)"
    continue
  fi

  # 1. recovery point
  # pg_create_restore_point WRITES a log record. Without it an idle database
  # produces no new segment, pg_switch_wal is a no-op and nothing new ever
  # reaches the archive - the wait below would then time out for ever.
  rp="freeze-$(date -u +%Y%m%dT%H%M%SZ)"
  before="$(psql_exec "$ns" "$primary" postgres "select now()::timestamptz(0)")"
  pos="$(psql_exec "$ns" "$primary" postgres "select pg_create_restore_point('$rp')")"
  echo "  restore point: $rp at $before (log position $pos)"

  # 2. flush the current log segment
  if [ "$NO_FLUSH" -eq 0 ]; then
    echo "  closing current log segment..."
    psql_exec "$ns" "$primary" postgres "select pg_switch_wal()" >/dev/null || true
  fi

  # 3. wait for an archive that covers the recovery point
  archived=0
  started=$(date +%s)
  deadline=$(( started + 180 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    line="$(psql_exec "$ns" "$primary" postgres \
      "select (coalesce(last_archived_time,'epoch'::timestamptz) >= '$before'::timestamptz)::text || '|' || coalesce(to_char(last_archived_time,'HH24:MI:SS'),'never') || '|' || failed_count from pg_stat_archiver")"
    flag="${line%%|*}"; rest="${line#*|}"; last_time="${rest%%|*}"; fails="${rest#*|}"
    if [ "$flag" = "true" ]; then
      archived=1
      echo "  archive ok: last segment $last_time, failures since start: $fails"
      break
    fi
    echo "  waiting for archive... $(( $(date +%s) - started ))s (last $last_time, failures $fails)"
    sleep 5
  done
  if [ "$archived" -eq 0 ]; then
    echo "  ! no archived segment covering the recovery point after 180s"
    FAIL+=("$item: archive not confirmed")
    continue
  fi

  # 4. full backup
  if [ "$NO_BASE" -eq 0 ]; then
    if [ -z "$plugin" ]; then
      echo "  ! no barman plugin on this cluster, skipping full backup"
    else
      bname="manual-$(date -u +%Y%m%d-%H%M%S)"
      kubectl apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${bname}
  namespace: ${ns}
spec:
  cluster:
    name: ${cluster}
  method: plugin
  pluginConfiguration:
    name: ${plugin}
  target: primary
EOF
      echo "  full backup requested: $bname"
      phase=""; last_phase=""
      deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
      while [ "$(date +%s)" -lt "$deadline" ]; do
        phase="$(kubectl -n "$ns" get backup.postgresql.cnpg.io "$bname" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        if [ "$phase" != "$last_phase" ]; then
          echo "  backup phase: ${phase:-pending}"
          last_phase="$phase"
        fi
        case "$phase" in completed|failed) break ;; *) sleep 10 ;; esac
      done
      if [ "$phase" = "completed" ]; then
        echo "  full backup: completed"
      else
        echo "  ! full backup: ${phase:-unknown} (is the CNPG operator running?)"
        FAIL+=("$item: backup $bname ${phase:-unknown}")
        continue
      fi
    fi
  fi

  OK+=("$item @ $before")
done

echo
echo "=== Result"
echo "  ok     : ${#OK[@]}"
[ "${#OK[@]}" -gt 0 ] && printf '    %s\n' "${OK[@]}"
if [ "${#FAIL[@]}" -gt 0 ]; then
  echo "  failed : ${#FAIL[@]}"
  printf '    %s\n' "${FAIL[@]}"
  exit 1
fi
echo "  record the timestamps above: they are your restore targets."
