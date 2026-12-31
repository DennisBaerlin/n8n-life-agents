# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) in den Nutzertexten sind gewollt
# apply_schema.sh — bash-Pendant zu db_apply.ps1 fuer den Auslieferungs-Kern.
# Gesourct von provision.sh (und der Runtime-CLI); definiert apply_schema().
#
# Faehrt dasselbe Schema wie die Dev-Werkzeugkette (db_apply.ps1) aus denselben getrackten
# packages/*/db-Artefakten — Drift kann nur in dieser duennen Ausfuehrungslogik entstehen. Flyway-Modell,
# vier Phasen:
#   1. idempotente Baseline-Inits (packages/<pkg>/db/*.sql: Tabellen/Trigger/inline-Baseline-fns) — laufen immer
#   2. versionierte Einmal-Migrationen (packages/<pkg>/db/migrations/V{NNN}__*.sql) — je genau einmal,
#      gated ueber core.migration_should_apply (unveraenderlich).
#   3. Repeatables (packages/<pkg>/db/migrations/R__*.sql: Views + Tool-Functions) — bei Inhalts-
#      Aenderung neu, gated ueber core.repeatable_should_apply (Checksum). Beide Typen leben in der einen
#      Tabelle core.schema_version (packages/core/db/core.schema_version_init.sql, Flyway-Single-Table).
#   4. Hardening + drei DB-Rollen + Laufzeit-Grants (packages/core/db/util/util_*.sql) — laufen immer, nach den
#      R__-Repeatables (GRANT SELECT ON ALL TABLES deckt die Views, GRANT EXECUTE die R__-Functions).
#
# Laeuft als postgres-Superuser (pg_su_psql, runtime.sh: Peer-Auth am lokalen Socket bzw. docker exec im Verbund): CREATE ROLE
# (core_ro/context_ro + per-Paket finance_rw/finance_ro via fn_provision_package_roles),
# CREATE EXTENSION pgcrypto und REVOKE auf schema public brauchen Superuser. Alles in einer psql-Session,
# ON_ERROR_STOP=1 (Fail-fast, identische Semantik zum PowerShell-Pendant).
#
# Liest Globals (provision.sh setzt Defaults): REPO_ROOT, N8N_DB_NAME, N8N_DB_USER.

DB_SUPERUSER="postgres"

# --- Baseline (Grundstand) der versionierten Migrationen ---------------------------------------------------------------
# Die V-Dateien bis zu dieser Grenze je Paket sind geloescht: die Inits tragen ihren Endstand (Flyway-Baseline). Eine
# Installation, die sie angewendet hat, traegt ihre Ledger-Eintraege weiter; eine aeltere fehlte der Umbau. Feste Liste
# statt aus dem Dateisystem abgeleitet (eine neue V-Datei darf die Grenze nie verschieben). Pflicht-Zwischenstand =
# das Release, das alle diese Dateien noch enthielt.
LA_SCHEMA_BASELINE='core:V042 finance:V045 career:V008 estate:V004 paperless:V001'
LA_SCHEMA_BASELINE_RELEASE='v0.51.0-rc.8'
# Weitere Pflicht-Zwischenversionen, aelteste zuerst: <zwischenversion>:<ab hier erfuellt>. Die erste holt offene Karten, Zeitplaene und Kosten aus n8n; danach
# baut es niemand mehr nach. v0.66.1 behebt Fehler von v0.66.0, die Vorab-Fassung uebernahm schon.
LA_STEP_RELEASES='v0.66.1:v0.66.0-rc.1'

# shellcheck source=update_step.sh
. "$(dirname "${BASH_SOURCE[0]}")/update_step.sh"

# schema_baseline_missing -> installierte Pakete (Leerzeichen-Liste) mit einem Ledger-Eintrag UNTER ihrer Baseline, aber ohne
#   den Baseline-Eintrag selbst; leer = alles gut, '?' = Stand nicht bestimmbar. Nur unter der Baseline zaehlt: eine frische
#   Installation traegt nur Eintraege darueber (z. B. core:V043), die geloeschten Dateien hat sie nie gesehen. Frisch (keine
#   VERSION und kein laufendes Postgres, keine App-DB, kein Ledger) laeuft durch. Eine bestehende Installation mit
#   angehaltenem Postgres startet ihn fuer die Pruefung (das aendert keine Daten); jeder Lese- oder Abfragefehler ergibt '?',
#   nie leer. Nur Pakete aus core.package_registry (Core immer): ein mit --keep-data abgebautes Paket haelt sonst jedes Update
#   an. Die Abfrage steht in schema_baseline_missing.sql (dort auch ihr Test).
schema_baseline_missing() {
  local db="${N8N_DB_NAME:-n8n}" out
  if ! svc_is_active postgresql; then
    [ -e "$(lifeagents_version_marker)" ] || return 0
    { svc_up postgresql && rt_wait_healthy "$LA_PG_CONTAINER" 180 && pg_wait_ready 30; } >/dev/null 2>&1 || { printf '?'; return 0; }
  fi
  out="$(pg_su_psql -X -tA -v ON_ERROR_STOP=1 -d postgres -c "SELECT count(*) FROM pg_database WHERE datname = '${db}'" 2>/dev/null)" \
    || { printf '?'; return 0; }
  [ "$(printf '%s' "$out" | tr -d '\r[:space:]')" = 1 ] || return 0
  out="$(pg_su_psql -X -tA -v ON_ERROR_STOP=1 -d "$db" -v baseline="$LA_SCHEMA_BASELINE" \
           -f "$(dirname "${BASH_SOURCE[0]}")/schema_baseline_missing.sql" 2>/dev/null)" || { printf '?'; return 0; }
  # Nur die Marker-Zeile zaehlt (sonst liest ein Hinweis von psql als Paketliste); fehlt sie, ist der Stand unbekannt.
  case "$out" in *baseline-missing:*) ;; *) printf '?'; return 0 ;; esac
  printf '%s\n' "$out" | tr -d '\r' | sed -n 's/^baseline-missing: *//p' | tail -n1 | tr -d '\n'
}

# takeover_step_release -> der Zwischenschritt, der vor dieser Version noch fehlt; rc 1 = keiner. Er fehlt, wenn die eingespielte Version aelter
#   ist oder eine Uebernahme aus n8n offen blieb (Vermerk kern-takeover.<paket>, install_kern.sh); dann ist es nie eine aeltere als die
#   eingespielte. Frisch (keine VERSION) und dev (nicht vergleichbar) ohne Vermerk laufen durch.
takeover_step_release() {
  local have f pkgs step takeover="${LA_STEP_RELEASES%%:*}"
  have="$(cat "$(lifeagents_version_marker)" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
  for step in $LA_STEP_RELEASES; do
    [ "$(release_cmp "$have" "${step#*:}" 2>/dev/null || true)" != -1 ] || { printf '%s' "${step%%:*}"; return 0; }
  done
  for f in "${UPGRADE_STATE_DIR:-/var/lib/lifeagents}"/kern-takeover.*; do
    [ -e "$f" ] || continue
    installed_needs_n8n || continue
    # Der Zwischenschritt uebernimmt nur Installiertes; der Vermerk eines entfernten Pakets hielte sonst jedes Update fuer immer an.
    ! pkgs="$(pg_su_psql -X -tA -v ON_ERROR_STOP=1 -d "${N8N_DB_NAME:-n8n}" -c 'SELECT package FROM core.package_registry' 2>/dev/null)" \
      || grep -qxF "${f##*.}" <<<"$pkgs" || continue
    if [ "$(release_cmp "$have" "$takeover" 2>/dev/null || true)" = 1 ]; then printf '%s' "$have"; else printf '%s' "$takeover"; fi
    return 0
  done
  return 1
}

# schema_baseline_guard — vor der ersten Aenderung (provision.sh direkt nach load_install_env, vor jeder Frage und jedem
#   Schreiben nach core.env): eine Installation unter der Baseline bricht ab, statt mit fehlenden Umbauten weiterzulaufen.
#   Zu alt: Grund master_image wie classic_install_guard, auch eine alte DB meldet das als „kein Neuversuch“. Nicht lesbar: Grund
#   db, denn ein neuer Versuch kann helfen, und der Satz raet dazu. Nach einem master-Wechsel laeuft schon das neue Abbild; dieser
#   Lauf hat trotzdem nichts geaendert (ein offenes frueheres Update schon: result_untouched), und VERSION nennt den alten Stand,
#   darum nimmt `lifeagents update --version <Pflicht-Zwischenstand>` danach den Zwischenschritt an.
#   Meist geht der Zwischenschritt von selbst (update_step.sh step_park): Dann endet der Lauf hier mit 0. Hat er aufgegeben oder kam der Auftrag mit einem
#   Rueckweg zurueck, ist der Grund unknown: Ein neuer Auftrag beginnt von vorn, der Knopf dafuer muss in der Meldung stehen.
#   Test: tests/mock_runtime/cases.sh (BL.*).
schema_baseline_guard() {
  local miss cli step="$LA_SCHEMA_BASELINE_RELEASE" run='Dein Assistent läuft weiter. ' why=master_image
  miss="$(schema_baseline_missing)"
  [ -n "$miss" ] || step="$(takeover_step_release)" || { step_done; return 0; }
  if [ "$miss" != '?' ]; then
    if step_park "$step"; then exit 0; elif [ "$?" -eq 2 ]; then why=unknown; fi
  fi
  ! upgrade_open_backup >/dev/null || run=''   # halb umgebaut: ob er noch ganz laeuft, ist offen
  result_untouched; cli="$(rt_master_cli_hint tty)"
  if [ "$miss" = '?' ]; then
    log "Datenbank-Grundstand nicht lesbar (Baseline ${LA_SCHEMA_BASELINE})."
    die_because db "Das Update wurde angehalten, dieser Versuch hat an deinen Daten nichts geändert. Der Datenspeicher hat auf die Prüfung nicht geantwortet. Prüfe mit „${cli} doctor“, was los ist, und starte das Update danach erneut."
  fi
  log "Zwischenschritt noetig: ${step} (Datenbank-Grundstand fehlt fuer: ${miss:-nichts}, Baseline ${LA_SCHEMA_BASELINE})."
  result_set step "$step"   # fuer _tell_unchanged
  die_because "$why" "Das Update wurde angehalten, dieser Versuch hat an deinen Daten nichts geändert. ${run}Für neuere Versionen brauchst du erst einen Zwischenschritt: Gib „${cli} update --version ${step}“ ein und starte das Update danach erneut."
}

# _schema_psql … — psql als postgres-Superuser gegen die n8n-DB. Peer-Auth am Socket,
# kein Passwort. ON_ERROR_STOP=1 + -X (ignoriert ~/.psqlrc des postgres-Users).
_schema_psql() {
  pg_su_psql -v ON_ERROR_STOP=1 -X -d "$N8N_DB_NAME" "$@"
}

# _emit_sql_file <path>  — Datei-Inhalt inline in den Treiber-Stream (statt psql \i,
# damit der postgres-User die root-eigenen Repo-Dateien nicht selbst lesen muss; nur
# die 0644-Treiberdatei in /tmp wird von postgres geoeffnet).
_emit_sql_file() {
  printf '\n-- ===== %s =====\n' "${1#"$REPO_ROOT/"}"
  cat "$1"
  printf '\n'
}

# _emit_migration <path>  — eine versionierte Migration als atomar-gegatete Einheit:
# Reservierung (core.migration_should_apply) + Anwendung in einer Transaktion. Schon
# angewandt -> \if-FALSE ueberspringt den Inhalt; Fehler -> ON_ERROR_STOP rollt die
# offene Transaktion (inkl. Reservierung) zurueck -> laeuft beim naechsten Mal erneut.
_emit_migration() {
  local path="$1" base ver sum
  base="$(basename "$path")"
  ver="${base%%__*}"                         # 'V001__foo.sql' -> 'V001'
  sum="$(md5sum "$path" | awk '{print $1}')"
  printf '\nBEGIN;\n'
  printf "SELECT CASE WHEN core.migration_should_apply('%s', '%s', '%s') THEN 'true' ELSE 'false' END AS _mig \\gset\n" \
    "$ver" "$base" "$sum"
  printf '\\if :_mig\n'
  # %s-Form statt printf-Format fuer das \echo: printf interpretiert im Format-String `\e` als ESC (0x1B)
  # -> aus `\echo` wuerde `<ESC>cho` und psql wirft einen Syntaxfehler. Als %s-Argument werden
  # Backslash-Escapes nicht verarbeitet -> der Meta-Befehl bleibt intakt.
  printf '%s\n' "\\echo '  [MIGRATION] anwenden: ${base}'"
  cat "$path"
  printf '\n\\else\n'
  printf '%s\n' "\\echo '  [MIGRATION] bereits angewandt, uebersprungen: ${base}'"
  printf '\\endif\n'
  printf 'COMMIT;\n'
}

# _emit_repeatable <path>  — ein Flyway-Repeatable (Views/Tool-Functions, packages/<pkg>/db/migrations/R__*.sql)
# als checksum-gegatete Einheit: core.repeatable_should_apply(relpfad, md5) entscheidet, ob der
# Inhalt neu ist. Unveraendert -> \if-FALSE ueberspringt; geaendert/neu -> anwenden. Tracking-Key =
# relativer Pfad (Forward-Slashes). Fehler -> ON_ERROR_STOP rollt die offene Transaktion (inkl.
# Reservierung/Update) zurueck -> laeuft beim naechsten Mal erneut.
_emit_repeatable() {
  local path="$1" base rel sum
  base="$(basename "$path")"
  rel="${path#"$REPO_ROOT/"}"                 # relativer Pfad = Tracking-Key
  sum="$(md5sum "$path" | awk '{print $1}')"
  printf '\nBEGIN;\n'
  printf "SELECT CASE WHEN core.repeatable_should_apply('%s', '%s') THEN 'true' ELSE 'false' END AS _rep \\gset\n" \
    "$rel" "$sum"
  printf '\\if :_rep\n'
  printf '%s\n' "\\echo '  [REPEATABLE] anwenden: ${base}'"   # %s-Form: s. _emit_migration (printf \e = ESC)
  cat "$path"
  printf '\n\\else\n'
  printf '%s\n' "\\echo '  [REPEATABLE] unveraendert, uebersprungen: ${base}'"
  printf '\\endif\n'
  printf 'COMMIT;\n'
}

# _emit_set_package <pkg>  — Session-GUC fuer das Ledger-Eigentum. Steht bewusst ausserhalb der
# per-Datei-BEGIN/COMMIT von _emit_migration/_emit_repeatable (Session-Level) -> wirkt fuer alle folgenden
# gegateten Dateien dieses Batches, bis der naechste Batch sie umsetzt. Inits/util sind ungegated -> die GUC
# ist dort wirkungslos, wird aber konsistent gesetzt.
_emit_set_package() { printf "\nSET lifeagents.package = '%s';\n" "$1"; }

# _emit_inits_for_dir <db_dir> <is_core 0|1>  — Phase-1-Baseline-Inits eines Verzeichnisses.
#   is_core=1: schema_version zuerst (der Treiber braucht core.migration_should_apply), dann ai_models vor
#   core.config (Modell-Trigger), dann der Rest sortiert. is_core=0: nur sortiert (Paket-/Flach-Inits sind
#   reihenfolge-tolerant: CREATE … IF NOT EXISTS, Helfer im selben *_init.sql).
_emit_inits_for_dir() {
  local d="$1" core="$2" f
  if [ "$core" = "1" ]; then
    local ord=("$d/core.schema_version_init.sql" "$d/agent.ai_models_init.sql" "$d/core.config_init.sql")
    for f in "${ord[@]}"; do [ -f "$f" ] || die "Pflicht-Init fehlt: $f"; _emit_sql_file "$f"; done
    for f in "$d"/*.sql; do
      case "$f" in "${ord[0]}"|"${ord[1]}"|"${ord[2]}") continue ;; esac
      [ -f "$f" ] && _emit_sql_file "$f"
    done
  else
    for f in "$d"/*.sql; do [ -f "$f" ] && _emit_sql_file "$f"; done
  fi
}

# _emit_core_role_phase  — Core-Phase 4: Hardening + RO-Rollen + Laufzeit-Owner-Grants auf agent,core.
#   Nur im Core-Apply (is_core). util_create_*_ro: LOGIN ohne Passwort bis bootstrap_owner es setzt.
_emit_core_role_phase() {
  local repo_db="$REPO_ROOT/packages/core/db" f
  _emit_set_package core
  for f in util_harden_db_security.sql util_create_core_ro.sql util_create_context_ro.sql; do
    [ -f "$repo_db/util/$f" ] || die "Pflicht-Util fehlt: $repo_db/util/$f"
    _emit_sql_file "$repo_db/util/$f"
  done
  printf '\n-- ===== runtime write-role grants core (%s) =====\n' "$N8N_DB_USER"
  printf 'GRANT USAGE ON SCHEMA agent, core TO %s;\n' "$N8N_DB_USER"
  # CREATE auf schema agent: der n8n-Memory-Node (memoryPostgresChat) legt agent.<agent>_chat_memory
  # zur Laufzeit selbst an -> ohne CREATE faellt der erste Agent-Turn mit "permission denied for schema agent".
  printf 'GRANT CREATE ON SCHEMA agent TO %s;\n' "$N8N_DB_USER"
  printf 'GRANT ALL ON ALL TABLES IN SCHEMA agent, core TO %s;\n' "$N8N_DB_USER"
  printf 'GRANT ALL ON ALL SEQUENCES IN SCHEMA agent, core TO %s;\n' "$N8N_DB_USER"
  printf 'GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA agent, core TO %s;\n' "$N8N_DB_USER"
  printf 'ALTER DEFAULT PRIVILEGES FOR ROLE %s IN SCHEMA agent GRANT ALL ON TABLES TO %s;\n' "$DB_SUPERUSER" "$N8N_DB_USER"
  printf 'ALTER DEFAULT PRIVILEGES FOR ROLE %s IN SCHEMA core  GRANT ALL ON TABLES TO %s;\n' "$DB_SUPERUSER" "$N8N_DB_USER"
  printf 'ALTER ROLE %s SET search_path = pg_catalog, agent, core;\n' "$N8N_DB_USER"
  # Keine Mitgliedschaft in core_ro: die Monitor-Specs laufen ueber das DEFINER-Fenster
  # agent.fn_monitor_ro_eval (EXECUTE oben per Sammel-Grant). Das REVOKE raeumt eine Mitgliedschaft auf
  # Bestands-Installationen ab (ohne Mitgliedschaft nur eine WARNING).
  printf 'REVOKE core_ro FROM %s;\n' "$N8N_DB_USER"
  # core.backup_key bleibt dem Owner-Schreibpfad vorbehalten, nie an Leserollen (REVOKE in
  # core.backup_key_init / util_create_core_ro).
}

# _emit_pkg_owner_grants <pkg>  — Laufzeit-Owner-Grants nur aufs <pkg>-Schema (Owner-Cred-Nodes:
#   die Crons schreiben/lesen finance.* schema-qualifiziert). Kein CREATE. Die enge Paket-Rolle
#   <pkg>_rw/_ro provisioniert pkg_install_one Stufe 3 (core.fn_provision_package_roles), nicht hier.
#   search_path: generisch je Paket-Install via core.fn_sync_role_search_paths(<owner>) — Desired-State
#   aus core.package_registry (Basis pg_catalog,agent,core + Tail je existierendem Paket-Schema), nicht
#   ueberschreibend (Multi-Paket: das 2. Paket haengt an, statt das 1. zu verdraengen).
_emit_pkg_owner_grants() {
  local pkg="$1"
  printf '\n-- ===== runtime write-role grants %s (%s) =====\n' "$pkg" "$N8N_DB_USER"
  printf 'GRANT USAGE ON SCHEMA %s TO %s;\n' "$pkg" "$N8N_DB_USER"
  printf 'GRANT ALL ON ALL TABLES IN SCHEMA %s TO %s;\n' "$pkg" "$N8N_DB_USER"
  printf 'GRANT ALL ON ALL SEQUENCES IN SCHEMA %s TO %s;\n' "$pkg" "$N8N_DB_USER"
  printf 'GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA %s TO %s;\n' "$pkg" "$N8N_DB_USER"
  printf 'ALTER DEFAULT PRIVILEGES FOR ROLE %s IN SCHEMA %s GRANT ALL ON TABLES TO %s;\n' "$DB_SUPERUSER" "$pkg" "$N8N_DB_USER"
  # Owner-search_path generisch neu berechnen (Full-Replace aus core.package_registry) statt zu ueberschreiben —
  # sonst verdraengt das 2. Paket das 1. Der Owner-Rollen-Name (nie current_user=postgres) geht rein; die
  # fn ist zu diesem Zeitpunkt appliziert (Core-R__ vor jedem Paket-Apply). Das gerade installierende Paket ist
  # registriert (pkg_install_one Stage 1) + Schema existiert (Phase-1-Inits dieses Applys) -> im Tail.
  printf "SELECT core.fn_sync_role_search_paths('%s');\n" "$N8N_DB_USER"
}

# apply_schema [pkg]  — ein Paket anwenden (bare-core ist der Standard).
#   pkg='core' (Default, bare Core: Schema + Hardening/RO-Rollen + Owner-Grants agent,core) |
#   pkg='<paket>' (per-Paket: Schema + Owner-Grants aufs <pkg>-Schema; Rollen via pkg_install_one Stage 3).
#   provision.sh installiert Core, dann jedes Paket ueber den per-Paket-Pfad (Bundle = Metapackage) —
#   Core ist immer vor den Paketen voll angewandt, also sieht ein Paket-R__ den Core; ein Core-R__ mit
#   finance.*-Bezug ist plpgsql (zur Laufzeit aufgeloest) -> CREATE ok ohne finance (bare-core sicher).
#   Reads globals: REPO_ROOT, N8N_DB_NAME, N8N_DB_USER (CLI-Kontext: db_env_value).
apply_schema() {
  local only="${1:-core}"
  printf '%s' "$only" | grep -qE '^[a-z][a-z0-9_]*$' || die "Ungueltiger Paketname: $only"
  [ -n "${N8N_DB_NAME:-}" ] || die "N8N_DB_NAME nicht gesetzt."
  # Die Runtime-CLI laeuft ausserhalb provision.sh.
  if [ -z "${N8N_DB_USER:-}" ]; then
    N8N_DB_USER="$(db_env_value DB_POSTGRESDB_USER || true)"
    [ -n "${N8N_DB_USER:-}" ] || die "N8N_DB_USER nicht gesetzt + weder in core.env noch in n8n.env hinterlegt."
  fi
  require_su_tools
  require_cmd md5sum

  local is_core=0 db_dir f
  if [ "$only" = "core" ]; then db_dir="$REPO_ROOT/packages/core/db"; is_core=1
  else                          db_dir="$REPO_ROOT/packages/$only/db"; fi
  [ -d "$db_dir" ] || die "packages/$only/db fehlt: $db_dir (unvollstaendiges Paket)."

  log "Schema anwenden: Paket '$only' (Flyway: Inits, V__, R__, $([ "$is_core" = 1 ] && printf "Hardening/RO-Rollen" || printf "Owner-Grants"))..."

  local driver; driver="$(mktemp /tmp/apply_schema.XXXXXX.sql)"
  chmod 0644 "$driver"   # postgres-User oeffnet den Treiber; Repo-Dateien bleiben root-only

  {
    printf '\\set ON_ERROR_STOP on\n'
    _emit_set_package "$only"
    # Phase 1: Baseline-Inits (core: schema_version->ai_models->config->Rest; sonst sortiert).
    _emit_inits_for_dir "$db_dir" "$is_core"
    # Phase 2: versionierte V__-Migrationen (je gegated).
    for f in "$db_dir"/migrations/V*.sql; do [ -f "$f" ] && _emit_migration "$f"; done
    # Phase 3: R__-Repeatables (Views + Tool-Functions, checksum-gegatet).
    for f in "$db_dir"/migrations/R__*.sql; do [ -f "$f" ] && _emit_repeatable "$f"; done
    # Phase 4: Hardening/RO-Rollen (Core) bzw. Owner-Grants aufs Paket-Schema (nach den Views/Functions).
    if [ "$is_core" = 1 ]; then _emit_core_role_phase; else _emit_pkg_owner_grants "$only"; fi
  } > "$driver"

  if _schema_psql -f "$driver"; then
    rm -f "$driver"
    ok "Schema '$only' angewandt (Baseline-Inits + V__ + R__ + $([ "$is_core" = 1 ] && printf 'Hardening/Rollen' || printf 'Owner-Grants'))."
  else
    local rc=$?
    warn "Treiber zur Fehlersuche behalten: $driver"
    die "Schema-Apply '$only' fehlgeschlagen (psql exit $rc) — Fehlerstelle in der Ausgabe oben."
  fi
}
