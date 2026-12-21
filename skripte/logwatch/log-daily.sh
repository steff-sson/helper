#!/bin/bash
# /opt/logwatch/log-analyse.sh
# Tägliche Log-Analyse: Docker-Container + journalctl + Backup-/Security-Collector
# Version 6 – normalisierte Muster (uniq auf Muster statt Rohzeile), JSON-Ausgabe (schema 1, siehe SCHEMA.md)
set -u

# ── Zeit & Pfade ───────────────────────────────────────────────────
DATE=$(date +%Y-%m-%d)
NOW_EPOCH=$(date +%s)
NOW_ISO=$(date --iso-8601=seconds)
HOST=$(hostname -s)
OUTPUT_DIR="${LOGWATCH_OUTPUT_DIR:-$HOME/logwatch}"
mkdir -p "$OUTPUT_DIR"
OUTPUT_FILE="$OUTPUT_DIR/${DATE}.txt"
JSON_FILE="$OUTPUT_DIR/${DATE}.json"
# gemeinsames 24-h-Fenster aller Collector (identisch zu "since" im JSON)
DOCKER_SINCE=$(date -d "@$((NOW_EPOCH - 86400))" --iso-8601=seconds)
SINCE_EPOCH=$(date -d "$DOCKER_SINCE" +%s)
SINCE_NGINX=$(date -d "$DOCKER_SINCE" +%Y%m%d%H%M%S)
CS_SINCE="$(( (NOW_EPOCH - SINCE_EPOCH + 3599) / 3600 ))h"

# ── Konstanten: Schwellwerte, Container, Pfade ─────────────────────
PAPERLESS_UNITS="paperless-backup.service paperless-backup-db.service"
PAPERLESS_MAX_AGE_H=26
BTRFS_UNITS="btrfs-scrub btrfs-balance"
BTRFS_MAX_AGE_H=840
BTRBK_UNITS="root daten video"
BTRBK_MAX_AGE_H=26
BTRBK_VIDEO_MAX_AGE_H=192
DB_DUMP_UNIT="db-dump.service"
DB_DUMP_DIR="$HOME/db-backups"
DB_DUMP_MAX_AGE_H=26
SYNCTHING_DEVICE_MAX_AGE_H=72
DUPLICATI_CONTAINER=duplicati
DUPLICATI_DB=/config/Duplicati-server.sqlite
DUPLICATI_FALLBACK_H=36
DUPLICATI_FACTOR=1.5
SYNCTHING_CONTAINER=syncthing
CROWDSEC_CONTAINER=crowdsec
AUTHELIA_CONTAINER=authelia
SWAG_LOG_DIR="$HOME/docker/admin/swag/log/nginx"
SSH_UNIT=sshd.service
COLLECTORS="containers container_health journal paperless db-dump btrbk duplicati btrfs syncthing crowdsec authelia swag ssh ports"
PATTERN_MAX=50            # JSON: Muster je Container
JOURNAL_PATTERN_MAX=100   # JSON: Muster journal
CONTAINER_SHOW=5          # Terminal/.txt: Top-N je Container
JOURNAL_SHOW=10           # Terminal/.txt: Top-N journal
SAMPLE_MAX=300            # max Zeichen je sample und pattern
CROWDSEC_TOP=5
SWAG_TOP_IPS=10
AUTHELIA_MAX=50

# ── Container-Gruppen ──────────────────────────────────────────────
CRITICAL="homeassistant vaultwarden authelia nextcloud nextcloud-redis wireguard crowdsec mariadb swag"
MEDIA="jellyfin sonarr radarr bazarr prowlarr nzbget recyclarr mediathekarr \
       qbittorrent gluetun gluetun-webui livestream-recorder tonuino-importer"
PAPERLESS="paperless paperless-db paperless-broker paperless-ai docker-tika-1 docker-gotenberg-1"
AI_VOICE="whisper wyoming-openai musicassistant"
INFRA="mosquitto zigbee2mqtt duplicati dockhand syncthing prometheus grafana"
APPS="mealie karakeep-web karakeep-chrome karakeep-meilisearch \
      calibre-web-automated heimdall yourls yourls_db \
      bentopdf languagetool esphome perlite perlite-fpm \
      mcp-vault nextcloud-mcp open-design"

ALL_CONTAINERS="$CRITICAL $MEDIA $PAPERLESS $AI_VOICE $INFRA $APPS"
read -r -a ALL_ARR <<< "$ALL_CONTAINERS"

# ── Noise-Filter ───────────────────────────────────────────────────
GLOBAL_NOISE="kex_exchange|preauth|blob data|Connection reset|\
Health check|recaptcha site key|Logging to.*mariadb-error"

PAPERLESS_NOISE="$GLOBAL_NOISE|\
filename format|double curly|No passphrase|sensitive fields|\
WARNINGS:|passphrase|plaintext|\
Access denied for user 'root'.*using password: NO|\
init-db-wait|init-start|init-folders|\
<bf>|<search>|Module.*loaded|RedisBloom|gc: ON"

MEDIA_NOISE="$GLOBAL_NOISE|\
Item not found|not found in database|Language not found|\
No results|Skipping|already exists|is not monitored|\
Using.*again after"

AI_NOISE="$GLOBAL_NOISE|\
Loaded model|inference|sample rate|chunk|silence|wake word|\
will be retried|\
Error fetching metadata|Failed to connect to service.*retrying|Failed to determine cast type"

INFRA_NOISE="$GLOBAL_NOISE|\
reconnect|keepalive|retain|subscribe|heartbeat|\
certificate|renewal|TLS handshake|\
MQTT failed to connect|ECONNREFUSED|\
Jobs completed"

APPS_NOISE="$GLOBAL_NOISE|\
404|favicon|robots.txt|static|OPTIONS|HEAD request|\
rate limit|timeout waiting|\
dark_error|light_error|\
dbus|system_bus_socket|\
xdg-desktop|bash completions|\
log_error ="

ERR_RE='error|fatal|critical|exception|failed|crash|panic|refused|denied|killed|oom'

# ── Farben (nur im Terminal, nicht in Datei) ───────────────────────
if [ -t 1 ]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' NC=''
fi

# ── Arbeitsverzeichnis (Temp unter ~/tmp, wird beim Exit entfernt) ─
mkdir -p "$HOME/tmp"
WORK=$(mktemp -d "$HOME/tmp/logwatch-run.XXXXXX") || { echo "mktemp fehlgeschlagen" >&2; exit 1; }
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/containers"
: > "$WORK/collector_errors"

# ── Normalisierung (awk, gawk) ─────────────────────────────────────
# Eingabe je Zeile: P1<TAB>P2<TAB>Rohnachricht<TAB>TS (ISO-8601 mit Offset, leer wenn unbekannt)
#                   (keine Tabs in Rohnachricht)
# Ausgabe je Muster: count<TAB>P1<TAB>P2<TAB>pattern<TAB>sample<TAB>last_seen (ISO lokal, leer wenn unbekannt)
# shellcheck disable=SC2016  # awk-Programm, bewusst single-quoted
NORM_AWK='
# ISO-8601 -> Epoch (reine Arithmetik, Offset berücksichtigt); 0 wenn nicht parsbar
function ts2ep(s,   y, mo, d, H, M, S, rest, off, sg, era, yoe, doy, doe) {
  if (s !~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}/) return 0
  y = substr(s, 1, 4) + 0; mo = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
  H = substr(s, 12, 2) + 0; M = substr(s, 15, 2) + 0; S = substr(s, 18, 2) + 0
  rest = substr(s, 20); sub(/^\.[0-9]+/, "", rest)
  off = 0
  if (rest ~ /^[-+][0-9]{2}:?[0-9]{2}$/) {
    sg = (substr(rest, 1, 1) == "-") ? -1 : 1
    off = sg * (substr(rest, 2, 2) * 3600 + substr(rest, length(rest) - 1, 2) * 60)
  }
  if (mo <= 2) y--
  era = int(y / 400); yoe = y - era * 400
  doy = int((153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5) + d - 1
  doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + H * 3600 + M * 60 + S - off
}
# Epoch -> ISO-8601 lokal mit Offset (Format wie generated_at)
function iso_local(e,   s) {
  s = strftime("%Y-%m-%dT%H:%M:%S%z", e)
  return substr(s, 1, length(s) - 2) ":" substr(s, length(s) - 1)
}
function norm(s) {
  gsub(/[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9:.,]+(Z|[-+][0-9]{2}:?[0-9]{2})?/, "<ts>", s)
  gsub(/(Mon|Tue|Wed|Thu|Fri|Sat|Sun), /, "<wd>, ", s)   # HTTP-Datum: Wochentag sonst = neues Muster pro Tag
  gsub(/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/, "<uuid>", s)
  gsub(/([0-9]{1,3}\.){3}[0-9]{1,3}/, "<ip>", s)
  gsub(/[0-9A-Fa-f:]*::[0-9A-Fa-f:]*/, "<ip>", s)
  gsub(/[0-9A-Fa-f]{8,}/, "<hex>", s)
  gsub(/[0-9]+/, "<n>", s)
  return s
}
BEGIN { FS = "\t" }
{
  msg = $3
  key = $1 "\t" $2 "\t" substr(norm(msg), 1, smax)   # gekürzt vor uniq: lange Muster mit gleichem Präfix zählen zusammen
  cnt[key]++
  if (!(key in smp)) smp[key] = substr(msg, 1, smax)
  e = ts2ep($4)
  if (e > last[key]) last[key] = e                   # max. Zeitstempel je Muster
}
END {
  for (k in cnt) printf "%d\t%s\t%s\t%s\n", cnt[k], k, smp[k], (last[k] > 0 ? iso_local(last[k]) : "")
}
'

# ── Hilfsfunktionen ────────────────────────────────────────────────
# Zeilen aus Musterdatei (count|P1|P2|pattern|sample) anzeigen: show_rows DATEI N
show_rows() {
  head -n "$2" "$1" | awk -F'\t' '{ printf "%6d %s\n", $1, $5 }'
}

# status_json NAME STATUS [FEHLER]
status_json() {
  jq -cn --arg s "$2" --arg e "${3:-}" \
    '{status: $s, error: (if $e == "" then null else $e end)}' > "$WORK/$1.status"
}

# Collector-Lauf: Funktion liefert JSON-Daten auf stdout; Fehler -> Default + status error
run_collector() {
  local name=$1 default=$2 fn=$3 data reason
  if data=$("$fn" 2>"$WORK/$name.err") && jq -e . >/dev/null 2>&1 <<< "$data"; then
    printf '%s\n' "$data" > "$WORK/$name.data"
    status_json "$name" ok
  else
    reason=$(head -n 1 "$WORK/$name.err" 2>/dev/null | head -c 200)
    [ -z "$reason" ] && reason="Ausgabe leer oder ungültig"
    printf '%s\n' "$default" > "$WORK/$name.data"
    status_json "$name" error "$reason"
    echo "$name: $reason" >> "$WORK/collector_errors"
  fi
}

# sd_get PROPS KEY -> Wert aus "systemctl show"-Ausgabe
sd_get() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

# sd_epoch "Mon 2026-12-14 06:30:28 CET" -> epoch (leer bei leer/unparsbar)
sd_epoch() { [ -n "$1" ] && date -d "$1" +%s 2>/dev/null; }

# journal_end UNIT [--user] -> "EPOCH<TAB>RESULT" des letzten Abschlusses aus dem Journal (leer, wenn keiner)
# Erfolg: "Finished …" (39f5…) bzw. "Deactivated successfully" (7ad2…); Fehler: "Failed with result" (d9b3…).
# Neuester Fehler gewinnt, wenn er nicht älter als der letzte Erfolg ist.
journal_end() {
  local sel=(-u "$1") ok bad
  [ "${2:-}" = --user ] && sel=(--user-unit "$1")
  ok=$(journalctl "${sel[@]}" MESSAGE_ID=39f53479d3a045ac8e11786248231fbf MESSAGE_ID=7ad2d189f7e94e70a38c781354912448 \
    -r -n 1 -o json --no-pager 2>/dev/null | jq -r '.__REALTIME_TIMESTAMP // empty')
  bad=$(journalctl "${sel[@]}" MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c \
    -r -n 1 -o json --no-pager 2>/dev/null | jq -r '.__REALTIME_TIMESTAMP // empty')
  if [ -n "$bad" ] && { [ -z "$ok" ] || [ "$bad" -ge "$ok" ]; }; then
    printf '%s\tfailed\n' "$((bad / 1000000))"
  elif [ -n "$ok" ]; then
    printf '%s\tsuccess\n' "$((ok / 1000000))"
  fi
  return 0
}

# journal_start UNIT END_EPOCH [--user] -> Epoch des letzten "Starting"-Eintrags vor END_EPOCH (leer, wenn keiner)
journal_start() {
  local sel=(-u "$1") ts
  [ "${3:-}" = --user ] && sel=(--user-unit "$1")
  ts=$(journalctl "${sel[@]}" MESSAGE_ID=7d4958e842da4a758f6c1cdc7b36dcc5 --until "@$2" \
    -r -n 1 -o json --no-pager 2>/dev/null | jq -r '.__REALTIME_TIMESTAMP // empty')
  [ -n "$ts" ] && echo "$((ts / 1000000))"
  return 0
}

# unit_end PROPS UNIT [--user] -> setzt END_EPOCH (leer = unbekannt), END_RESULT, END_EXIT, END_SRC
# systemd-Zeitstempel (ExecMainExitTimestamp) ist leer, wenn die Unit seit dem Boot nicht gelaufen ist
# (Result meldet dann nur den Default "success") -> Fallback auf den letzten Abschluss im Journal.
unit_end() {
  local jl
  END_RESULT=$(sd_get "$1" Result)
  END_EXIT=$(sd_get "$1" ExecMainStatus)
  END_EPOCH=$(sd_epoch "$(sd_get "$1" ExecMainExitTimestamp)")
  END_SRC=systemd
  if [ -z "$END_EPOCH" ]; then
    jl=$(journal_end "$2" "${3:-}")
    if [ -n "$jl" ]; then
      IFS=$'\t' read -r END_EPOCH END_RESULT <<< "$jl"
      END_EXIT=n/a
      END_SRC=journal
    fi
  fi
  return 0
}

# timer_last UNIT [--user] -> Epoch des letzten Triggers von UNIT.timer (leer, wenn keiner)
timer_last() {
  local sel=()
  [ "${2:-}" = --user ] && sel=(--user)
  sd_epoch "$(systemctl "${sel[@]}" show "${1%.service}.timer" -p LastTriggerUSec --value 2>/dev/null)"
  return 0
}

# timer_fallback UNIT [--user] -> nur wenn noch kein Abschluss bekannt: END_EPOCH aus Timer-Trigger,
# END_RESULT=unknown (Trigger ist kein Ergebnis; systemd-Default Result=success wäre kein Nachweis)
timer_fallback() {
  [ -n "$END_EPOCH" ] && return 0
  END_EPOCH=$(timer_last "$@")
  if [ -n "$END_EPOCH" ]; then
    END_RESULT=unknown
    END_EXIT=n/a
    END_SRC=timer
  fi
  return 0
}

# end_note -> Hinweis für detail, wenn der Abschluss nicht aus systemd-Zeitstempeln stammt
end_note() {
  case $END_SRC in
    journal) printf ' (aus Journal)' ;;
    timer) printf ' (nur Timer-Trigger, kein Ergebnis)' ;;
  esac
  return 0
}

# scope_args UNIT -> setzt SCOPE_ARGS=(--user), wenn UNIT als User-Unit geladen ist, sonst leer (System)
scope_args() {
  SCOPE_ARGS=()
  [ "$(systemctl --user show "$1" -p LoadState --value 2>/dev/null)" = loaded ] && SCOPE_ARGS=(--user)
  return 0
}

# age_h_of EPOCH -> Alter in Stunden (1 Nachkommastelle)
age_h_of() { awk -v n="$NOW_EPOCH" -v e="$1" 'BEGIN { x = (n - e) / 3600; if (x < 0) x = 0; printf "%.1f", x }'; }

# age_status AGE_H THRESHOLD_H -> ok|stale|unknown
age_status() {
  if [ -z "$1" ]; then
    echo unknown
  elif awk -v a="$1" -v t="$2" 'BEGIN { exit !(a > t) }'; then
    echo stale
  else
    echo ok
  fi
}

# svc_status RESULT AGE_H THRESHOLD_H -> ok|stale|failed|unknown
svc_status() {
  if [ -z "$2" ] || [ "$1" = unknown ]; then
    echo unknown
  elif [ "$1" != success ]; then
    echo failed
  else
    age_status "$2" "$3"
  fi
}

# backup_entry SOURCE STATUS LAST_RUN LAST_SUCCESS AGE_H THRESHOLD_H|null DETAIL
backup_entry() {
  jq -cn --arg source "$1" --arg status "$2" --arg lr "$3" --arg ls "$4" \
    --arg age "$5" --argjson thr "$6" --arg detail "$7" \
    '{source: $source, status: $status,
      last_run: (if $lr == "" then null else $lr end),
      last_success: (if $ls == "" then null else $ls end),
      age_h: (if $age == "" then null else ($age | tonumber) end),
      threshold_h: $thr, detail: $detail}'
}

# json_array ELEMENTE... -> JSON-Array (leer -> [])
json_array() {
  if [ "$#" -eq 0 ]; then echo '[]'; else printf '%s\n' "$@" | jq -cs '.'; fi
}

# st_get PFAD -> Syncthing-REST im Container (API-Key nur innerhalb des Containers gelesen)
st_get() {
  docker exec "$SYNCTHING_CONTAINER" sh -c \
    'K=$(sed -n "s:.*<apikey>\([^<]*\)</apikey>.*:\1:p" /config/config.xml); [ -n "$K" ] && wget -qT 10 -O - --header "X-API-Key: $K" "http://127.0.0.1:8384$1"' \
    sh "$1"
}

# ── Collector: Container-Health ────────────────────────────────────
container_health_collector() {
  local out
  out=$(docker inspect -f '{{.Name}}|{{.RestartCount}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.OOMKilled}}|{{.State.ExitCode}}' "${ALL_ARR[@]}" 2>"$WORK/inspect.err")
  if [ -z "$out" ]; then
    echo "docker inspect: $(head -n 1 "$WORK/inspect.err")" >&2
    return 1
  fi
  printf '%s\n' "$out" | jq -R -s '
    split("\n") | map(select(length > 0) | split("|") | {
      container: (.[0] | ltrimstr("/")),
      restarts: (.[1] | tonumber),
      health: .[2],
      oom_killed: (.[3] == "true"),
      exit_code: (.[4] | tonumber)
    })'
}

# ── Collector: Paperless-Backups (systemd, User- oder System-Unit, nur lesen) ──
paperless_collector() {
  local entries=() unit source props result exitst epoch iso age status last_ok
  for unit in $PAPERLESS_UNITS; do
    case $unit in
      paperless-backup.service) source=paperless-export ;;
      *) source=paperless-db ;;
    esac
    scope_args "$unit"   # Übergangsphase: User-Unit bevorzugt, sonst System
    props=$(systemctl "${SCOPE_ARGS[@]}" show "$unit" -p Result,ExecMainStatus,ExecMainExitTimestamp) || return 1
    unit_end "$props" "$unit" "${SCOPE_ARGS[@]}"
    timer_fallback "$unit" "${SCOPE_ARGS[@]}"
    result=$END_RESULT; exitst=$END_EXIT; epoch=$END_EPOCH
    iso=""; age=""
    if [ -n "$epoch" ]; then
      iso=$(date -d "@$epoch" --iso-8601=seconds)
      age=$(age_h_of "$epoch")
    fi
    status=$(svc_status "$result" "$age" "$PAPERLESS_MAX_AGE_H")
    last_ok=""
    [ "$result" = success ] && last_ok=$iso
    entries+=("$(backup_entry "$source" "$status" "$iso" "$last_ok" "$age" "$PAPERLESS_MAX_AGE_H" "$unit: Result=$result$(end_note), ExitStatus=$exitst")")
  done
  json_array "${entries[@]}"
}

# ── Collector: db-dump (User-Unit + jüngste Dump-Datei) ────────────
db_dump_collector() {
  local props result exitst epoch iso age status last_ok detail
  local newest mtime size file dage
  props=$(systemctl --user show "$DB_DUMP_UNIT" -p Result,ExecMainStatus,ExecMainExitTimestamp) || return 1
  unit_end "$props" "$DB_DUMP_UNIT" --user
  timer_fallback "$DB_DUMP_UNIT" --user
  result=$END_RESULT; exitst=$END_EXIT; epoch=$END_EPOCH
  iso=""; age=""
  if [ -n "$epoch" ]; then
    iso=$(date -d "@$epoch" --iso-8601=seconds)
    age=$(age_h_of "$epoch")
  fi
  status=$(svc_status "$result" "$age" "$DB_DUMP_MAX_AGE_H")
  detail="$DB_DUMP_UNIT: Result=$result$(end_note), ExitStatus=$exitst"

  # jüngste Dump-Datei (<container>/<container>-DATUM.*.gz): Mtime, Größe
  newest=$(find "$DB_DUMP_DIR" -mindepth 2 -maxdepth 2 -type f -name '*.gz' \
    -printf '%T@\t%s\t%p\n' 2>/dev/null | sort -t $'\t' -k1,1nr | head -n 1)
  if [ -z "$newest" ]; then
    status=failed
    detail="$detail; keine Dump-Datei in $DB_DUMP_DIR"
  else
    IFS=$'\t' read -r mtime size file <<< "$newest"
    dage=$(age_h_of "${mtime%.*}")
    detail="$detail; jüngster Dump $(basename "$file") (${size} Byte, ${dage} h alt)"
    if [ "$size" -le 0 ]; then
      status=failed
      detail="$detail, leer"
    elif [ "$status" = ok ] && [ "$(age_status "$dage" "$DB_DUMP_MAX_AGE_H")" = stale ]; then
      status=stale
    fi
  fi

  last_ok=""
  [ "$result" = success ] && [ "$status" != failed ] && last_ok=$iso
  json_array "$(backup_entry "db-dump" "$status" "$iso" "$last_ok" "$age" "$DB_DUMP_MAX_AGE_H" "$detail")"
}

# ── Collector: btrbk (System-Units; ERROR/aborted im Journal des letzten Laufs) ──
btrbk_collector() {
  local entries=() name unit thr props result exitst start_ep epoch iso age
  local status last_ok detail jout errs
  for name in $BTRBK_UNITS; do
    unit="btrbk-$name.service"
    thr=$BTRBK_MAX_AGE_H
    [ "$name" = video ] && thr=$BTRBK_VIDEO_MAX_AGE_H
    props=$(systemctl show "$unit" -p Result,ExecMainStatus,ExecMainStartTimestamp,ExecMainExitTimestamp) || return 1
    unit_end "$props" "$unit"
    timer_fallback "$unit"
    result=$END_RESULT; exitst=$END_EXIT; epoch=$END_EPOCH
    start_ep=$(sd_epoch "$(sd_get "$props" ExecMainStartTimestamp)")
    if [ -z "$start_ep" ] && [ -n "$epoch" ] && [ "$END_SRC" = journal ]; then
      start_ep=$(journal_start "$unit" "$epoch")
    fi
    iso=""; age=""
    if [ -n "$epoch" ]; then
      iso=$(date -d "@$epoch" --iso-8601=seconds)
      age=$(age_h_of "$epoch")
    fi
    status=$(svc_status "$result" "$age" "$thr")
    detail="$unit: Result=$result$(end_note), ExitStatus=$exitst"

    if [ -n "$epoch" ]; then
      if jout=$(journalctl -u "$unit" --since "@$(( ${start_ep:-$epoch} - 60 ))" \
                  --until "@$(( epoch + 60 ))" -o cat --no-pager 2>"$WORK/btrbk.err"); then
        errs=$(grep -E 'ERROR|[Aa]borted' <<< "$jout" | head -n 3 | tr '\n' ' ')
        if [ -n "$errs" ]; then
          status=failed
          detail="$detail; ${errs:0:200}"
        else
          detail="$detail; keine ERROR/aborted-Zeilen im letzten Lauf"
        fi
      else
        [ "$status" = ok ] && status=unknown
        detail="$detail; Journal nicht lesbar"
      fi
    fi

    last_ok=""
    [ "$result" = success ] && [ "$status" != failed ] && last_ok=$iso
    entries+=("$(backup_entry "btrbk:$name" "$status" "$iso" "$last_ok" "$age" "$thr" "$detail")")
  done
  json_array "${entries[@]}"
}

# ── Collector: Duplicati (Job-DB per docker cp, read-only, danach gelöscht) ──
duplicati_collector() {
  local dir db out rc
  dir=$(mktemp -d "$HOME/tmp/logwatch-dup-XXXX") || return 1
  chmod 700 "$dir"
  db="$dir/Duplicati-server.sqlite"
  if ! docker cp "$DUPLICATI_CONTAINER:$DUPLICATI_DB" "$db" >/dev/null 2>&1; then
    rm -rf "$dir"
    echo "docker cp der Duplicati-DB fehlgeschlagen" >&2
    return 1
  fi
  chmod 600 "$db"
  out=$(duplicati_read "$db")
  rc=$?
  rm -rf "$dir"   # Kopie der Config-DB sofort wieder entfernen
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$out"
}

# duplicati_read DB -> Backup-Einträge (JSON-Array), liest nur read-only
duplicati_read() {
  local db=$1 jobs id name repeat_s interval_h thr last_bak last_start last_err
  local iso_bak iso_start iso_err ep_bak age status last_ok detail mult
  local entries=()

  jobs=$(sqlite3 -readonly -separator $'\t' "$db" "SELECT ID, Name FROM Backup;") || {
    echo "sqlite3-Abfrage Backup fehlgeschlagen" >&2
    return 1
  }

  while IFS=$'\t' read -r id name; do
    [ -z "$id" ] && continue
    meta() { sqlite3 -readonly "$db" "SELECT Value FROM Metadata WHERE BackupID=$id AND Name='$1';"; }
    last_bak=$(meta LastBackupDate)
    last_start=$(meta LastBackupStarted)
    last_err=$(meta LastErrorDate)
    repeat_s=$(sqlite3 -readonly "$db" "SELECT Repeat FROM Schedule WHERE Tags='ID=$id';")

    # Schwelle: Intervall × Faktor, sonst Fallback
    interval_h=""
    if [[ "$repeat_s" =~ ^([0-9]+)([hDWM])$ ]]; then
      case ${BASH_REMATCH[2]} in
        h) mult=1 ;; D) mult=24 ;; W) mult=168 ;; M) mult=720 ;;
      esac
      interval_h=$(( BASH_REMATCH[1] * mult ))
      thr=$(awk -v i="$interval_h" -v f="$DUPLICATI_FACTOR" 'BEGIN { printf "%.1f", i * f }')
    else
      thr=$DUPLICATI_FALLBACK_H
    fi

    iso_bak=""; iso_start=""; iso_err=""; ep_bak=""; age=""
    if [ -n "$last_bak" ]; then
      iso_bak=$(date -u -d "$(sed -E 's/^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$/\1-\2-\3T\4:\5:\6Z/' <<< "$last_bak")" --iso-8601=seconds 2>/dev/null)
      ep_bak=$(sd_epoch "$iso_bak")
      [ -n "$ep_bak" ] && age=$(age_h_of "$ep_bak")
    fi
    [ -n "$last_start" ] && iso_start=$(date -u -d "$(sed -E 's/^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$/\1-\2-\3T\4:\5:\6Z/' <<< "$last_start")" --iso-8601=seconds 2>/dev/null)
    [ -n "$last_err" ] && iso_err=$(date -u -d "$(sed -E 's/^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$/\1-\2-\3T\4:\5:\6Z/' <<< "$last_err")" --iso-8601=seconds 2>/dev/null)

    if [ -z "$last_bak" ]; then
      status=unknown
    elif [ -n "$last_err" ] && [[ "$last_err" > "$last_bak" ]]; then
      status=failed
    else
      status=$(age_status "$age" "$thr")
    fi

    last_ok=$iso_bak
    detail="Schedule=${repeat_s:-?}, Schwelle=${thr} h"
    [ -n "$iso_err" ] && [ "$status" = failed ] && detail="$detail, letzter Fehler $iso_err"
    entries+=("$(backup_entry "duplicati:$name" "$status" "$iso_start" "$last_ok" "$age" "$thr" "$detail")")
  done <<< "$jobs"

  json_array "${entries[@]}"
}

# ── Collector: btrfs-Scrub/Balance ─────────────────────────────────
btrfs_collector() {
  local entries=() u props result tprops epoch iso age status last_ok summary detail
  for u in $BTRFS_UNITS; do
    props=$(systemctl show "$u.service" -p Result,ExecMainStatus,ExecMainExitTimestamp) || return 1
    unit_end "$props" "$u.service"
    result=$END_RESULT; epoch=$END_EPOCH
    if [ -z "$epoch" ]; then
      tprops=$(systemctl show "$u.timer" -p LastTriggerUSec) || return 1
      epoch=$(sd_epoch "$(sd_get "$tprops" LastTriggerUSec)")
    fi
    iso=""; age=""
    if [ -n "$epoch" ]; then
      iso=$(date -d "@$epoch" --iso-8601=seconds)
      age=$(age_h_of "$epoch")
    fi
    status=$(svc_status "$result" "$age" "$BTRFS_MAX_AGE_H")

    summary=""
    if [ -n "$epoch" ]; then
      summary=$(journalctl -u "$u.service" --since "@$((epoch - 3600))" --until "@$((epoch + 86400))" \
        -o cat --no-pager 2>/dev/null | grep -i 'error summary' | tail -n 1)
    fi
    detail="Result=$result$(end_note)"
    if [ -n "$summary" ]; then
      detail="$detail; $(printf '%s' "$summary" | head -c 200)"
      if printf '%s' "$summary" | grep -Eq '=[1-9][0-9]*'; then
        status=failed
      fi
    else
      detail="$detail; keine Fehlerzähler im Journal"
    fi
    last_ok=""
    [ "$result" = success ] && last_ok=$iso
    entries+=("$(backup_entry "$u" "$status" "$iso" "$last_ok" "$age" "$BTRFS_MAX_AGE_H" "$detail")")
  done
  json_array "${entries[@]}"
}

# ── Collector: Syncthing (API-Key nur im Container) ────────────────
syncthing_collector() {
  local entries=() sysst cfg stats myid fid paused fst state errs err did dname lastseen
  local epoch iso age status detail
  sysst=$(st_get /rest/system/status) || { echo "REST system/status nicht erreichbar" >&2; return 1; }
  cfg=$(st_get /rest/system/config) || { echo "REST system/config nicht erreichbar" >&2; return 1; }
  stats=$(st_get /rest/stats/device) || { echo "REST stats/device nicht erreichbar" >&2; return 1; }
  myid=$(jq -r '.myID // ""' <<< "$sysst") || return 1

  while IFS=$'\t' read -r fid paused; do
    [ -z "$fid" ] && continue
    if [ "$paused" = true ]; then
      entries+=("$(backup_entry "syncthing-folder:$fid" unknown "" "" "" null "pausiert")")
      continue
    fi
    if ! fst=$(st_get "/rest/db/status?folder=$fid"); then
      entries+=("$(backup_entry "syncthing-folder:$fid" unknown "" "" "" null "REST-Abfrage fehlgeschlagen")")
      continue
    fi
    state=$(jq -r '.state // "?"' <<< "$fst")
    errs=$(jq -r '.errors // 0' <<< "$fst")
    err=$(jq -r '.error // ""' <<< "$fst" | head -c 200)
    detail="state=$state, errors=$errs"
    status=ok
    if [ "$state" = error ] || [ "$errs" -gt 0 ] 2>/dev/null || [ -n "$err" ]; then
      status=failed
      [ -n "$err" ] && detail="$detail, $err"
    fi
    entries+=("$(backup_entry "syncthing-folder:$fid" "$status" "" "" "" null "$detail")")
  done < <(jq -r '.folders[] | [.id, (.paused | tostring)] | @tsv' <<< "$cfg")

  while IFS=$'\t' read -r did dname; do
    [ -z "$did" ] && continue
    [ -z "$dname" ] && dname="${did:0:7}"
    lastseen=$(jq -r --arg d "$did" '.[$d].lastSeen // ""' <<< "$stats")
    if [ -z "$lastseen" ] || [[ "$lastseen" == 1970-* ]]; then
      entries+=("$(backup_entry "syncthing-device:$dname" unknown "" "" "" "$SYNCTHING_DEVICE_MAX_AGE_H" "nie gesehen")")
      continue
    fi
    epoch=$(sd_epoch "$lastseen")
    iso=$(date -d "@$epoch" --iso-8601=seconds)
    age=$(age_h_of "$epoch")
    status=$(age_status "$age" "$SYNCTHING_DEVICE_MAX_AGE_H")
    entries+=("$(backup_entry "syncthing-device:$dname" "$status" "$iso" "$iso" "$age" "$SYNCTHING_DEVICE_MAX_AGE_H" "lastSeen")")
  done < <(jq -r --arg me "$myid" '.devices[] | select(.deviceID != $me) | [.deviceID, (.name // "")] | @tsv' <<< "$cfg")

  json_array "${entries[@]}"
}

# ── Collector: CrowdSec-Alerts (letzte 24 h) ───────────────────────
crowdsec_collector() {
  local raw
  raw=$(docker exec "$CROWDSEC_CONTAINER" cscli alerts list --since "$CS_SINCE" --limit 0 -o json 2>"$WORK/cs.err") || {
    echo "cscli: $(head -n 1 "$WORK/cs.err")" >&2
    return 1
  }
  [ -z "$raw" ] && raw="[]"
  jq -c --argjson top "$CROWDSEC_TOP" '
    (. // []) as $a
    | {
        alerts: ($a | length),
        top_scenarios: ([$a[] | .scenario // empty] | group_by(.) | map([.[0], length]) | sort_by(-.[1]) | .[0:$top]),
        top_ips: ([$a[] | .source.value // empty] | group_by(.) | map([.[0], length]) | sort_by(-.[1]) | .[0:$top])
      }' <<< "$raw"
}

# ── Collector: Authelia (fehlgeschlagene 1FA-Logins) ───────────────
# Format: "Unsuccessful 1FA authentication attempt by user '<u>' and remote IP '<ip>'"
# (Im aktuellen Log-Fenster gab es keine solchen Zeilen; Muster nicht gegen Live-Log verifiziert.)
authelia_collector() {
  local out
  out=$(docker logs --since "$DOCKER_SINCE" "$AUTHELIA_CONTAINER" 2>&1) || {
    echo "docker logs $AUTHELIA_CONTAINER fehlgeschlagen" >&2
    return 1
  }
  local failed
  failed=$(printf '%s\n' "$out" \
    | sed -nE "s/.*Unsuccessful [^']*attempt by user '([^']*)' and remote IP '([^']*)'.*/\1\t\2/p" \
    | sort | uniq -c | sort -nr | head -n "$AUTHELIA_MAX" \
    | sed -E 's/^ *([0-9]+) /\1\t/')
  jq -cn --arg f "$failed" '{failed: ($f | split("\n") | map(select(length > 0) | split("\t")
    | {count: (.[0] | tonumber), user: .[1], ip: .[2]}))}'
}

# ── Collector: SWAG/nginx-Access-Log (Zählung, Log ohne Host-Feld → vhost "*") ──
# shellcheck disable=SC2016  # awk-Programm, bewusst single-quoted
SWAG_AWK='
BEGIN {
  split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", M, " ")
  for (i = 1; i <= 12; i++) mon[M[i]] = sprintf("%02d", i)
}
match($0, /\[[0-9]+\/[A-Za-z]+\/[0-9]+:[0-9:]+ [-+][0-9]+\]/) {
  ts = substr($0, RSTART + 1, 20)
  key = substr(ts, 8, 4) mon[substr(ts, 4, 3)] substr(ts, 1, 2) substr(ts, 13, 2) substr(ts, 16, 2) substr(ts, 19, 2)
  if (key < since) next
  if (!match($0, /" [1-5][0-9][0-9] /)) next
  st = substr($0, RSTART + 2, 3)
  if (st == "401") s401++
  if (st == "403") s403++
  if (st ~ /^4/) { s4++; ip4[$1]++ }
  if (st ~ /^5/) s5++
}
END {
  printf "S\t%d\t%d\t%d\t%d\n", s401 + 0, s403 + 0, s4 + 0, s5 + 0
  for (ip in ip4) printf "I\t%s\t%d\n", ip, ip4[ip]
}
'
swag_collector() {
  local files=() f summary ips
  for f in "$SWAG_LOG_DIR/access.log" "$SWAG_LOG_DIR/access.log.1"; do
    [ -r "$f" ] && files+=("$f")
  done
  if [ "${#files[@]}" -eq 0 ]; then
    echo "keine swag access.log lesbar ($SWAG_LOG_DIR)" >&2
    return 1
  fi
  awk -v since="$SINCE_NGINX" "$SWAG_AWK" "${files[@]}" > "$WORK/swag.txt" 2>"$WORK/swag.err" || {
    echo "awk swag: $(head -n 1 "$WORK/swag.err")" >&2
    return 1
  }
  summary=$(grep '^S' "$WORK/swag.txt" | head -n 1)
  ips=$(grep '^I' "$WORK/swag.txt" | sort -t $'\t' -k3,3nr | head -n "$SWAG_TOP_IPS")
  jq -cn --arg s "$summary" --arg ips "$ips" '
    ($s | split("\t")) as $a
    | {
        vhosts: [{vhost: "*", s401: ($a[1] | tonumber), s403: ($a[2] | tonumber),
                  s4xx: ($a[3] | tonumber), s5xx: ($a[4] | tonumber)}],
        top_4xx_ips: ($ips | split("\n") | map(select(length > 0) | split("\t")
                     | [.[1], (.[2] | tonumber)]))
      }'
}

# ── Collector: SSH (Accepted-Logins, Fehlversuche zählen) ──────────
ssh_collector() {
  local out
  out=$(journalctl -u "$SSH_UNIT" --since "$DOCKER_SINCE" -o json --no-pager 2>"$WORK/ssh.err") || {
    echo "journalctl $SSH_UNIT: $(head -n 1 "$WORK/ssh.err")" >&2
    return 1
  }
  printf '%s' "$out" | jq -cs '
    {
      accepted: [ .[]
        | select((.MESSAGE | type) == "string" and (.MESSAGE | startswith("Accepted ")))
        | (.MESSAGE | capture("^Accepted (?<method>\\S+) for (?<user>\\S+) from (?<ip>\\S+) port "))
          + {time: ((.__REALTIME_TIMESTAMP | tonumber) / 1000000 | floor | strftime("%Y-%m-%dT%H:%M:%SZ"))} ],
      failed_count: ([ .[] | select((.MESSAGE | type) == "string" and (.MESSAGE | startswith("Failed "))) ] | length)
    }'
}

# ── Collector: Listening-Ports (ss; Prozessname nur wenn ohne root sichtbar) ──
ports_collector() {
  local out
  out=$(ss -tlnupH 2>"$WORK/ss.err") || {
    echo "ss: $(head -n 1 "$WORK/ss.err")" >&2
    return 1
  }
  printf '%s\n' "$out" | awk '
    NF >= 5 {
      proto = $1
      la = $5
      n = split(la, a, ":")
      port = a[n]
      addr = substr(la, 1, length(la) - length(port) - 1)
      gsub(/[][]/, "", addr)
      sub(/%.*/, "", addr)
      proc = ""
      if (match($0, /users:\(\("[^"]+"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
      printf "%s\t%s\t%s\t%s\n", proto, addr, port, proc
    }' | sort -u | jq -R -s '
    split("\n") | map(select(length > 0) | split("\t")
      | {proto: .[0], addr: .[1], port: (.[2] | tonumber),
         process: (if .[3] == "" then null else .[3] end)})'
}

# ── Namen (additiv, schema 1) ──────────────────────────────────────
# names_json JSON_DATEI -> {"ip": {"<ip>": "<name>"}, "syncthing_device": {"<id7>": "<name>"}}
# IP: nur private IPv4 (RFC1918), die als String im JSON vorkommen; Reverse-DNS via getent, ohne Treffer weglassen.
# Syncthing: Device-Namen aus REST-Config (vorhandener Container-Zugang), Schlüssel = erste 7 Zeichen der ID.
names_json() {
  local ip name ipmap='{}' stn='{}' st
  while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    name=$(getent hosts "$ip" 2>/dev/null | awk '{print $2; exit}')
    [ -z "$name" ] && continue
    ipmap=$(jq -cn --argjson m "$ipmap" --arg k "$ip" --arg v "$name" '$m + {($k): $v}')
  done < <(jq -r '[.. | strings | scan("(?:[0-9]{1,3}\\.){3}[0-9]{1,3}")] | unique | .[]
    | select(test("^(10\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)"))' "$1" 2>/dev/null)
  if st=$(st_get /rest/system/config 2>/dev/null); then
    stn=$(jq -c '[.devices[]? | select((.name // "") != "") | {key: (.deviceID[0:7]), value: .name}] | from_entries' <<< "$st" 2>/dev/null) || stn='{}'
  fi
  jq -cn --argjson ip "$ipmap" --argjson st "$stn" '{ip: $ip, syncthing_device: $st}'
}

# ── Header ─────────────────────────────────────────────────────────
HEADER="=== Log-Analyse $DATE (seit $DOCKER_SINCE) ==="
echo -e "${YELLOW}$HEADER${NC}"
: > "$OUTPUT_FILE"
echo "$HEADER" >> "$OUTPUT_FILE"
echo "" >> "$OUTPUT_FILE"

# ── Container-Prüfung ──────────────────────────────────────────────
if docker ps --format '{{.Names}}' > "$WORK/running" 2>"$WORK/docker_ps.err"; then
  DOCKER_OK=1
else
  DOCKER_OK=0
fi
SKIPPED_ARR=()

check_container() {
  local CONTAINER=$1 NOISE_FILTER=$2 LABEL=$3
  local ROWS="$WORK/containers/$CONTAINER.tsv" COUNT

  if [ "$DOCKER_OK" -eq 0 ] || ! grep -qxF "$CONTAINER" "$WORK/running"; then
    SKIPPED_ARR+=("$CONTAINER")
    return
  fi

  docker logs --since "$DOCKER_SINCE" --timestamps "$CONTAINER" 2>&1 | \
    grep -iE "$ERR_RE" | grep -vE "$NOISE_FILTER" | tr '\t' ' ' | \
    sed -E 's/^(([^ ]+) .*)$/\1\t\2/' | \
    sed "s/^/$CONTAINER\t$LABEL\t/" | \
    awk -v smax="$SAMPLE_MAX" "$NORM_AWK" | \
    sort -t $'\t' -k1,1nr | head -n "$PATTERN_MAX" > "$ROWS"

  COUNT=$(head -n "$CONTAINER_SHOW" "$ROWS" | wc -l)

  if [ "$COUNT" -gt 0 ]; then
    echo -e "${RED}⚠️  [$LABEL] $CONTAINER ($COUNT Fehler-Typen):${NC}"
    show_rows "$ROWS" "$CONTAINER_SHOW" | sed 's/^/    /'
    # In Datei schreiben (ohne Farben)
    {
      echo "[$LABEL] $CONTAINER:"
      show_rows "$ROWS" "$CONTAINER_SHOW"
      echo ""
    } >> "$OUTPUT_FILE"
    TOTAL_ERRORS=$((TOTAL_ERRORS + COUNT))
    SUMMARY="$SUMMARY\n⚠️  [$LABEL] $CONTAINER: $COUNT Fehler-Typen"
  else
    echo -e "${GREEN}✅  [$LABEL] $CONTAINER${NC}"
  fi
}

TOTAL_ERRORS=0
SUMMARY=""

echo "── KRITISCH ──────────────────────────────────────────────────"
echo "── KRITISCH ──────────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $CRITICAL; do check_container "$C" "$GLOBAL_NOISE" "KRITISCH"; done

echo ""
echo "── MEDIA ─────────────────────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── MEDIA ─────────────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $MEDIA; do check_container "$C" "$MEDIA_NOISE" "MEDIA"; done

echo ""
echo "── PAPERLESS ─────────────────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── PAPERLESS ─────────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $PAPERLESS; do check_container "$C" "$PAPERLESS_NOISE" "PAPERLESS"; done

echo ""
echo "── AI / VOICE ────────────────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── AI / VOICE ────────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $AI_VOICE; do check_container "$C" "$AI_NOISE" "AI"; done

echo ""
echo "── INFRASTRUKTUR ─────────────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── INFRASTRUKTUR ─────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $INFRA; do check_container "$C" "$INFRA_NOISE" "INFRA"; done

echo ""
echo "── APPS ──────────────────────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── APPS ──────────────────────────────────────────────────────" >> "$OUTPUT_FILE"
for C in $APPS; do check_container "$C" "$APPS_NOISE" "APPS"; done

# Container-Daten für JSON
if [ "$DOCKER_OK" -eq 1 ]; then
  status_json containers ok
else
  status_json containers error "docker ps fehlgeschlagen: $(head -n 1 "$WORK/docker_ps.err" | head -c 200)"
  echo "containers: docker ps fehlgeschlagen" >> "$WORK/collector_errors"
fi
NOT_RUNNING_JSON=$(printf '%s\n' "${SKIPPED_ARR[@]}" | jq -R -s 'split("\n") | map(select(length > 0))')
CHECKED=$(( ${#ALL_ARR[@]} - ${#SKIPPED_ARR[@]} ))
PATTERNS_JSON=$(cat "$WORK"/containers/*.tsv 2>/dev/null | jq -R -s '
  split("\n") | map(select(length > 0) | split("\t")
    | {container: .[1], group: .[2], count: (.[0] | tonumber), pattern: .[3], sample: .[4],
       last_seen: (.[5] | if . == "" then null else . end)})')
jq -cn --argjson checked "$CHECKED" --argjson nr "$NOT_RUNNING_JSON" --argjson pat "$PATTERNS_JSON" \
  '{checked: $checked, not_running: $nr, patterns: $pat}' > "$WORK/containers.data"

# ── journalctl (System) ────────────────────────────────────────────
# JSON-Felder: _SYSTEMD_UNIT, PRIORITY (0=emerg..3=err), MESSAGE
# shellcheck disable=SC2016  # jq-Programm, bewusst single-quoted
JOURNAL_JQ='
  ["emerg", "alert", "crit", "err"] as $prio
  | select(.CONTAINER_NAME | not)   # Container-stderr (journald-Treiber, PRIORITY=3) deckt der containers-Collector ab
  | select((.MESSAGE | type) == "string")
  | (.MESSAGE | gsub("[\\t\\r\\n]"; " ")) as $msg
  | select($msg | test("kex_exchange|preauth|Connection reset by peer|invalid user") | not)
  | ((._SYSTEMD_UNIT // .SYSLOG_IDENTIFIER // "?") | gsub("[\\t\\r\\n]"; " ")) as $unit
  | (try ((.__REALTIME_TIMESTAMP | tonumber) / 1000000 | floor | strftime("%Y-%m-%dT%H:%M:%SZ")) catch "") as $ts
  | [$unit, ($prio[(.PRIORITY // "3" | tonumber)] // "err"), ($unit + ": " + $msg), $ts]
  | join("\t")
'
JOURNAL_OK=1
JOURNAL_ROWS="$WORK/journal.rows"
if ! journalctl --since "$DOCKER_SINCE" -p err..emerg -o json --no-pager > "$WORK/journal.json" 2>"$WORK/journal.err"; then
  JOURNAL_OK=0
fi
if [ "$JOURNAL_OK" -eq 1 ]; then
  jq -r "$JOURNAL_JQ" "$WORK/journal.json" > "$WORK/journal.tsv" 2>>"$WORK/journal.err" || JOURNAL_OK=0
fi
if [ "$JOURNAL_OK" -eq 1 ]; then
  awk -v smax="$SAMPLE_MAX" "$NORM_AWK" "$WORK/journal.tsv" | sort -t $'\t' -k1,1nr | \
    head -n "$JOURNAL_PATTERN_MAX" > "$JOURNAL_ROWS"
  jq -R -s '
    split("\n") | map(select(length > 0) | split("\t")
      | {unit: .[1], priority: .[2], count: (.[0] | tonumber), pattern: .[3], sample: .[4],
         last_seen: (.[5] | if . == "" then null else . end)})' \
    < "$JOURNAL_ROWS" > "$WORK/journal.patterns"
  jq -cn --slurpfile p "$WORK/journal.patterns" '{patterns: $p[0]}' > "$WORK/journal.data"
  status_json journal ok
else
  echo '{"patterns": []}' > "$WORK/journal.data"
  status_json journal error "journalctl nicht lesbar: $(head -n 1 "$WORK/journal.err" | head -c 200)"
  echo "journal: journalctl nicht lesbar" >> "$WORK/collector_errors"
fi

echo ""
echo "── SYSTEM (journalctl) ───────────────────────────────────────"
echo "" >> "$OUTPUT_FILE"
echo "── SYSTEM (journalctl) ───────────────────────────────────────" >> "$OUTPUT_FILE"

if [ "$JOURNAL_OK" -eq 0 ]; then
  echo -e "${RED}⚠️  [SYSTEM] journalctl nicht lesbar${NC}"
  echo "[SYSTEM] journalctl: nicht lesbar" >> "$OUTPUT_FILE"
else
  JOURNAL_COUNT=$(head -n "$JOURNAL_SHOW" "$JOURNAL_ROWS" | wc -l)
  if [ "$JOURNAL_COUNT" -gt 0 ]; then
    echo -e "${RED}⚠️  [SYSTEM] journalctl ($JOURNAL_COUNT Fehler-Typen):${NC}"
    show_rows "$JOURNAL_ROWS" "$JOURNAL_SHOW" | sed 's/^/    /'
    {
      echo "[SYSTEM] journalctl:"
      show_rows "$JOURNAL_ROWS" "$JOURNAL_SHOW"
      echo ""
    } >> "$OUTPUT_FILE"
    TOTAL_ERRORS=$((TOTAL_ERRORS + JOURNAL_COUNT))
    SUMMARY="$SUMMARY\n⚠️  [SYSTEM] journalctl: $JOURNAL_COUNT Fehler-Typen"
  else
    echo -e "${GREEN}✅  [SYSTEM] journalctl – sauber${NC}"
    echo "[SYSTEM] journalctl: sauber" >> "$OUTPUT_FILE"
  fi
fi

# ── Collectors (fehlertolerant, nur JSON) ──────────────────────────
run_collector container_health '[]' container_health_collector
run_collector paperless '[]' paperless_collector
run_collector db-dump '[]' db_dump_collector
run_collector btrbk '[]' btrbk_collector
run_collector duplicati '[]' duplicati_collector
run_collector btrfs '[]' btrfs_collector
run_collector syncthing '[]' syncthing_collector
run_collector crowdsec '{"alerts":0,"top_scenarios":[],"top_ips":[]}' crowdsec_collector
run_collector authelia '{"failed":[]}' authelia_collector
run_collector swag '{"vhosts":[],"top_4xx_ips":[]}' swag_collector
run_collector ssh '{"accepted":[],"failed_count":0}' ssh_collector
run_collector ports '[]' ports_collector

# ── JSON zusammenbauen (atomar, chmod 600) ─────────────────────────
STATUSES=$(for n in $COLLECTORS; do
  jq -c --arg n "$n" '{key: $n, value: .}' "$WORK/$n.status"
done | jq -s 'from_entries')

jq -n \
  --arg host "$HOST" --arg generated "$NOW_ISO" --arg since "$DOCKER_SINCE" \
  --argjson collectors "$STATUSES" \
  --slurpfile containers "$WORK/containers.data" \
  --slurpfile health "$WORK/container_health.data" \
  --slurpfile journal "$WORK/journal.data" \
  --slurpfile paperless "$WORK/paperless.data" \
  --slurpfile dbdump "$WORK/db-dump.data" \
  --slurpfile btrbk "$WORK/btrbk.data" \
  --slurpfile duplicati "$WORK/duplicati.data" \
  --slurpfile btrfs "$WORK/btrfs.data" \
  --slurpfile syncthing "$WORK/syncthing.data" \
  --slurpfile crowdsec "$WORK/crowdsec.data" \
  --slurpfile authelia "$WORK/authelia.data" \
  --slurpfile swag "$WORK/swag.data" \
  --slurpfile ssh "$WORK/ssh.data" \
  --slurpfile ports "$WORK/ports.data" \
  '{
    schema: 1,
    host: $host,
    generated_at: $generated,
    since: $since,
    collectors: $collectors,
    containers: ($containers[0] + {health: $health[0]}),
    journal: $journal[0],
    backups: ($paperless[0] + $dbdump[0] + $btrbk[0] + $duplicati[0] + $btrfs[0] + $syncthing[0]),
    security: {crowdsec: $crowdsec[0], authelia: $authelia[0], swag: $swag[0], ssh: $ssh[0], ports: $ports[0]}
  }' > "$WORK/out.json" || { echo "JSON-Erzeugung fehlgeschlagen" >&2; exit 1; }

NAMES=$(names_json "$WORK/out.json") || NAMES='{"ip":{},"syncthing_device":{}}'
if jq --argjson names "$NAMES" '. + {names: $names}' "$WORK/out.json" > "$WORK/out.names.json"; then
  mv -f "$WORK/out.names.json" "$WORK/out.json"
else
  echo "JSON-Erzeugung fehlgeschlagen (names)" >&2
  exit 1
fi

TMP_JSON="$OUTPUT_DIR/.${DATE}.json.tmp.$$"
if ! install -m 600 "$WORK/out.json" "$TMP_JSON" || ! mv -f "$TMP_JSON" "$JSON_FILE"; then
  rm -f "$TMP_JSON"
  echo "JSON-Schreiben fehlgeschlagen: $JSON_FILE" >&2
  exit 1
fi

# ── Zusammenfassung ────────────────────────────────────────────────
echo ""
echo "══════════════════════════════════════════════════════════════"
echo -e "${YELLOW}=== ZUSAMMENFASSUNG $DATE ===${NC}"

{
  echo ""
  echo "══════════════════════════════════════════════════════════════"
  echo "=== ZUSAMMENFASSUNG $DATE ==="
  echo "Container geprüft: ${#ALL_ARR[@]}"
  if [ "${#SKIPPED_ARR[@]}" -gt 0 ]; then
    echo "Nicht aktiv: ${SKIPPED_ARR[*]}"
  fi
  echo "Fehler-Typen gesamt: $TOTAL_ERRORS"
  if [ -n "$SUMMARY" ]; then
    echo -e "$SUMMARY"
  else
    echo "✅ Alles sauber!"
  fi
  if [ -s "$WORK/collector_errors" ]; then
    echo "Collector-Fehler:"
    sed 's/^/  - /' "$WORK/collector_errors"
  fi
  echo "══════════════════════════════════════════════════════════════"
} | tee -a "$OUTPUT_FILE"

echo ""
echo "Gespeichert: $OUTPUT_FILE ($(wc -l < "$OUTPUT_FILE") Zeilen)"
echo "Gespeichert: $JSON_FILE"
