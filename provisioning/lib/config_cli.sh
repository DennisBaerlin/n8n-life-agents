# config_cli.sh — Runtime-CLI fuer den zentralen Config-Store (core.config).
# Gesourct (kein Shebang, kein `set -e` — der Top-Aufrufer `lifeagents` traegt den Error-Mode).
#
# Aufruf: `lifeagents config <verb> [args]` (die CLI sourct diese Datei + common.sh).
# DB-Zugriff: postgres-Superuser via pg_su_psql (runtime.sh: Peer-Auth am lokalen Socket bzw. docker exec; host-vermittelt, wie
# pkg_lifecycle.sh/apply_schema.sh).
#
# Zugriffsmodell: Config ist ein flacher zentraler Store mit global eindeutigem (category,key); die
# `package`-Spalte ist Vor-Installations-Deklaration (Manifest) und reine Info — per CLI nie aenderbar
# (die CLI setzt nur Werte, nie die Paket-Zuordnung).
# `set` ist UPDATE-only (kein INSERT) -> ein unbekannter Key ist ein Fehler, kein stiller Drift; die
# Defaults deklariert das Manifest (.config-Block), der Installer-Seeder (_seed_package_config) legt
# die Zeilen an. Die DB prueft jeden neuen Wert (category='model': bekanntes Modell derselben Art wie der Standard,
# core.fn_model_value_eligible + Fremdschluessel; value_type/Grenzen,
# z. B. Zeitplan oder ganze Zahl, trg_config_check_value_type) und meldet bei Ablehnung, was erwartet wird.
#
# Jede Zeile, die `list` zeigt, wirkt: Systemwerte (managed_by='system', z. B. api.core_version) sind ausgeblendet
# und nicht aenderbar, Installationswerte (managed_by='instance', z. B. telegram.bot_username) sichtbar, aber nicht
# aenderbar und reisen nie mit einer Sicherung; ein Zeitplan (category='schedule') steckt im Workflow (n8n liest ihn nur beim Aktivieren)
# -> nach `set`/`reset` spielt die CLI die Workflows des besitzenden Pakets neu ein (_cfg_apply_schedule); bei `runtime: kern` liest ihn
# der Dienst selbst.

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"

# N8N_DB_NAME aus der n8n.env ableiten (Runtime-CLI laeuft ausserhalb von provision.sh) — eine Adresse: common.sh.
_cfg_resolve_db() { lifeagents_db_name >/dev/null; }

# _cfg_psql <psql-args...>  -> psql als postgres-Superuser am lokalen Socket (ON_ERROR_STOP).
# -q (quiet) unterdrueckt den Command-Status-Tag ("UPDATE 0/1") -> bei `set` liefert RETURNING auf
# eine nicht-existente Zeile wirklich leeren stdout (sonst maskiert "UPDATE 0" die 0-Treffer-Erkennung);
# Ergebniszeilen von SELECT bleiben unberuehrt.
# VERBOSITY=terse: eine abgelehnte Eingabe zeigt nur die DB-Meldung ("Ungültiger Wert … — erwartet: …"), ohne die
# technische CONTEXT-Zeile der PL/pgSQL-Funktion.
_cfg_psql() {
  _cfg_resolve_db
  pg_su_psql -v ON_ERROR_STOP=1 -v VERBOSITY=terse -X -q -d "$N8N_DB_NAME" "$@"
}

# _cfg_ident_ok <s>  -> 0 wenn ^[a-z][a-z0-9_]*$ (category/key-Vertrag; Injection-Schutz vor Interpolation).
_cfg_ident_ok() { printf '%s' "$1" | grep -qE '^[a-z][a-z0-9_]*$'; }

# _cfg_managed_by <category> <key>  -> owner | system | instance | leer (Zeile fehlt). Argumente vorher ident-geprueft.
_cfg_managed_by() {
  _cfg_psql -tA -c "SELECT managed_by FROM core.config WHERE category = '$1' AND key = '$2'" 2>/dev/null || true
}

# _cfg_require_owner <category> <key> — Abbruch mit Satz, wenn die Zeile kein Owner-Wert ist (system, instance); eine fehlende
#   Zeile laesst sie durch (den Fall meldet die fn danach).
_cfg_require_owner() {
  case "$(_cfg_managed_by "$1" "$2")" in
    system)   die "${1}.${2} ist ein Systemwert (setzt jedes Update selbst) und nicht änderbar." ;;
    instance) die "${1}.${2} gehört zu dieser Installation (setzt der Installer selbst) und ist nicht änderbar." ;;
  esac
}

# _cfg_apply_schedule <category> <key>  — nach set/reset: ist es ein Zeitplan, die Workflows des besitzenden Pakets
#   neu einspielen. deploy_workflows setzt den Wert aus core.config ein und meldet den alten Zeitplan vorher ab ->
#   der neue gilt sofort, ohne n8n-Neustart. Nicht installiertes Paket -> nichts zu tun (der Wert gilt ab der
#   Installation). Laeuft in einer Subshell (deploy_workflows kann `die`n); Fehlschlag = Warnung, der Wert ist
#   trotzdem gespeichert und wirkt beim naechsten `lifeagents update`.
_cfg_apply_schedule() {
  if _cfg_is_window "$1" "$2"; then _cfg_redeploy_window; return 0; fi
  [ "$1" = "schedule" ] || return 0
  local pkg
  pkg="$(_cfg_psql -tA -c "SELECT package FROM core.config WHERE category = 'schedule' AND key = '$2'" 2>/dev/null || true)"
  _cfg_ident_ok "$pkg" || { warn "Besitzendes Paket von schedule/$2 unbekannt — Zeitplan wirkt nach 'lifeagents update'."; return 0; }
  _cfg_redeploy_pkg "$pkg" SCHEDULE "$2"
}

# Das Erinnerungs-Fenster steckt in den Sende-Knoten der Workflows ("ohne Ton" ausserhalb, Resolve-MessageMark).
_cfg_is_window() { [ "$1" = general ] && case "$2" in reminders_from|reminders_until) return 0 ;; *) return 1 ;; esac; }
_cfg_redeploy_window() {
  local pkg
  while IFS= read -r pkg; do
    if _cfg_ident_ok "$pkg"; then _cfg_redeploy_pkg "$pkg" GENERAL </dev/null; fi
  done < <(_cfg_psql -tA -c "SELECT package FROM core.package_registry ORDER BY package <> 'core', package" 2>/dev/null)
}

# _cfg_redeploy_pkg <pkg> <SCHEDULE|GENERAL> [<key>] — Workflows eines installierten Pakets neu einspielen, damit ein geaenderter Zeitplan
#   oder das Erinnerungs-Fenster gilt. Traegt keiner den Platzhalter __CFG_<art>_…, liest der Dienst kern den Wert selbst: nichts zu tun.
_cfg_redeploy_pkg() {
  local pkg="$1" status
  status="$(_cfg_psql -tA -c "SELECT status FROM core.package_registry WHERE package = '${pkg}'" 2>/dev/null || true)"
  case "$status" in
    active|inactive) ;;
    *) log "Paket '$pkg' ist nicht installiert — der Zeitplan gilt ab der Installation."; return 0 ;;
  esac
  if ! grep -qs "__CFG_$2_" "$(_pkg_dir)/$pkg"/workflows/*.json; then ok "Neuer Zeitplan gilt sofort."; return 0; fi
  log "Zeitplan geändert -> Workflows von '$pkg' neu einspielen ..."
  _pkg_resolve_env
  # DEPLOY_STRICT_ACTIVATE=1: lief ein deaktivierter Workflow danach nicht wieder an, ist das ein Fehler (sonst
  # meldete die CLI "aktiv", waehrend der Zeitplan-Workflow stillsteht).
  if ( DEPLOY_STRICT_ACTIVATE=1 deploy_workflows "$pkg" ); then
    ok "Neuer Zeitplan für ${3:-$pkg} ist aktiv."
  else
    warn "Workflows von '$pkg' konnten nicht (vollständig) neu eingespielt bzw. aktiviert werden — der Wert ist gespeichert; 'lifeagents doctor' prüft, 'lifeagents update' spielt erneut ein."
  fi
}

# --- list: alle Config-Zeilen, je Paket eine Ueberschrift, je Eintrag zwei Zeilen -------------------
# Reine Anzeige (zweizeilig, auch ohne Terminal; kein --plain/--json — Skripte lesen core.config direkt, nie diese
# Ausgabe): `category/key = value [*]` + darunter eingerueckt der deutsche Einzeiler `summary` (Manifest-Feld
# `.config.<c>.<k>.summary`; `description` bleibt englischer Entwickler-Text und wird hier bewusst nicht gezeigt).
# Grundsystem (core) zuerst, dann die Pakete alphabetisch; Ueberschrift im ui_section-Plain-Stil.
config_cmd_list() {
  local rows out='' c_head='' c_dim='' c_rst='' wrap=0 width=0 cols
  local pkg label category key mark sum val cur='' wrapped line shown
  # Farbe + Breite einmal vorab: danach geht stdout ggf. in die Pipe zum Pager (ui_page) und waere kein TTY mehr.
  # Eigene Codes statt _C_CYAN/_C_RST (common.sh): die richten sich nach stderr (fd 2), die Liste geht auf stdout;
  # Ueberschrift im Plain-Stil von ui_section, das selbst auf stderr schreibt.
  if ui_color_enabled 1; then c_head=$'\033[0;36m'; c_dim=$'\033[2m'; c_rst=$'\033[0m'; fi
  if [ -t 1 ]; then
    cols="$(tput cols 2>/dev/null || true)"      # ohne TERM scheitert tput -> Fallback 80
    case "$cols" in '' | *[!0-9]*) cols=80 ;; esac
    width=$((cols - 6))
    if [ "$width" -lt 40 ]; then width=40; fi
    wrap=1
  fi
  # Trenner \x1f statt \t: summary/value koennen leer sein, und bash `read` kollabiert konsekutive Tabs (Tab ist
  # IFS-whitespace, gleiche Begruendung wie seed_data.sh _seed_package_config). value als letzte Spalte -> `read`
  # haengt den Rest dort an. mark = '*' wenn der Wert vom ausgelieferten Default abweicht (conffile,
  # core.fn_config_seed) — solche Werte ueberleben Updates; `lifeagents config reset` holt den Default zurueck.
  rows="$(_cfg_psql -tA -F $'\x1f' -c \
    "SELECT c.package, COALESCE(NULLIF(r.display_name, ''), c.package), c.category, c.key,
            CASE WHEN c.default_value IS NULL OR c.value IS DISTINCT FROM c.default_value THEN '*' ELSE ' ' END,
            c.summary, c.value
       FROM core.config c LEFT JOIN core.package_registry r USING (package)
      WHERE c.managed_by = 'owner'
      ORDER BY (c.package <> 'core'), c.package, c.category, c.key")" || \
    die "Config-Abfrage fehlgeschlagen (Schema angewandt?)."
  if [ -z "$rows" ]; then log "core.config ist leer."; return 0; fi
  while IFS=$'\x1f' read -r pkg label category key mark sum val; do
    [ -n "$pkg" ] || continue
    if [ "$pkg" != "$cur" ]; then
      if [ -n "$cur" ]; then out+=$'\n'; fi
      out+="${c_head}--- ${label} (${pkg}) ---${c_rst}"$'\n'
      cur="$pkg"
    fi
    shown="$val"
    if [ -z "$shown" ]; then shown="${c_dim}(leer)${c_rst}"; fi
    out+="  ${category}/${key} = ${shown}"
    if [ "$mark" = "*" ]; then out+=" *"; fi
    out+=$'\n'
    # leer = Zeile noch nicht neu geseedet (Update vor diesem Release) -> sichtbar statt still.
    if [ -z "$sum" ]; then sum='(keine Beschreibung — lifeagents update)'; fi
    # Erst den reinen Text umbrechen, dann je Zeile einfaerben (Farbcodes zaehlten sonst als Breite). fold zaehlt
    # Bytes -> Umlaute brechen minimal frueher um, nie ueber den Rand. Ohne Terminal: eine Zeile.
    if [ "$wrap" = 1 ]; then wrapped="$(printf '%s\n' "$sum" | fold -s -w "$width")"; else wrapped="$sum"; fi
    while IFS= read -r line; do
      out+="      ${c_dim}${line% }${c_rst}"$'\n'
    done <<<"$wrapped"
  done <<<"$rows"
  out+=$'\n''* = von dir angepasst (bleibt bei Updates erhalten; Standard zurück: lifeagents config reset <category> <key>)'
  printf '%s\n' "$out" | ui_page
}

# --- reset: Wert einer Zeile auf den ausgelieferten Standard zuruecksetzen (core.fn_config_reset) -----
config_cmd_reset() {
  if [ "$#" -eq 0 ] && ui_interactive; then
    ensure_gum
    local pick
    pick="$(_cfg_psql -tA -F $'\t' -c \
      "SELECT category || '/' || key || ' = ' || value || '   (Standard: ' || COALESCE(default_value,'?') || ')', category || ' ' || key
         FROM core.config WHERE managed_by = 'owner' AND default_value IS NOT NULL AND value IS DISTINCT FROM default_value
        ORDER BY package, category, key" 2>/dev/null \
      | ui_choose 'Angepassten Wert auf den Standard zurücksetzen:' 0 || true)"
    [ -n "$pick" ] && set -- "${pick%% *}" "${pick##* }"
  fi
  if [ "$#" -lt 2 ]; then die "Usage: lifeagents config reset <category> <key>"; fi
  local category="$1" key="$2" res ok_flag val
  _cfg_ident_ok "$category" || die "Ungueltige category (erwarte ^[a-z][a-z0-9_]*\$): $category"
  _cfg_ident_ok "$key"      || die "Ungueltiger key (erwarte ^[a-z][a-z0-9_]*\$): $key"
  _cfg_require_owner "$category" "$key"
  res="$(_cfg_psql -tA -c "SELECT core.fn_config_reset(jsonb_build_object('category','${category}','key','${key}'))")" || \
    die "Config-Reset fehlgeschlagen (Schema angewandt?)."
  ok_flag="$(printf '%s' "$res" | jq -r '.ok // false' 2>/dev/null || echo false)"
  [ "$ok_flag" = "true" ] || die "Unbekannter Config-Key '${category}.${key}' oder kein Standard hinterlegt."
  val="$(printf '%s' "$res" | jq -r '.value // ""' 2>/dev/null || true)"
  ok "core.config: ${category}.${key} auf den Standard zurückgesetzt ('${val}')."
  _cfg_apply_schedule "$category" "$key"
}

# --- set: Wert einer bestehenden Zeile setzen (UPDATE-only, kein INSERT, package-Ownership fix) ----
config_cmd_set() {
  # Picker nur beim voll-leeren Aufruf (Teil-Aufrufe behalten die Usage): Key-Auswahl aus core.config; der
  # Picker-Value traegt "category key" (beide Tokens ident-gepinnt ^[a-z][a-z0-9_]*$ -> space-safe splitbar).
  # Wert danach: bei category='model' ein zweiter Picker ueber die passenden agent.ai_models (der DB-Trigger
  # validiert ohnehin), sonst ui_input. Abbruch an jeder Stelle -> unveraenderte Usage. `|| true` je Pipeline:
  # eine fehlende Registry/Schema darf unter set -e nicht crashen, sondern leer -> Usage.
  if [ "$#" -eq 0 ] && ui_interactive; then
    ensure_gum
    local pick
    pick="$(_cfg_psql -tA -F $'\t' -c \
      "SELECT category || '/' || key || ' = ' || value || '   [' || package || ']', category || ' ' || key FROM core.config WHERE managed_by = 'owner' ORDER BY package, category, key" 2>/dev/null \
      | ui_choose 'Config-Eintrag aendern:' 0 || true)"
    if [ -n "$pick" ]; then
      local p_category="${pick%% *}" p_key="${pick##* }" p_value="" p_info p_sum p_cur p_def p_exp
      # Erklaer-Kasten vor der Eingabe (Muster _prompt_validated: printf help | ui_box >&2): der deutsche
      # Einzeiler `summary` + aktueller Wert + Standard. Erst ident-pruefen (Interpolation), Fehlschlag -> kein
      # Kasten (die Pruefung unten bricht dann ohnehin ab).
      if _cfg_ident_ok "$p_category" && _cfg_ident_ok "$p_key"; then
        p_info="$(_cfg_psql -tA -F $'\x1f' -c \
          "SELECT COALESCE(NULLIF(summary, ''), '(keine Beschreibung — lifeagents update)'),
                  CASE WHEN value = '' THEN '(leer)' ELSE value END,
                  CASE WHEN default_value IS NULL THEN '—' WHEN default_value = '' THEN '(leer)' ELSE default_value END,
                  CASE WHEN value_type = 'string' THEN '' ELSE core.fn_config_value_expectation(value_type, minimum, maximum) END
             FROM core.config WHERE category = '${p_category}' AND key = '${p_key}'" 2>/dev/null || true)"
        if [ -n "$p_info" ]; then
          IFS=$'\x1f' read -r p_sum p_cur p_def p_exp <<<"$p_info" || true
          { printf '%s\n\nAktuell: %s   Standard: %s\n' "$p_sum" "$p_cur" "$p_def"
            if [ -n "$p_exp" ]; then printf 'Erwartet: %s\n' "$p_exp"; fi
          } | ui_box "${p_category}/${p_key}" >&2
        fi
      fi
      if [ "$p_category" = "model" ] && _cfg_ident_ok "$p_key"; then
        # Nur Modelle, die der Eintrag annimmt (core.fn_model_value_eligible: gleiche Modell-Art wie sein Standard —
        # dieselbe Regel wie der DB-Trigger), in Umschalter-Reihenfolge, mit der gepinnten Version dahinter.
        p_value="$(_cfg_psql -tA -F $'\t' -c \
          "SELECT m.model_key || '   (' || m.n8n_model_id || ')', m.model_key FROM agent.ai_models m
            WHERE core.fn_model_value_eligible(m.model_key,
                    (SELECT c.default_value FROM core.config c WHERE c.category = 'model' AND c.key = '${p_key}'))
            ORDER BY m.selector_index NULLS LAST, m.model_key" 2>/dev/null \
          | ui_choose "Neues Modell für ${p_key}:" 0 || true)"
      else
        p_value="$(ui_input "Neuer Wert für ${p_category}.${p_key}: ")"
      fi
      [ -n "$p_value" ] && set -- "$p_category" "$p_key" "$p_value"
    fi
  fi
  if [ "$#" -lt 3 ]; then die "Usage: lifeagents config set <category> <key> <value>"; fi
  local category="$1" key="$2" value="$3"
  _cfg_ident_ok "$category" || die "Ungueltige category (erwarte ^[a-z][a-z0-9_]*\$): $category"
  _cfg_ident_ok "$key"      || die "Ungueltiger key (erwarte ^[a-z][a-z0-9_]*\$): $key"
  _cfg_require_owner "$category" "$key"

  # category/key sind ident-validiert; der Wert wird als SQL-Literal interpoliert -> Quotes verdoppeln.
  # UPDATE-only + RETURNING: matcht die (category,key)-Zeile nicht -> leere Rueckgabe -> Fehler (kein
  # stiller INSERT); lehnt die DB den Wert ab (Modell unbekannt, falscher Typ/ausserhalb der Grenzen) -> psql zeigt
  # ihre Meldung (was erwartet wird) auf stderr, ON_ERROR_STOP -> nonzero -> Fehler. managed_by='owner' im WHERE
  # doppelt die Pruefung oben ab (ein Systemwert wird nie per CLI geschrieben).
  local v_esc="${value//\'/\'\'}" updated
  updated="$(_cfg_psql -tA -c \
    "UPDATE core.config SET value = '${v_esc}' WHERE category = '${category}' AND key = '${key}' AND managed_by = 'owner' RETURNING key")" || \
    die "Wert für ${category}.${key} abgelehnt (Grund siehe Meldung oben) — nichts geändert."
  if [ -z "$updated" ]; then
    die "Unbekannter Config-Key '${category}.${key}' — in core.config nicht vorhanden. Config-Keys werden in den Paket-Manifesten (.config) deklariert + vom Seeder angelegt; die CLI legt keine neuen Zeilen an."
  fi
  ok "core.config: ${category}.${key} = '${value}' gesetzt (package-Ownership unveraendert)."
  _cfg_apply_schedule "$category" "$key"
}

# --- import: geaenderte Einstellungen aus einer Sicherung einspielen -----------------------------------------------------------------
# Liste [{package,category,key,value}] (core.fn_config_export). Die Regel lebt in core.fn_config_import (Test
# tests/db/core/test_fn_config_import.sql): nur bekannte Owner-Zeilen mit gueltigem Wert, alles andere mit Grund in skipped[], nicht
# genannte Owner-Zeilen zurueck auf den Standard. Gerufen von `backup restore`.

# config_import_rows <datei> [<pakete-json>] -> Ergebnis-JSON von core.fn_config_import auf stdout. Der Inhalt geht als base64 im
#   SQL ueber stdin (nie argv, kein Quoting-Risiko); pg_su_stdin, weil psql im Postgres-Container laeuft und die Datei im master
#   nicht sieht. <pakete-json> = Pakete der Sicherung (nur deren nicht genannte Werte gehen auf den Standard zurueck);
#   ohne Angabe setzt der Import nichts zurueck.
config_import_rows() {
  local b64 pk
  b64="$(base64 -w0 "$1" 2>/dev/null || base64 "$1" | tr -d '\n')"
  pk="$(printf '%s' "${2:-[]}" | base64 | tr -d '\n')"
  _cfg_resolve_db
  printf "SELECT core.fn_config_import(jsonb_build_object('rows', convert_from(decode('%s','base64'),'UTF8')::jsonb, 'packages', convert_from(decode('%s','base64'),'UTF8')::jsonb));\n" "$b64" "$pk" |
    pg_su_stdin psql -v ON_ERROR_STOP=1 -X -q -tA -d "$N8N_DB_NAME" -f -
}

# config_import_report <ergebnis-json> — meldet Uebernommenes und Uebersprungenes (Namen + Grund, nie Werte) und spielt je
#   betroffenem Paket die Workflows einmal neu ein, wenn ein Zeitplan sich geaendert hat (ausser LIFEAGENTS_CONFIG_DEFER_APPLY=1:
#   der Aufrufer spielt danach ohnehin alles neu ein). rc 1, wenn etwas uebersprungen wurde.
config_import_report() {
  local res="$1" n_app n_res n_skip line pkg
  n_app="$(jq '.applied | length' <<<"$res" 2>/dev/null || echo 0)"
  n_res="$(jq '.reset | length' <<<"$res" 2>/dev/null || echo 0)"
  n_skip="$(jq '.skipped | length' <<<"$res" 2>/dev/null || echo 0)"
  while IFS= read -r line; do
    [ -n "$line" ] && warn "$line"
  done < <(jq -r '.skipped[] | "\(.category).\(.key): " + ({unknown: "gibt es hier nicht", system: "ist ein Systemwert",
      instance: "gehört zu dieser Installation", invalid: "Wert passt hier nicht"}[.reason] // .reason) + " — nicht übernommen."' <<<"$res" 2>/dev/null)
  local tail=''; [ "$n_skip" = 0 ] || tail=", ${n_skip} nicht übernommen"
  ok "Einstellungen: ${n_app} übernommen, ${n_res} auf den Standard zurückgesetzt${tail}."
  if [ "${LIFEAGENTS_CONFIG_DEFER_APPLY:-0}" != 1 ]; then
    if jq -e 'any((.applied + .reset)[]; .category == "general" and (.key == "reminders_from" or .key == "reminders_until"))' <<<"$res" >/dev/null 2>&1; then
      _cfg_redeploy_window
    else while IFS= read -r pkg; do
      [ -n "$pkg" ] && _cfg_redeploy_pkg "$pkg" SCHEDULE
    done < <(jq -r '[(.applied + .reset)[] | select(.category == "schedule") | .package] | unique[]' <<<"$res" 2>/dev/null)
    fi
  fi
  [ "$n_skip" = 0 ]
}

# --- Dispatcher: `lifeagents config <verb> [args]` ------------------------------------------------
config_cli() {
  # Verb-Picker: nacktes `lifeagents config` auf TTY -> Menue statt Hilfetext; ESC/non-TTY ->
  # Hilfetext (Exit 0).
  if [ "$#" -eq 0 ] && ui_interactive; then
    ensure_gum
    local _menu_verb
    _menu_verb="$(ui_choose 'lifeagents config — was tun?' 0 <<'MENU'
list — Alle Config-Zeilen anzeigen	list
set — Einen Wert ändern (Auswahl-Liste)	set
reset — Angepassten Wert auf den Standard zurücksetzen	reset
help — Hilfe anzeigen	help
MENU
)"
    [ -n "$_menu_verb" ] && set -- "$_menu_verb"
  fi
  local verb="${1:-help}"; shift || true
  case "$verb" in
    list)   config_cmd_list "$@" ;;
    set)    config_cmd_set "$@" ;;
    reset)  config_cmd_reset "$@" ;;
    help|--help|-h)
      cat >&2 <<'EOF'
lifeagents config <verb> — zentralen Config-Store (core.config) ansehen/ändern.

  list                          Alle Config-Zeilen je Paket, mit einem Satz, was die Einstellung bewirkt.
                                Read-only. '*' markiert Werte, die du angepasst hast.
  set <category> <key> <value>  Wert einer BESTEHENDEN Zeile setzen (UPDATE-only, kein INSERT).
                                Die package-Ownership bleibt unangetastet (Manifest-Deklaration).
                                Angepasste Werte bleiben bei Updates erhalten.
                                Cron abschalten z. B.: lifeagents config set cron_enable refresh_fx_rates false
                                Zeitplan ändern z. B.: lifeagents config set schedule job_scan '0 8 * * 1-5'
                                (Jobsuche montags bis freitags um 8 Uhr; gilt sofort).
  reset <category> <key>        Einen angepassten Wert auf den ausgelieferten Standard zurücksetzen.

Hinweis: neue Keys legt die CLI NICHT an — sie kommen aus den Paket-Manifesten (.config-Block) über
den Installer-Seeder. Die Datenbank prüft jeden Wert (Modell bekannt, Zeitplan/Zahl/true-false gültig)
und sagt bei Ablehnung, was erwartet wird.
EOF
      ;;
    *) err "lifeagents config: unbekannter Verb: $verb"; config_cli help; return 1 ;;
  esac
}
