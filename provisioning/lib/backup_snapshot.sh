# backup_snapshot.sh — ein Stand fuer den ganzen Export (backup_cli.sh backup_cmd_export), gesourct von backup_cli.sh.
# Abzug, gefilterte Zeilen, Gedaechtnis, Einstellungen und Zaehlung (verify_counts, memory.counts) entstehen in getrennten
# Verbindungen. Schriebe dazwischen ein Zeitplan oder eine Chat-Nachricht, passte die Zaehlung nie zum Inhalt und jede
# Wiederherstellung dieser Datei braeche ab (`verify failed` bzw. `Zeilen in … weichen ab`). Darum haelt eine Sitzung einen
# exportierten Schnappschuss (REPEATABLE READ + pg_export_snapshot), pg_dump liest mit --snapshot, jede Abfrage mit
# SET TRANSACTION SNAPSHOT. Muster aus der PostgreSQL-Doku (Snapshot Synchronization Functions; pg_dump --snapshot).
# _bkp_bundle_check zaehlt das fertige Buendel nach, bevor es verschluesselt wird.
# Tests: tests/backup/cases.sh (E.schreiber-*, E.export-waechter-zaehlt-nach)

# _bkp_snap_open -> haelt die exportierende Sitzung als Co-Prozess offen, _BKP_SNAP = Schnappschuss-ID. rc 1 ohne ID.
#   Die Sitzung lebt, bis _bkp_snap_close ihre Eingabe schliesst (psql endet, die Transaktion rollt zurueck); nur solange gilt
#   die ID. idle_in_transaction_session_timeout = 0: eine Server-Grenze wuerde die wartende Sitzung sonst mitten im Export kappen.
_bkp_snap_open() {
  _BKP_SNAP=''
  _bkp_resolve_db
  coproc _BKP_SNAP_PROC { pg_su_stdin psql -X -q -tA -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" 2>/dev/null; }
  printf '%s\n' 'SET idle_in_transaction_session_timeout = 0;' 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;' \
    'SELECT pg_export_snapshot();' 1>&"${_BKP_SNAP_PROC[1]}" 2>/dev/null || { _bkp_snap_close; return 1; }
  IFS= read -r -t 60 _BKP_SNAP <&"${_BKP_SNAP_PROC[0]}" 2>/dev/null || _BKP_SNAP=''
  # Die ID landet in SQL-Literalen und im argv von pg_dump: nur die Form, die PostgreSQL liefert (Hex-Gruppen und Ziffern).
  [[ $_BKP_SNAP =~ ^[0-9A-Fa-f]+(-[0-9A-Fa-f]+)+$ ]] || { _bkp_snap_close; return 1; }
}

# _bkp_snap_close — Eingabe der Sitzung schliessen und auf ihr Ende warten. Mehrfach und ohne offene Sitzung harmlos (EXIT-Trap).
_bkp_snap_close() {
  local pid="${_BKP_SNAP_PROC_PID:-}" fd="${_BKP_SNAP_PROC[1]:-}"
  _BKP_SNAP=''
  [ -z "$fd" ] || { exec {fd}>&-; } 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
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
_bkp_dump_rows() {
  pg_su_stdin pg_restore -a -f - < "$1" 2>/dev/null \
    | awk '/^COPY / && !t { t = $2; gsub(/"/, "", t); c = 0; next } t && $0 == "\\." { print t "\t" c; t = ""; next } t { c++ }' | LC_ALL=C sort
}

# _bkp_bundle_check <arbeitsordner> -> leer, wenn die Zaehlung zum Inhalt passt; sonst die abweichenden Tabellen (nur Namen).
#   verify_counts = Zeilen in data.dump (bulk) bzw. Laenge in shared.json (gefiltert); memory.counts = Zeilen in memory.dump.
#   rc 1, wenn sich das Buendel nicht lesen laesst.
_bkp_bundle_check() {
  local d="$1" have want mhave='' mwant=''
  have="$( { _bkp_dump_rows "$d/data.dump"; jq -r 'to_entries[] | "\(.key)\t\(.value | length)"' "$d/shared.json"; } | LC_ALL=C sort)" || return 1
  want="$(jq -r '.verify_counts | to_entries[] | "\(.key)\t\(.value)"' "$d/manifest.json" | LC_ALL=C sort)" || return 1
  if [ -s "$d/memory.counts" ]; then
    mhave="$(_bkp_dump_rows "$d/memory.dump")" || return 1
    mwant="$(cut -f1,2 "$d/memory.counts" | LC_ALL=C sort)"
  fi
  # Eine Zeile, die nur auf einer Seite steht, ist eine Abweichung (beide Listen haben je Tabelle genau eine Zeile).
  printf '%s\n' "$want" "$have" "$mwant" "$mhave" | { grep -v '^$' || true; } | LC_ALL=C sort | uniq -u | cut -f1 | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//'
}
