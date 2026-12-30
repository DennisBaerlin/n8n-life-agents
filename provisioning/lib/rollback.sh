# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# rollback.sh — `lifeagents rollback`: zurueck auf den Stand vor einem Update. Gesourct von upgrade_guard.sh (kein Shebang, kein
# `set -e`), damit auch eine aeltere CLI die Datei laedt.
#
# Die Sicherung entsteht neben der laufenden Datenbank; erst wenn sie ganz da ist, tauschen beide in einer Transaktion ihre Namen.
# So zeigt der App-Name immer auf eine ganze Datenbank, n8n steht nur fuer den Tausch, und ein Abbruch davor aendert nichts.
# Verworfen: umbenennen, dann unter dem App-Namen herstellen; dort muesste die Erholung eine halbe Datenbank erkennen.
#
# Vermerk RB_NOTE (KEY=wert, wird immer als Ganzes ersetzt):
#   TRY_*   der laufende Versuch, vor dem Anlegen der neuen Datenbank geschrieben. Die Kennung (oid) einer Datenbank ueberlebt das
#           Umbenennen: Traegt die App-Datenbank TRY_OID, ist getauscht.
#   uebrige Felder (dieselben Namen wie im Merkzettel des Updates) = die Daten sind zurueck, das Programm noch nicht. KEEP_DB ist die
#           beiseitegelegte Datenbank von vor dem Rueckweg; sie geht erst, wenn eine Version wirklich laeuft.
# Eine Wiederholung schreibt nur TRY_* dazu: Bricht sie ab, gilt der Stand des ersten Versuchs samt KEEP_DB weiter.
# Test: tests/mock_runtime/rollback_abort_cases.sh (Abbruch an jeder Stelle).

RB_NOTE="${RB_NOTE:-${UPGRADE_STATE_DIR}/rollback.pending}"
# Name der Sitzung: ein beendeter docker-Client laesst psql im Postgres-Container weiterlaufen, die Erholung beendet sie daran.
_RB_SESSION='dbname=postgres application_name=lifeagents-rollback'
RB_STATE=none

_rb_get() { read_env_value "$RB_NOTE" "$1" 2>/dev/null || true; }

# _rb_write <datei> <modus> — stdin nach <datei>, ganz oder gar nicht: rc 1 (volle Platte) laesst die alte Datei stehen.
_rb_write() {
  local want tmp
  want="$(cat)"; mkdir -p "$(dirname "$1")" && tmp="$(mktemp "${1}.XXXXXX")" || return 1
  if printf '%s\n' "$want" > "$tmp" && sync "$tmp" && [ "$(cat "$tmp")" = "$want" ] && chmod "$2" "$tmp" && mv -f "$tmp" "$1"; then return 0; fi
  rm -f "$tmp"; return 1
}

# _rb_set <KEY> <wert> [<KEY> <wert>…] — Felder des Vermerks in einem Schritt setzen.
_rb_set() {
  local add='' keys=''
  while [ "$#" -gt 0 ]; do add="${add}$1=$2"$'\n'; keys="${keys:+$keys|}$1"; shift 2; done
  { grep -vE "^(${keys})=" "$RB_NOTE" 2>/dev/null || true; printf '%s' "$add"; } | _rb_write "$RB_NOTE" 0600
}

# _rb_oid <datenbank> -> ihre Kennung, leer = gibt es nicht; rc 1 = Abfrage gescheitert, dann ist nichts bekannt.
_rb_oid() { pg_su_psql -X -tA -v ON_ERROR_STOP=1 -d "$_RB_SESSION" -c "SELECT oid FROM pg_database WHERE datname = '$1'" 2>/dev/null; }

# _rb_drop <datenbank> <kennung|-> — nur loeschen, wenn Name und Kennung stimmen ('-' = Name genuegt), nie die App-Datenbank. rc 0 =
#   sie ist weg oder gehoert jemand anderem.
_rb_drop() {
  local have
  [ -n "$1" ] && [ "$1" != "$N8N_DB_NAME" ] || return 1
  have="$(_rb_oid "$1")" || return 1
  [ -n "$have" ] && { [ "$2" = - ] || [ "$have" = "$2" ]; } || return 0
  pg_su_exec dropdb --if-exists --force "$1" >/dev/null 2>&1 || true
  have="$(_rb_oid "$1")" && [ -z "$have" ]
}

# _rb_rename <sql> <alt> <neu> [<alt> <neu>] — <sql> und das Umbenennen in einer Transaktion, vorher alle Sitzungen darauf beenden (eine
#   offene hielte es auf; verbindet sich inzwischen eine neue, hilft der naechste Versuch).
_rb_rename() {
  local sql="$1 ALTER DATABASE \"$2\" RENAME TO \"$3\";" names="'$2'"
  if [ "$#" -eq 5 ]; then sql="${sql} ALTER DATABASE \"$4\" RENAME TO \"$5\";"; names="${names},'$4'"; fi
  for _ in 1 2 3; do
    pg_su_psql -X -q -v ON_ERROR_STOP=1 -d "$_RB_SESSION" \
      -c "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE datname IN (${names}) AND pid <> pg_backend_pid()" \
      -c "BEGIN; ${sql} COMMIT;" >/dev/null && return 0
  done
  return 1
}

# _rb_swap <neue> <beiseite> — der Tausch. Besitzer und Zeitzone haengen an der Datenbank, nicht an ihrem Inhalt (pg_restore braechte sie
#   nur mit --create mit): die neue uebernimmt sie von der bisherigen.
_rb_swap() {
  _rb_rename "DO \$rb\$ DECLARE r record; BEGIN
    SELECT pg_get_userbyid(d.datdba) AS own, (SELECT split_part(s, '=', 2) FROM pg_db_role_setting x, unnest(x.setconfig) s
      WHERE x.setdatabase = d.oid AND x.setrole = 0 AND lower(split_part(s, '=', 1)) = 'timezone') AS tz
      INTO STRICT r FROM pg_database d WHERE d.datname = '${N8N_DB_NAME}';
    EXECUTE format('ALTER DATABASE %I OWNER TO %I', '$1', r.own);
    IF r.tz IS NOT NULL THEN EXECUTE format('ALTER DATABASE %I SET timezone = %L', '$1', r.tz); END IF; END \$rb\$;" \
    "$N8N_DB_NAME" "$2" "$1" "$N8N_DB_NAME"
}

# _rb_catch_up — was zum Stand der Daten gehoert: VERSION nennt ihr Release, der Merkzettel des zurueckgenommenen Updates geht. Genau
#   einmal (APPLIED), sonst traefe es den Merkzettel eines spaeteren Updates.
_rb_catch_up() {
  local v rel
  [ "$(_rb_get APPLIED)" != 1 ] || return 0
  v="$(lifeagents_version_marker)"; rel="$(_rb_get FROM_RELEASE)"
  [ "$(cat "$v" 2>/dev/null)" = "$rel" ] || printf '%s' "$rel" | _rb_write "$v" 0644 || return 1
  rm -f "$UPGRADE_MARKER"
  [ ! -e "$UPGRADE_MARKER" ] && _rb_set APPLIED 1
}

# _rb_settle — nach dem Tausch: aus TRY_* werden die festen Felder. Beiseite bleibt immer die Datenbank des ersten Versuchs; was eine
#   Wiederholung abloest, ist nur die Sicherung samt dem, was das falsche Programm inzwischen darauf schrieb.
#   kern.env geht zuerst, auch bei voller Platte: Mit ihr liefen die Zeitplaene des Dienstes kern auf den zurueckgeholten Daten. Danach haelt
#   er an, falls ihn nach einem Abbruch der Start des Verbunds schon mit ihr hochholte (er liest sie nur einmal); neu gestartet wartet er nur
#   noch. Geht beides nicht, bleibt TRY_* stehen, und der naechste Minuten-Lauf versucht es wieder.
_rb_settle() {
  local keep koid aside old have
  rm -f "$LA_KERN_DIR/kern.env"; kern_stop
  ! svc_is_active lifeagents-kern || svc_restart lifeagents-kern || return 1
  keep="$(_rb_get KEEP_DB)"; koid="$(_rb_get KEEP_OID)"; aside="$(_rb_get TRY_ASIDE)"; old="$(_rb_get TRY_OLD_OID)"
  if [ -n "$keep" ]; then have="$(_rb_oid "$keep")" || return 1; fi
  if [ -n "$keep" ] && [ "$have" = "$koid" ]; then _rb_drop "$aside" "$old" || return 1
  else keep="$aside"; koid="$old"; fi
  { sed -n 's/^TRY_\(BACKUP\|KEY_TABLE\|FROM_[A-Z_]*\)=/\1=/p' "$RB_NOTE"; printf 'KEEP_DB=%s\nKEEP_OID=%s\n' "$keep" "$koid"; } | _rb_write "$RB_NOTE" 0600
}

# _rb_stale — 0, wenn der Vermerk nur noch Rest ist und `rollback` alles seither mitnaehme: Der Rueckweg ist fertig (DONE), oder seit dem
#   Tausch wurde eine andere Version fertig. Der Rueckweg selbst schreibt VERSION = FROM_RELEASE, bevor er APPLIED setzt; eine andere Nummer
#   schreibt danach nur install_cli am Ende eines Laufs, und dessen Merkzettel geht erst im letzten Schritt. Nicht vergleichbare Staende
#   (dev) gelten als offen.
_rb_stale() {
  [ "$(_rb_get DONE)" != 1 ] || return 0
  [ -n "$(_rb_get KEEP_DB)" ] && [ "$(_rb_get APPLIED)" = 1 ] && [ ! -e "$UPGRADE_MARKER" ] || return 1
  case "$(release_cmp "$(_upg_installed_release)" "$(_rb_get FROM_RELEASE)" || true)" in 1|-1) return 0 ;; esac
  return 1
}

# rollback_open — 0, wenn die Daten zurueck sind und `rollback` der naechste Schritt ist: eine Frage fuer doctor und `reconfigure core`. Ein
#   Merkzettel aendert das nur, wenn schon eine neuere Version an den Daten arbeitet; das alte Release schreibt beim Einspielen selbst einen.
rollback_open() {
  [ -n "$(_rb_get KEEP_DB)" ] && ! _rb_stale && ! upgrade_open_to "$(_rb_get FROM_RELEASE)" >/dev/null
}
# upgrade_next_cmd -> update | rollback: der Befehl, der einen angefangenen Versionswechsel zu Ende bringt; leer = keiner offen. dev-Staende sind
#   nicht vergleichbar und gelten als fertig.
upgrade_next_cmd() {
  local have run
  if rollback_open; then printf rollback
  elif [ -f "$UPGRADE_MARKER" ]; then printf update
  elif [ -f "$RB_NOTE" ] && ! _rb_stale; then printf rollback
  elif have="$(_upg_installed_release)" && [ -n "$have" ] && run="$(rt_master_release_tag)"; then
    case "$(release_cmp "$run" "$have" 2>/dev/null || true)" in 1) printf update ;; -1) printf rollback ;; esac
  fi
  return 0
}

# bot_wait_tag -> die Version, auf die ein fertiger Rueckweg ging, seit dem der Bot nicht empfaengt (BOT_WAIT, _ur_rollback_done). rc 1 = keine,
#   oder ein neuer Versionswechsel ist offen: Dann gilt dessen Rat.
bot_wait_tag() {
  local v; v="$(read_env_value "${UPDATE_TICK_STATE:-${UPGRADE_STATE_DIR}/update-tick.state}" BOT_WAIT || true)"
  [ -n "$v" ] && [ -z "$(upgrade_next_cmd)" ] && printf '%s' "$v"
}

# _rb_recover [quiet] — nach einem Abbruch (Strom, Strg-C) aus Vermerk und Kennungen den Stand bestimmen und aufraeumen. RB_STATE:
#   none    nichts offen
#   undone  Versuch vor dem Tausch abgebrochen: die Daten sind, wie sie waren, n8n laeuft wieder
#   swapped die Daten sind zurueck, das Programm noch nicht
#   healed  ein Rueckweg einer aelteren Fassung war mitten im Herstellen gestorben: die Daten von davor sind wieder da
#   done    die beiseitegelegte Datenbank ist schon weg, das alte Release lief also; oder ein neueres Update ist fertig (_rb_stale)
#   unknown (rc 1) Postgres antwortet nicht oder die App-Datenbank fehlt: nichts angefasst; stuck (rc 1) = Platte voll oder der
#           Dienst kern laesst sich nicht anhalten
#   n8n geht vor jedem Vermerk wieder an. Nach dem Tausch startet es nur der Aufrufer: Vor dem Einspielen des alten Releases liefe sonst
#   das neue n8n noch einmal ueber die alten Daten.
_rb_recover() {
  local app try toid keep have undone=0
  RB_STATE=none
  if [ ! -f "$RB_NOTE" ] || [ "$(_rb_get HEAL)" = 1 ]; then _rb_old_leftover; return; fi
  RB_STATE=unknown
  pg_su_psql -X -q -v ON_ERROR_STOP=1 -d postgres -c \
    "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE application_name = 'lifeagents-rollback'" >/dev/null 2>&1 || return 1
  app="$(_rb_oid "$N8N_DB_NAME")" && [ -n "$app" ] || return 1
  try="$(_rb_get TRY_DB)"; toid="$(_rb_get TRY_OID)"
  if [ -n "$try" ] && [ "$toid" = "$app" ]; then
    _rb_settle || { RB_STATE=stuck; return 1; }
  elif [ -n "$try" ]; then
    assistant_start
    _rb_drop "$try" "${toid:--}" || return 1
    if [ -n "$(_rb_get KEEP_DB)" ]; then grep -v '^TRY_' "$RB_NOTE" | _rb_write "$RB_NOTE" 0600 || { RB_STATE=stuck; return 1; }
    else rm -f "$RB_NOTE"; RB_STATE=undone; return 0; fi
    undone=1
  fi
  keep="$(_rb_get KEEP_DB)"; have="$(_rb_oid "$keep")" || return 1
  if [ "$have" != "$(_rb_get KEEP_OID)" ] || _rb_stale; then
    _rb_drop "$keep" "$(_rb_get KEEP_OID)" && rm -f "$RB_NOTE" && RB_STATE='done'
    return
  fi
  _rb_catch_up || { RB_STATE=stuck; return 1; }
  RB_STATE=swapped
  [ "$undone" = 0 ] || _rb_set TOLD ''   # der Owner hat es noch einmal versucht: er erfaehrt, dass es wieder nicht fertig wurde
  return 0
}

# _rb_old_leftover — Aeltere Fassungen legten die App-Datenbank beiseite und stellten die Sicherung unter ihrem Namen her, ohne Vermerk.
#   Starb das mittendrin, fehlt sie oder ist halb: dann kommt die beiseitegelegte zurueck, die halbe wird nur umbenannt. "Halb" sagt
#   allein der Vergleich: pg_restore vergibt Rechte zuletzt, also hat nur die beiseitegelegte welche am Schema core.
#   HEAL im Vermerk: Stirbt es zwischen Zurueckbenennen und Start, waere sonst nichts mehr zu erkennen und n8n bliebe aus.
#   Eine ganze App-Datenbank ist der normale Weg jener Fassung (oder ein Rest davon) und bleibt, wie sie ist.
_rb_old_leftover() {
  local keep="${N8N_DB_NAME}_before_rollback" have app='' k=1 a=0
  RB_STATE=unknown
  have="$(_rb_oid "$keep")" || return 1
  if [ -n "$have" ]; then
    app="$(_rb_oid "$N8N_DB_NAME")" || return 1
    if [ -n "$app" ]; then k="$(_rb_rights "$keep")" && a="$(_rb_rights "$N8N_DB_NAME")" && [ -n "$k" ] && [ -n "$a" ] || return 1; fi
  fi
  if [ -n "$have" ] && [ "$k" != 0 ] && [ "$a" = 0 ]; then
    _rb_set HEAL 1 || true   # auch bei voller Platte: die Daten zurueckzuholen geht vor
    _upg_stop_n8n >/dev/null 2>&1 || true
    if [ -n "$app" ]; then _rb_rename '' "$N8N_DB_NAME" "${N8N_DB_NAME}_incomplete_$(date -u +%Y%m%dT%H%M%S)" "$keep" "$N8N_DB_NAME" || return 1
    else _rb_rename '' "$keep" "$N8N_DB_NAME" || return 1; fi
  elif [ "$(_rb_get HEAL)" != 1 ]; then RB_STATE=none; return 0; fi
  assistant_start; rm -f "$RB_NOTE"; RB_STATE=healed
}
_rb_rights() {
  pg_su_psql -X -tA -v ON_ERROR_STOP=1 -d "$1" -c \
    "SELECT count(*) FROM pg_namespace n CROSS JOIN LATERAL aclexplode(n.nspacl) x WHERE n.nspname = 'core' AND x.grantee <> n.nspowner" 2>/dev/null
}

# rollback_guard — provision.sh vor jeder Frage und Aenderung, auch bei offenem master-Wechsel: Ein Lauf ueber einer fehlenden oder halben
#   App-Datenbank legte sonst eine leere an bzw. baute auf der halben weiter. Still; melden darf nur der Minuten-Lauf, denn der Rueckweg
#   selbst kommt auch hier vorbei. Ein angehaltenes Postgres startet unveraendert: `up` legte es schon mit dem neuen Abbild an, also vor der
#   Sicherung; nur ohne Container (neu eingerichtet auf alten Daten) gibt es nichts zu tauschen.
rollback_guard() {
  local what='' up=svc_up
  [ -e "$(lifeagents_version_marker)" ] || return 0
  if ! svc_is_active postgresql; then
    if [ -n "$(rt_container_image "$LA_PG_CONTAINER")" ]; then up=svc_start; fi
    { "$up" postgresql && rt_wait_healthy "$LA_PG_CONTAINER" 180 && pg_wait_ready 30; } >/dev/null 2>&1 || true
  fi
  _rb_recover && return 0
  what='Die Datenbank ist nicht erreichbar'
  [ "$RB_STATE" != stuck ] || what='Ein früherer Rückweg lässt sich nicht abschließen, vermutlich ist der Speicher voll'
  result_untouched
  die_because db "${what} — Update abgebrochen, dieser Versuch hat an deinen Daten nichts geändert. Prüfen: „$(rt_master_cli_hint tty) doctor“. Danach erneut starten: „$(rt_master_cli_hint tty) update“."
}

# rollback_minute — Schritt des Minuten-Laufs unter der Update-Sperre, wenn kein master-Wechsel offen ist: einen abgebrochenen Rueckweg
#   erholen, den Owner einmal informieren, den Assistenten nie aus lassen.
rollback_minute() {
  local note=0 tag
  [ ! -f "$RB_NOTE" ] || note=1
  tag="$(_rb_get FROM_RELEASE)"; tag="${tag:-$(_rb_get TRY_FROM_RELEASE)}"
  _rb_recover || true
  case "$RB_STATE" in
    undone) _rb_tell update.rollback.undone "$tag" ;;
    healed) _rb_tell update.rollback.healed '' ;;
    swapped)
      assistant_runs || assistant_start
      if [ "$(_rb_get TOLD)" != 1 ]; then _rb_tell update.rollback.half "$(_rb_get FROM_RELEASE)"; _rb_set TOLD 1 || true; fi ;;
    unknown|stuck)
      [ "$note" = 0 ] || warn "Rückweg: Stand nicht bestimmbar (${RB_STATE}) — nichts geändert. Prüfen: $(rt_master_cli_hint) doctor"
      [ -z "$(_rb_oid "$N8N_DB_NAME" || true)" ] || assistant_runs || assistant_start ;;
    none)   # Rest einer aelteren Fassung: Ihr Rueckweg liess n8n aus, wenn der master-Wechsel gar nicht erst begann.
      [ -z "$(_rb_oid "${N8N_DB_NAME}_before_rollback" || true)" ] || assistant_runs || assistant_start ;;
  esac
  return 0
}

# rollback_text <key> <release> -> Satz aus dem Katalog in der Owner-Sprache, Befehle in der Aufruf-Form dieses Rechners.
rollback_text() {
  local t lang; lang="$(backup_kit_lang)"
  t="$(pkg_text core "$1" "$lang")"
  t="${t//"{tag}"/"$2"}"; t="${t//"{help_url}"/"$(lifeagents_help_url)"}"; t="${t//"{cli_tty}"/"$(rt_master_cli_hint tty)"}"; t="${t//"{cli}"/"$(rt_master_cli_hint)"}"
  printf '%s' "${t//"{where}"/"$(pkg_text core update.where.docker "$lang")"}"
}
_rb_tell() { notify_owner_telegram "$(rollback_text "$1" "$2")" || note "Owner konnte nicht per Telegram informiert werden."; }

# rollback_finish — nach einem fertigen Lauf (upgrade_finish, auch ein neueres Update): Antwortet der Assistent mit dem Release des laufenden
#   master, geht die beiseitegelegte Datenbank samt Vermerk. DONE zuerst: Stirbt es beim Loeschen, raeumt die naechste Erholung weiter. Fehlt ein Paket
#   oder laeuft der Dienst nicht vollstaendig (provision.sh, status=partial), ist der Rueckweg nicht fertig; MISSING merkt sich, was fehlt.
rollback_finish() {
  [ -n "$(_rb_get KEEP_DB)" ] && _upg_is_release "${RELEASE_TAG:-}" rt_master_release_tag || return 0
  if [ -n "${FAILED_PACKAGES:-}" ]; then _rb_set MISSING "$FAILED_PACKAGES" || true; return 0; fi
  assistant_ready 60 || { warn "Dein Assistent meldet sich noch nicht bereit — die Daten von vor dem Rückweg bleiben deshalb aufgehoben."; return 0; }
  if _rb_set DONE 1 && _rb_drop "$(_rb_get KEEP_DB)" "$(_rb_get KEEP_OID)"; then rm -f "$RB_NOTE"; fi
  return 0
}

# rollback_package_done <anzeigename> — pkg_install_one: `package install` hat ein Paket nachgeholt. War es das letzte, das dem Rueckweg fehlte,
#   ist er fertig; ein weiteres `rollback` naehme nur noch alles seither mit. Ein ganzer Lauf (haelt die Sperre) entscheidet an seinem Ende selbst.
rollback_package_done() {
  local left
  [ -n "$(_rb_get MISSING)" ] && [ "${LIFEAGENTS_UPDATE_LOCK_HELD:-0}" != 1 ] && update_lock_acquire 30 || return 0
  if [ -e "$UPGRADE_MARKER" ] || [ -n "$(_rb_get TRY_DB)" ]; then return 0; fi
  left=", $(_rb_get MISSING), "; left="${left/", $1, "/, }"; left="${left#, }"; left="${left%, }"
  if [ -n "$left" ]; then _rb_set MISSING "$left" || true; return 0; fi
  RELEASE_TAG="$(_upg_installed_release)" rollback_finish
  [ -f "$RB_NOTE" ] || ok "Damit ist auch der Rückweg auf die vorige Version fertig."
}

# _upg_carry_backup_keys <bisherige-db> — die hergestellte Datenbank (N8N_DB_NAME des Aufrufs) traegt die Schluessel-Zeilen von VOR dem
#   Update. Hat seither ein Restore einen Schluessel vom Notfallblatt uebernommen, galte sonst wieder der alte und das Blatt
#   waere falsch. Darum: alle Zeilen der bisherigen uebernehmen, ihr aktiver bleibt der aktive; ein abweichender
#   aktiver der hergestellten DB wird prev-Zeile (nichts geht verloren). Werte laufen nur ueber stdin (\set), nie argv.
#   rc 0 auch, wenn eine der beiden DBs keine core.backup_key hat (v0.1.0-Bestand: core.secret, nichts zu tun).
_upg_carry_backup_keys() {
  local from="$1" rows k v i=0 drv=''
  [ "$(pg_su_psql -X -tA -d "$from" -c "SELECT to_regclass('core.backup_key') IS NOT NULL" 2>/dev/null)" = t ] || return 0
  [ "$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT to_regclass('core.backup_key') IS NOT NULL" 2>/dev/null)" = t ] || return 0
  rows="$(pg_su_psql -v ON_ERROR_STOP=1 -X -tA -F $'\t' -d "$from" -c \
    "SELECT key, value FROM core.backup_key WHERE value !~ '[[:space:]]' AND value <> '' ORDER BY key")" || return 1
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    drv="${drv}$(psql_setvar "ck$i" "$k")"$'\n'"$(psql_setvar "cv$i" "$v")"$'\n'
    if [ "$k" = "$BACKUP_KEY_NAME" ]; then
      drv="${drv}$(psql_setvar ca "$v")"$'\n'
      drv="${drv}INSERT INTO core.backup_key(key, value) SELECT '${BACKUP_KEY_PREV_PREFIX}' || to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYYMMDD\"T\"HH24MISSUS'), value FROM core.backup_key WHERE key = '${BACKUP_KEY_NAME}' AND value <> :'ca' AND NOT EXISTS (SELECT 1 FROM core.backup_key x WHERE x.value = core.backup_key.value AND x.key <> '${BACKUP_KEY_NAME}');"$'\n'
    fi
    drv="${drv}INSERT INTO core.backup_key(key, value) VALUES (:'ck$i', :'cv$i') ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now() WHERE core.backup_key.key = '${BACKUP_KEY_NAME}';"$'\n'
    i=$((i + 1))
  done <<<"$rows"
  printf 'BEGIN;\n%sCOMMIT;\n' "$drv" | psql_superuser_driver -q >/dev/null
}

# _rb_plan — wohin es zurueckgeht, in die Variablen des Aufrufers: mode (data = Daten und Programm, program = nur das Programm), src
#   backup from_rel ktab from_img from_compose. rc 1 = keine Sicherung. Quelle: _upg_rollback_src.
#   program: Ohne offenes Update ist VERSION der Stand der Daten. Laeuft darueber ein neuerer master, hielt das Update vor jeder Aenderung
#   an (es fehlte eine Angabe); die juengste Sicherung gehoert dann zu einem frueheren Update und naehme alles seither mit.
_rb_plan() {
  local have run rc=0
  mode=data; from_img=''; from_compose=''
  src="$(_upg_rollback_src)"
  if [ "$src" != "$UPGRADE_MARKER" ] && [ "$src" != "$RB_NOTE" ]; then
    have="$(_upg_installed_release)"; run="$(rt_master_release_tag)" || rc=$?
    [ "$rc" -ne 2 ] || [ -z "$have" ] || die "Die Version des laufenden Programms ist nicht feststellbar — Rückweg abgebrochen, es wurde nichts geändert. In ein paar Minuten erneut starten: „${cli} rollback“."
    if [ "$rc" -eq 0 ] && [ "$(release_cmp "$run" "$have" 2>/dev/null || true)" = 1 ]; then
      mode=program; src=''; backup=''; ktab=''; from_rel="$have"; from_compose="${UPGRADE_STATE_DIR}/rollback.compose.yml"
      from_img="$(_upg_master_of "$have" "$from_compose")" \
        || die "Das Programm der Version ${have} ist auf diesem Rechner nicht mehr eindeutig zu finden — kein Rückweg, es wurde nichts geändert. Vorwärts geht es mit „${cli} update“."
      return 0
    fi
  fi
  if [ "$src" = "$UPGRADE_MARKER" ] || [ "$src" = "$RB_NOTE" ]; then backup="$(read_env_value "$src" BACKUP || true)"; else backup="${src%.meta}"; fi
  [ -n "$backup" ] && [ -s "$backup" ] && [ -n "$src" ] && [ -r "$src" ] || return 1
  from_rel="$(read_env_value "$src" FROM_RELEASE || true)"
  ktab="$(read_env_value "$src" KEY_TABLE || true)"
  from_img="$(read_env_value "$src" FROM_MASTER_IMAGE || true)"; from_compose="$(read_env_value "$src" FROM_COMPOSE || true)"
}

# upgrade_rollback — `lifeagents rollback`: der gefuehrte Rueckweg (fuehrt aus, was upgrade_rollback_hint druckt). Zeigt, was passiert, und
#   fragt nach (nur mit Terminal: Daten seit der Sicherung gehen verloren -> nie automatisch, auch nicht aus dem Chat).
#   Braucht: common.sh, master_swap.sh.
upgrade_rollback() {
  # --yes fuer einen Aufruf per `docker exec` ohne Terminal (Aufrufer: CI genericity.yml). Das "rollback" der Start-App ist
  # etwas anderes (nimmt das Journal der Einrichtung zurueck) und ruft dies nicht auf.
  local assume_yes=0
  # Optionen vor allem anderen pruefen: eine vertippte Option darf den Rueckweg nie starten.
  case "${1:-}" in
    '') ;;
    --help|-h)
      printf '%s\n' 'Usage: lifeagents rollback [--yes]' \
        '  Nach einem gescheiterten Update: Daten von vor dem Update herstellen und den vorherigen Stand einspielen.' \
        '  Was seit der Sicherung gespeichert wurde, geht verloren; fragt vorher nach. Braucht root.' \
        '  --yes  ohne Rückfrage (Aufruf ohne Terminal)' >&2
      return 0 ;;
    --yes) assume_yes=1 ;;
    *) die "Unbekannte Option für rollback: $1 — es wurde nichts geändert (lifeagents rollback --help)." ;;
  esac
  [ "$#" -le 1 ] || die "Zu viele Angaben für rollback — es wurde nichts geändert (lifeagents rollback --help)."
  require_root
  lifeagents_db_name >/dev/null
  local mode src backup from_rel ktab from_img from_compose key choice when tz asked cli
  cli="$(rt_master_cli_hint tty)"
  _rb_plan || die "Keine Sicherung von vor einem Update gefunden (${UPGRADE_BACKUP_DIR}) — ein Rückweg ist nicht möglich."
  if _release_is_gone "$from_rel"; then
    die "Der vorherige Stand ${from_rel} stammt aus der Zeit vor ${RELEASE_HISTORY_START} und ist im öffentlichen Repo nicht ladbar — kein Rückweg. Die Sicherung bleibt unter ${backup}."
  fi
  # Der vorherige Stand ist das vorherige master-Image samt compose.yml (Merkzettel), kein Release-Download -> auch ein
  # Stand mit FROM_RELEASE=dev kommt zurueck (die Nummer liefert dann sein Abbild, siehe unten). Fehlt das Image oder ist die
  # Versionsangabe unbrauchbar, gilt die strenge Release-Pruefung (bricht vor jeder Aenderung ab).
  if [ "$mode" = data ] && ! _upg_compose_can_rollback "$src"; then
    case "$from_rel" in
      v[0-9]*) is_release_tag "$from_rel" || is_prerelease_tag "$from_rel" || die "Vorherige Version '${from_rel}' ist kein Release — kein automatischer Rückweg." ;;
      *) die "Vorherige Version unbekannt ('${from_rel:-?}') — kein automatischer Rückweg (Einzelschritte: docs/reference/provisioning.md *Versionswechsel*)." ;;
    esac
  fi
  when=''
  if [ "$mode" = program ]; then
    printf '\n  Rückweg auf %s\n  Das letzte Update hat an deinen Daten nichts geändert. Zurück geht nur das Programm.\n  Deine Daten bleiben, wie sie sind.\n\n' "$from_rel" >&2
  else
    tz="$(read_env_value "$(lifeagents_env_file core)" HOUSEHOLD_TIMEZONE 2>/dev/null || true)"   # der master selbst laeuft in UTC
    when="$(TZ="${tz:-Europe/Berlin}" date -r "$backup" '+%d.%m.%Y %H:%M' 2>/dev/null || printf '?')"
    printf '\n  Rückweg auf %s\n  Die Daten werden auf den Stand der Sicherung vom %s zurückgesetzt:\n    %s\n  Alles, was seitdem gespeichert wurde, geht dabei verloren.\n\n' \
    "$from_rel" "$when" "$backup" >&2
  fi
  if [ "$assume_yes" -eq 1 ]; then choice=yes
  else choice="$(_upg_rollback_confirm "$from_rel")"; fi
  [ "$choice" = yes ] || die "Abgebrochen — es wurde nichts geändert (der Rückweg braucht ein Terminal für die Bestätigung)."

  update_lock_acquire 30 || die_because locked "Gerade läuft ein Update oder eine Einrichtung — danach erneut starten."
  if master_swap_pending || rt_core_changing; then
    die_because locked "Gerade wird eine Version gewechselt oder der Assistent eingerichtet — es wurde nichts geändert. In ein paar Minuten erneut starten: „${cli} rollback“."
  fi
  # Erst jetzt steht fest, was ein frueherer, abgebrochener Rueckweg hinterliess: Ziel neu bestimmen, bestaetigt ist nur das gezeigte.
  asked="${mode}|${backup}|${from_rel}"
  _rb_recover || die_because db "Der Stand der Datenbank ist nicht feststellbar — Rückweg abgebrochen, es wurde nichts geändert. Prüfen: „${cli} doctor“."
  _rb_plan && [ "${mode}|${backup}|${from_rel}" = "$asked" ] \
    || die "Inzwischen hat sich geändert, wohin der Rückweg führt — es wurde nichts zurückgesetzt. Erneut starten: „${cli} rollback“."
  if [ "$mode" = data ]; then
    case "$ktab" in core.secret) ;; *) ktab=core.backup_key ;; esac
    [ -n "$(backup_key_read "$ktab" 2>/dev/null || true)" ] || die "Sicherungsschlüssel nicht lesbar (${ktab}) — Rückweg abgebrochen, es wurde nichts geändert."
    # Alle gespeicherten Schluessel: hat seit dem Update ein Restore einen Schluessel vom Notfallblatt uebernommen, ist der
    # Schluessel dieser Sicherung jetzt eine prev-Zeile.
    gpg_sym_decrypt_any "$backup" /dev/null "$ktab" \
      || die "Die Sicherung lässt sich mit keinem gespeicherten Schlüssel öffnen (beschädigt?) — Rückweg abgebrochen, es wurde nichts geändert."
    key="$_BK_HIT_KEY"
  fi

  # Der vorherige Stand IST das vorherige master-Image (lief hier schon, per Digest festgelegt) samt seiner compose.yml aus
  # dem Merkzettel; beides muss vor jeder Aenderung bereitliegen.
  [ -n "$from_img" ] && [ -r "$from_compose" ] \
    || die "Der Merkzettel nennt kein vorheriges Programm-Paket (FROM_MASTER_IMAGE/FROM_COMPOSE) — kein automatischer Rückweg, es wurde nichts geändert."
  rt_image_ensure "$from_compose" "$from_img" \
    || die_because net "Die vorherige Version ließ sich nicht herunterladen (keine Internet-Verbindung oder zu wenig Speicherplatz?) — Rückweg abgebrochen, es wurde nichts geändert. Beides prüfen, dann 'lifeagents rollback' erneut starten."
  # Ein Merkzettel aelterer Fassungen konnte ein anderes Programm nennen; es faende Daten vor, die nicht zu ihm passen.
  _upg_is_release "$from_rel" rt_image_release_tag "$from_img" \
    || die "Das gemerkte Programm-Paket gehört nicht zu ${from_rel} — Rückweg abgebrochen, es wurde nichts geändert. Vorwärts geht es mit „${cli} update“."
  # Auch die Dienste des vorherigen Stands (nach einem Versionssprung ein anderes n8n): fehlte eines erst beim Einspielen,
  # waeren die Daten schon zurueckgesetzt.
  rt_target_images "$from_compose" "$from_img" \
    || die_because net "Teile der vorherigen Version ließen sich nicht herunterladen (keine Internet-Verbindung oder zu wenig Speicherplatz?) — Rückweg abgebrochen, es wurde nichts geändert. Beides prüfen, dann 'lifeagents rollback' erneut starten."
  # Gesetz Versionsnummer (common.sh): ein Ziel ohne Nummer (Merkzettel aus einem dev-Stand) nimmt die seines Abbilds; sonst
  # braeche release_tag_resolve das Einspielen erst ab, nachdem die Daten schon zurueckgesetzt sind.
  if [ "$(_install_profile)" = release ] && ! version_is_named "$from_rel"; then
    from_rel="$(rt_image_release_tag "$from_img")" \
      || die_because no_version "Der vorherige Stand trägt keine Versionsnummer, auch sein Programm-Paket nicht — Rückweg abgebrochen, es wurde nichts geändert."
  fi
  # Auch wenn nur das Programm zurueckgeht: Die vorherige Version meldet den Bot neu bei Telegram an, sonst bliebe er danach stumm.
  telegram_reachable \
    || die_because telegram "Telegram antwortet nicht — Rückweg abgebrochen, es wurde nichts geändert. Internetverbindung prüfen; ist sie in Ordnung, hat vielleicht Telegram eine Störung. Später erneut starten: „${cli} rollback“."
  [ "$mode" = program ] || _rb_space_check

  local rc=0
  # shellcheck disable=SC2030  # RB_OK gilt nur in der Teilschale, dort liest sie auch _rb_trap
  ( RB_OK=0; trap '_rb_trap' EXIT; [ "$mode" = program ] || _rb_data; _rb_program && RB_OK=1 ) || rc=1
  return "$rc"
}

# _rb_trap — Ende der Teilschale, auch durch Strg-C oder ein Signal (dann kann $? 0 sein, darum RB_OK): aufraeumen und den Stand nennen.
_rb_trap() {
  # shellcheck disable=SC2031
  [ "$RB_OK" != 1 ] || return 0
  trap '' INT TERM HUP
  _rb_recover || true
  case "$RB_STATE" in
    undone|none) err "Es wurde nichts geändert, dein Assistent läuft weiter wie bisher. Noch einmal versuchen: „${cli} rollback“." ;;
    swapped)
      assistant_start; _rb_set TOLD 1 || true
      err "Deine Daten sind auf dem Stand vom ${when}, das Programm ${from_rel} ist noch nicht vollständig eingespielt. Noch einmal starten: „${cli} rollback“." ;;
    *) assistant_start
       err "Der Rückweg wurde unterbrochen; dein Assistent räumt in den nächsten Minuten selbst auf und meldet sich. Prüfen: „${cli} doctor“." ;;
  esac
  exit 1
}

# _rb_space_check — die Sicherung entsteht neben der laufenden Datenbank, beide liegen kurz auf demselben Volume. Dazu
#   das Schreibprotokoll (WAL): bis max_wal_size (1 GB), und laeuft es voll, stuerzt Postgres ab. Unbekannt = weiter.
_rb_space_check() {
  local need free
  need="$(rt_app_db_mb)"; need=$((need + (need < 1024 ? need : 1024))); free="$(pg_su_exec df -Pm /var/lib/postgresql/data 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [ "$need" -gt 0 ] && [[ $free =~ ^[0-9]+$ ]] && [ "$free" -lt "$need" ]; then
    die_because disk "Zu wenig freier Speicher für den Rückweg: ${free} MB frei, ${need} MB nötig — es wurde nichts geändert. Platz schaffen, dann erneut starten: „${cli} rollback“."
  fi
}

# _rb_data — die Daten zurueck (Teilschale von upgrade_rollback, mit deren Variablen). Bis zum Tausch laeuft der Assistent weiter bzw. geht wieder an.
_rb_data() {
  local app="$N8N_DB_NAME" ts new aside old oid
  ts="$(date -u +%Y%m%dT%H%M%S)"; new="${app}_rollback_${ts}"
  # Der erste Versuch behaelt den festen Namen (genericity.yml prueft, dass er am Ende weg ist); ist er vom Rest einer aelteren Fassung belegt, bleibt der liegen.
  aside="${app}_before_rollback"
  if [ -n "$(_rb_get KEEP_DB)" ]; then aside="${app}_replaced_${ts}"
  else oid="$(_rb_oid "$aside")" || die "Die Datenbank antwortet nicht."; [ -z "$oid" ] || aside="${aside}_${ts}"; fi
  old="$(_rb_oid "$app")" && [ -n "$old" ] || die "Die Datenbank antwortet nicht."
  _rb_set TRY_DB "$new" TRY_OID '' TRY_OLD_OID "$old" TRY_ASIDE "$aside" TRY_BACKUP "$backup" TRY_KEY_TABLE "$ktab" \
          TRY_FROM_RELEASE "$from_rel" TRY_FROM_MASTER_IMAGE "$from_img" TRY_FROM_COMPOSE "$from_compose" \
    || die "Der Rückweg lässt sich nicht vermerken, vermutlich ist der Speicher voll."
  log "Sicherung vom ${when} neben der laufenden Datenbank herstellen (dein Assistent läuft so lange weiter) ..."
  { pg_su_exec createdb --maintenance-db="$_RB_SESSION" -E UTF8 --locale=C.UTF-8 -T template0 "$new" >&2 \
    && oid="$(_rb_oid "$new")" && [ -n "$oid" ] && _rb_set TRY_OID "$oid"; } \
    || die "Die neue Datenbank ließ sich nicht anlegen (Speicher voll?)."
  _rb_restore "$new" || die "Herstellen der Sicherung fehlgeschlagen. Diagnose: $(svc_logs_hint postgresql 50)"
  # Die Sicherung eines Updates aus dem Chat entstand mitten in dessen Auftrag; offen meldete ihn der naechste Minuten-Lauf als unterbrochen. superseded
  # bleibt still, auch in doctor. Die Tabelle ist die der alten Version. Dieselbe Anweisung: tests/db/core/test_fn_update_requests.sql, Abschnitt 20.
  pg_su_psql -X -q -v ON_ERROR_STOP=1 -d "$new" -c "UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded' WHERE finished_at IS NULL" >/dev/null </dev/null \
    || warn "Der alte Update-Auftrag ließ sich nicht schließen. Meldet dein Assistent gleich ein unterbrochenes Update, brauchst du nichts zu tun."
  log "Den Assistenten kurz anhalten und die Datenbank tauschen ..."
  svc_stop n8n 2>/dev/null || true
  ! svc_is_active n8n || die "n8n ließ sich nicht anhalten."
  kern_stop   # der Tausch beendet seine Sitzungen, aber er verbaende sich sofort neu
  ! svc_is_active lifeagents-kern || die "Der Dienst kern ließ sich nicht anhalten."
  N8N_DB_NAME="$new" _upg_carry_backup_keys "$app" \
    || die "Die Sicherungs-Schlüssel ließen sich nicht in die wiederhergestellten Daten übernehmen."
  _rb_swap "$new" "$aside" || die "Die Datenbank ließ sich nicht tauschen (noch Verbindungen?)."
  { _rb_settle && _rb_catch_up; } || die "Der Rückweg lässt sich nicht vermerken, vermutlich ist der Speicher voll."
  ok "Daten vom ${when} wiederhergestellt."
}

# _rb_restore <datenbank> — ohne `-1`: eine einzige Transaktion hielte fast die Haelfte aller Sperren von Postgres.
_rb_restore() {
  local st
  gpg_sym_decrypt "$key" "$backup" | pg_su_stdin pg_restore -e -d "$1"
  st=("${PIPESTATUS[@]}")
  [ "${st[0]}" -eq 0 ] && [ "${st[1]}" -eq 0 ]
}

# _rb_program — jetzt das Programm: den master auf das vorherige Image wechseln (lib/master_swap.sh, Modus rollback, Downgrade erlaubt);
#   der vorherige master spielt danach seinen Stand ein, schliesst ab und loescht die beiseitegelegte DB. Laeuft schon das vorherige
#   Image (kein Image-Wechsel seitdem), spielt dieser master den Stand direkt ein.
_rb_program() {
  local rc=0 rf status done_text; done_text="$(rollback_text "update.rollback.${mode}_done" "$from_rel")"
  done_text="${done_text//"{when}"/"$when"}"
  if [ "$from_img" != "${LA_MASTER_IMAGE:-}" ]; then
    LIFEAGENTS_ALLOW_DOWNGRADE=1 LIFEAGENTS_UPDATE_REQUEST_ID='' SWAP_DROP_DB_AFTER="$(_rb_get KEEP_DB)" SWAP_NOTIFY="$done_text" \
      master_swap_begin "$from_rel" "$from_compose" "$from_img" rollback || return 1
    [ ! -f "$RB_NOTE" ] || _rb_set TOLD 1 || true   # ab hier meldet der Minuten-Lauf, wie der Wechsel ausging
    ok "$([ "$mode" = program ] || printf 'Daten zurück. ')Der vorherige Stand ${from_rel} wird gerade eingespielt (docker logs $(rt_master_container))."
    return 0
  fi
  # Vor dem Einspielen: Danach liegt hier der Baum der vorherigen Version.
  # shellcheck source=/dev/null  # update_runner.sh laedt seinerseits diese Datei: shellcheck liefe im Kreis
  declare -F _ur_rollback_done >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/update_runner.sh"
  log "Vorherigen Stand ${from_rel} einspielen ..."
  rf="$(mktemp /tmp/lifeagents-update-result.XXXXXX)" || return 1
  RELEASE_TAG="$from_rel" LIFEAGENTS_ALLOW_DOWNGRADE=1 LIFEAGENTS_RESULT_FILE="$rf" bash "${MASTER_IMAGE_TREE}/provisioning/provision.sh" </dev/null || rc=$?
  status="$(read_env_value "$rf" status || true)"; rm -f -- "$rf"
  # Ein Lauf kann mit Exit 0 enden und doch unvollstaendig sein (partial, held).
  [ "$status" = ok ] || rc="${rc/#0/1}"
  # Eine aeltere Fassung kennt den Vermerk nicht: dann raeumt dieser Lauf.
  [ "$rc" -ne 0 ] || [ ! -f "$RB_NOTE" ] || RELEASE_TAG="$from_rel" rollback_finish
  if [ "$rc" -ne 0 ] || [ -f "$RB_NOTE" ]; then warn "Das Einspielen von ${from_rel} ist nicht fertig geworden (Exit ${rc})."; return 1; fi
  RB_OK=1   # ab hier ist nur noch der Bot offen, ein Strg-C aendert daran nichts
  _ur_rollback_done "$from_rel" "$done_text"
}
