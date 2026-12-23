#!/bin/bash
# shellcheck disable=SC2016  # Dump-Befehle sind absichtlich single-quoted (Expansion erst im Container)
# db-dump.sh – konsistente Dumps aller laufenden Datenbank-Container
#
# Erkennt Container automatisch am Image-Namen (mariadb/mysql, postgres/postgis, mongo),
# liest Zugangsdaten ausschließlich IM Container (Env, *_FILE, FILE__*) und schreibt
# komprimierte Dumps nach $DUMP_DIR/<container>/<container>-YYYY-MM-DD.<ext>.gz.
# Fehler bei einem Container werden geloggt, die übrigen laufen trotzdem durch.
# Exit-Code != 0, sobald mindestens ein Dump fehlgeschlagen ist.

set -uo pipefail

DUMP_DIR="${DUMP_DIR:-$HOME/db-backups}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
DATE=$(date +%F)

umask 077
mkdir -p "$DUMP_DIR"

# Unter systemd landen "<3>"-Präfixe als Priorität "err" im Journal (logwatch filtert err..emerg)
if [ -n "${JOURNAL_STREAM:-}" ]; then ERR_PREFIX="<3>"; else ERR_PREFIX=""; fi
info() { echo "$*"; }
err()  { echo "${ERR_PREFIX}FEHLER: $*"; }

# Nur ein Lauf gleichzeitig (Timer und manueller Start); Lock fällt mit dem Prozess weg
exec 9>"$DUMP_DIR/.db-dump.lock"
flock -n 9 || { err "Anderer db-dump-Lauf läuft bereits – abgebrochen."; exit 1; }

# ── Dump-Befehle (laufen im Container, Passwörter verlassen den Container nicht) ──
# Hilfsfunktion: erste gesetzte Quelle aus VAR, VAR_FILE, FILE__VAR
RESOLVE='resolve() { for v in "$@"; do
  eval "x=\${$v:-}"; [ -n "$x" ] && { printf %s "$x"; return 0; }
  eval "f=\${${v}_FILE:-}"; [ -n "$f" ] && [ -r "$f" ] && { cat "$f"; return 0; }
  eval "f=\${FILE__${v}:-}"; [ -n "$f" ] && [ -r "$f" ] && { cat "$f"; return 0; }
done; return 1; }'

# Login-Reihenfolge: 1) Passwort aus Env/*_FILE/FILE__  2) Socket-Auth ohne Passwort
# 3) lesbare Dateien /run/secrets/*root* (fängt falsch gesetzte *_FILE-Pfade ab)
MYSQL_CMD="$RESOLVE"'
unset MARIADB_HOST MYSQL_HOST MYSQL_PWD
client=$(command -v mariadb || command -v mysql) || exit 98
dump=$(command -v mariadb-dump || command -v mysqldump) || exit 98
ok() { if [ -n "$1" ]; then MYSQL_PWD="$1" "$client" -h localhost -u root -e "select 1" >/dev/null 2>&1
       else "$client" -h localhost -u root -e "select 1" >/dev/null 2>&1; fi; }
pw=""; found=0
if c=$(resolve MARIADB_ROOT_PASSWORD MYSQL_ROOT_PASSWORD) && ok "$c"; then pw=$c; found=1
elif ok ""; then found=1
else
  for f in /run/secrets/*[Rr][Oo][Oo][Tt]*; do
    [ -r "$f" ] && c=$(cat "$f") && ok "$c" && { pw=$c; found=1; break; }
  done
fi
[ "$found" = 1 ] || exit 99
[ -n "$pw" ] && export MYSQL_PWD="$pw"
exec "$dump" -h localhost -u root --all-databases --single-transaction \
  --routines --events --triggers'

PG_CMD='command -v pg_dumpall >/dev/null || exit 98
exec pg_dumpall -U "${POSTGRES_USER:-postgres}"'

MONGO_CMD="$RESOLVE"'
user=$(resolve MONGO_INITDB_ROOT_USERNAME) || exit 99
pw=$(resolve MONGO_INITDB_ROOT_PASSWORD) || exit 99
command -v mongodump >/dev/null || exit 98
exec mongodump --archive --quiet --username "$user" --password "$pw" \
  --authenticationDatabase admin'

FAILED=()
OK=()

dump_container() {
  local c=$1 type=$2 cmd ext marker
  case $type in
    mysql) cmd=$MYSQL_CMD; ext=sql;     marker="Dump completed" ;;
    pg)    cmd=$PG_CMD;    ext=sql;     marker="PostgreSQL database cluster dump complete" ;;
    mongo) cmd=$MONGO_CMD; ext=archive; marker="" ;;
  esac

  local dir="$DUMP_DIR/$c"
  local final="$dir/$c-$DATE.$ext.gz"
  local tmp="$final.tmp"
  local errlog="$dir/.last-error.log"
  mkdir -p "$dir"

  info "[$c] Dump startet ($type) …"
  docker exec "$c" sh -c "$cmd" 2>"$errlog" | gzip > "$tmp"
  local rc=${PIPESTATUS[0]} grc=${PIPESTATUS[1]}
  [ "$rc" -eq 0 ] && rc=$grc

  if [ "$rc" -ne 0 ]; then
    case $rc in
      99) err "[$c] Kein funktionierender Root-Login gefunden (geprüft: Env, *_FILE, FILE__*, Socket-Auth, /run/secrets/*root*). Container wird NICHT gesichert – Zugangsdaten prüfen." ;;
      98) err "[$c] Kein Dump-Werkzeug im Container gefunden. Container wird NICHT gesichert." ;;
      *)  err "[$c] Dump fehlgeschlagen (Exit $rc): $(tail -n 3 "$errlog" | tr '\n' ' ')" ;;
    esac
    rm -f "$tmp"; FAILED+=("$c"); return
  fi

  if ! gzip -t "$tmp" 2>/dev/null; then
    err "[$c] Dump-Datei ist kein gültiges gzip. Verworfen."
    rm -f "$tmp"; FAILED+=("$c"); return
  fi

  if [ -n "$marker" ] && [[ $(zcat "$tmp" | tail -c 500) != *"$marker"* ]]; then
    err "[$c] Abschlussmarke \"$marker\" fehlt – Dump unvollständig. Verworfen."
    rm -f "$tmp"; FAILED+=("$c"); return
  fi

  if ! mv -f "$tmp" "$final"; then
    err "[$c] Verschieben nach $final fehlgeschlagen. Verworfen."
    rm -f "$tmp"; FAILED+=("$c"); return
  fi
  rm -f "$errlog"
  info "[$c] OK: $final ($(du -h "$final" | cut -f1))"
  OK+=("$c")

  # Aufräumen nur nach erfolgreichem Dump – alte Stände bleiben bei Fehlern erhalten
  find "$dir" -maxdepth 1 -type f -name "$c-*.gz" -mtime +$((RETENTION_DAYS - 1)) -print -delete \
    | sed "s|^|[$c] gelöscht (älter als $RETENTION_DAYS Tage): |"
}

# ── Container erkennen ─────────────────────────────────────────────
containers=$(docker ps --format '{{.Names}}\t{{.Image}}') || { err "docker ps fehlgeschlagen – keine Container geprüft."; exit 1; }
while IFS=$'\t' read -r name image; do
  base=${image##*/}; base=${base%%[:@]*}
  case $base in
    mariadb|mysql)     dump_container "$name" mysql ;;
    postgres|postgis)  dump_container "$name" pg ;;
    mongo)             dump_container "$name" mongo ;;
  esac
done <<< "$containers"

[ $(( ${#OK[@]} + ${#FAILED[@]} )) -gt 0 ] || { err "Kein Datenbank-Container erkannt (mariadb/mysql, postgres/postgis, mongo) – nichts gesichert."; exit 1; }

info "Fertig: ${#OK[@]} OK${OK[*]:+ (${OK[*]})}, ${#FAILED[@]} fehlgeschlagen${FAILED[*]:+ (${FAILED[*]})}"
[ ${#FAILED[@]} -eq 0 ]
