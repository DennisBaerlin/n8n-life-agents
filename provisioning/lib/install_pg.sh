# install_pg.sh — PostgreSQL im Docker-Verbund (offizieller postgres-Container, Hauptversion PG_VERSION per Image-Pin)
# mit n8n-DB und -Rolle. Gesourct von provision.sh. Definiert install_postgres (Container + DB/Rolle), require_utf8_db,
# apply_db_timezone. Liest Globals (provision.sh setzt Defaults): PG_VERSION, N8N_DB_NAME, N8N_DB_USER, N8N_DB_PASSWORD,
# TIMEZONE (nur install_postgres).

# Ein Programm als Postgres-Superuser (pg_su_exec, runtime.sh: docker exec im Postgres-Container).
_pg_super() { pg_su_exec "$@"; }

# require_utf8_db — UTF-8 ist Gesetz (provisioning/CLAUDE.md): eine bestehende Nicht-UTF8-App-DB (angelegt auf einem
# System mit LANG="C", Proxmox-Vorlage) speichert Umlaute nur als Bytes. Nie still weiter, nie automatisch
# loeschen. Laeuft zweimal: in preflight() (vor upgrade_prepare -> ein Update haelt n8n gar nicht erst an) und nach
# createdb in install_postgres. Fehlt die DB (oder PG), ist nichts zu pruefen.
require_utf8_db() {
  local enc
  enc="$(pg_db_encoding "${N8N_DB_NAME}")"
  if [ -z "$enc" ] || [ "$enc" = "UTF8" ]; then return 0; fi
  if [ "$(_pg_super psql -X -tA -d "${N8N_DB_NAME}" -c "SELECT 1 FROM pg_namespace WHERE nspname='core'" 2>/dev/null)" = "1" ]; then
    # Bestand mit Daten: kein Loesch-Rat (purge vernichtet alles). Ein Umzugs-Pfad (Dump -> UTF8-DB -> Restore) ist
    # bewusst nicht gebaut, solange keine solche Instanz existiert.
    die "Die Datenbank '${N8N_DB_NAME}' ist nicht UTF-8 (sondern ${enc}) und enthält bereits Daten. NICHTS löschen — \
dieser Installer bricht ab, n8n läuft unverändert weiter. Für den Umzug auf UTF-8 bitte im Projekt melden."
  fi
  die "Die Datenbank '${N8N_DB_NAME}' ist nicht UTF-8 (sondern ${enc}) — angelegt von einer älteren Installer-Version auf \
einem System ohne Spracheinstellung; Umlaute würden darin nicht korrekt gespeichert. Sie enthält noch keine Daten \
(fehlgeschlagene Erstinstallation): 'bash setup.sh --uninstall --delete-data' auf dem Rechner löscht sie, danach neu \
einrichten."
}

# apply_db_timezone — Sitzungs-Zeitzone der App-DB = Haushalts-Zeitzone (TIMEZONE, provision.sh
# resolve_household_timezone). Jede SQL-Stelle mit CURRENT_DATE / ::date / core.fn_today() rechnet "heute" in der
# Sitzungs-Zeitzone; ohne das gilt die initdb-Zeitzone des Clusters (Container: UTC -> zwischen 00 und 02 Uhr ein
# anderer Tag). PostgreSQL-Weg: Default je Datenbank (ALTER DATABASE … SET, gilt fuer neue Sitzungen jeder Rolle);
# PostgreSQL prueft den Namen selbst gegen seine tz-Datenbank. Idempotent: nur bei Abweichung (pg_db_role_setting),
# dann PG_TZ_CHANGED=1 -> install_n8n_unit startet n8n neu (seine offenen DB-Verbindungen behielten sonst die alte).
apply_db_timezone() {
  [ -n "${TIMEZONE:-}" ] || die "TIMEZONE nicht gesetzt (derive_network_config muss vorher laufen)."
  local cur
  cur="$(_pg_super psql -X -tA -d "${N8N_DB_NAME}" -c "SELECT split_part(s, '=', 2) FROM pg_db_role_setting r \
JOIN pg_database d ON d.oid = r.setdatabase CROSS JOIN LATERAL unnest(r.setconfig) s \
WHERE d.datname = current_database() AND r.setrole = 0 AND lower(split_part(s, '=', 1)) = 'timezone'")"
  if [ "$cur" = "$TIMEZONE" ]; then
    log "Datenbank-Zeitzone ${TIMEZONE} (unverändert)."
    return 0
  fi
  _pg_super psql -X -q -v ON_ERROR_STOP=1 -d "${N8N_DB_NAME}" \
    -c "ALTER DATABASE \"${N8N_DB_NAME}\" SET timezone = '${TIMEZONE}';" \
    || die "Datenbank-Zeitzone '${TIMEZONE}' konnte nicht gesetzt werden (PostgreSQL kennt den Namen nicht?)."
  # shellcheck disable=SC2034  # liest install_n8n_unit (install_n8n.sh, gesourct): Neustart nach Zeitzonen-Wechsel
  PG_TZ_CHANGED=1
  ok "Datenbank-Zeitzone auf ${TIMEZONE} gesetzt${cur:+ (vorher ${cur})}."
}

install_postgres() {
  # Der offizielle postgres:17-Container (UTF-8/C.UTF-8 per initdb-Args in compose.yml). Auf frischem Volume laeuft erst ein
  # Init-Server nur am Socket, dann der echte Start -> auf den TCP-Healthcheck warten, sonst greift der Installer in den
  # Neustart hinein.
  svc_up postgresql
  rt_wait_healthy "$LA_PG_CONTAINER" 180 || die "PostgreSQL-Container wurde nicht gesund ($(svc_logs_hint postgresql))."

  # Eine frische Installation braucht einen Moment, bis der Cluster Verbindungen annimmt.
  pg_wait_ready 30 || die "PostgreSQL-Cluster nimmt keine Verbindungen an."

  # --- role + database (guarded). Passwort nur ueber die 600-Treiberdatei als psql-Variable (nie im argv, quoting-sicher). ---
  log "n8n-DB-Rolle/Datenbank sicherstellen ..."
  [ -n "${N8N_DB_PASSWORD:-}" ] || die "N8N_DB_PASSWORD nicht gesetzt (prepare_n8n_env muss vorher laufen)."

  local verb=CREATE
  if [ "$(_pg_super psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${N8N_DB_USER}'")" = "1" ]; then verb=ALTER; fi
  # N8N_DB_NAME=postgres: die App-Datenbank existiert beim Erstlauf noch nicht (createdb folgt unten).
  { psql_setvar dbpw "$N8N_DB_PASSWORD"
    printf "%s ROLE %s WITH LOGIN PASSWORD :'dbpw';\n" "$verb" "$N8N_DB_USER"
  } | N8N_DB_NAME=postgres psql_superuser_driver -q || die "n8n-DB-Rolle '${N8N_DB_USER}' konnte nicht angelegt/aktualisiert werden."

  if [ "$(_pg_super psql -tAc "SELECT 1 FROM pg_database WHERE datname='${N8N_DB_NAME}'")" != "1" ]; then
    # Kodierung ausdruecklich (template0, sonst erbt sie template1 des Clusters) — contract_lint Check 20.
    _pg_super createdb -O "${N8N_DB_USER}" -E UTF8 --locale=C.UTF-8 -T template0 "${N8N_DB_NAME}"
  fi

  # Guard vor jedem Schema-/Seed-Schritt (der erste Lauf in preflight sah eine frische DB noch nicht).
  require_utf8_db
  apply_db_timezone

  ok "PostgreSQL ${PG_VERSION} bereit (DB '${N8N_DB_NAME}', Rolle '${N8N_DB_USER}')."
}
