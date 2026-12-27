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
  scripts/plex_butler [commande]

Sans commande (ou 'status') : affiche les tâches Plex actuellement en cours.

Commandes:
  tasks                  Liste les tâches Butler (commande, état, intervalle, aléatoire)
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
