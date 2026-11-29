# upgrade_guard.sh — Schutz fuer Versionswechsel auf Bestands-Instanzen (n8n, Node.js, PostgreSQL-Minor).
# Gesourct von provision.sh (kein Shebang, kein `set -e` — erbt den Error-Mode des Top-Skripts).
#
# Warum: n8n migriert beim ersten Start einer neuen Version seine Tabellen (nicht automatisch umkehrbar, nur
# `n8n db:revert` je Migration), und n8n + alle lifeagents-Schemas liegen in einer Datenbank (N8N_DB_NAME).
# Darum „erst sichern, dann aendern" (Muster GitLab Omnibus: Auto-Backup vor jedem Paket-Upgrade):
#   upgrade_detect   — gibt es etwas zu schuetzen? (Versionswechsel n8n, Node oder PG-Minor auf einer Instanz mit DB,
#                      oder ein unvollendeter frueherer Tausch = Merkzettel vorhanden)
#   upgrade_prepare  — vor install_postgres: Merkzettel -> laufende Ausfuehrungen abwarten -> n8n stoppen ->
#                      ganze DB per pg_dump -Fc verschluesselt sichern (common.sh gpg_sym_encrypt, core.backup_key).
#                      Danach tauschen install_postgres/install_n8n bei stehendem n8n (PG-Neustart gefahrlos, kein
#                      Absturz-Neustart auf halb getauschte Dateien); install_n8n_unit startet + wartet hart auf
#                      /healthz/readiness (UPGRADE_ACTIVE).
#   upgrade_finish   — sobald der Tausch steht (n8n bereit + Gateway neu gestartet): Merkzettel weg, Sicherungen bis
#                      auf die letzten UPGRADE_KEEP raeumen. Das Workflow-Deploy danach ist ein normaler, wiederholbarer
#                      Schritt — ein dort gescheiterter Lauf soll beim naechsten Update nicht erneut stoppen/neu starten.
# Der Merkzettel (upgrade.pending) haelt den Zustand ueber Abbrueche: existiert er, setzt jeder Wiederholungslauf
# die Sicherung voraus (fehlt sie, wird sie gezogen, solange noch etwas zu tauschen ist) und startet n8n + Gateway neu.
# Rueckweg bewusst manuell (upgrade_rollback_hint): ein automatisches Zurueckspielen auf eine halb migrierte DB waere
# riskanter als ein Mensch im Loop.
# Ein normales Update ohne Versionswechsel beruehrt nichts davon (kein Stopp, keine Sicherung).
# Reads globals: N8N_VERSION, NODE_MAJOR, PG_VERSION, N8N_DB_NAME, N8N_PORT, N8N_OWNER_ENV_FILE.

UPGRADE_STATE_DIR="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}"
UPGRADE_MARKER="${UPGRADE_STATE_DIR}/upgrade.pending"
# Verbund: auf dem Volume var_la — das Container-Dateisystem des master verschwindet mit jedem Image-Wechsel (Rueckweg!).
if rt_is_compose; then UPGRADE_BACKUP_DIR="${UPGRADE_BACKUP_DIR:-/var/lib/lifeagents/backups}"; fi
UPGRADE_BACKUP_DIR="${UPGRADE_BACKUP_DIR:-/var/backups/lifeagents}"
UPGRADE_KEEP=2
UPGRADE_DRAIN_SECS="${UPGRADE_DRAIN_SECS:-120}"
UPGRADE_ACTIVE=0      # 1 = dieser Lauf tauscht Versionen (oder setzt einen abgebrochenen Tausch fort)
UPGRADE_CHANGES=''    # von upgrade_detect gefuellt: eine Zeile je anstehendem Tausch
RELEASE_HISTORY_START="v0.35.0"   # erstes Release im Repo; aeltere Tags sind dort nicht ladbar (Repo ohne Historie)

# _release_is_gone <tag> — 0, wenn <tag> ein reines oder Vorab-Tag vor RELEASE_HISTORY_START ist (also nicht mehr ladbar).
#   Vergleich per release_cmp wie _refuse_downgrade: bewusst ohne DB, der Rueckweg muss auch bei einer kaputten DB laufen.
_release_is_gone() { [ "$(release_cmp "$1" "$RELEASE_HISTORY_START" 2>/dev/null)" = -1 ]; }

# _upg_pg_versions -> "<installiert> <kandidat>" von postgresql-<PG_VERSION> (leer, wenn nicht installiert).
# Setzt ein vorheriges apt-get update voraus (install_base_packages). Ein apt-Hold aendert den Kandidaten nicht.
_upg_pg_versions() {
  dpkg -s "postgresql-${PG_VERSION}" >/dev/null 2>&1 || return 0
  LC_ALL=C apt-cache policy "postgresql-${PG_VERSION}" 2>/dev/null \
    | awk '/Installed:/ {i=$2} /Candidate:/ {c=$2} END {print i, c}'
}

# _upg_n8n_version -> installierte n8n-Version (leer, wenn keins). Gecacht: der n8n-CLI-Start dauert Sekunden, und
# preflight, upgrade_detect und upgrade_prepare fragen vor dem Tausch mehrfach (danach liest ensure_n8n_package frisch).
_UPG_N8N_VER=''
_UPG_N8N_VER_SET=0
_upg_n8n_version() {
  if [ "$_UPG_N8N_VER_SET" -eq 0 ]; then
    if rt_is_compose; then
      # Verbund: die Version des laufenden n8n-Containers (vor dem Tausch = die alte), nicht die des Pins.
      if svc_is_active n8n; then _UPG_N8N_VER="$(n8n_exec n8n --version 2>/dev/null || true)"; fi
    elif need_cmd n8n; then _UPG_N8N_VER="$(n8n --version 2>/dev/null || true)"; fi
    _UPG_N8N_VER_SET=1
  fi
  printf '%s' "$_UPG_N8N_VER"
}

# _upg_changes -> eine Zeile je anstehendem Tausch (leer = nichts zu tun).
_upg_changes() {
  if rt_is_compose; then _upg_changes_compose; else _upg_changes_systemd; fi
  _upg_release_change
  return 0
}

# _upg_changes_compose — Verbund: Image des laufenden Containers != Pin der compose.yml im master (n8n, Postgres). Die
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

# _upg_changes_systemd — LXC: installierte Pakete gegen die Pins (npm-n8n, Node, apt-Kandidat von PostgreSQL).
_upg_changes_systemd() {
  local cur inst cand
  if need_cmd n8n; then
    cur="$(_upg_n8n_version)"
    if [ -n "$cur" ] && [ "$cur" != "$N8N_VERSION" ]; then printf 'n8n %s -> %s\n' "$cur" "$N8N_VERSION"; fi
  fi
  if need_cmd node; then
    cur="$(node_major)"
    if [ -n "$cur" ] && [ "$cur" != "$NODE_MAJOR" ]; then printf 'Node.js %s -> %s\n' "$cur" "$NODE_MAJOR"; fi
    # Gleiche Hauptversion, neuere NodeSource-Unterversion (ensure_node hebt sie an; Sicherheits-Releases).
    if [ "$cur" = "$NODE_MAJOR" ]; then
      inst="$(_node_pkg_installed)"; cand="$(_node_pkg_candidate)"
      if node_minor_newer "$inst" "$cand"; then printf 'Node.js %s -> %s\n' "${inst%%-*}" "${cand%%-*}"; fi
    fi
  fi
  read -r inst cand <<<"$(_upg_pg_versions)"
  if [ -n "${inst:-}" ] && [ -n "${cand:-}" ] && [ "$cand" != "(none)" ] \
     && dpkg --compare-versions "$cand" gt "$inst"; then
    printf 'PostgreSQL %s -> %s\n' "$inst" "$cand"
  fi
  return 0
}

# _upg_release_change — beide Betriebsarten. Release-Wechsel (Update im Chat; GitLab Omnibus sichert vor jedem Paket-
#   Upgrade): ein neues Release bringt Schema-Migrationen mit, die sich nicht automatisch umkehren -> auch ohne n8n-/Node-/
#   PG-Wechsel erst sichern. So hat jeder Rueckweg (lifeagents rollback) eine Sicherung von direkt davor. Erneut anwenden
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

# upgrade_move_guard --any|<ziel> — bei offenem Umzug (runtime.sh la_move_open) Abbruch mit dem Satz der Update-Sperre, vor jeder Aenderung.
#   --any immer (rollback: die pre-upgrade-Sicherung ist der Stand vor dem Umzug). <ziel> = was install_cli als VERSION schriebe:
#   nur bei einem anderen Wert als der installierten VERSION; dieselbe Release erneut anwenden (reconfigure, compose/reach_ctl.sh
#   activate) bleibt erlaubt. Grund `locked` wie die Sperre im Chat-Runner (Ergebnis-Datei eines Chat-Updates).
upgrade_move_guard() {
  la_move_open || return 0
  if [ "$1" != --any ]; then
    [ "$1" != "$(head -n1 "$(lifeagents_version_marker)" 2>/dev/null | tr -d '[:space:]')" ] || return 0
  fi
  die_because locked "$(la_move_text)"
}

# _upg_db_exists — 0, wenn PG laeuft und die App-DB existiert (sonst: Erstinstallation, nichts zu schuetzen).
_upg_db_exists() {
  [ "$(pg_su_psql -X -tAc "SELECT 1 FROM pg_database WHERE datname='${N8N_DB_NAME}'" 2>/dev/null)" = 1 ]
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
    # Verbund: zusaetzlich eine Kopie in den Ordner auf dem Rechner — die Docker-Platte kann samt Volume verschwinden.
    local hd
    hd="$(read_env_value "$(lifeagents_env_file core)" BACKUP_HOST_DIR 2>/dev/null || true)"
    if rt_is_compose && [ -n "$hd" ]; then
      rt_host_put "$hd" "$(basename "$out")" "$out" \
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

# upgrade_detect — 0, wenn dieser Lauf geschuetzt tauschen muss (fuellt UPGRADE_CHANGES). Nach install_base_packages
# rufen (apt-Kandidaten aktuell), vor install_postgres.
upgrade_detect() {
  # Verbund: das Datenverzeichnis gehoert einer PostgreSQL-Hauptversion; ein Pin auf eine andere (compose.yml, contract_lint 33
  # haelt ihn = PG_VERSION) liesse den neuen Container auf den alten Daten nicht starten -> Abbruch, bevor etwas getauscht wird.
  if rt_is_compose && svc_is_active postgresql; then
    local major
    major="$(pg_su_exec cat /var/lib/postgresql/data/PG_VERSION 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -n "$major" ] && [ "$major" != "$PG_VERSION" ]; then
      die_because pg_major "Die Datenbank ist PostgreSQL ${major}, dieser Stand erwartet ${PG_VERSION} — ein Wechsel der Hauptversion braucht eine Umwandlung der Daten; Update abgebrochen, es wurde nichts geändert."
    fi
  fi
  [ -f "$UPGRADE_MARKER" ] && return 0
  UPGRADE_CHANGES="$(_upg_changes)"
  [ -n "$UPGRADE_CHANGES" ] || return 1
  if rt_is_compose; then svc_is_active postgresql || return 1   # Verbund: kein dpkg, der Datenbank-Container zaehlt
  else dpkg -s "postgresql-${PG_VERSION}" >/dev/null 2>&1 || return 1; fi
  _upg_db_exists || return 1
  return 0
}

# upgrade_prepare — Merkzettel, Abwarten, Stopp, Sicherung (siehe Kopf). Fehlgeschlagene Sicherung = Abbruch, bevor
# irgendetwas getauscht wurde; n8n laeuft dann in der alten Version weiter.
upgrade_prepare() {
  local from backup line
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
    UPGRADE_CHANGES="$(_upg_changes)"
    warn "Ein früheres Update wurde nicht abgeschlossen — setze es fort (Sicherung: ${backup:-keine})."
    if [ -z "$UPGRADE_CHANGES" ]; then _upg_backup_recorded "$backup"; return 0; fi   # alles schon getauscht -> nur Neustart + Pruefung
    _upg_drain; _upg_stop_n8n
    # Damals ohne Schluessel, inzwischen mit -> jetzt doch sichern (der Merkzettel bekommt den Pfad nachgetragen).
    if [ -z "$backup" ] && [ -n "$_UPG_KEY" ]; then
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
    return 0
  fi

  log "Versionswechsel erkannt — erst sichern, dann tauschen:"
  while IFS= read -r line; do [ -n "$line" ] && log "  ${line}"; done <<<"$UPGRADE_CHANGES"
  from="$(_upg_n8n_version)"; from="${from:-unbekannt}"
  backup=''
  [ -n "$_UPG_KEY" ] && backup="$(_upg_new_backup_path)"
  mkdir -p "$UPGRADE_STATE_DIR"; chmod 0700 "$UPGRADE_STATE_DIR"
  # FROM_RELEASE = das noch installierte Release (install_cli schreibt VERSION erst am Ende dieses Laufs neu) ->
  # der Rueckweg kann genau dieses wieder installieren. KEY_TABLE: wo der Rueckweg den Schluessel findet.
  printf 'FROM_N8N=%s\nFROM_NODE=%s\nFROM_RELEASE=%s\nBACKUP=%s\nKEY_TABLE=%s\nSTARTED=%s\n' \
    "$from" "$(node_major)" "$(cat "$(lifeagents_version_marker)" 2>/dev/null || true)" "$backup" \
    "$_UPG_KEY_TABLE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | write_file "$UPGRADE_MARKER" 0600
  # Verbund: der Rueckweg wechselt den master auf das vorherige Image zurueck (lib/master_swap.sh). Laeuft dieser Lauf nach
  # einem master-Wechsel, stehen Image + compose.yml von vorher noch im Wechsel-Ordner; sonst ist es das laufende.
  if rt_is_compose; then _upg_record_master_from; fi

  _upg_drain
  _upg_stop_n8n
  if [ -z "$_UPG_KEY" ]; then
    # Ohne Schluessel und ohne core-Schema kam die Erstinstallation nie bis zu den Nutzerdaten (oder der Owner hat
    # UPGRADE_ALLOW_NO_BACKUP=1 gesetzt) -> ohne Sicherung weiter.
    warn "Kein Sicherungsschlüssel — Update ohne Sicherung (Erstinstallation nie abgeschlossen bzw. bewusst so gewählt)."
  elif _upg_snapshot "$_UPG_KEY" "$backup"; then
    _upg_backup_recorded "$backup"
  else
    rm -f "$UPGRADE_MARKER"
    svc_start n8n || true
    die_because backup "Sicherung fehlgeschlagen — Update abgebrochen, es wurde nichts getauscht (n8n läuft weiter in Version ${from}). Platz prüfen: df -h ${UPGRADE_BACKUP_DIR}"
  fi
}

# _upg_backup_recorded <sicherung> — eine vorhandene Sicherung fuer den Rueckweg + die Chat-Meldung festhalten (frischer
#   UND fortgesetzter Lauf): Begleitdatei <sicherung>.meta = Kopie des Merkzettels (lifeagents rollback kennt den
#   Vorgaenger so auch NACH upgrade_finish, wenn der Merkzettel weg ist) + result_set backup. Ohne Sicherung no-op.
_upg_backup_recorded() {
  local b="$1"
  [ -n "$b" ] && [ -s "$b" ] || return 0
  if [ ! -s "${b}.meta" ] && [ -f "$UPGRADE_MARKER" ]; then cp -f "$UPGRADE_MARKER" "${b}.meta" && chmod 0600 "${b}.meta"; fi
  result_set backup "$b"
}

# upgrade_node_switched — 0, wenn dieser (ggf. fortgesetzte) Tausch die Node-Hauptversion wechselt (native n8n-
# Bausteine wie isolated-vm muessen dann gegen die neue Node-Version neu gebaut werden).
upgrade_node_switched() {
  local from
  [ -f "$UPGRADE_MARKER" ] || return 1
  from="$(read_env_value "$UPGRADE_MARKER" FROM_NODE || true)"
  [ -n "$from" ] && [ "$from" != "$NODE_MAJOR" ]
}

# _upg_record_master_from — Verbund: Image + compose.yml vor diesem Update in den Merkzettel (FROM_MASTER_IMAGE, FROM_COMPOSE).
#   Nach einem master-Wechsel (lib/master_swap.sh) stehen sie noch im Wechsel-Ordner, sonst gilt das laufende. Die Datei liegt
#   neben der Sicherung (<sicherung>.compose.yml), damit der Rueckweg auch nach upgrade_finish weiss, wohin zurueck.
_upg_record_master_from() {
  local img="${LA_MASTER_IMAGE:-}" src="$LA_COMPOSE_FILE" dst backup
  if master_swap_pending; then img="$(_swap_get FROM)"; src="$SWAP_DIR/compose.old.yml"; fi
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP || true)"
  dst="${backup:-$UPGRADE_MARKER}.compose.yml"
  mkdir -p "$(dirname "$dst")"
  install -m 0600 "$src" "$dst"
  env_upsert "$UPGRADE_MARKER" FROM_MASTER_IMAGE "$img"
  env_upsert "$UPGRADE_MARKER" FROM_COMPOSE "$dst"
}

# upgrade_finish — sobald der Tausch steht (n8n bereit, Gateway neu gestartet; vor dem Workflow-Deploy): Merkzettel weg,
# alte Sicherungen bis auf die letzten UPGRADE_KEEP raeumen (erst jetzt, damit ein gescheiterter Tausch nie die juengste loescht).
upgrade_finish() {
  [ -f "$UPGRADE_MARKER" ] || return 0
  local backup
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP || true)"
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

# _upg_compose_can_rollback <merkzettel> — kann `lifeagents rollback` im Verbund aus diesem Merkzettel zurueck? Vorheriges
#   master-Image eingetragen und irgendeine Versionsangabe (auch 'dev'). Die eine Regel fuer Rueckweg und Hinweis.
_upg_compose_can_rollback() {
  [ -n "$(read_env_value "$1" FROM_MASTER_IMAGE 2>/dev/null || true)" ] \
    && [[ "$(read_env_value "$1" FROM_RELEASE 2>/dev/null || true)" =~ ^[A-Za-z0-9._-]{1,64}$ ]]
}

# upgrade_rollback_hint — der manuelle Rueckweg (nur wenn n8n nach dem Update nicht bereit wird). Druckt die
# Kommandos mit eingesetzten Pfaden; Ablauf: n8n stoppen -> DB aus der Sicherung neu anlegen -> alte Version
# installieren. Die DB wird komplett neu angelegt (dropdb + pg_restore --create), damit keine Tabellen der neuen
# n8n-Version liegen bleiben, an denen ein spaeteres Update erneut scheitern wuerde. Im Verbund nur der Befehl
# `lifeagents rollback` ueber docker exec -it (Tests: tests/mock_runtime/cases.sh RH).
upgrade_rollback_hint() {
  local backup from_n8n from_node from_rel ktab reinstall txt
  backup="$(read_env_value "$UPGRADE_MARKER" BACKUP 2>/dev/null || true)"
  from_n8n="$(read_env_value "$UPGRADE_MARKER" FROM_N8N 2>/dev/null || true)"
  from_node="$(read_env_value "$UPGRADE_MARKER" FROM_NODE 2>/dev/null || true)"
  from_rel="$(read_env_value "$UPGRADE_MARKER" FROM_RELEASE 2>/dev/null || true)"
  ktab="$(read_env_value "$UPGRADE_MARKER" KEY_TABLE 2>/dev/null || true)"
  # Das Vorgaenger-Release ueber den Bootstrap-Launcher install.sh — nicht ueber `lifeagents update`: scheitert der Tausch,
  # ist noch die alte CLI installiert (install_cli laeuft erst am Ende) und kennt keine Versionswahl. install.sh ist
  # self-contained und prueft die SHA256-Summe. Geladen wird das install.sh des neuen Release (Release-Asset, anonym). URL
  # fest auf github.com (PROVISION_GH_API = nur Test-Override).
  local boot_rel="latest/download"
  case "${RELEASE_TAG:-}" in v[0-9]*) boot_rel="download/${RELEASE_TAG}" ;; esac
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
  # Verbund: kein systemctl/runuser/dropdb/install.sh auf dem Rechner; der Rueckweg ist `lifeagents rollback` im master
  # (vorheriges master-Image + compose.yml aus dem Merkzettel). Versprochen nur, wenn er dort laufen kann.
  if rt_is_compose; then
    if [ -z "$backup" ]; then
      txt='
  Es gibt keine Sicherung von vor dem Update (die Erstinstallation war nie abgeschlossen) — ein Rückweg ist nicht möglich.
'
    elif _upg_compose_can_rollback "$UPGRADE_MARKER"; then
      txt="
  Zurück zur vorigen Version — nur nötig, wenn dein Assistent nach dem Update dauerhaft nicht startet.
  Gib im Terminal (Mac) oder in der PowerShell (Windows) ein:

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
    printf '%s\n' "$txt" >&2
    if [ "$(ui_fd)" = 3 ]; then { printf '%s\n' "$txt" >&3; } 2>/dev/null || true; fi
    return 0
  fi
  case "$from_rel" in
    v[0-9]*) reinstall="    curl -fsSL 'https://github.com/${PROVISION_REPO_SLUG}/releases/${boot_rel}/install.sh' -o /root/install.sh \\
      && bash /root/install.sh --version ${from_rel} --profile ${PROFILE:-release}" ;;
    *)       reinstall="    # Der vorherige Stand war kein Release ('${from_rel:-unbekannt}') -> den alten Baum erneut mit provision.sh einspielen." ;;
  esac
  if [ -z "$backup" ]; then
    txt='
  Es gibt keine Sicherung von vor dem Update (die Erstinstallation war nie abgeschlossen) — Installation neu aufsetzen.
'
  else
    txt="
  RÜCKWEG — nur nötig, wenn n8n nach dem Update dauerhaft nicht startet (Diagnose zuerst: journalctl -u n8n -n 100).
  Am einfachsten: lifeagents rollback (führt genau die Schritte unten aus, mit Rückfrage). Von Hand:
  Als root ausführen; holt die Daten von VOR dem Update zurück und spielt danach wieder den vorherigen Stand ein
  (${from_rel:-?}, n8n ${from_n8n:-?}; vorher Node.js ${from_node:-?}):

    systemctl stop n8n
    K=\"\$(runuser -u postgres -- psql -X -tA -d ${N8N_DB_NAME} -c \"SELECT value FROM ${ktab:-core.backup_key} WHERE key='${BACKUP_KEY_NAME}'\")\"
    runuser -u postgres -- dropdb ${N8N_DB_NAME}
    gpg --batch --pinentry-mode loopback --passphrase-fd 3 -d ${backup} 3< <(printf '%s' \"\$K\") \\
      | runuser -u postgres -- pg_restore --create -d postgres
    rm -f ${UPGRADE_MARKER}
${reinstall}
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
#   Quelle: der Merkzettel eines unvollendeten Updates, sonst die juengste pre-upgrade-Sicherung samt Begleitdatei .meta
#   (upgrade_prepare). Zeigt, was passiert, fragt nach (nur mit Terminal: Daten seit der Sicherung gehen verloren -> nie
#   automatisch, auch nicht aus dem Chat), prueft den Schluessel an der Sicherung, stellt die ganze DB her und spielt den
#   vorherigen Stand ueber dessen install.sh ein (--version, anonym, SHA256). Sicherheitsnetz: die aktuelle DB wird nur
#   umbenannt (<db>_before_rollback); scheitert das Herstellen, kommt sie unveraendert zurueck. Erst nach einem
#   erfolgreichen Einspielen wird sie geloescht.
# _rb_resume — nach einem Abbruch des Rueckwegs n8n und die Update-Timer wieder an (sonst kaeme keine Release-Karte mehr
#   und Chat-Auftraege blieben liegen, bis zum naechsten vollen Provision).
_rb_resume() { svc_start n8n lifeagents-update-run.timer lifeagents-update-check.timer 2>/dev/null || true; }
# _rb_profile_args -> "--profile <p>" mit derselben Aufloesung wie provision.sh (gespeichert, sonst dev): dev wird nie gespeichert,
#   und install.sh haengt ohne --profile selbst release an (fragte eine dev-Installation beim Rueckweg wie neu).
_rb_profile_args() { local p; p="$(_install_profile)"; case "$p" in release) ;; *) p=dev ;; esac; printf -- '--profile %s' "$p"; }

#   Braucht: common.sh, fetch_release.sh (_gh_release_json/_gh_fetch), deploy_workflows.sh (Owner-chat_id fuer die Meldung).
upgrade_rollback() {
  # --yes nur im Docker-Verbund: fuer einen Aufruf per `docker exec` ohne Terminal (Aufrufer: CI genericity.yml). Das
  # "rollback" der Start-App ist etwas anderes (nimmt das Journal der Einrichtung zurueck) und ruft dies nicht auf.
  local assume_yes=0
  # Optionen vor allem anderen pruefen: eine vertippte Option darf den Rueckweg nie starten.
  case "${1:-}" in
    '') ;;
    --help|-h)
      printf '%s\n' 'Usage: lifeagents rollback [--yes]' \
        '  Nach einem gescheiterten Update: Daten von vor dem Update herstellen und den vorherigen Stand einspielen.' \
        '  Was seit der Sicherung gespeichert wurde, geht verloren; fragt vorher nach. Braucht root.' \
        '  --yes  ohne Rückfrage (nur im Docker-Verbund, Aufruf ohne Terminal)' >&2
      return 0 ;;
    --yes)
      rt_is_compose || die "--yes gibt es nur im Docker-Verbund — hier bitte im Terminal bestätigen."
      assume_yes=1 ;;
    *) die "Unbekannte Option für rollback: $1 — es wurde nichts geändert (lifeagents rollback --help)." ;;
  esac
  [ "$#" -le 1 ] || die "Zu viele Angaben für rollback — es wurde nichts geändert (lifeagents rollback --help)."
  upgrade_move_guard --any
  require_root
  lifeagents_db_name >/dev/null
  local src backup from_rel ktab key choice when work url kr rc=0 keep="${N8N_DB_NAME}_before_rollback" from_img="" from_compose=""
  if [ -f "$UPGRADE_MARKER" ]; then
    src="$UPGRADE_MARKER"; backup="$(read_env_value "$src" BACKUP || true)"
  else
    backup="$(find "$UPGRADE_BACKUP_DIR" -maxdepth 1 -name 'pre-upgrade-*.dump.gpg' -printf '%T@\t%p\n' 2>/dev/null \
                | sort -rn | head -n1 | cut -f2- || true)"   # fehlt der Ordner (nie ein Update), gilt: keine Sicherung
    src="${backup:+${backup}.meta}"
  fi
  [ -n "$backup" ] && [ -s "$backup" ] && [ -n "$src" ] && [ -r "$src" ] \
    || die "Keine Sicherung von vor einem Update gefunden (${UPGRADE_BACKUP_DIR}) — ein Rückweg ist nicht möglich."
  from_rel="$(read_env_value "$src" FROM_RELEASE || true)"
  ktab="$(read_env_value "$src" KEY_TABLE || true)"
  if _release_is_gone "$from_rel"; then
    die "Der vorherige Stand ${from_rel} stammt aus der Zeit vor ${RELEASE_HISTORY_START} und ist im öffentlichen Repo nicht ladbar — kein Rückweg. Die Sicherung bleibt unter ${backup}."
  fi
  # Verbund: der vorherige Stand ist das vorherige master-Image samt compose.yml (Merkzettel), es wird nichts geladen ->
  # auch ein Stand mit FROM_RELEASE=dev kommt zurueck (die Nummer liefert dann sein Abbild, siehe unten). Klassisch braucht der
  # Rueckweg das install.sh eines Release.
  if rt_is_compose && _upg_compose_can_rollback "$src"; then
    :
  else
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

  # Vorab das install.sh des Vorgaengers holen und pruefen — Netz- oder Signaturfehler fallen so auf, bevor irgendetwas
  # geaendert ist. Mit Schluesselbund: Unterschrift + exakte Zeile in SHA256SUMS (gh-download-Block). Ein unsigniertes
  # Vorgaenger-Release scheitert damit hier (sein install.sh verlangte mit dem installierten Bund dieselbe Unterschrift
  # erst nach dem Zuruecksetzen der Daten). Ohne Bund: Abbruch (nie ein ungepruefter
  # install.sh als root; Paritaet fetch_and_run_release).
  # Docker-Verbund: kein install.sh — der vorherige Stand IST das vorherige master-Image (lief hier schon, per Digest
  # festgelegt) samt seiner compose.yml aus dem Merkzettel; beides muss vor jeder Aenderung bereitliegen.
  if rt_is_compose; then
    from_img="$(read_env_value "$src" FROM_MASTER_IMAGE || true)"; from_compose="$(read_env_value "$src" FROM_COMPOSE || true)"
    [ -n "$from_img" ] && [ -r "$from_compose" ] \
      || die "Der Merkzettel nennt kein vorheriges Programm-Paket (FROM_MASTER_IMAGE/FROM_COMPOSE) — kein automatischer Rückweg, es wurde nichts geändert."
    rt_image_ensure "$from_compose" "$from_img" \
      || die "Das vorherige Programm-Paket ${from_img} ist nicht ladbar — Rückweg abgebrochen, es wurde nichts geändert."
    # Gesetz Versionsnummer (common.sh): ein Ziel ohne Nummer (Merkzettel aus einem dev-Stand) nimmt die seines Abbilds; sonst
    # braeche release_tag_resolve das Einspielen erst ab, nachdem die Daten schon zurueckgesetzt sind.
    if [ "$(_install_profile)" = release ] && ! version_is_named "$from_rel"; then
      from_rel="$(rt_image_release_tag "$from_img")" \
        || die_because no_version "Der vorherige Stand trägt keine Versionsnummer, auch sein Programm-Paket nicht — Rückweg abgebrochen, es wurde nichts geändert."
    fi
  else
  work="$(mktemp -d)"
  _gh_release_json "${PROVISION_GH_API}/repos/${PROVISION_REPO_SLUG}/releases/tags/${from_rel}" "$work/rel.json"
  url="$(_asset_url "$work/rel.json" install.sh)"
  [ -n "$url" ] || die "Release ${from_rel} hat kein install.sh — kein automatischer Rückweg, es wurde nichts geändert."
  kr="$(_release_keyring)"
  [ -n "$kr" ] || die "Der Release-Signierschlüssel fehlt (/etc/lifeagents/release-signing.gpg) — der Rückweg lädt nichts Ungeprüftes, es wurde nichts geändert. Abhilfe: install.sh der gewünschten Version erneut ausführen."
  _release_fetch_verify "$work/rel.json" "$work" install.sh "$from_rel" "$kr"
  fi

  log "Dienste anhalten und die Datenbank aus der Sicherung herstellen ..."
  svc_stop lifeagents-update-run.timer lifeagents-update-check.timer n8n 2>/dev/null || true
  pg_su_exec dropdb --if-exists --force "$keep" >/dev/null 2>&1 || true
  pg_su_psql -X -q -v ON_ERROR_STOP=1 -d postgres \
      -c "ALTER DATABASE \"${N8N_DB_NAME}\" RENAME TO \"${keep}\"" \
    || { _rb_resume; die "Datenbank ließ sich nicht beiseitelegen (noch Verbindungen?) — Rückweg abgebrochen, es wurde nichts geändert."; }
  if ! gpg_sym_decrypt "$key" "$backup" | pg_su_stdin pg_restore --create -d postgres; then
    pg_su_exec dropdb --if-exists --force "$N8N_DB_NAME" >/dev/null 2>&1 || true
    pg_su_psql -X -q -d postgres -c "ALTER DATABASE \"${keep}\" RENAME TO \"${N8N_DB_NAME}\"" || true
    _rb_resume
    die "Herstellen der Sicherung fehlgeschlagen — die bisherige Datenbank ist unverändert zurück. Diagnose: journalctl -u postgresql -n 50"
  fi
  _upg_carry_backup_keys "$keep" \
    || warn "Die Sicherungs-Schlüssel von vor dem Rückweg ließen sich nicht übernehmen (die beiseitegelegte Datenbank ${keep} hat sie noch) — Notfallblatt danach mit 'lifeagents backup key' prüfen."
  rm -f "$UPGRADE_MARKER"
  ok "Daten vom ${when} wiederhergestellt."

  if rt_is_compose; then
    _rb_compose_switch "$from_rel" "$from_img" "$from_compose" "$keep" "$when"
    return 0
  fi
  log "Vorherigen Stand ${from_rel} einspielen ..."
  # shellcheck disable=SC2046  # bewusst geteilt: genau "--profile dev|release"
  LIFEAGENTS_ALLOW_DOWNGRADE=1 bash "$work/install.sh" --version "$from_rel" $(_rb_profile_args) || rc=$?
  rm -rf -- "$work"
  if [ "$rc" -ne 0 ]; then
    _rb_resume
    warn "Die Daten sind zurückgesetzt, das Einspielen von ${from_rel} ist aber gescheitert (Exit ${rc}). Die vorige Datenbank liegt noch als ${keep}. Nur das Einspielen erneut starten (die Daten NICHT noch einmal zurücksetzen): curl -fsSL '${url}' -o /root/install.sh && bash /root/install.sh --version ${from_rel} $(_rb_profile_args)"
    return 1
  fi
  pg_su_exec dropdb --if-exists --force "$keep" >/dev/null 2>&1 || true
  notify_owner_telegram "Rückweg fertig: dein System läuft wieder auf ${from_rel}, mit den Daten vom ${when}." || true
  ok "Rückweg fertig: ${from_rel} mit den Daten vom ${when}."
}

# _rb_compose_switch <from_rel> <image> <compose-datei> <beiseite-db> <wann> — Verbund-Schluss von upgrade_rollback: die Daten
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
