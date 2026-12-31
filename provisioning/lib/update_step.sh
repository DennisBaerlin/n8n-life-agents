# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# update_step.sh — eine Pflicht-Zwischenversion von selbst einspielen (Ablauf und Gruende: docs/reference/provisioning.md *Zwischenschritt*).
#   Gesourct von apply_schema.sh: Die Sperre (schema_baseline_guard) ruft step_park und step_done.
#   Direkt gestartet (`bash …/lib/update_step.sh`, Schleife im master vor dem Tick): step_run. Laeuft aus dem Abbild der Zielversion gegen Datenbank
#   und CLI der alten (ab v0.60.1): nur benutzen, was es dort schon gibt.
# Merkdatei UPDATE_STEP_STATE, KEY=VALUE, immer als Ganzes ersetzt: FROM, STEP, TARGET, REQ (Auftrag, leer = im Terminal gestartet), DB_OID (eine andere
#   heisst: Die Daten kamen per Rueckweg zurueck), TRIES, NEXT_TRY und UNTIL (Unix-Sekunden), REASON (warum der letzte Versuch scheiterte),
#   STATE (waiting|gave_up), TOLD.
# Test: tests/mock_runtime/update_step_cases.sh; die Anweisungen an der echten Tabelle: tests/db/core/test_fn_update_requests.sql, Abschnitt 21.
UPDATE_STEP_STATE="${UPDATE_STEP_STATE:-/var/lib/lifeagents/update-step.state}"
# shellcheck source=update_progress.sh
. "$(dirname "${BASH_SOURCE[0]}")/update_progress.sh"

_step_get() { read_env_value "$UPDATE_STEP_STATE" "$1" 2>/dev/null || true; }
_step_set() { RB_NOTE="$UPDATE_STEP_STATE" _rb_set "$@"; }
_step_num() { local v; v="$(_step_get "$1")"; [[ $v =~ ^[0-9]{1,12}$ ]] || v="$2"; printf '%s' "$v"; }
_step_sql() { pg_su_psql -X -tA -q -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -c "$1" 2>/dev/null </dev/null; }

# _step_close <auftrag> — parken: still schliessen (superseded meldet niemand). rc 1 = nicht geschlossen.
_step_close() {
  local got
  got="$(_step_sql "UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded', report_state = NULL WHERE id = $1 AND finished_at IS NULL RETURNING id")" \
    && [ -n "$got" ]
}

# _step_open <NULL|now()> -> Nummer des Auftrags fuer TARGET, wieder offen (now() = gleich uebernommen); leer = ein Auftrag fuer eine andere Version
#   geht vor. Auch 'interrupted': So schliesst der Minuten-Lauf der alten Version, was nach einem Abbruch uebernommen liegen blieb.
_step_open() {
  local id to got; id="$(_step_num REQ 0)"; to="$(_step_get TARGET)"
  got="$(_step_sql "UPDATE core.update_requests SET claimed_at = $1, finished_at = NULL, outcome = NULL, report_state = NULL, report_params = NULL
    WHERE id = ${id} AND (finished_at IS NULL OR outcome IN ('superseded', 'interrupted'))
      AND NOT EXISTS (SELECT 1 FROM core.update_requests o WHERE o.finished_at IS NULL AND o.id <> ${id}) RETURNING id")" || return 1
  [ -n "$got" ] || got="$(_step_sql "INSERT INTO core.update_requests (tag) VALUES ('${to}') ON CONFLICT DO NOTHING;
    UPDATE core.update_requests SET claimed_at = $1 WHERE finished_at IS NULL AND tag = '${to}' RETURNING id")" || return 1
  printf '%s' "$got"
}

# step_blocked <from> <step> — 0, wenn ein Rueckweg offen ist oder ein angefangenes Update nicht zu diesem Schritt passt.
step_blocked() {
  [ ! -e "$RB_NOTE" ] && [ "$(_swap_get MODE)" != rollback ] || return 0
  [ -e "$UPGRADE_MARKER" ] || return 1
  [ "$(read_env_value "$UPGRADE_MARKER" FROM_RELEASE || true)" = "$1" ] || return 0
  [ "$(read_env_value "$UPGRADE_MARKER" SWAPPING || true)" = 1 ] && [ "$(read_env_value "$UPGRADE_MARKER" TO_RELEASE || true)" != "$2" ]
}

# _step_restored <auftrag> — 0, wenn der Auftrag aelter ist als seine Datenbank: Dann kam er mit einer Sicherung zurueck, denn jeder Rueckweg der
#   Daten legt sie neu an. PostgreSQL schreibt PG_VERSION beim Anlegen und nach einem Absturz kurz danach noch einmal, die Zeit wird also nur spaeter.
#   Keine Antwort zaehlt als aelter: Anhalten schadet nicht, ein neuer Auftrag geht wieder.
_step_restored() {
  [ "$(_step_sql "SELECT count(*) FROM core.update_requests WHERE id = $1 AND requested_at > (SELECT (pg_stat_file('base/' || oid || '/PG_VERSION')).modification
    FROM pg_database WHERE datname = current_database())")" != 1 ]
}

# step_park <step> — rc 0: Der Zwischenschritt geht von selbst, der Lauf endet hier. rc 1: anhalten und den Befehl nennen; rc 2: ebenso, aber ein neuer
#   Auftrag ginge wieder von selbst. Nur wer die Update-Sperre geerbt hat, kommt aus dem Chat oder von `lifeagents update` (LA_RUN_INHERITED_LOCK,
#   provision.sh).
step_park() {
  local step="$1" to="${RELEASE_TAG:-}" from id oid old='' tries=0 told=0 state=waiting until t
  [ "${LA_RUN_INHERITED_LOCK:-0}" = 1 ] && [ "${UNATTENDED:-0}" = 0 ] && is_release_tag "$to" || return 1
  from="$(_upg_installed_release)"
  [ "$to" != "$from" ] && [ "$(release_cmp "$step" "$from" || true)" = 1 ] && ! step_blocked "$from" "$step" || return 1
  oid="$(_rb_oid "$N8N_DB_NAME")" && [ -n "$oid" ] || return 1
  id="${LIFEAGENTS_UPDATE_REQUEST_ID:-$(_swap_get REQUEST_ID)}"; until=$(($(date +%s) + 86400))
  # Im Terminal ist jeder Start ein neuer Wunsch. Ein Auftrag kann dagegen aus der zurueckgeholten Sicherung stammen.
  if [ -f "$UPDATE_STEP_STATE" ]; then old="$(cat "$UPDATE_STEP_STATE")"; fi
  if [ -n "$id" ]; then
    # Nach einem Rueckweg sagt eine gleiche Nummer nichts, der Zaehler kam mit zurueck: Darum zaehlt der Vermerk nur zur selben Datenbank.
    if _step_restored "$id"; then state=gave_up
    elif [ "$(_step_get DB_OID)" = "$oid" ] && [ "$(_step_get REQ)" = "$id" ] && [ "$(_step_get FROM)" = "$from" ] && [ "$(_step_get STEP)" = "$step" ]; then
      tries="$(_step_num TRIES 2)"; until="$(_step_num UNTIL 0)"; told="$(_step_get TOLD)"
      if [ "$tries" -ge 2 ] || [ "$(_step_get STATE)" != waiting ]; then state=gave_up; fi
    fi
  fi
  printf 'FROM=%s\nSTEP=%s\nTARGET=%s\nREQ=%s\nDB_OID=%s\nTRIES=%s\nNEXT_TRY=0\nUNTIL=%s\nSTATE=%s\nTOLD=%s' \
    "$from" "$step" "$to" "$id" "$oid" "$tries" "$until" "$state" "$told" | _rb_write "$UPDATE_STEP_STATE" 0600 || return 1
  [ -f "$UPDATE_STEP_STATE" ] || return 1
  [ "$state" = waiting ] || return 2
  if [ -n "$id" ] && ! _step_close "$id"; then
    if [ -n "$old" ]; then printf '%s' "$old" | _rb_write "$UPDATE_STEP_STATE" 0600 || true; else rm -f "$UPDATE_STEP_STATE" || true; fi
    return 1
  fi
  if [ "$told" != 1 ]; then
    t="$(rollback_text update.step.auto "$to")"
    if [ -n "$t" ] && notify_owner_telegram "${t//"{step}"/"$step"}"; then _step_set TOLD 1 || true; fi
  fi
  ok "Von ${from} geht es nicht direkt auf ${to}: Gleich kommt von selbst erst ${step}, danach ${to}. Du musst nichts tun."
}

# step_done — kein Schritt fehlt mehr, die Merkdatei ist erledigt. Laeuft gerade die Zwischenversion selbst, bleibt sie: Das Ziel steht noch aus.
step_done() {
  local id st
  [ -f "$UPDATE_STEP_STATE" ] || return 0
  case "$(release_cmp "${RELEASE_TAG:-}" "$(_step_get TARGET)" || true)" in 0|1) ;; *) return 0 ;; esac
  # Der Fortschritt desselben Auftrags beginnt neu, sonst stuende seine Nachricht im zweiten Lauf bei 95 %.
  id="$(_step_get REQ)"; st="$(_up_state_read)"
  if [ -n "$id" ] && st="$(jq -ce --arg id "$id" 'select((.id | tostring) == $id) | .pct = -1' <<<"$st" 2>/dev/null)" && [ -n "$st" ]; then _up_state_write "$st"; fi   # jq 1.6 endet bei leerer Eingabe trotz -e mit 0
  rm -f "$UPDATE_STEP_STATE" || true
}

# _step_later <grund> <versuche-davor> — naechster Versuch; der Grund steht beim Aufgeben in der Meldung. Was von aussen kommt, zaehlt nicht als
#   Versuch; UNTIL begrenzt es.
_step_later() {
  local s=300 back=(TRIES "$2")
  case "$1" in rate_limit) s=3600 ;; net|telegram|locked) s=900 ;; *) back=() ;; esac
  _step_set NEXT_TRY $(($(date +%s) + s)) REASON "$1" "${back[@]}" || true
}

# _step_give_up [grund] — der Auftrag endet als gescheitert, samt Grund und Befehl; die Meldung schickt der Tick gleich danach. gave_up erst, wenn das
#   in der Datenbank steht, sonst endete es stumm. UNTIL=0 zuerst: Antwortet sie nicht, wiederholt der naechste Durchlauf nur noch das Aufgeben. Bei
#   voller Platte geht die Meldung trotzdem hinaus, ausser ohne Auftrag: Seine Nummer waere nicht zu merken, jede Minute kaeme ein neuer dazu.
_step_give_up() {
  local why="${1:-$(_step_get REASON)}" id had code step detail; step="$(_step_get STEP)"; had="$(_step_get REQ)"
  _step_set UNTIL 0 REASON "$why" || [ -n "$had" ] || return 0
  if ! _step_reported; then
    id="$(_step_open 'now()')" && [ -n "$id" ] || return 0
    if [ "$id" != "$had" ] && ! _step_set REQ "$id"; then _step_close "$id" || true; return 0; fi
    # not_found hiesse in der Meldung, das Ziel gebe es nicht; freier Text ist kein Code.
    case "$why" in ''|not_found|*' '*) code=unknown ;; *) code="$why" ;; esac
    detail="Der Zwischenschritt auf ${step} ging nicht von selbst${why:+ ($why)}."
    # Die Sicherheitswarnung raet ab, etwas von Hand zu installieren; was es bei GitHub nicht gibt, findet auch der Befehl nicht.
    case "$why" in signature|checksum) ;; not_found) detail+=" Diese Version ist bei GitHub gerade nicht abrufbar." ;; *) detail+=" Hilft ein neuer Versuch nicht: Gib auf dem Rechner, auf dem dein Assistent läuft, im Terminal „$(rt_master_cli_hint tty) update --version ${step}“ ein und starte das Update danach erneut." ;; esac
    _ur_finish "$id" failed preflight "$code" false "$detail"
    _step_reported || return 0
  fi
  _step_set STATE gave_up || true
}
_step_reported() {
  [ "$(_step_sql "SELECT count(*) FROM core.update_requests WHERE id = $(_step_num REQ 0) AND outcome = 'failed' AND report_state IN ('due', 'sent') AND detail LIKE 'Der Zwischenschritt auf $(_step_get STEP) %'")" = 1 ]
}

# step_run — ein Durchlauf: den geparkten Auftrag oeffnen und die Zwischenversion mit der installierten CLI einspielen lassen, wie von Hand. Ihr Runner
#   nimmt danach den offenen Auftrag.
step_run() {
  local from step to id tries oid now rf reason status
  [ "$(_step_get STATE)" = waiting ] && [ ! -e "$UPDATE_TICK_PAUSE_FILE" ] || return 0
  lifeagents_db_name >/dev/null
  update_lock_acquire 5 || return 0
  from="$(_step_get FROM)"; step="$(_step_get STEP)"; to="$(_step_get TARGET)"; id="$(_step_get REQ)"; tries="$(_step_num TRIES 2)"; now="$(date +%s)"
  is_release_tag "$to" && { is_release_tag "$step" || is_prerelease_tag "$step"; } || return 0
  [ "$now" -ge "$(_step_num NEXT_TRY 0)" ] && [ "$(_upg_installed_release)" = "$from" ] && [ "$(rt_master_release_tag)" = "$to" ] || return 0
  ! master_swap_pending && ! step_blocked "$from" "$step" || return 0
  oid="$(_rb_oid "$N8N_DB_NAME")" && [ -n "$oid" ] || return 0
  if [ "$oid" != "$(_step_get DB_OID)" ]; then _step_set STATE gave_up || true; return 0; fi   # still: Der Rueckweg hat selbst berichtet
  if [ "$tries" -ge 2 ] || [ "$now" -ge "$(_step_num UNTIL 0)" ]; then _step_give_up; return 0; fi

  _ur_latest
  if [ -z "$UR_LATEST" ]; then _step_later "$UR_REASON" "$tries"; return 0; fi
  # Den Auftrag aus dem Chat ersetzt der Runner danach selbst durch die Karte der neueren Version; im Terminal gab es keinen.
  if [ "$UR_LATEST" != "$to" ] && [ -z "$id" ]; then _step_give_up "${UR_LATEST} ist neuer als ${to}"; return 0; fi

  rf="$(mktemp /run/lifeagents-update-result.XXXXXX)"
  if ! { id="$(_step_open NULL)" && [ -n "$id" ]; }; then rm -f -- "$rf"; return 0; fi
  if ! _step_set REQ "$id" TRIES $((tries + 1)) REASON ''; then _step_close "$id" || true; rm -f -- "$rf"; return 0; fi
  log "Zwischenschritt: ${from} -> ${step}, danach ${to} (Auftrag ${id}, Versuch $((tries + 1)))."
  heartbeat_record loop busy "$(_ur_busy_s "$UPDATE_RUN_TIMEOUT_S")"
  LIFEAGENTS_RESULT_FILE="$rf" _ur_step "$UPDATE_RUN_TIMEOUT_S" update --version "$step"
  heartbeat_record loop ok
  status="$(_ur_result "$rf" status)"; reason="$(_ur_result "$rf" reason_code)"; rm -f -- "$rf"
  if [ "$status" = handoff ] || master_swap_pending; then return 0; fi
  case "$reason" in signature|checksum|not_found) _step_give_up "$reason"; return 0 ;; esac
  _step_later "$reason" "$tries"
  _step_close "$id" || true   # sonst naehme ihn der Tick gleich danach
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  export LANG=C.UTF-8 LC_ALL=C.UTF-8
  for f in common fetch_release update_runner; do
    # shellcheck source=/dev/null
    . "$(dirname "$0")/$f.sh"
  done
  # Aeussere Zeitgrenze wie beim Tick (update_cli): Haengt docker selbst, stuende sonst die Schleife.
  if [ -z "${LA_STEP_INNER:-}" ]; then
    export LA_STEP_INNER=1
    exec timeout --kill-after="$UPDATE_STEP_KILL_S" $((UPDATE_RUN_TIMEOUT_S + UPDATE_STEP_KILL_S + 600)) bash "$0"
  fi
  step_run
fi
