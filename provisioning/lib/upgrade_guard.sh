# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# upgrade_guard.sh — Schutz fuer Versionswechsel auf Bestands-Instanzen (n8n-/PostgreSQL-Image, Release).
# Gesourct von provision.sh (kein Shebang, kein `set -e` — erbt den Error-Mode des Top-Skripts).
#
# Warum: n8n migriert beim ersten Start einer neuen Version seine Tabellen (nicht automatisch umkehrbar, nur
# `n8n db:revert` je Migration), und n8n + alle lifeagents-Schemas liegen in einer Datenbank (N8N_DB_NAME).
# Darum „erst sichern, dann aendern" (Muster GitLab Omnibus: Auto-Backup vor jedem Paket-Upgrade):
#   upgrade_detect   — gibt es etwas zu schuetzen? (Image-Wechsel von n8n oder PostgreSQL oder Release-Wechsel auf einer Instanz
#                      mit DB, oder ein unvollendeter frueherer Tausch = Merkzettel vorhanden)
#   upgrade_prepare  — vor install_postgres: Merkzettel -> laufende Ausfuehrungen abwarten -> n8n stoppen ->
#                      ganze DB per pg_dump -Fc verschluesselt sichern (common.sh gpg_sym_encrypt, core.backup_key).
#                      Danach tauschen install_postgres/install_n8n die Container bei stehendem n8n; install_n8n_unit
#                      startet + wartet hart auf /healthz/readiness (UPGRADE_ACTIVE).
#   upgrade_finish   — nach install_cli: Merkzettel weg, Sicherungen bis auf die letzten UPGRADE_KEEP raeumen. Vorher sind
#                      die Daten halb umgebaut und VERSION nennt noch den alten Stand; ein Lauf ohne Merkzettel sicherte dann die
#                      halb umgebauten Daten, und der Rueckweg naehme diese Sicherung.
# VERSION ist der Stand der Daten; das Programm dazu ist das lokale master-Abbild mit dieser Nummer. Welches Abbild gerade
# laeuft, sagt darueber nichts: Nach einem gescheiterten Update ist das schon das neue.
# Der Merkzettel (upgrade.pending) haelt den Zustand ueber Abbrueche: existiert er, setzt jeder Wiederholungslauf
# die Sicherung voraus (fehlt sie, wird sie gezogen, solange noch nichts getauscht ist: SWAPPING) und startet n8n + Gateway neu.
# Rueckweg bewusst manuell (upgrade_rollback_hint -> `lifeagents rollback` mit Rueckfrage): ein automatisches Zurueckspielen
# auf eine halb migrierte DB waere riskanter als ein Mensch im Loop.
# Ein normales Update ohne Versionswechsel beruehrt nichts davon (kein Stopp, keine Sicherung).
# Reads globals: PG_VERSION, N8N_DB_NAME, N8N_PORT, N8N_OWNER_ENV_FILE, LA_N8N_IMAGE, LA_PG_IMAGE, LA_MASTER_IMAGE.

UPGRADE_STATE_DIR="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}"
UPGRADE_MARKER="${UPGRADE_STATE_DIR}/upgrade.pending"
# Auf dem Volume var_la — das Container-Dateisystem des master verschwindet mit jedem Image-Wechsel (Rueckweg!).
UPGRADE_BACKUP_DIR="${UPGRADE_BACKUP_DIR:-/var/lib/lifeagents/backups}"
UPGRADE_KEEP=2
UPGRADE_DRAIN_SECS="${UPGRADE_DRAIN_SECS:-120}"
UPGRADE_ACTIVE=0      # 1 = dieser Lauf tauscht Versionen (oder setzt einen abgebrochenen Tausch fort)
UPGRADE_CHANGES=''    # von upgrade_detect gefuellt: eine Zeile je anstehendem Tausch
RELEASE_HISTORY_START="v0.35.0"   # erstes Release im Repo; aeltere Tags sind dort nicht ladbar (Repo ohne Historie)

# _release_is_gone <tag> — 0, wenn <tag> ein reines oder Vorab-Tag vor RELEASE_HISTORY_START ist (also nicht mehr ladbar).
#   Vergleich per release_cmp wie _refuse_downgrade: bewusst ohne DB, der Rueckweg muss auch bei einer kaputten DB laufen.
_release_is_gone() { [ "$(release_cmp "$1" "$RELEASE_HISTORY_START" 2>/dev/null)" = -1 ]; }

# _upg_n8n_version -> Version des laufenden n8n-Containers (vor dem Tausch = die alte, nicht die des Pins; leer, wenn er
#   nicht laeuft). Gecacht: der n8n-CLI-Start dauert Sekunden, und preflight, upgrade_detect und upgrade_prepare fragen vor
#   dem Tausch mehrfach.
_UPG_N8N_VER=''
_UPG_N8N_VER_SET=0
_upg_n8n_version() {
  if [ "$_UPG_N8N_VER_SET" -eq 0 ]; then
    if svc_is_active n8n; then _UPG_N8N_VER="$(n8n_exec n8n --version 2>/dev/null || true)"; fi
    _UPG_N8N_VER_SET=1
  fi
  printf '%s' "$_UPG_N8N_VER"
}

# _upg_changes -> eine Zeile je anstehendem Tausch (leer = nichts zu tun).
_upg_changes() {
  _upg_changes_compose
  _upg_release_change
  return 0
}

# _upg_changes_compose — Image des laufenden Containers != Pin der compose.yml im master (n8n, Postgres). Die
#   Node-Version steckt im n8n-Image (ein Tausch kommt als n8n-Image-Wechsel). Ein noch nie angelegter Container ist
#   kein Tausch (Erstinstallation).
_upg_changes_compose() {
  local cur
  cur="$(rt_container_image "$LA_N8N_CONTAINER" || true)"
  if [ -n "$cur" ] && [ -n "${LA_N8N_IMAGE:-}" ] && [ "$cur" != "$LA_N8N_IMAGE" ]; then printf 'n8n-Image %s -> %s\n' "$cur" "$LA_N8N_IMAGE"; fi
  cur="$(rt_container_image "$LA_PG_CONTAINER" || true)"
  if [ -n "$cur" ] && [ -n "${LA_PG_IMAGE:-}" ] && [ "$cur" != "$LA_PG_IMAGE" ]; then printf 'PostgreSQL-Image %s -> %s\n' "$cur" "$LA_PG_IMAGE"; fi
  return 0
}

# _upg_release_change — Release-Wechsel (Update im Chat; GitLab Omnibus sichert vor jedem Paket-Upgrade): ein neues Release
#   bringt Schema-Migrationen mit, die sich nicht automatisch umkehren -> auch ohne Image-Wechsel erst sichern. So hat jeder Rueckweg (lifeagents rollback) eine Sicherung von direkt davor. Erneut anwenden
#   (gleiches Tag) sichert nicht.
_upg_release_change() {
  local cur
  cur="$(_upg_installed_release)"
  if [ -n "$cur" ] && [ -n "${RELEASE_TAG:-}" ] && [ "$RELEASE_TAG" != dev ] && [ "$cur" != "$RELEASE_TAG" ]; then
    printf 'Release %s -> %s\n' "$cur" "$RELEASE_TAG"
  fi
  return 0
}

# _upg_installed_release -> das installierte Release- oder Vorab-Tag (VERSION), leer bei dev/keinem. Ein Wechsel ab einem
#   Vorab-Stand ist ein Release-Wechsel wie jeder andere: erst sichern.
_upg_installed_release() {
  local v
  v="$(cat "$(lifeagents_version_marker)" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
  if is_release_tag "$v" || is_prerelease_tag "$v"; then printf '%s' "$v"; fi
  return 0
}

# _upg_db_exists — 0, wenn die App-DB existiert; 1 = Erstinstallation, nichts zu schuetzen. Gibt es schon eine VERSION, ist
#   eine unerreichbare Datenbank ein Defekt und nie eine Erstinstallation (sonst liefe der Umbau ohne Sicherung).
_upg_db_exists() {
  local out
  if ! svc_is_active postgresql \
     || ! out="$(pg_su_psql -X -tAc "SELECT 1 FROM pg_database WHERE datname='${N8N_DB_NAME}'" 2>/dev/null)"; then
    [ ! -e "$(lifeagents_version_marker)" ] \
      || die_because db "Die Datenbank ist nicht erreichbar, also ist keine Sicherung möglich — Update abgebrochen, dieser Versuch hat an deinen Daten nichts geändert. Prüfen: „$(rt_master_cli_hint tty) doctor“. Danach erneut starten: „$(rt_master_cli_hint tty) update“."
    return 1
  fi
  [ "$out" = 1 ]
}

# _upg_load_backup_key — Sicherungsschluessel nach _UPG_KEY, seine Tabelle nach _UPG_KEY_TABLE (direkt rufen, nicht in
# $(…) — die Globals muessen im Aufrufer ankommen). rc 0 = gelesen (_UPG_KEY leer = es gibt noch keine Schluessel-Tabelle
# bzw. -Zeile -> die Erstinstallation kam nie bis zum Owner-Bootstrap, keine Nutzerdaten); rc 1 = nicht lesbar -> der
# Aufrufer bricht ab (nie still "ohne Sicherung" weiter). Vor core:V006 hiess die Tabelle core.secret (v0.1.0-Bestand;
# die Umbenennung laeuft erst in apply_schema, also NACH der Sicherung).
_UPG_KEY=''
_UPG_KEY_TABLE=''
_upg_load_backup_key() {
  local tables t
  _UPG_KEY=''; _UPG_KEY_TABLE=''
  tables="$(pg_su_psql -v ON_ERROR_STOP=1 -X -tA -d "$N8N_DB_NAME" -c \
    "SELECT concat_ws(' ', CASE WHEN to_regclass('core.backup_key') IS NOT NULL THEN 'core.backup_key' END,
                           CASE WHEN to_regclass('core.secret') IS NOT NULL THEN 'core.secret' END)" 2>/dev/null)" || return 1
  # Erste Tabelle mit Schluessel gewinnt (zwischen Init und V006 koennen beide existieren, der Wert steht in core.secret).
  for t in $tables; do
    _UPG_KEY="$(backup_key_read "$t" 2>/dev/null)" || return 1
    if [ -n "$_UPG_KEY" ]; then _UPG_KEY_TABLE="$t"; return 0; fi
  done
  return 0
}

# _upg_has_user_data — 0, wenn die Instanz echte Daten traegt (das core-Schema existiert = apply_schema lief, der
# Owner-Bootstrap legt den Schluessel im selben Lauf direkt danach an). Fehlt dann der Schluessel, ist das ein Defekt,
# keine "nie abgeschlossene Erstinstallation" -> nie still ohne Sicherung weiter.
_upg_has_user_data() {
  [ "$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT to_regnamespace('core') IS NOT NULL" 2>/dev/null)" = t ]
}

# _upg_new_backup_path -> Zieldatei einer neuen Sicherung (Versionsname: welches n8n die DB beschrieb).
_upg_new_backup_path() {
  printf '%s/pre-upgrade-n8n-%s-%s.dump.gpg' "$UPGRADE_BACKUP_DIR" "$(_upg_n8n_version || true)" "$(date -u +%Y%m%dT%H%M%SZ)"
}

# _upg_drain — laufende Ausfuehrungen begrenzt abwarten (UPGRADE_DRAIN_SECS), damit ein Agenten-Lauf nicht mitten im
# Schritt abbricht. Wartende HITL-Bestaetigungen (status=waiting) ueberleben den Stopp ohnehin (in der DB persistiert).
# Ohne API-Key oder ohne laufendes n8n: nichts abzuwarten. Die "Bot denkt nach"-Schleife zaehlt nicht (common.sh
# thinking_workflow_id) -> sonst reizte jede offene Karte die volle Wartezeit aus.
_upg_drain() {
  local key n skip='' left="$UPGRADE_DRAIN_SECS"
  key="$(read_env_value "$N8N_OWNER_ENV_FILE" N8N_API_KEY 2>/dev/null || true)"
  if [ -z "$key" ] || ! svc_is_active n8n; then return 0; fi
  skip="$(thinking_workflow_id)"
  while [ "$left" -gt 0 ]; do
    n="$(n8n_api_curl "$key" "http://127.0.0.1:${N8N_PORT}/api/v1/executions?status=running&limit=100" \
           -fsS -H 'accept: application/json' 2>/dev/null \
         | jq -r --arg skip "$skip" '[(.data // [])[] | select(.workflowId != $skip)] | length' 2>/dev/null || true)"
    case "$n" in ''|0) return 0 ;; esac
    log "Warte auf ${n} laufende Ausführung(en), bevor n8n für das Update anhält (noch höchstens ${left} s) ..."
    sleep 5; left=$((left - 5))
  done
  warn "Nach ${UPGRADE_DRAIN_SECS} s laufen noch Ausführungen — n8n hält trotzdem an (offene Bestätigungen bleiben erhalten)."
}

# _upg_snapshot <key> <ziel> — pg_dump -Fc der ganzen App-DB, direkt in gpg gestreamt (kein Klartext auf der Platte).
# Schreibt erst <ziel>.part und benennt nur bei Erfolg um -> ein halbes Chiffrat gilt nie als Sicherung.
_upg_snapshot() {
  local key="$1" out="$2" part="${2}.part"
  mkdir -p "$UPGRADE_BACKUP_DIR"; chmod 0700 "$UPGRADE_BACKUP_DIR"
  log "Datenbank verschlüsselt sichern -> ${out} ..."
  rm -f "$part"
  if ( umask 077; cd /; pg_su_exec pg_dump -Fc -d "$N8N_DB_NAME" | gpg_sym_encrypt "$key" "$part" ) \
     && [ -s "$part" ]; then
    mv -f "$part" "$out"; chmod 0600 "$out"
    ok "Sicherung geschrieben: ${out} ($(du -h "$out" | cut -f1))"
    # Zusaetzlich eine Kopie in den Ordner auf dem Rechner — die Docker-Platte kann samt Volume verschwinden.
    local hd
    hd="$(read_env_value "$(lifeagents_env_file core)" BACKUP_HOST_DIR 2>/dev/null || true)"
    if [ -n "$hd" ]; then
      rt_host_put "$(_bkp_hd "$hd")" "$(basename "$out")" "$out" \
        || warn "Kopie der Update-Sicherung in den Rechner-Ordner '${hd}' fehlgeschlagen — sie liegt nur in ${out}."
    fi
    return 0
  fi
  rm -f "$part"
  return 1
}

# _upg_stop_n8n — n8n anhalten (idempotent).
_upg_stop_n8n() {
  if svc_is_active n8n; then
    log "n8n für das Update anhalten ..."
    svc_stop n8n
  fi
}

# upgrade_detect — 0, wenn dieser Lauf geschuetzt tauschen muss (fuellt UPGRADE_CHANGES). Vor install_postgres rufen.
upgrade_detect() {
  # Das Datenverzeichnis gehoert einer PostgreSQL-Hauptversion; ein Pin auf eine andere (compose.yml, contract_lint 33 haelt
  # ihn = PG_VERSION) liesse den neuen Container auf den alten Daten nicht starten -> Abbruch, bevor etwas getauscht wird.
  if svc_is_active postgresql; then
    local major
    major="$(pg_su_exec cat /var/lib/postgresql/data/PG_VERSION 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -n "$major" ] && [ "$major" != "$PG_VERSION" ]; then
      die_because pg_major "Die Datenbank ist PostgreSQL ${major}, dieser Stand erwartet ${PG_VERSION} — ein Wechsel der Hauptversion braucht eine Umwandlung der Daten; Update abgebrochen, dieser Versuch hat nichts geändert."
    fi
  fi
  [ -f "$UPGRADE_MARKER" ] && return 0
  UPGRADE_CHANGES="$(_upg_changes)"
  [ -n "$UPGRADE_CHANGES" ] || return 1
  _upg_db_exists
}

# upgrade_prepare — Merkzettel, Abwarten, Stopp, Sicherung (siehe Kopf). Fehlgeschlagene Sicherung = Abbruch, bevor
# irgendetwas getauscht wurde; n8n laeuft dann in der alten Version weiter.
upgrade_prepare() {
  local from backup line swapping old=0
  # shellcheck disable=SC2034  # gelesen von install_n8n.sh + install_llm_gateway.sh (erzwungener Neustart)
  UPGRADE_ACTIVE=1
  # PostgreSQL sicher an (ein frueher Lauf kann mitten im PG-Tausch abgebrochen sein; install_postgres startet es sonst
  # erst nach dieser Stelle) -> dann den Schluessel zuerst: ist er nicht lesbar, bricht der Lauf ab, bevor etwas
  # (weiter) getauscht wird.
  svc_start postgresql >/dev/null 2>&1 || true
  pg_wait_ready 30 || true
  _upg_load_backup_key \
    || die "Sicherungsschlüssel nicht lesbar (Datenbank-Fehler) — Update angehalten, es wird nichts getauscht. Diagnose: lifeagents doctor"
  # Kein Schluessel, aber echte Daten -> Defekt, nicht still ohne Sicherung weiter (Notschalter fuer den bewussten Fall).
  if [ -z "$_UPG_KEY" ] && _upg_has_user_data && [ "${UPGRADE_ALLOW_NO_BACKUP:-0}" != 1 ]; then
    die "Kein Sicherungsschlüssel gefunden, die Datenbank enthält aber Daten — Update angehalten, es wird nichts getauscht. Bewusst ohne Sicherung fortfahren: UPGRADE_ALLOW_NO_BACKUP=1 lifeagents update"
  fi

  if [ -f "$UPGRADE_MARKER" ]; then
    backup="$(read_env_value "$UPGRADE_MARKER" BACKUP || true)"
    swapping="$(read_env_value "$UPGRADE_MARKER" SWAPPING || true)"
    # Umgebaut und keine Sicherung da: jetzt zu sichern hielte halb umgebaute Daten fuer den Stand von vorher.
    if [ "$swapping" = 1 ] && [ ! -s "$backup" ]; then backup=''; env_upsert "$UPGRADE_MARKER" BACKUP ''; fi
    # Ein Merkzettel einer Fassung ohne TO_RELEASE kannte auch SWAPPING nicht: sein Fehlen heisst dort nicht "noch nichts umgebaut".
    grep -q '^TO_RELEASE=' "$UPGRADE_MARKER" || old=1
    [ -n "$(read_env_value "$UPGRADE_MARKER" FROM_MASTER_IMAGE || true)" ] || _upg_record_master_from
    UPGRADE_CHANGES="$(_upg_changes)"
    warn "Ein früheres Update wurde nicht abgeschlossen — setze es fort (Sicherung: ${backup:-keine})."
    if [ -z "$UPGRADE_CHANGES" ] && { [ "$swapping" = 1 ] || [ "$old" = 1 ]; }; then   # alles schon getauscht -> nur Neustart + Pruefung
      _upg_backup_recorded "$backup"; _upg_mark_swapping "$old"; return 0
    fi
    _upg_drain; _upg_stop_n8n
    # Damals ohne Schluessel, inzwischen mit -> jetzt doch sichern (der Merkzettel bekommt den Pfad nachgetragen).
    if [ -z "$backup" ] && [ -n "$_UPG_KEY" ] && [ "$swapping" != 1 ]; then
      backup="$(_upg_new_backup_path)"
      env_upsert "$UPGRADE_MARKER" BACKUP "$backup"
      env_upsert "$UPGRADE_MARKER" KEY_TABLE "$_UPG_KEY_TABLE"
    fi
    if [ -n "$backup" ] && [ ! -s "$backup" ]; then
      [ -n "$_UPG_KEY" ] \
        || die "Sicherungsschlüssel fehlt, die Sicherung ${backup} aber auch — Update angehalten, n8n bleibt gestoppt. Diagnose: lifeagents doctor"
      _upg_snapshot "$_UPG_KEY" "$backup" \
        || die_because backup "Sicherung fehlgeschlagen — Update angehalten, n8n bleibt gestoppt. Platz prüfen (df -h ${UPGRADE_BACKUP_DIR}) und 'lifeagents update' erneut starten."
    fi
    _upg_backup_recorded "$backup"
    _upg_mark_swapping "$old"
    return 0
  fi

  log "Versionswechsel erkannt — erst sichern, dann tauschen:"
  while IFS= read -r line; do [ -n "$line" ] && log "  ${line}"; done <<<"$UPGRADE_CHANGES"
  from="$(_upg_n8n_version)"; from="${from:-unbekannt}"
  backup=''
  [ -n "$_UPG_KEY" ] && backup="$(_upg_new_backup_path)"
  mkdir -p "$UPGRADE_STATE_DIR"; chmod 0700 "$UPGRADE_STATE_DIR"
  # FROM_RELEASE = das noch installierte Release (install_cli schreibt VERSION erst am Ende dieses Laufs neu) ->
  # der Rueckweg kann genau dieses wieder installieren. TO_RELEASE: _upg_mark_swapping. KEY_TABLE: wo der Rueckweg den Schluessel findet.
  printf 'FROM_N8N=%s\nFROM_RELEASE=%s\nTO_RELEASE=\nBACKUP=%s\nKEY_TABLE=%s\nSTARTED=%s\n' \
    "$from" "$(cat "$(lifeagents_version_marker)" 2>/dev/null || true)" "$backup" \
    "$_UPG_KEY_TABLE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | write_file "$UPGRADE_MARKER" 0600
  result_set changed true
  _upg_record_master_from

  _upg_drain
  _upg_stop_n8n
  if [ -z "$_UPG_KEY" ]; then
    # Ohne Schluessel und ohne core-Schema kam die Erstinstallation nie bis zu den Nutzerdaten (oder der Owner hat
    # UPGRADE_ALLOW_NO_BACKUP=1 gesetzt) -> ohne Sicherung weiter.
    warn "Kein Sicherungsschlüssel — Update ohne Sicherung (Erstinstallation nie abgeschlossen bzw. bewusst so gewählt)."
    _upg_backup_recorded ''
  elif _upg_snapshot "$_UPG_KEY" "$backup"; then
    _upg_backup_recorded "$backup"
  else
    rm -f "$UPGRADE_MARKER"
    svc_start n8n || true
    if svc_is_active n8n; then
      result_set changed false
      die_because backup "Sicherung fehlgeschlagen — Update abgebrochen, es wurde nichts getauscht (n8n läuft weiter in Version ${from}). Platz prüfen: df -h ${UPGRADE_BACKUP_DIR}"
    fi
    die_because backup "Sicherung fehlgeschlagen — Update abgebrochen, an den Daten wurde nichts geändert. n8n ist aber nicht wieder gestartet, dein Assistent antwortet gerade nicht. Platz prüfen: df -h ${UPGRADE_BACKUP_DIR}"
  fi
  _upg_mark_swapping 0
}

# _upg_mark_swapping <alter merkzettel 0|1> — ab hier baut der Lauf die Daten um; eine fehlende Sicherung ist nicht mehr nachholbar.
#   TO_RELEASE = die hoechste Version, die seit der Sicherung an den Daten gearbeitet hat: nie gesenkt, ohne SWAPPING ungueltig. Der
#   laufende master zaehlt, wenn dabei ein Abbild wechselt (`reconfigure` faehrt den alten Baum mit den Abbildern des neuen master).
#   Die Reihenfolge der Felder traegt einen Abbruch dazwischen: SWAPPING zuletzt, beim alten Merkzettel zuerst.
_upg_mark_swapping() {
  local top='' v
  [ "$1" = 0 ] || env_upsert "$UPGRADE_MARKER" SWAPPING 1
  [ "$(read_env_value "$UPGRADE_MARKER" SWAPPING || true)" != 1 ] || top="$(read_env_value "$UPGRADE_MARKER" TO_RELEASE || true)"
  for v in "${RELEASE_TAG:-}" "$([ -z "$(_upg_changes_compose)" ] || rt_master_release_tag || true)"; do
    [ -n "$v" ] || continue
    # Ein dev-Stand ist nicht vergleichbar: er verdraengt nie eine Nummer.
    if [ "$(release_cmp "$v" "$top" || true)" = 1 ] || ! { is_release_tag "$top" || is_prerelease_tag "$top"; }; then top="$v"; fi
  done
  env_upsert "$UPGRADE_MARKER" TO_RELEASE "$top"
  env_upsert "$UPGRADE_MARKER" SWAPPING 1
}

# _upg_backup_recorded <sicherung> — eine vorhandene Sicherung fuer den Rueckweg + die Chat-Meldung festhalten (frischer
#   UND fortgesetzter Lauf): Begleitdatei <sicherung>.meta = Kopie des Merkzettels (lifeagents rollback kennt den
#   Vorgaenger so auch NACH upgrade_finish, wenn der Merkzettel weg ist) + result_set backup (leer = es gibt keine).
_upg_backup_recorded() {
  local b="$1"
  [ -n "$b" ] && [ -s "$b" ] || { result_set backup ''; return 0; }
  if [ -f "$UPGRADE_MARKER" ] && ! cmp -s "$UPGRADE_MARKER" "${b}.meta"; then write_file "${b}.meta" 0600 < "$UPGRADE_MARKER"; fi
  result_set backup "$b"
}

# _upg_record_master_from — das Programm zu FROM_RELEASE (Abbild + compose.yml) in den Merkzettel (FROM_MASTER_IMAGE,
#   FROM_COMPOSE). Die Datei liegt neben der Sicherung (<sicherung>.compose.yml), damit der Rueckweg auch nach upgrade_finish
#   weiss, wohin zurueck. Kein passendes Abbild: beide Felder bleiben leer und der Rueckweg haelt an, statt zu raten.
_upg_record_master_from() {
  local want img dst backup
  want="$(read_env_value "$UPGRADE_MARKER" FROM_RELEASE || true)"
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP || true)"
  dst="${backup:-$UPGRADE_MARKER}.compose.yml"
  mkdir -p "$(dirname "$dst")"
  if ! img="$(_upg_master_of "$want" "$dst")"; then
    warn "Das Programm der Version ${want:-?} ist auf diesem Rechner nicht mehr eindeutig zu finden. Das Update läuft weiter, aber '$(rt_master_cli_hint tty) rollback' kann danach nicht auf ${want:-diese Version} zurückgehen."
    return 0
  fi
  # FROM_MASTER_IMAGE zuletzt: ein Wiederholungslauf traegt das Ziel nach, solange dieses Feld fehlt.
  env_upsert "$UPGRADE_MARKER" FROM_COMPOSE "$dst"
  env_upsert "$UPGRADE_MARKER" FROM_MASTER_IMAGE "$img"
}

# _upg_master_of <release> <ziel> — master-Abbild dieses Release auf stdout, seine compose.yml nach <ziel>; rc 1 = keins.
#   Der Ausgang eines offenen master-Wechsels bzw. das laufende zuerst: Dort liegt die compose.yml mit ihren Pins bereit.
_upg_master_of() {
  local want="$1" dst="$2" img="${LA_MASTER_IMAGE:-}" src="$LA_COMPOSE_FILE"
  if master_swap_pending; then img="$(_swap_get FROM)"; src="$SWAP_DIR/compose.old.yml"; fi
  if _upg_is_release "$want" rt_image_release_tag "$img"; then
    install -m 0600 "$src" "$dst" || return 1
  else
    img="$(rt_master_image_by_tag "$want")" && rt_image_compose "$img" | write_file "$dst" 0600 && [ -s "$dst" ] || { rm -f "$dst"; return 1; }
  fi
  printf '%s' "$img"
}

# _upg_is_release <release> <abfrage…> — nennt die Abfrage (rt_*_release_tag) dieses Release? Auch 0, wenn eine Seite keine
#   Nummer hat (dev-Stand: nicht vergleichbar); scheitert die Abfrage selbst (rc 2), ist nichts bekannt: 1.
_upg_is_release() {
  local want="$1" t rc=0; shift
  t="$("$@")" || rc=$?
  [ "$rc" -ne 2 ] || return 1
  [ "$rc" -eq 0 ] && { is_release_tag "$want" || is_prerelease_tag "$want"; } || return 0
  [ "$t" = "$want" ]
}

# upgrade_finish — nach install_cli: Merkzettel weg, alte Sicherungen bis auf die letzten UPGRADE_KEEP raeumen. Nur, wenn dieser
# Lauf das Release des laufenden master einspielte (`reconfigure` faehrt nach einem gescheiterten Update noch den alten Baum im
# neuen master) und keine neuere Version an den Daten gearbeitet hat (TO_RELEASE).
upgrade_finish() {
  [ -f "$UPGRADE_MARKER" ] || return 0
  local backup txt
  if txt="$(upgrade_open_text "${RELEASE_TAG:-}")"; then
    warn "$txt"
    result_set open_to "$(read_env_value "$UPGRADE_MARKER" TO_RELEASE || true)"   # auch die Meldung im Chat sagt es (core.fn_update_report)
    return 0
  fi
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP || true)"
  if ! _upg_is_release "${RELEASE_TAG:-}" rt_master_release_tag; then
    if [ -s "$backup" ]; then txt='Die Sicherung von vorher ist noch da.'; else txt='Eine Sicherung von vorher gibt es nicht.'; fi
    warn "Ein früheres Update wurde nicht abgeschlossen. ${txt} Fortsetzen: „$(rt_master_cli_hint tty) update“."
    return 0
  fi
  rm -f "$UPGRADE_MARKER"
  # Korrektur-Ordner der vorigen n8n-Fassung: erst jetzt, der neue Container laeuft mit seinen eigenen (lib/n8n_patches.sh).
  if declare -F n8n_patches_prune >/dev/null; then n8n_patches_prune; fi
  if [ -d "$UPGRADE_BACKUP_DIR" ]; then
    local old
    find "$UPGRADE_BACKUP_DIR" -maxdepth 1 -name 'pre-upgrade-*.dump.gpg' -printf '%T@\t%p\n' 2>/dev/null \
      | sort -rn | tail -n +$((UPGRADE_KEEP + 1)) | cut -f2- \
      | while IFS= read -r old; do rm -f -- "$old" "${old}.meta" "${old}.compose.yml"; done
  fi
  ok "Update abgeschlossen${backup:+ — Sicherung von vorher: ${backup}}."
}

# _upg_compose_can_rollback <merkzettel> — kann `lifeagents rollback` aus diesem Merkzettel zurueck? Vorheriges
#   master-Image eingetragen und irgendeine Versionsangabe (auch 'dev'). Die eine Regel fuer Rueckweg und Hinweis.
_upg_compose_can_rollback() {
  [ -n "$(read_env_value "$1" FROM_MASTER_IMAGE 2>/dev/null || true)" ] \
    && [[ "$(read_env_value "$1" FROM_RELEASE 2>/dev/null || true)" =~ ^[A-Za-z0-9._-]{1,64}$ ]]
}

# _upg_rollback_src -> der Merkzettel, aus dem `lifeagents rollback` zurueckgeht: der eines offenen Updates, sonst die Begleitdatei
#   .meta der juengsten Sicherung (upgrade_prepare); leer = keine Sicherung (auch, wenn der Ordner fehlt: nie ein Update).
_upg_rollback_src() {
  local b
  if [ -f "$UPGRADE_MARKER" ]; then printf '%s' "$UPGRADE_MARKER"; return 0; fi
  b="$(find "$UPGRADE_BACKUP_DIR" -maxdepth 1 -name 'pre-upgrade-*.dump.gpg' -printf '%T@\t%p\n' 2>/dev/null | sort -rn | head -n1 | cut -f2- || true)"
  printf '%s' "${b:+${b}.meta}"
}

# upgrade_can_rollback — kann `lifeagents rollback` jetzt zurueck? Die Meldungen nennen den Weg nur dann.
upgrade_can_rollback() {
  local src; src="$(_upg_rollback_src)"
  _upg_compose_can_rollback "$src" && ! _release_is_gone "$(read_env_value "$src" FROM_RELEASE || true)"
}

# _upg_rollback_confirm <version> -> yes | no | leer (abgebrochen, kein Terminal). Steht hier, weil contract_lint 12d die Eingabe je Datei freigibt.
_upg_rollback_confirm() {
  printf '%s\t%s\n%s\t%s\n' "Ja, zurück auf $1" yes 'Abbrechen' no | ui_choose 'Wirklich zurücksetzen?'
}

# upgrade_open_to <installiert> -> die Version, an der die Daten schon sind (TO_RELEASE), wenn ein Update offen und <installiert>
#   aelter ist; sonst rc 1. Die eine Regel fuer Terminal, doctor und Chat.
upgrade_open_to() {
  local to
  to="$(read_env_value "$UPGRADE_MARKER" TO_RELEASE 2>/dev/null || true)"
  [ "$(read_env_value "$UPGRADE_MARKER" SWAPPING 2>/dev/null || true)" = 1 ] && [ "$(release_cmp "$1" "$to" || true)" = -1 ] || return 1
  printf '%s' "$to"
}

# upgrade_open_text <installiert> — Hinweis dazu fuer upgrade_finish und doctor; rc 1 wie upgrade_open_to. Den Rueckweg nennt er nur,
#   wenn der Befehl laufen kann.
upgrade_open_text() {
  local have="$1" to from cli back
  to="$(upgrade_open_to "$have")" || return 1
  from="$(read_env_value "$UPGRADE_MARKER" FROM_RELEASE || true)"; cli="$(rt_master_cli_hint tty)"
  if [ -z "$(upgrade_open_backup || true)" ] || ! upgrade_can_rollback; then
    back='Ein Rückweg ist hier nicht möglich.'
  else
    if [ "$have" = "$from" ]; then back='Oder setz Programm und Daten auf den Stand vor dem früheren Update zurück'
    else back="Oder geh zurück auf ${from}, die Version vor dem früheren Update"; fi
    back="${back}: „${cli} rollback“. Dabei geht alles verloren, was seit der Sicherung vor dem früheren Update gespeichert wurde; der Befehl fragt vorher nach."
  fi
  printf 'Achtung, ein früheres Update ist noch nicht fertig: Installiert ist jetzt %s, deine Daten sind aber schon zum Teil auf %s umgebaut. Gibt es %s oder eine neuere Version schon, gib gleich ein: „%s update“. Sonst warte, bis eine erscheint. %s' \
    "$have" "$to" "$to" "$cli" "$back"
}

# upgrade_rollback_hint — der manuelle Rueckweg (nur wenn n8n nach dem Update nicht bereit wird): der Befehl
# `lifeagents rollback` ueber docker exec -it (vorheriges master-Image + compose.yml aus dem Merkzettel), versprochen nur,
# wenn er laufen kann (Tests: tests/mock_runtime/cases.sh RH).
upgrade_rollback_hint() {
  local backup from_rel txt
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP 2>/dev/null || true)"
  from_rel="$(read_env_value "$UPGRADE_MARKER" FROM_RELEASE 2>/dev/null || true)"
  # Releases vor RELEASE_HISTORY_START: im Repo gibt es ihr Tag nicht mehr. Dann keine Rueckweg-Kommandos drucken — alte
  # Daten ohne den alten Programmstand liessen n8n erst recht nicht starten (neue n8n-Version, altes Schema).
  if _release_is_gone "$from_rel"; then
    txt="
  KEIN RÜCKWEG über das öffentliche Repo: der vorherige Stand ${from_rel} stammt aus der Zeit vor ${RELEASE_HISTORY_START} und ist dort
  nicht mehr ladbar. Die Daten NICHT zurückspielen. Die Sicherung von vor dem Update liegt unverändert unter
  ${backup:-?}; die Diagnose ($(svc_logs_hint n8n)) bitte an den Entwickler geben.
"
    printf '%s\n' "$txt" >&2
    if [ "$(ui_fd)" = 3 ]; then { printf '%s\n' "$txt" >&3; } 2>/dev/null || true; fi
    return 0
  fi
  if [ -z "$backup" ]; then
    txt='
  Es gibt keine Sicherung von vor dem Update (die Erstinstallation war nie abgeschlossen) — ein Rückweg ist nicht möglich.
'
  elif _upg_compose_can_rollback "$UPGRADE_MARKER"; then
    txt="
  Zurück zur vorigen Version — nur nötig, wenn dein Assistent nach dem Update dauerhaft nicht startet.
  Gib im Terminal (Mac, Linux) oder in der PowerShell (Windows) ein:

    $(rt_master_cli_hint tty) rollback

  Der Befehl fragt vorher nach. Er holt die Daten von vor dem Update zurück (Sicherung ${backup}) und startet wieder den
  vorherigen Stand (${from_rel}); alles, was seitdem gespeichert wurde, geht dabei verloren.
  Was los war, zeigt: $(svc_logs_hint n8n)
"
  else
    txt="
  Ein Rückweg per Befehl geht hier nicht: der Merkzettel nennt kein vorheriges Programm-Paket oder keine Version.
  Die Daten von vor dem Update liegen unverändert unter ${backup}. Was los war, zeigt: $(svc_logs_hint n8n)
"
  fi
  # Ins Protokoll (stderr) UND — im ruhigen TUI-Modus — aufs Terminal (fd3): dort sieht der Owner sonst nur die ✗-Zeile.
  printf '%s\n' "$txt" >&2
  if [ "$(ui_fd)" = 3 ]; then { printf '%s\n' "$txt" >&3; } 2>/dev/null || true; fi
}

# _upg_carry_backup_keys <beiseite-db> — nach `pg_restore --create` traegt die Datenbank die Schluessel-Zeilen von VOR dem
#   Update. Hat seither ein Restore einen Schluessel vom Notfallblatt uebernommen, galte sonst wieder der alte und das Blatt
#   waere falsch. Darum: alle Zeilen der beiseitegelegten DB uebernehmen, ihr aktiver bleibt der aktive; ein abweichender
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

# upgrade_rollback — `lifeagents rollback`: der gefuehrte Rueckweg (fuehrt aus, was upgrade_rollback_hint druckt).
#   Quelle: _upg_rollback_src. Zeigt, was passiert, fragt nach (nur mit Terminal: Daten seit der Sicherung gehen verloren -> nie
#   automatisch, auch nicht aus dem Chat), prueft den Schluessel an der Sicherung, stellt die ganze DB her und wechselt
#   auf das vorherige master-Image samt compose.yml (_rb_compose_switch). Sicherheitsnetz: die aktuelle DB wird nur
#   umbenannt (<db>_before_rollback); scheitert das Herstellen, kommt sie unveraendert zurueck. Erst nach einem
#   erfolgreichen Einspielen wird sie geloescht.
# _rb_resume — nach einem Abbruch des Rueckwegs n8n wieder an.
_rb_resume() { svc_start n8n 2>/dev/null || true; }

#   Braucht: common.sh, master_swap.sh, deploy_workflows.sh (Owner-chat_id fuer die Meldung).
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
  local src backup from_rel ktab key choice when keep="${N8N_DB_NAME}_before_rollback" from_img="" from_compose=""
  src="$(_upg_rollback_src)"
  if [ "$src" = "$UPGRADE_MARKER" ]; then backup="$(read_env_value "$src" BACKUP || true)"; else backup="${src%.meta}"; fi
  [ -n "$backup" ] && [ -s "$backup" ] && [ -n "$src" ] && [ -r "$src" ] \
    || die "Keine Sicherung von vor einem Update gefunden (${UPGRADE_BACKUP_DIR}) — ein Rückweg ist nicht möglich."
  from_rel="$(read_env_value "$src" FROM_RELEASE || true)"
  ktab="$(read_env_value "$src" KEY_TABLE || true)"
  if _release_is_gone "$from_rel"; then
    die "Der vorherige Stand ${from_rel} stammt aus der Zeit vor ${RELEASE_HISTORY_START} und ist im öffentlichen Repo nicht ladbar — kein Rückweg. Die Sicherung bleibt unter ${backup}."
  fi
  # Der vorherige Stand ist das vorherige master-Image samt compose.yml (Merkzettel), kein Release-Download -> auch ein
  # Stand mit FROM_RELEASE=dev kommt zurueck (die Nummer liefert dann sein Abbild, siehe unten). Fehlt das Image oder ist die
  # Versionsangabe unbrauchbar, gilt die strenge Release-Pruefung (bricht vor jeder Aenderung ab).
  if ! _upg_compose_can_rollback "$src"; then
    case "$from_rel" in
      v[0-9]*) is_release_tag "$from_rel" || is_prerelease_tag "$from_rel" || die "Vorherige Version '${from_rel}' ist kein Release — kein automatischer Rückweg." ;;
      *) die "Vorherige Version unbekannt ('${from_rel:-?}') — kein automatischer Rückweg (Einzelschritte: docs/reference/provisioning.md *Versionswechsel*)." ;;
    esac
  fi
  when="$(date -r "$backup" '+%d.%m.%Y %H:%M' 2>/dev/null || printf '?')"
  printf '\n  Rückweg auf %s\n  Die Daten werden auf den Stand der Sicherung vom %s zurückgesetzt:\n    %s\n  Alles, was seitdem gespeichert wurde, geht dabei verloren.\n\n' \
    "$from_rel" "$when" "$backup" >&2
  if [ "$assume_yes" -eq 1 ]; then choice=yes
  else choice="$(printf '%s\t%s\n%s\t%s\n' "Ja, zurück auf ${from_rel}" yes 'Abbrechen' no | ui_choose 'Wirklich zurücksetzen?')"; fi
  [ "$choice" = yes ] || die "Abgebrochen — es wurde nichts geändert (der Rückweg braucht ein Terminal für die Bestätigung)."

  update_lock_acquire 30 || die_because locked "Gerade läuft ein Update oder eine Einrichtung — danach erneut starten."
  case "$ktab" in core.secret) ;; *) ktab=core.backup_key ;; esac
  [ -n "$(backup_key_read "$ktab" 2>/dev/null || true)" ] || die "Sicherungsschlüssel nicht lesbar (${ktab}) — Rückweg abgebrochen, es wurde nichts geändert."
  # Alle gespeicherten Schluessel: hat seit dem Update ein Restore einen Schluessel vom Notfallblatt uebernommen, ist der
  # Schluessel dieser Sicherung jetzt eine prev-Zeile.
  gpg_sym_decrypt_any "$backup" /dev/null "$ktab" \
    || die "Die Sicherung lässt sich mit keinem gespeicherten Schlüssel öffnen (beschädigt?) — Rückweg abgebrochen, es wurde nichts geändert."
  key="$_BK_HIT_KEY"

  # Der vorherige Stand IST das vorherige master-Image (lief hier schon, per Digest festgelegt) samt seiner compose.yml aus
  # dem Merkzettel; beides muss vor jeder Aenderung bereitliegen.
  from_img="$(read_env_value "$src" FROM_MASTER_IMAGE || true)"; from_compose="$(read_env_value "$src" FROM_COMPOSE || true)"
  [ -n "$from_img" ] && [ -r "$from_compose" ] \
    || die "Der Merkzettel nennt kein vorheriges Programm-Paket (FROM_MASTER_IMAGE/FROM_COMPOSE) — kein automatischer Rückweg, es wurde nichts geändert."
  rt_image_ensure "$from_compose" "$from_img" \
    || die_because net "Die vorherige Version ließ sich nicht herunterladen (keine Internet-Verbindung oder zu wenig Speicherplatz?) — Rückweg abgebrochen, es wurde nichts geändert. Beides prüfen, dann 'lifeagents rollback' erneut starten."
  # Ein Merkzettel aelterer Fassungen konnte ein anderes Programm nennen; es faende Daten vor, die nicht zu ihm passen.
  _upg_is_release "$from_rel" rt_image_release_tag "$from_img" \
    || die "Das gemerkte Programm-Paket gehört nicht zu ${from_rel} — Rückweg abgebrochen, es wurde nichts geändert. Vorwärts geht es mit „$(rt_master_cli_hint tty) update“."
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

  log "Dienste anhalten und die Datenbank aus der Sicherung herstellen ..."
  svc_stop n8n 2>/dev/null || true
  pg_su_exec dropdb --if-exists --force "$keep" >/dev/null 2>&1 || true
  pg_su_psql -X -q -v ON_ERROR_STOP=1 -d postgres \
      -c "ALTER DATABASE \"${N8N_DB_NAME}\" RENAME TO \"${keep}\"" \
    || { _rb_resume; die "Datenbank ließ sich nicht beiseitelegen (noch Verbindungen?) — Rückweg abgebrochen, es wurde nichts geändert."; }
  if ! gpg_sym_decrypt "$key" "$backup" | pg_su_stdin pg_restore --create -d postgres; then
    pg_su_exec dropdb --if-exists --force "$N8N_DB_NAME" >/dev/null 2>&1 || true
    pg_su_psql -X -q -d postgres -c "ALTER DATABASE \"${keep}\" RENAME TO \"${N8N_DB_NAME}\"" || true
    _rb_resume
    die "Herstellen der Sicherung fehlgeschlagen — die bisherige Datenbank ist unverändert zurück. Diagnose: $(svc_logs_hint postgresql 50)"
  fi
  _upg_carry_backup_keys "$keep" \
    || warn "Die Sicherungs-Schlüssel von vor dem Rückweg ließen sich nicht übernehmen (die beiseitegelegte Datenbank ${keep} hat sie noch) — Notfallblatt danach mit 'lifeagents backup key' prüfen."
  rm -f "$UPGRADE_MARKER"
  ok "Daten vom ${when} wiederhergestellt."

  _rb_compose_switch "$from_rel" "$from_img" "$from_compose" "$keep" "$when"
}

# _rb_compose_switch <from_rel> <image> <compose-datei> <beiseite-db> <wann> — Schluss von upgrade_rollback: die Daten
#   sind schon zurueck, jetzt den master auf das vorherige Image wechseln (lib/master_swap.sh, Modus rollback, Downgrade
#   erlaubt); der vorherige master spielt danach seinen Stand ein, schliesst ab und loescht die beiseitegelegte DB.
#   Laeuft schon das vorherige Image (kein Image-Wechsel seitdem), spielt dieser master den Stand direkt ein.
_rb_compose_switch() {
  local rel="$1" img="$2" cf="$3" keep="$4" when="$5" rc=0
  if [ "$img" != "${LA_MASTER_IMAGE:-}" ]; then
    LIFEAGENTS_ALLOW_DOWNGRADE=1 LIFEAGENTS_UPDATE_REQUEST_ID='' SWAP_DROP_DB_AFTER="$keep" \
      SWAP_NOTIFY="Rückweg fertig: dein System läuft wieder auf ${rel}, mit den Daten vom ${when}." \
      master_swap_begin "$rel" "$cf" "$img" rollback
    ok "Daten zurück; der vorherige Stand ${rel} wird gerade eingespielt (docker logs $(rt_master_container))."
    return 0
  fi
  log "Vorherigen Stand ${rel} einspielen ..."
  RELEASE_TAG="$rel" LIFEAGENTS_ALLOW_DOWNGRADE=1 bash "${MASTER_IMAGE_TREE}/provisioning/provision.sh" </dev/null || rc=$?
  if [ "$rc" -ne 0 ]; then
    _rb_resume
    warn "Die Daten sind zurückgesetzt, das Einspielen von ${rel} ist aber gescheitert (Exit ${rc}). Die vorige Datenbank liegt noch als ${keep}."
    return 1
  fi
  pg_su_exec dropdb --if-exists --force "$keep" >/dev/null 2>&1 || true
  notify_owner_telegram "Rückweg fertig: dein System läuft wieder auf ${rel}, mit den Daten vom ${when}." || true
  ok "Rückweg fertig: ${rel} mit den Daten vom ${when}."
}
