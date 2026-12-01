# backup_snapshot.sh — ein Stand fuer den ganzen Export (backup_cli.sh backup_cmd_export), gesourct von backup_cli.sh.
# Abzug, gefilterte Zeilen, Gedaechtnis, Einstellungen und Zaehlung (verify_counts, memory.counts) entstehen in getrennten
# Verbindungen. Schriebe dazwischen ein Zeitplan oder eine Chat-Nachricht, passte die Zaehlung nie zum Inhalt und jede
# Wiederherstellung dieser Datei braeche ab (`verify failed` bzw. `Zeilen in … weichen ab`). Darum haelt eine Sitzung einen
# exportierten Schnappschuss (REPEATABLE READ + pg_export_snapshot), pg_dump liest mit --snapshot, jede Abfrage mit
# SET TRANSACTION SNAPSHOT. Muster aus der PostgreSQL-Doku (Snapshot Synchronization Functions; pg_dump --snapshot).
# _bkp_bundle_check zaehlt das fertige Buendel nach, bevor es verschluesselt wird.
# Tests: tests/backup/cases.sh (E.schreiber-*, E.export-waechter-zaehlt-nach)
# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt

# Schluss-Saetze der Abbruch-Meldungen von backup_cmd_export (Laien-Pruefung): was tun, wenn es wieder passiert, und der Befehl.
_BKP_MSG_AGAIN=' Kommt das wieder, zeigt „lifeagents doctor“, was nicht läuft. Du kannst die Sicherung sofort noch einmal starten: lifeagents backup export'
_BKP_MSG_DOCTOR_FIRST=' Prüfe mit „lifeagents doctor“, ob alles läuft. Danach kannst du die Sicherung noch einmal starten: lifeagents backup export'

# _bkp_snap_open -> haelt die exportierende Sitzung als Co-Prozess offen, _BKP_SNAP = Schnappschuss-ID. rc 1 ohne ID.
#   Die Sitzung lebt, bis _bkp_snap_close ihre Eingabe schliesst (psql endet, die Transaktion rollt zurueck); nur solange gilt
#   die ID. idle_in_transaction_session_timeout und transaction_timeout (PostgreSQL 17) = 0: eine Server-Grenze kappte die
#   wartende Transaktion sonst mitten im Export. Ein schon beendeter Co-Prozess (Datenbank-Container weg) ist rc 1, kein
#   "unbound variable": bash entfernt das Feld _BKP_SNAP_PROC, sobald es ihn abraeumt.
_bkp_snap_open() {
  local r w
  _BKP_SNAP=''
  _bkp_resolve_db
  coproc _BKP_SNAP_PROC { pg_su_stdin psql -X -q -tA -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" 2>/dev/null; }
  r="${_BKP_SNAP_PROC[0]:-}"; w="${_BKP_SNAP_PROC[1]:-}"
  [ -n "$r" ] && [ -n "$w" ] || { _bkp_snap_close; return 1; }
  printf '%s\n' 'SET idle_in_transaction_session_timeout = 0;' 'SET transaction_timeout = 0;' \
    'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;' 'SELECT pg_export_snapshot();' 1>&"$w" 2>/dev/null || { _bkp_snap_close; return 1; }
  IFS= read -r -t 60 _BKP_SNAP <&"$r" 2>/dev/null || _BKP_SNAP=''
  # Die ID landet in SQL-Literalen und im argv von pg_dump: nur die Form, die PostgreSQL liefert (Hex-Gruppen und Ziffern).
  [[ $_BKP_SNAP =~ ^[0-9A-Fa-f]+(-[0-9A-Fa-f]+)+$ ]] || { _bkp_snap_close; return 1; }
}

# _bkp_snap_close — beide Enden der Sitzung schliessen, auf ihr Ende warten, Merker loeschen. Mehrfach und ohne offene Sitzung
#   harmlos (EXIT-Trap nach einem frueheren Aufruf): Fd-Nummern nur aus dem noch gesetzten Feld, nie eine gemerkte, inzwischen
#   neu vergebene Nummer.
_bkp_snap_close() {
  local pid="${_BKP_SNAP_PROC_PID:-}" r="${_BKP_SNAP_PROC[0]:-}" w="${_BKP_SNAP_PROC[1]:-}"
  _BKP_SNAP=''
  [ -z "$w" ] || { exec {w}>&-; } 2>/dev/null || true
  [ -z "$r" ] || { exec {r}<&-; } 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  unset _BKP_SNAP_PROC _BKP_SNAP_PROC_PID 2>/dev/null || true
}

# _bkp_snap_scalar <sql> -> wie _bkp_psql_scalar, aber im Stand von _BKP_SNAP. Ohne offenen Schnappschuss rc 1 (nie still
#   ein anderer Stand).
_bkp_snap_scalar() {
  [ -n "${_BKP_SNAP:-}" ] || return 1
  pg_su_psql -v ON_ERROR_STOP=1 -X -q -tA -d "$N8N_DB_NAME" -c 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY' \
    -c "SET TRANSACTION SNAPSHOT '${_BKP_SNAP}'" -c "$1"
}

# _bkp_dump_rows <abzug> -> "schema.tabelle<TAB>zeilen" je Tabelle mit Daten im Abzug (pg_restore -Fc), sortiert. Eine Zeile je
#   Datensatz zwischen "COPY …" und "\.": Zeilenumbrueche im Wert stehen im COPY-Text maskiert, ein Wert "\." als "\\.".
#   Ein Schluesselwort als Name setzt pg_restore in Anfuehrungszeichen (finance."order"), verify_counts nicht: sie fallen weg.
#   rc != 0, wenn pg_restore scheitert (pipefail hier gesetzt, unabhaengig vom Aufrufer).
_bkp_dump_rows() {
  local -; set -o pipefail
  pg_su_stdin pg_restore -a -f - < "$1" 2>/dev/null \
    | awk '/^COPY / && !t { t = $2; gsub(/"/, "", t); c = 0; next } t && $0 == "\\." { print t "\t" c; t = ""; next } t { c++ }' | LC_ALL=C sort
}

# _bkp_bundle_check <arbeitsordner> -> leer, wenn die Zaehlung zum Inhalt passt; sonst die abweichenden Tabellen (nur Namen).
#   verify_counts = Zeilen in data.dump (bulk) bzw. Laenge in shared.json (gefiltert); memory.counts = Zeilen in memory.dump.
#   rc 1, wenn sich das Buendel nicht lesen laesst.
_bkp_bundle_check() {
  local d="$1" rows have want mhave='' mwant=''
  # Erst der Abzug allein: ein Lesefehler hiesse sonst "alle Tabellen weichen ab" statt "nicht nachzaehlbar".
  rows="$(_bkp_dump_rows "$d/data.dump")" || return 1
  have="$( { printf '%s\n' "$rows"; jq -r 'to_entries[] | "\(.key)\t\(.value | length)"' "$d/shared.json"; } | LC_ALL=C sort)" || return 1
  want="$(jq -r '.verify_counts | to_entries[] | "\(.key)\t\(.value)"' "$d/manifest.json" | LC_ALL=C sort)" || return 1
  if [ -s "$d/memory.counts" ]; then
    mhave="$(_bkp_dump_rows "$d/memory.dump")" || return 1
    mwant="$(cut -f1,2 "$d/memory.counts" | LC_ALL=C sort)"
  fi
  # Eine Zeile, die nur auf einer Seite steht, ist eine Abweichung (beide Listen haben je Tabelle genau eine Zeile).
  printf '%s\n' "$want" "$have" "$mwant" "$mhave" | { grep -v '^$' || true; } | LC_ALL=C sort | uniq -u | cut -f1 | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//'
}
