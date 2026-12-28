#!/usr/bin/env bash
#
# Contrôle manuel des tâches Butler de Plex (VAD, BIF, loudness, etc.).
# Sans argument : affiche les activités en cours.
#
set -euo pipefail

PLEX_URL="${PLEX_URL:-http://192.168.0.232:32400}"
PLEX_URL="${PLEX_URL%/}"
PLEX_TOKEN="${PLEX_TOKEN:-}"

# Alias courts -> noms exacts des tâches Plex Butler (GET /butler)
declare -A TASKS=(
  [updates]="AutomaticUpdates"
  [backup]="BackupDatabase"
  [cleanlogs]="ButlerTaskCleanSupplementalLogFiles"
  [ads]="ButlerTaskGenerateAdMarkers"
  [credits]="ButlerTaskGenerateCreditsMarkers"
  [intro]="ButlerTaskGenerateIntroMarkers"
  [vad]="ButlerTaskGenerateVoiceActivity"
  [bundles]="CleanOldBundles"
  [cache]="CleanOldCacheFiles"
  [temp]="CleanOldTempFiles"
  [deep]="DeepMediaAnalysis"
  [blobs]="GarbageCollectBlobs"
  [gcmedia]="GarbageCollectLibraryMedia"
  [chapters]="GenerateChapterThumbs"
  [bif]="GenerateMediaIndexFiles"
  [loudness]="LoudnessAnalysis"
  [music]="MusicAnalysis"
  [optimize]="OptimizeDatabase"
  [assets]="ProcessAssets"
  [epg]="RefreshEpgGuides"
  [libs]="RefreshLibraries"
  [local]="RefreshLocalMedia"
  [meta]="RefreshPeriodicMetadata"
  [upgrade]="UpgradeMediaAnalysis"
)

# Reverse map: nom exact -> alias court
declare -A ALIASES=()
for _alias in "${!TASKS[@]}"; do
  ALIASES["${TASKS[$_alias]}"]="$_alias"
done
unset _alias

usage() {
  cat <<'EOF'
Contrôle manuel des tâches Butler de Plex.

Usage:
  scripts/plex_butler.sh [commande]

Sans commande (ou 'status') : affiche les tâches Plex actuellement en cours.

Commandes:
  tasks                  Liste les tâches Butler (commande, état, intervalle, aléatoire)
  progress               Avancement VAD, BIF, Loudness et Crédits (total, films, TV)
  all                    Démarre toutes les tâches Butler activées
  vad                    Analyse vocale / VAD (auto-sync des sous-titres)
  bif                    Miniatures vidéo (BIF)
  loudness               Analyse de loudness (normalisation audio)
  deep                   Analyse de débit étendue (DeepMediaAnalysis)
  upgrade                Mise à jour de l'analyse média
  chapters               Miniatures de chapitres
  intro                  Marqueurs d'intro
  credits                Marqueurs de générique
  ads                    Marqueurs de publicité
  local                  Rafraîchit les métadonnées locales
  libs                   Scan des bibliothèques
  meta                   Rafraîchit les métadonnées périodiques
  epg                    Rafraîchit les guides EPG
  backup                 Sauvegarde de la base
  optimize               Optimise la base
  bundles                Nettoie les anciens bundles
  cache                  Nettoie l'ancien cache
  cleanlogs              Nettoie les logs supplémentaires
  temp                   Nettoie les anciens fichiers temporaires
  blobs                  Garbage-collecte les blobs
  gcmedia                Garbage-collecte les médias de bibliothèque
  music                  Analyse musicale
  assets                 Traite les assets
  updates                Mises à jour automatiques (désactivé par défaut)
  run <task>             Démarre une tâche (alias ou nom exact, cf. 'tasks')
  stop <task>            Arrête une tâche (alias ou nom exact)
  stop-all               Arrête toutes les tâches Butler

Options:
  -h, --help             Affiche cette aide

Variables d'environnement:
  PLEX_URL               URL Plex (défaut: http://192.168.0.232:32400)
  PLEX_TOKEN             Token Plex (sinon récupéré depuis le pod 'plex')

Notes:
  - 'vad' et 'credits' sont planifiés aléatoirement dans la fenêtre de
    maintenance. Un POST hors fenêtre démarre immédiatement ; dans la
    fenêtre, Plex peut les replanifier à une heure aléatoire.
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "Commande requise introuvable: $1" >&2; exit 1; }
}

get_token() {
  if [[ -n "$PLEX_TOKEN" ]]; then
    printf '%s' "$PLEX_TOKEN"
    return 0
  fi
  require_cmd kubectl
  local t
  t=$(kubectl -n plex exec deploy/plex -- sh -c \
    "grep -o 'PlexOnlineToken=\"[^\"]*\"' '/config/Library/Application Support/Plex Media Server/Preferences.xml' | sed 's/.*=\"//;s/\"//'" 2>/dev/null || true)
  if [[ -z "$t" ]]; then
    echo "Impossible de récupérer le token Plex depuis le pod 'plex'." >&2
    echo "Définis PLEX_TOKEN ou vérifie que le pod Plex tourne." >&2
    exit 1
  fi
  printf '%s' "$t"
}

api_get() {
  local path="$1"
  curl -fsS -H "X-Plex-Token: $TOKEN" "$PLEX_URL$path"
}

api_get_json() {
  local path="$1"
  curl -fsS -H "X-Plex-Token: $TOKEN" -H 'Accept: application/json' "$PLEX_URL$path"
}

api_request() {
  local method="$1" path="$2" code
  code=$(curl -sS -o /dev/null -w '%{http_code}' -X "$method" \
    -H "X-Plex-Token: $TOKEN" "$PLEX_URL$path" 2>/dev/null || true)
  [[ -n "$code" ]] || code="000"
  if [[ "$code" =~ ^20[02]$ ]]; then
    return 0
  fi
  echo "Échec ($method $path): HTTP $code (Plex joignable sur $PLEX_URL ?)" >&2
  return 1
}

resolve_task() {
  local name="$1"
  if [[ -n "${TASKS[$name]+x}" ]]; then
    printf '%s' "${TASKS[$name]}"
  else
    printf '%s' "$name"
  fi
}

show_status() {
  local json
  require_cmd python3
  json=$(api_get_json "/activities") || { echo "Impossible de contacter Plex sur $PLEX_URL." >&2; exit 1; }
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception as e:
    print("Réponse Plex invalide: %s" % e, file=sys.stderr); sys.exit(1)
acts = (d.get("MediaContainer") or {}).get("Activity") or []
if not acts:
    print("Aucune tâche en cours.")
    sys.exit(0)
print("Tâches en cours :")
for a in acts:
    typ = a.get("type", "?")
    title = a.get("title", "")
    sub = a.get("subtitle", "")
    prog = a.get("progress", None)
    try:
        prog_i = int(prog)
    except Exception:
        prog_i = -1
    state = ("%d%%" % prog_i) if prog_i >= 0 else "en cours"
    line = "  %s | %s" % (typ, title)
    if sub:
        line += " — %s" % sub
    line += " [%s]" % state
    print(line)
'
}

show_tasks() {
  local xml tsvent
  require_cmd python3
  xml=$(api_get "/butler") || { echo "Impossible de contacter Plex sur $PLEX_URL." >&2; exit 1; }
  tsvent=$(mktemp)
  if ! printf '%s' "$xml" | python3 -c '
import sys, xml.etree.ElementTree as ET
try:
    root = ET.fromstring(sys.stdin.read())
except Exception as e:
    print("Réponse Plex invalide: %s" % e, file=sys.stderr); sys.exit(1)
for t in root.findall("ButlerTask"):
    name = t.get("name", "")
    enabled = "activée" if t.get("enabled") == "1" else "désactivée"
    interval = t.get("interval", "?")
    rnd = "oui" if t.get("scheduleRandomized") == "1" else "non"
    print("%s\t%s\t%s\t%s" % (name, enabled, interval, rnd))
' > "$tsvent"; then
    rm -f "$tsvent"
    exit 1
  fi
  if [[ ! -s "$tsvent" ]]; then
    echo "Aucune tâche Butler."
    rm -f "$tsvent"
    return 0
  fi
  printf '%-12s %-42s %-11s %-10s %s\n' "COMMANDE" "TÂCHE" "ÉTAT" "INTERVALLE" "ALÉATOIRE"
  while IFS=$'\t' read -r name enabled interval rnd; do
    local alias_name="${ALIASES[$name]:--}" interval_label
    case "$interval" in
      1) interval_label="1 jour" ;;
      *) interval_label="$interval jours" ;;
    esac
    printf '%-12s %-42s %-11s %-10s %s\n' "$alias_name" "$name" "$enabled" "$interval_label" "$rnd"
  done < "$tsvent"
  rm -f "$tsvent"
  echo
  echo "Intervalle en jours ; aléatoire = heure de départ tirée au sort dans la fenêtre de maintenance."
}

show_progress() {
  require_cmd kubectl
  if ! kubectl -n plex exec -i deploy/plex -- python3 - <<'PY'
import sqlite3, json
from collections import defaultdict
db = "/config/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"
con = sqlite3.connect("file:%s?mode=ro" % db, uri=True)
cur = con.cursor()
items = {}
q = """select mi.id, mi.library_section_id, mp.extra_data
       from media_items mi join media_parts mp on mp.media_item_id=mi.id
       where mi.deleted_at is null and mi.library_section_id in (1,2)"""
for mi_id, sec, extra in cur.execute(q):
    st = items.setdefault(mi_id, [sec, False, False, False, False])
    try:
        j = json.loads(extra or "{}")
    except Exception:
        continue
    if "mi:indexes" in j:
        st[1] = True
    if "pv:voiceActivityDetectionVersion" in j:
        st[2] = True
    if "pv:credits" in j:
        st[4] = True
for mid, extra in cur.execute("select media_item_id, extra_data from media_streams where stream_type_id=2"):
    if mid in items and "ln:loudnessAnalysisVersion" in (extra or ""):
        items[mid][3] = True
agg = defaultdict(lambda: [0, 0, 0, 0, 0])
for sec, bif, vad, loud, credits in items.values():
    a = agg[sec]
    a[0] += 1
    if bif:
        a[1] += 1
    if vad:
        a[2] += 1
    if loud:
        a[3] += 1
    if credits:
        a[4] += 1
def pct(n, d):
    return (100.0 * n / d) if d else 0.0
def fmt(n, d):
    return "%5d/%-5d (%5.1f%%)" % (n, d, pct(n, d))
names = {1: "Films", 2: "Séries TV"}
print("%-10s %-20s %-20s %-20s %-20s" % ("", "VAD", "BIF", "Loudness", "Crédits"))
for sec in (1, 2):
    t, b, v, l, cr = agg[sec]
    print("%-10s %-20s %-20s %-20s %-20s" % (names.get(sec, str(sec)), fmt(v, t), fmt(b, t), fmt(l, t), fmt(cr, t)))
total_t = total_b = total_v = total_l = total_c = 0
for sec in (1, 2):
    total_t += agg[sec][0]
    total_b += agg[sec][1]
    total_v += agg[sec][2]
    total_l += agg[sec][3]
    total_c += agg[sec][4]
print("%-10s %-20s %-20s %-20s %-20s" % ("Total", fmt(total_v, total_t), fmt(total_b, total_t), fmt(total_l, total_t), fmt(total_c, total_t)))
PY
  then
    echo "Impossible d'interroger la base Plex depuis le pod 'plex'." >&2
    exit 1
  fi
}

start_task() {
  local task="$1"
  [[ -n "$task" ]] || { echo "Nom de tâche requis." >&2; return 1; }
  if api_request POST "/butler/$task"; then
    echo "OK: $task"
  else
    return 1
  fi
}

start_all() {
  if api_request POST "/butler"; then
    echo "OK: toutes les tâches Butler activées"
  else
    return 1
  fi
}

stop_task() {
  local task="$1"
  [[ -n "$task" ]] || { echo "Nom de tâche requis." >&2; return 1; }
  if api_request DELETE "/butler/$task"; then
    echo "OK: arrêt de $task"
  else
    return 1
  fi
}

stop_all() {
  if api_request DELETE "/butler"; then
    echo "OK: arrêt de toutes les tâches Butler"
  else
    return 1
  fi
}

case "${1:-}" in
  -h|--help|help)
    usage
    exit 0
    ;;
  progress|stats)
    show_progress
    exit 0
    ;;
esac

require_cmd curl
TOKEN="$(get_token)"

case "${1:-}" in
  ""|status) show_status ;;
  tasks|list) show_tasks ;;
  all|run-all) start_all ;;
  run|start)
    [[ $# -ge 2 ]] || { echo "Usage: $0 run <task>" >&2; exit 2; }
    start_task "$(resolve_task "$2")"
    ;;
  stop)
    [[ $# -ge 2 ]] || { echo "Usage: $0 stop <task>" >&2; exit 2; }
    stop_task "$(resolve_task "$2")"
    ;;
  stop-all) stop_all ;;
  *)
    if [[ -n "${TASKS[$1]+x}" ]]; then
      start_task "${TASKS[$1]}"
    else
      echo "Commande inconnue: $1" >&2
      usage >&2
      exit 2
    fi
    ;;
esac
