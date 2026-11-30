# seed_data.sh — getrackte Daten-Seeds in eine frische Instanz laden.
# Gesourct von provision.sh. Definiert seed_data().
#
# Warum: apply_schema legt nur die leeren Tabellen an (CREATE … IF NOT EXISTS). Die
# Zeilen — Modell-Registry, Zentral-Config und die Agent-Instruktions-Contexts — leben in
# getrackten Artefakten: packages/core/seed/ai_models.json, die .config-Bloecke der
# packages/*/manifest.json und packages/*/contexts/*.md. Ein frisches Release ohne Seed
# haette leere core.config / agent.ai_models / core_contexts -> Agenten ohne Modell, ohne
# Config, ohne System-Prompt = funktionslos. seed_data() ist der Seeder (Dev/Test wie Prod).
#
# Reihenfolge (Pflicht): ai_models vor config (der core.config-Modell-Trigger referenziert
# agent.ai_models.model_key). Danach die Contexts.
#
# Seed vs. Onboarding (Privacy-Trennlinie):
#   - Seed (hier, getrackt, keine PII): die Agent-Instruktionen + global_instructions +
#     trigger_design (englische Modell-Instruktionen / System-Protokoll). managed_by='seed'.
#   - Onboarding (nicht hier, PII): family/finance_profile/financial_planning (managed_by=
#     'agent') sowie die persoenlichen Lazy-Docs (vehicles/financial_planning/career_planning/
#     shared_memory) — die fuellt der Owner/Guide zur Laufzeit. Sie liegen im .local-Mirror
#     (gitignored) und kommen nie in den Tarball.
# capabilities_catalog/installed_packages (managed_by='build') liest den Paket-Zustand der Registry und laeuft darum als
# refresh_capabilities_catalog nach der Paket-Schleife, nicht hier.
# Zweitlauf (SEED_SKIP_UNCHANGED=1): gleicher Fingerabdruck der Eingaben (_seed_fingerprint) wie in
# core.package_registry.seed_fingerprint -> nichts einspielen. In der DB, nicht in einer Datei: reist mit Restore/Rueckweg mit,
# faellt mit der Deinstallation. Ohne den Schalter (_bkp_converge) oder mit LIFEAGENTS_DEPLOY_FULL=1 immer. Grenze: eine von
# Hand per SQL geaenderte Seed-Zeile heilt erst ein Lauf mit geaenderten Eingaben oder LIFEAGENTS_DEPLOY_FULL=1; wer Seed-Zeilen
# loescht und die Registry-Zeile stehen laesst, muss seed_fingerprint auf '' setzen (sonst gilt der Seed als eingespielt).
#
# Laeuft als postgres-Superuser (pg_su_psql, Postgres-Container) in einer psql-Session, ON_ERROR_STOP=1.
# Der Treiber ist 0644 in /tmp — zulaessig, weil alle Inhalte hier PII-frei sind (genau das ist
# der Sinn der Seed/Onboarding-Trennung; PII laeuft ueber die 600-Treiber in bootstrap_owner.sh).
#
# Reads globals (provision.sh): REPO_ROOT, N8N_DB_NAME.

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"
_SEED_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _seed_psql … — psql als postgres-Superuser gegen die n8n-DB (peer-Auth, ON_ERROR_STOP, -X).
_seed_psql() {
  pg_su_psql -v ON_ERROR_STOP=1 -X -d "$N8N_DB_NAME" "$@"
}

# _sql_str <value>  → in SQL-Single-Quotes gewrappter, escapeter String ('' fuer eingebettete ').
# Leerer Wert -> '' (leerer String), nicht NULL (Aufrufer entscheidet NULL separat).
_sql_str() {
  local v="${1//\'/\'\'}"
  printf "'%s'" "$v"
}

# _seed_skip_pkg <pkg>  -> 0 (= skip) wenn SEED_PKG gesetzt ist und != pkg; sonst 1 (nicht skippen).
# Derselbe Seeder-Code dient dem Voll-Seed (SEED_PKG leer = alle Pakete) und dem per-Paket-
# Install (SEED_PKG=<pkg> = nur dieses Paket) — ein Code-Pfad, kein Cross-Package-Side-Effect.
_seed_skip_pkg() { [ -n "${SEED_PKG:-}" ] && [ "${SEED_PKG}" != "$1" ]; }

# _seed_keys <manifest> <jq-ausdruck> -> SQL-Liste 'a','b' der Schluessel, die der Ausdruck liefert (eine Zeile je Schluessel).
_seed_keys() {
  local k out=''
  while IFS= read -r k; do [ -n "$k" ] && out="${out}${out:+,}$(_sql_str "$k")"; done < <(jq -r "$2" "$1" 2>/dev/null)
  printf '%s' "$out"
}

# _seed_reconcile <tabelle> <schluessel-spalte> <pkg> <sql-liste> — Registry-Zeilen des Pakets entfernen, die sein Manifest nicht
#   mehr fuehrt (auch bei leerem Block). Grund: der Upsert allein liesse umbenannte oder entfernte Eintraege fuer immer stehen
#   (Fall: core.context_validators 'career_planning'); Update und Restore (_bkp_converge) raeumen so mit auf.
#   Bewusst ohne core.monitor_acquisition_methods (FK von monitor_triggers: ein DELETE kippte den ganzen Seed) und ohne
#   core.protected_contexts (Loeschschutz endet nur ueber die Deinstallation, fn_pkg_purge_data).
#   Test: tests/backup/cases.sh S.registry-altreste
_seed_reconcile() {
  if [ -n "$4" ]; then printf 'DELETE FROM %s WHERE package = %s AND %s <> ALL (ARRAY[%s]::text[]);\n' "$1" "$(_sql_str "$3")" "$2" "$4"
  else printf 'DELETE FROM %s WHERE package = %s;\n' "$1" "$(_sql_str "$3")"; fi
}

# _seed_reconcile_unowned <tabelle> <schluessel-spalte> <sql-liste aller Manifeste> — Altzeilen ohne Paket (package = '' aus der
#   Zeit vor der package-Spalte), die kein Manifest mehr nennt. Die Liste sammeln die Seeder ueber alle Manifeste, auch fuer
#   uebersprungene Pakete; geloescht wird nur im Core- bzw. Voll-Lauf (ein Paket-Lauf raeumt keine fremden Zeilen).
_seed_reconcile_unowned() {
  [ -z "${SEED_PKG:-}" ] || [ "$SEED_PKG" = core ] || return 0
  if [ -n "$3" ]; then printf "DELETE FROM %s WHERE package = '' AND %s <> ALL (ARRAY[%s]::text[]);\n" "$1" "$2" "$3"
  else printf "DELETE FROM %s WHERE package = '';\n" "$1"; fi
}

# --- (1) agent.ai_models  ----------------------------------------------------
# jq liefert metadaten-flache TSV-Zeilen (Werte ohne Tabs/Newlines by construction); bash baut
# das UPSERT.
_seed_ai_models() {
  _seed_skip_pkg core && return 0   # ai_models ist core-eigen
  local file="$REPO_ROOT/packages/core/seed/ai_models.json"
  [ -f "$file" ] || { warn "Seed fehlt: $file — ai_models uebersprungen."; return 0; }
  # mode (chat|embedding, core:V024) zusammen mit selector_index: der CHECK ai_models_mode_selector_check
  # koppelt beide, deshalb setzt das UPSERT sie in derselben Zeile. Je Modell eine Anweisung in JSON-Reihenfolge
  # -> das Umnummerieren (z. B. 2/4/6 -> 1/2/3 nach V024) kollidiert nie mit dem UNIQUE auf selector_index.
  # pricing_usd_per_mtok (Kosten-Report) als kompaktes JSON (enthaelt keine Tabs/Newlines); fehlt es -> SQL NULL.
  jq -r '.[] | [.model_key, .provider, .n8n_model_id, (.selector_index|tostring), .mode, (.pricing_usd_per_mtok // null | tojson)] | @tsv' "$file" |
  while IFS=$'\t' read -r mk pv mid si md pr; do
    [ -n "$mk" ] || continue
    local prsql='NULL'
    [ "$pr" = 'null' ] || prsql="$(_sql_str "$pr")::jsonb"
    printf 'INSERT INTO agent.ai_models (model_key, provider, n8n_model_id, selector_index, mode, pricing_usd_per_mtok)\n'
    printf 'VALUES (%s, %s, %s, %s, %s, %s)\n' "$(_sql_str "$mk")" "$(_sql_str "$pv")" "$(_sql_str "$mid")" "$si" "$(_sql_str "$md")" "$prsql"
    printf 'ON CONFLICT (model_key) DO UPDATE SET provider=EXCLUDED.provider, n8n_model_id=EXCLUDED.n8n_model_id, selector_index=EXCLUDED.selector_index, mode=EXCLUDED.mode, pricing_usd_per_mtok=EXCLUDED.pricing_usd_per_mtok;\n'
  done
}

# --- (2) core.config — generischer per-Paket-Config-Seeder ------------
# Jedes Paket deklariert seine Config im manifest.json (.config: {category:{key:{value,description,summary}}});
# der Host laedt sie paket-skopiert (package=<pkg>) in core.config. 'core' ist nur ein erweitertes privilegiertes
# Paket und deklariert seine Config genauso im Manifest. Upsert-Regel = core.fn_config_seed (dpkg-conffile):
#   der Manifest-Wert ist der Default (default_value wird immer nachgezogen); value folgt ihm nur, solange der
#   Owner ihn nie geaendert hat — `lifeagents config set`/Wizard-/Agent-Werte ueberleben jedes Update.
#   cron_enable = Laufzeit-Schalter (nie ueberschrieben; der Erst-Seed legt die Default-Zeile an = Garantie fuers
#   fail-closed Cron-Gate), api.* = System-Werte (immer ueberschrieben).
# description (EN Entwickler-Text) optional; summary = DE Owner-Einzeiler fuer `lifeagents config list`
# (contract_lint erzwingt ihn). UNIQUE(category,key) bleibt global -> die CLI adressiert eine Zeile ohne Paket.
_seed_package_config() {
  local mf pkg cat key val desc sum typ min max mby
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    # Feld-Trenner = Unit-Separator (\x1f), nicht \t: bash `read` mit IFS=$'\t' kollabiert konsekutive Tabs
    # (Tab ist IFS-whitespace) -> ein leerer value (z. B. estate.general.bundesland = fail-closed-Default '')
    # bekaeme sonst die description in val geschoben. \x1f ist Nicht-whitespace -> leere Felder bleiben leer.
    # type/minimum/maximum/managed_by (Wert-Pruefung + System-Werte, core.config_init.sql): fehlt ein Feld -> ''
    # -> core.fn_config_seed nimmt den Default (string / keine Grenze / owner). minimum/maximum sind JSON-Zahlen.
    jq -r '.name as $pkg | (.config // {}) | to_entries[] | select(.key != "_comment")
           | .key as $cat | .value | to_entries[] | select(.key != "_comment")
           | [$pkg, $cat, .key, (.value.value // ""), (.value.description // ""), (.value.summary // ""),
              (.value.type // ""), (.value.minimum // "" | tostring), (.value.maximum // "" | tostring),
              (.value.managed_by // "")] | join("")' "$mf" |
    while IFS=$'\x1f' read -r pkg cat key val desc sum typ min max mby; do
      [ -n "$pkg" ] && [ -n "$cat" ] || continue
      printf 'SELECT core.fn_config_seed(jsonb_build_object(%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s));\n' \
        "'category'" "$(_sql_str "$cat")" "'key'" "$(_sql_str "$key")" "'value'" "$(_sql_str "$val")" \
        "'description'" "$(_sql_str "$desc")" "'summary'" "$(_sql_str "$sum")" "'package'" "$(_sql_str "$pkg")" \
        "'type'" "$(_sql_str "$typ")" "'minimum'" "$(_sql_str "$min")" "'maximum'" "$(_sql_str "$max")" \
        "'managed_by'" "$(_sql_str "$mby")"
    done
  done
}

# _seed_cron_disable — Install-Schalter CRON_DISABLE="<cron_enable-key> ..." (Leerzeichen oder Komma getrennt): setzt die genannten
#   cron_enable-Zeilen im selben Seed-Lauf auf false, also vor dem Aktivieren der Workflows. Nur Test-Installationen setzen ihn
#   (scripts/lib/test_install_env.ps1): ein Cron mit n8n-Start-Eingang liest sein Gate schon beim Start, ein `config set` nach der
#   Installation kaeme zu spaet. Nur Prozess-Env (Antwort-Datei); ohne den Schalter kein Effekt, und ein spaeterer Seed laesst den Wert
#   stehen (core.fn_config_seed ueberschreibt owner-geaenderte Werte nie). Ein Schluessel ohne Zeile (Paket noch nicht installiert) aendert
#   nichts; dass ein Schluessel im Manifest steht, prueft scripts/dev/test_stack_test.ps1.
_seed_cron_disable() {
  local raw="${CRON_DISABLE:-}" key keys=()
  [ -n "$raw" ] || return 0
  IFS=', ' read -ra keys <<< "$raw"
  for key in "${keys[@]}"; do
    [ -n "$key" ] || continue
    if [[ $key =~ ^[a-z][a-z0-9_]*$ ]]; then
      printf "UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = %s AND managed_by = 'owner';\n" "$(_sql_str "$key")"
    else
      warn "CRON_DISABLE: '$key' ist ungueltig (erwartet ein cron_enable-Key aus Kleinbuchstaben, Ziffern, _) -- uebersprungen." >&2
    fi
  done
}

# _seed_fm_value <key> <frontmatter>  -> Wert der ersten Zeile "<key>:" (ohne fuehrende Leerzeichen), sonst leer. Liest die
# ganze Eingabe (kein `head`/`exit`): ein frueh aussteigender Leser liesse den Schreiber unter pipefail mit 141 sterben.
_seed_fm_value() {
  printf '%s\n' "$2" | awk -v k="$1:" 'index($0, k) == 1 && !seen { v = substr($0, length(k) + 1); sub(/^[[:space:]]+/, "", v); print v; seen = 1 }'
}

# --- Markdown-Context-Seed (_seed_context_md: packages/*/contexts/*.md und der Katalog aus refresh_capabilities_catalog) -----
# Frontmatter (--- … ---) + Body trennen; Body via Dollar-Quoting (beliebiger Inhalt, inkl.
# '---' im Body). managed_by wird vom Aufrufer gesetzt (build|seed).
#
# _seed_context_md <file> <managed_by> [package]
#   package = besitzendes Paket (Lifecycle-/Uninstall-Purge-Key) und managed_by = Sync-Provenienz
#   (seed|build|agent) sind typisierte Spalten auf agent.core_contexts.
#   metadata wird hier auf '{}' gesetzt; das Loeschschutz-Flag
#   (protected) stempelt _seed_protected_contexts danach additiv ein.
_seed_context_md() {
  local file="$1" managed="$2" pkg="${3:-core}"
  [ -f "$file" ] || return 0
  local name; name="$(basename "$file" .md)"
  # BOM (falls vorhanden) defensiv strippen, sonst matcht /^---/ nicht.
  local clean; clean="$(sed '1s/^\xEF\xBB\xBF//' "$file")"

  # Frontmatter = Zeilen zwischen dem 1. und 2. '---'. Body = alles nach dem 2. '---'
  # (die Body-awk druckt erst, dann inkrementiert -> ein '---' im Body bleibt erhalten).
  local fm body desc agent strat
  fm="$(printf '%s\n' "$clean"  | awk '/^---[[:space:]]*$/{c++; next} c==1{print}')"
  body="$(printf '%s\n' "$clean" | awk 'c>=2{print} /^---[[:space:]]*$/{c++}')"

  desc="$(_seed_fm_value description "$fm")"
  agent="$(_seed_fm_value agent_name "$fm")"
  strat="$(_seed_fm_value load_strategy "$fm")"
  [ -n "$strat" ] || strat="lazy"

  local agent_sql='NULL'
  [ -n "$agent" ] && agent_sql="$(_sql_str "$agent")"

  # Eindeutiges Dollar-Quote-Tag (Kollision mit dem Body praktisch ausgeschlossen).
  local tag; tag="ctxbody$(rand_hex 6)"

  printf 'INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)\n'
  printf 'VALUES (%s, %s, %s, %s, $%s$%s$%s$, %s, %s, %s)\n' \
    "$(_sql_str "$name")" "$(_sql_str "$desc")" "$agent_sql" "$(_sql_str "$strat")" \
    "$tag" "$body" "$tag" "$(_sql_str "$managed")" "$(_sql_str "$pkg")" "'{}'::jsonb"
  # Conffile-Guard (dpkg-conffile-Semantik): eine Zeile, die der Owner
  # uebernommen hat (managed_by='agent': Prompt-Import, Feedback-Tool, Laufzeit-PII), wird vom
  # Re-Seed nie ueberschrieben — der Paket-Default gilt nur, solange der Nutzer nicht angefasst hat.
  # protected_contexts (§3.4) schuetzt nur vor DELETE; dieser Guard schuetzt vor UPDATE-Clobber.
  # Gegenstueck core.fn_reset_user_data: managed_by='agent' gilt dort als Laufzeit-Daten und wird beim
  # Werkszustand-Reset geloescht -> ein kuenftiger Uebernahme-Pfad braeuchte eine eigene Provenienz
  # (z. B. 'owner'; heute erlaubt core_contexts_managed_by_check nur seed/build/agent), nicht 'agent'.
  printf 'ON CONFLICT (name) DO UPDATE SET description=EXCLUDED.description, agent_name=EXCLUDED.agent_name, load_strategy=EXCLUDED.load_strategy, content=EXCLUDED.content, managed_by=EXCLUDED.managed_by, package=EXCLUDED.package, metadata=EXCLUDED.metadata WHERE core_contexts.managed_by <> %s;\n' "$(_sql_str 'agent')"
}

# --- Capabilities-Katalog (/help + Guide) aus den Fragmenten der installierten Pakete, je Sprache -------------
# build.ps1 rendert je Paket und Katalogsprache ein
# Fragment (packages/<pkg>/seed/capabilities_catalog/<lang>.fragment.md) und je Sprache die komponierte Uebersicht
# (packages/core/seed/capabilities_catalog/<lang>.md) aus allen Paketen. Der Installer komponiert zur Laufzeit je
# Sprache: Kopf (bis zur ersten '## '-Kategorie) der komponierten Datei + die Fragmente von Core + jedem 'active'
# Paket in core.package_registry (dieselbe Regel wie Telegram-Menue + Onboarding), sortiert nach Manifest catalog.ord.
# Gleiche Reihenfolge-/Strip-Regel wie Build-ComposedCatalog (scripts/build/lib/catalog.ps1).
#
# Zusatz-Sektion „Weitere Funktionen" am Ende (gebuendelte, aber nicht aktive Pakete mit
# Einzeiler + dem richtigen Server-Befehl, Texte core.help.more_* + <pkg>.package.*) — gleiche Zustands-Regel wie
# installed_packages (_pkg_state_rows).
# _capabilities_catalog_md <lang>
_capabilities_catalog_md() {
  local lang="$1" composed="$REPO_ROOT/packages/core/seed/capabilities_catalog/$1.md" mf pkg ord frag keep rows=''
  [ -f "$composed" ] || return 1
  keep=" core $(_seed_psql -tA -c "SELECT package FROM core.package_registry WHERE status = 'active'" 2>/dev/null | tr '\n' ' ') "
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)"
    [ -n "$pkg" ] || continue
    case "$keep" in *" $pkg "*) : ;; *) continue ;; esac
    frag="$REPO_ROOT/packages/$pkg/seed/capabilities_catalog/$lang.fragment.md"
    [ -f "$frag" ] || continue
    ord="$(jq -r '.catalog.ord // 500' "$mf" 2>/dev/null)"
    rows="${rows}${ord}"$'\t'"${pkg}"$'\n'
  done
  # Kopf + je Fragment (GENERATED-Kommentar + fuehrende Leerzeilen weg, Ende getrimmt) + eine Leerzeile;
  # zum Schluss Trailing-Leerzeilen weg (= Build-ComposedCatalog: TrimEnd + genau ein '\n').
  {
    awk '/^## /{exit} {print}' "$composed"
    printf '%s' "$rows" | sort -t$'\t' -k1,1n -k2,2 | while IFS=$'\t' read -r _ pkg; do
      [ -n "$pkg" ] || continue
      tr -d '\r' < "$REPO_ROOT/packages/$pkg/seed/capabilities_catalog/$lang.fragment.md" \
        | sed '1{/^[[:space:]]*<!--.*-->[[:space:]]*$/d}' | sed '/[^[:space:]]/,$!d' \
        | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
      printf '\n'
    done
    _more_packages_md "$lang"
  } | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
}

# _pkg_state_rows — TSV „<pkg>\t<state>" je gebuendeltem Nicht-Core-Paket (Manifest-Glob, nach Name sortiert).
# state = active | inactive | absent — nur aus der Registry (nicht aus SEED_PKG: ein abgebrochenes 'installing'
# zaehlt als nicht installiert). Eine Regel fuer installed_packages, den /help-Tail,
# Begruessung (core.fn_render_welcome liest dieselbe Registry) und den Recap. Anzeigenamen liefert der Aufrufer in
# seiner Sprache (pkg_display_name / pkg_text).
_pkg_state_rows() {
  local reg raw mf pkg st
  # Registry nicht lesbar -> return 1 (der Aufrufer ueberspringt das Seeden, die alte Zeile bleibt) statt still
  # "alles nicht installiert" zu behaupten.
  raw="$(_seed_psql -tA -c "SELECT package || ':' || status FROM core.package_registry" 2>/dev/null)" || return 1
  reg=" $(printf '%s' "$raw" | tr '\n' ' ') "
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)"
    [ -n "$pkg" ] && [ "$pkg" != core ] || continue
    case "$reg" in
      *" $pkg:active "*)   st=active ;;
      *" $pkg:inactive "*) st=inactive ;;
      *)                   st=absent ;;
    esac
    printf '%s\t%s\n' "$pkg" "$st"
  done
}

# _more_packages_md <lang> — /help-Sektion „Weitere Funktionen" (Relay-Text in <lang>): ausgeschaltete + nicht
# installierte Pakete mit Einzeiler und Server-Befehl. Leer, wenn alles aktiv ist (keine leere Ueberschrift).
_more_packages_md() {
  local lang="$1" rows pkg st name sum line
  rows="$(_pkg_state_rows)" || return 0   # Registry unlesbar -> Abschnitt weglassen statt falsch befuellen
  rows="$(printf '%s\n' "$rows" | awk -F'\t' '$2 != "active"')"
  [ -n "$rows" ] || return 0
  printf '## %s\n' "$(pkg_text core help.more_title "$lang")"
  printf '%s\n' "$(pkg_text core help.more_intro "$lang")"
  while IFS=$'\t' read -r pkg st; do
    [ -n "$pkg" ] || continue
    name="$(pkg_display_name "$pkg" "$lang")"; sum="$(pkg_text "$pkg" package.summary "$lang")"
    if [ "$st" = inactive ]; then line="$(pkg_text core help.more_inactive "$lang")"; else line="$(pkg_text core help.more_absent "$lang")"; fi
    # Ersetzung gequotet: bash >= 5.2 (patsub_replacement) macht sonst aus jedem "&" im Namen den Treffer.
    line="${line//\{name\}/"$name"}"; line="${line//\{summary\}/"$sum"}"; line="${line//\{package\}/"$pkg"}"
    printf -- '- %s\n' "$line"
  done <<< "$rows"
  printf '\n'
}

# _installed_packages_md — der statische globale Context `installed_packages`: jedem Agenten
# (static, agent_name leer) sagen, welche Pakete aktiv / ausgeschaltet / nicht installiert sind — sonst bot z. B.
# der Guide den „Buchhalter" an, obwohl Finance fehlt. Modell-Schicht -> Englisch, bewusst winzig (steht in jedem
# Prompt); deutsche Anzeigenamen nur als Nutzer-Begriff. Materialisierte Projektion aus Manifest + Registry ueber
# denselben Refresh-Haken wie der Katalog (nicht installierte Pakete stehen nicht in der DB).
_installed_packages_md() {
  local rows act ina='' abs=''
  act="core (\"$(pkg_display_name core)\")"
  rows="$(_pkg_state_rows)" || return 1   # Registry unlesbar -> nicht seeden (alte Zeile bleibt), nie still "nichts installiert"
  local pkg st name
  while IFS=$'\t' read -r pkg st; do
    [ -n "$pkg" ] || continue
    name="$(pkg_display_name "$pkg")"   # deutscher Anzeigename = Nutzer-Begriff im (englischen) Modell-Text
    case "$st" in
      active)   act="${act}, ${pkg} (\"${name}\")" ;;
      inactive) ina="${ina}${ina:+, }${pkg} (\"${name}\")" ;;
      *)        abs="${abs}${abs:+, }${pkg} (\"${name}\")" ;;
    esac
  done <<< "$rows"
  printf -- '---\n'
  printf 'description: Which feature packages are active, deactivated or not installed on this instance. Authoritative - check before mentioning or offering any package capability. Composed by the installer - never hand-edit.\n'
  printf 'agent_name:\n'
  printf 'load_strategy: static\n'
  printf -- '---\n\n'
  printf '# Installed packages\n\n'
  printf -- '- Active: %s.\n' "$act"
  # shellcheck disable=SC2016  # die Backticks sind Markdown-Code-Spans im Prompt-Text, KEINE Shell-Expansion
  [ -n "$ina" ] && printf -- '- Deactivated (the owner re-enables one on the server: `lifeagents package activate <name>`): %s.\n' "$ina"
  # shellcheck disable=SC2016  # dito: Markdown-Code-Span
  [ -n "$abs" ] && printf -- '- Not installed (the owner adds one on the server: `lifeagents package install <name>`): %s.\n' "$abs"
  printf '\nOnly offer or mention capabilities of ACTIVE packages. For a deactivated or not-installed one, say so plainly and name the exact server command (it runs in the server terminal, not in this chat).\n'
}

# _seed_capabilities_catalog — SQL-Upsert des laufzeit-komponierten Katalogs + des Paket-Zustands-Contexts
# installed_packages (managed_by='build', package core; ein Haken -> kein Drift zwischen /help und Prompt).
# Je Katalogsprache (Core-Manifest languages.list) eine Zeile in core.help_catalog (die liest
# der Orchestrator bei /help in der Sprache des Absenders); der Kontext capabilities_catalog (Guide-Agent, Modell-
# Wissen) ist die deutsche Fassung aus derselben Erzeugung.
_seed_capabilities_catalog() {
  local tmpd lang; tmpd="$(mktemp -d)"
  for lang in $(jq -r '.languages.list | sort_by(.ord) | .[].code' "$REPO_ROOT/packages/core/manifest.json" 2>/dev/null); do
    printf '%s' "$lang" | grep -qE '^[a-z]{2}$' || continue
    if _capabilities_catalog_md "$lang" > "$tmpd/help_$lang.md" 2>/dev/null && [ -s "$tmpd/help_$lang.md" ]; then
      printf 'INSERT INTO core.help_catalog (lang, content, updated_at) VALUES (%s, %s, now())\n' \
        "$(_sql_str "$lang")" "$(_sql_str "$(cat "$tmpd/help_$lang.md")")"
      printf 'ON CONFLICT (lang) DO UPDATE SET content = EXCLUDED.content, updated_at = now();\n'
    else
      warn "Hilfe-Katalog (/help) fuer Sprache '$lang' nicht komponierbar — die bisherige Fassung bleibt stehen."
    fi
  done
  if [ -s "$tmpd/help_de.md" ]; then
    {
      printf -- '---\n'
      printf 'description: Generated capability overview of the multi-agent system (categories + example utterances, German). Lazy global context for the guide agent; /help itself reads core.help_catalog in the sender language. Composed by the installer - never hand-edit.\n'
      printf 'agent_name:\n'
      printf 'load_strategy: lazy\n'
      printf -- '---\n\n'
      cat "$tmpd/help_de.md"
    } > "$tmpd/capabilities_catalog.md"
    _seed_context_md "$tmpd/capabilities_catalog.md" build core
  fi
  if _installed_packages_md > "$tmpd/installed_packages.md" 2>/dev/null; then
    _seed_context_md "$tmpd/installed_packages.md" build core
  fi
  rm -rf "$tmpd"
}

# refresh_capabilities_catalog — den Katalog nach einem Status-Wechsel bzw. am Ende einer Paket-Schleife neu komponieren (eigene
# kurze Transaktion; nie fatal). Aufrufer: pkg_lifecycle.sh und menus_flush (deploy_workflows.sh).
refresh_capabilities_catalog() {
  [ -n "${N8N_DB_NAME:-}" ] || return 0
  local driver; driver="$(mktemp /tmp/seed_catalog.XXXXXX.sql)"; chmod 0644 "$driver"
  { printf '\\set ON_ERROR_STOP on\nBEGIN;\n'; _seed_capabilities_catalog; printf 'COMMIT;\n'; } > "$driver"
  _seed_psql -q -f "$driver" >/dev/null 2>&1 || warn "Hilfe-Katalog (/help) konnte nicht aktualisiert werden — naechstes 'lifeagents update' holt es nach."
  rm -f "$driver"
  return 0
}

# --- (3) Contexts  -----------------------------------------------------------
_seed_contexts() {
  # Per-Paket-Contexts: packages/<pkg>/contexts/*.md (package = <pkg>). Alle Instruktions-Contexts sind
  # paket-besessen; der Capabilities-Katalog kommt aus refresh_capabilities_catalog (Kopf).
  local d pkg f seeded=0 seeded_names=''
  for d in "$REPO_ROOT"/packages/*/contexts; do
    [ -d "$d" ] || continue
    pkg="$(basename "$(dirname "$d")")"
    _seed_skip_pkg "$pkg" && continue
    for f in "$d"/*.md; do
      [ -f "$f" ] || continue
      _seed_context_md "$f" seed "$pkg"; seeded=1
      seeded_names="${seeded_names}${seeded_names:+, }$(_sql_str "$(basename "$f" .md)")"
    done
  done
  # Signalisierung zum Conffile-Guard: bewahrte Owner-Zeilen nicht still
  # ueberspringen — eine NOTICE nennt die Anzahl (der ON-CONFLICT-Skip selbst ist nicht zaehlbar,
  # daher separater count).
  if [ -n "$seeded_names" ]; then
    # shellcheck disable=SC2016  # $conffile$ ist ein SQL-Dollar-Quote-Tag, KEINE Shell-Expansion
    printf 'DO $conffile$ DECLARE n int; BEGIN\n'
    printf '  SELECT count(*) INTO n FROM agent.core_contexts WHERE managed_by = %s AND name IN (%s);\n' \
      "$(_sql_str 'agent')" "$seeded_names"
    printf '  IF n > 0 THEN RAISE NOTICE %s, n; END IF;\n' \
      "$(_sql_str '% owner-owned context rows preserved, not overwritten by seed (dpkg-conffile guard)')"
    # shellcheck disable=SC2016  # dito: SQL-Dollar-Quote-Tag
    printf 'END $conffile$;\n'
  fi
  # Warnung nur beim Voll-Seed (per-Paket-Seed eines context-losen Pakets ist legitim).
  [ "$seeded" = "1" ] || [ -n "${SEED_PKG:-}" ] || warn "Keine Instruktions-Contexts gefunden (packages/*/contexts leer — Agenten ohne System-Prompt!)."
  # Loeschschutz: die geschuetzten Namen kommen aus den Paket-Manifesten in core.protected_contexts
  # (_seed_protected_contexts).
}

# --- (4) core.context_validators — generische Validator-Registry -----
# Jedes Paket deklariert im manifest.json einen "context_validators"-Block
# { "<context_name>": "<pkg>.<fn>" }; der Host upsertet die Zeile in core.context_validators
# (Deklaration vs. Ausfuehrung, docs/package-contract.md §3.3 — das Paket schreibt die Registry nie
# selbst). Der Core-Trigger dispatcht generisch ueber diese Tabelle (kein hartkodierter Paket-Name im Core).
# Boundary (own-schema-scoping wie bei den Rollen-Grants): validate_fn muss ins eigene Paket-Schema
# zeigen — ein Paket darf keinen fremden/Core-Validator binden.
_seed_context_validators() {
  local mf pkg cname fn rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.context_validators // {}) | keys[] | select(. != "_comment")')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    jq -r '.name as $pkg | (.context_validators // {}) | to_entries[]
           | select(.key != "_comment") | [.key, .value, $pkg] | @tsv' "$mf" |
    while IFS=$'\t' read -r cname fn pkg; do
      [ -n "$cname" ] || continue
      case "$fn" in
        "$pkg".*) : ;;
        *) warn "context_validator '$cname' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;;
      esac
      printf 'INSERT INTO core.context_validators (context_name, validate_fn, package)\n'
      printf 'VALUES (%s, %s, %s)\n' "$(_sql_str "$cname")" "$(_sql_str "$fn")" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (context_name) DO UPDATE SET validate_fn=EXCLUDED.validate_fn, package=EXCLUDED.package, updated_at=now();\n'
      # Install-Zeit-Sichtbarkeit: fehlt die Ziel-fn (Manifest-Typo / Apply-Order),
      # WARNING statt stiller Laufzeit-Degradation. Non-fatal -> Zeile bleibt, Trigger-Guard skippt grazil.
      # shellcheck disable=SC2016  # $dv$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion (gewollt nicht expandieren).
      printf 'DO $dv$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $dv$;\n' \
        "$(_sql_str "$fn(jsonb)")" "$(_sql_str "context_validator $cname -> $fn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
    _seed_reconcile core.context_validators context_name "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.context_validators context_name "$all"
}

# --- (4a) core.context_scopes — Scope-/Permission-Registry -----
# Jedes Paket deklariert im manifest.json einen "context_scopes"-Block, verschachtelt (2 Werte je Context):
#   { "<context>": { "scope", "write_permission" } } ;
# der Host upsertet die Zeile in core.context_scopes (Deklaration vs. Ausfuehrung, analog _seed_context_validators).
# agent.fn_check_write_permission setzt die write_permission generisch durch (kein hartkodierter Paket-Name im Core).
# Kein own-schema-Boundary-Check (anders als validators/renderers/advisors, wie _seed_cron_labels): die Werte sind
# reine Daten-Enums, keine fn-Bezeichner — die Durchsetzung sind die Tabellen-CHECKs (scope/write_permission/Cross).
# package=<pkg> -> fn_pkg_purge_data raeumt die Zeile beim Uninstall. Definitions- = Aufrufreihenfolge (vor renderers).
_seed_context_scopes() {
  local mf pkg cname scope perm rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.context_scopes // {}) | keys[] | select(. != "_comment")')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    jq -r '.name as $pkg | (.context_scopes // {}) | to_entries[]
           | select(.key != "_comment")
           | .key as $cname | .value
           | [$pkg, $cname, (.scope // ""), (.write_permission // "")] | @tsv' "$mf" |
    while IFS=$'\t' read -r pkg cname scope perm; do
      [ -n "$cname" ] || continue
      [ -n "$scope" ] && [ -n "$perm" ] \
        || { warn "context_scope '$cname' ($pkg): scope/write_permission unvollstaendig — uebersprungen."; continue; }
      printf 'INSERT INTO core.context_scopes (context_name, scope, write_permission, package)\n'
      printf 'VALUES (%s, %s, %s, %s)\n' \
        "$(_sql_str "$cname")" "$(_sql_str "$scope")" "$(_sql_str "$perm")" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (context_name) DO UPDATE SET scope=EXCLUDED.scope, write_permission=EXCLUDED.write_permission, package=EXCLUDED.package, updated_at=now();\n'
    done
    _seed_reconcile core.context_scopes context_name "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.context_scopes context_name "$all"
}

# --- (4a2) Paket-Fakten-Skelette — leere facts-Kontexte, die das Paket besitzt -----
# Jedes Paket deklariert im manifest.json einen "context_skeletons"-Block, verschachtelt:
#   { "<context>": { "agent_name", "description", "content", "facts": {…} } } ;
# der Host legt die Zeile insert-only an (ON CONFLICT DO NOTHING — vorhandene PII-Fakten werden nie angefasst;
# Debian-postinst-Muster: das Paket legt seinen Zustand bei jeder Installation selbst an; dadurch fehlt die
# Zeile auch nach `--purge` + Neuinstallation nie). Laeuft auch mit --no-seed (Code-Seed; der Restore UPDATEt danach die
# Zeile aus dem Bundle). Nur wenn das Paket registriert ist (ein Voll-Seed auf einer Core-only-Instanz legt
# so keine Waise an). load_strategy lazy, managed_by='agent' (Seeder fasst sie danach nie wieder an), package=<pkg>.
# Der facts-Trigger validiert den Start-Sidecar (der Validator ist oben schon registriert).
_seed_context_skeletons() {
  local mf pkg cname agent desc content facts agent_sql
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    # Unit-Separator (\x1f) statt Tab: leere Felder (agent_name) duerfen nicht kollabieren (s. _seed_package_config).
    jq -r '.name as $pkg | (.context_skeletons // {}) | to_entries[]
           | select(.key != "_comment")
           | [$pkg, .key, (.value.agent_name // ""), (.value.description // ""), (.value.content // ""),
              ((.value.facts // {}) | tojson)] | join("\u001f")' "$mf" |
    while IFS=$'\x1f' read -r pkg cname agent desc content facts; do
      [ -n "$cname" ] || continue
      # Paritaet _seed_context_scopes: unvollstaendige Deklaration laut melden + ueberspringen (kein stilles Leer-Skelett).
      [ -n "$desc" ] && [ -n "$content" ] \
        || { warn "context_skeleton '$cname' ($pkg): description/content fehlt — uebersprungen."; continue; }
      agent_sql='NULL'; [ -n "$agent" ] && agent_sql="$(_sql_str "$agent")"
      printf 'INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)\n'
      printf "SELECT %s, %s, %s, 'lazy', %s, 'agent', %s, jsonb_build_object('facts', %s::jsonb)\n" \
        "$(_sql_str "$cname")" "$(_sql_str "$desc")" "$agent_sql" "$(_sql_str "$content")" "$(_sql_str "$pkg")" "$(_sql_str "$facts")"
      printf 'WHERE EXISTS (SELECT 1 FROM core.package_registry WHERE package = %s)\n' "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (name) DO NOTHING;\n'
    done
  done
}

# --- (4b) core.context_renderers — generische Render-Registry -----
# Jedes Paket deklariert im manifest.json einen "context_renderers"-Block
# { "<context_name>": "<pkg>.<fn>" }; der Host upsertet die Zeile in core.context_renderers
# (Deklaration vs. Ausfuehrung, docs/package-contract.md §3.3 — analog _seed_context_validators).
# Die generische Engine core.fn_fetch_context dispatcht generisch (kein hartkodierter Context-Name im Core).
# Boundary (own-schema-scoping wie die Rollen-Grants): render_fn muss ins eigene Paket-Schema zeigen.
# Signatur ist uniform fn(text)->text (Context-Name als Argument) — anders als die Validatoren fn(jsonb).
_seed_context_renderers() {
  local mf pkg cname fn rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.context_renderers // {}) | keys[] | select(. != "_comment")')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    jq -r '.name as $pkg | (.context_renderers // {}) | to_entries[]
           | select(.key != "_comment") | [.key, .value, $pkg] | @tsv' "$mf" |
    while IFS=$'\t' read -r cname fn pkg; do
      [ -n "$cname" ] || continue
      # Own-schema-scoping: ein Paket bindet nur <pkg>.*; der CORE (privilegiert, besitzt core+agent)
      # darf auch agent.* binden (die Haushalts-Renderer leben im geteilten agent-Layer).
      if [ "$pkg" = core ]; then
        case "$fn" in core.*|agent.*) : ;; *) warn "context_renderer '$cname' -> '$fn' zeigt nicht ins Core-Schema (core.*/agent.*) — uebersprungen (Boundary)."; continue ;; esac
      else
        case "$fn" in "$pkg".*) : ;; *) warn "context_renderer '$cname' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      fi
      printf 'INSERT INTO core.context_renderers (context_name, render_fn, package)\n'
      printf 'VALUES (%s, %s, %s)\n' "$(_sql_str "$cname")" "$(_sql_str "$fn")" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (context_name) DO UPDATE SET render_fn=EXCLUDED.render_fn, package=EXCLUDED.package, updated_at=now();\n'
      # Install-Zeit-Sichtbarkeit: fehlt die Ziel-fn (Manifest-Typo / Apply-Order), WARNING statt stiller
      # Laufzeit-Degradation (Engine faellt grazil auf rohen content zurueck). Signatur (text)!
      # shellcheck disable=SC2016  # $dr$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      printf 'DO $dr$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $dr$;\n' \
        "$(_sql_str "$fn(text)")" "$(_sql_str "context_renderer $cname -> $fn(text) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
    _seed_reconcile core.context_renderers context_name "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.context_renderers context_name "$all"
}

# --- (4c) core.advisors — generische Advisor-Registry -----
# Jedes Paket deklariert im manifest.json einen "advisors"-Block, verschachtelt:
#   { "<domain>": { "plan_context": "<context>", "review_fn": "<pkg>.<fn>", "advisor_agent": "agent.<a>",
#                   "learn_notes": true|false (optional, Default false) } } ;
# der Host upsertet die Zeile own-schema-scoped in core.advisors (Deklaration vs. Ausfuehrung, analog
# _seed_context_renderers — das Paket schreibt die Registry NIE selbst). Der generische Core-Wrapper
# core.fn_advisor_review_evaluate(domain) dispatcht ueber die Tabelle (kein hartkodierter Paket-Name im Core).
# Boundary (own-schema-scoping wie die Rollen-Grants): review_fn muss ins eigene Paket-Schema zeigen; der
# Core (privilegiert) darf core.*/agent.* binden. Signatur uniform fn(text,text,jsonb)->jsonb (domain, person_id, opts).
# package=<pkg> -> fn_pkg_purge_data raeumt die Zeile beim Uninstall (sonst Orphan-review_fn).
_seed_advisors() {
  local mf pkg domain plan_ctx fn agent agent_sql learn owncron planstep gapsfn readyfn rolloutfn pvfn factsfn hintsfn checkfn difffn efffn stages xfn xsql gaps_sql ready_sql rollout_sql pv_sql facts_sql hints_sql check_sql diff_sql eff_sql stages_sql rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.advisors // {}) | keys[] | select(. != "_comment")')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    # learn_notes strikt boolean (Muster member_permeable der callback_handlers): nur ein echtes JSON-true
    # zaehlt, alles andere (fehlend/String/Zahl) -> false (fail-closed).
    jq -r '.name as $pkg | (.advisors // {}) | to_entries[]
           | select(.key != "_comment")
           | .key as $domain | .value
           | [$pkg, $domain, (.plan_context // ""), (.review_fn // ""), (.advisor_agent // ""),
              (if .learn_notes == true then "true" else "false" end),
              (if .own_review_cron == true then "true" else "false" end),
              (if .plan_step == true then "true" else "false" end), (.gaps_fn // "-"), (.readiness_fn // "-"), (.rollout_fn // "-"), (.plan_validate_fn // "-"),
              (.section_facts_fn // "-"), (.hints_fn // "-"), (.handoff_check_fn // "-"), (.handoff_diff_fn // "-"), (.entry_effects_fn // "-"), (.ask_data_fn // "-"), (if (.stages | type) == "array" then (.stages | tojson) else "-" end)] | @tsv' "$mf" |
    while IFS=$'\t' read -r pkg domain plan_ctx fn agent learn owncron planstep gapsfn readyfn rolloutfn pvfn factsfn hintsfn checkfn difffn efffn askfn stages; do
      [ -n "$domain" ] || continue
      [ -n "$plan_ctx" ] && [ -n "$fn" ] || { warn "advisor '$domain' ($pkg): plan_context/review_fn fehlt — uebersprungen."; continue; }
      if [ "$pkg" = core ]; then
        case "$fn" in core.*|agent.*) : ;; *) warn "advisor '$domain' -> review_fn '$fn' zeigt nicht ins Core-Schema (core.*/agent.*) — uebersprungen (Boundary)."; continue ;; esac
      else
        case "$fn" in "$pkg".*) : ;; *) warn "advisor '$domain' -> review_fn '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      fi
      # advisor_agent (Datenquelle Domaene->Router-Ziel): leer -> NULL (CHECK erlaubt NULL).
      agent_sql='NULL'; [ -n "$agent" ] && agent_sql="$(_sql_str "$agent")"
      [ "$learn" = true ] || learn=false
      [ "$owncron" = true ] || owncron=false   # eigener Review-Cron -> geteilte Advisor-Crons lassen die Domaene aus
      [ "$planstep" = true ] || planstep=false # Onboarding-Plan-Schritt (Knopf plan:<domain>)
      # gaps_fn/readiness_fn/section_facts_fn (optional, Signatur (text,text)), hints_fn (text), rollout_fn, plan_validate_fn/handoff_check_fn (jsonb), handoff_diff_fn (int), entry_effects_fn (text), ask_data_fn (text,text,text):
      # Boundary wie review_fn (eigenes Paket-Schema), leer -> NULL.
      # Fehlt ein Feld, liefert jq "-" statt "": Tab ist IFS-Whitespace, read wuerde leere Felder zusammenziehen und
      # readiness_fn in gapsfn schieben.
      [ "$gapsfn" = "-" ] && gapsfn=""; [ "$readyfn" = "-" ] && readyfn=""; [ "$rolloutfn" = "-" ] && rolloutfn=""; [ "$pvfn" = "-" ] && pvfn=""
      [ "$factsfn" = "-" ] && factsfn=""; [ "$hintsfn" = "-" ] && hintsfn=""
      [ "$checkfn" = "-" ] && checkfn=""; [ "$difffn" = "-" ] && difffn=""; [ "$efffn" = "-" ] && efffn=""; [ "$askfn" = "-" ] && askfn=""
      gaps_sql='NULL'; ready_sql='NULL'; rollout_sql='NULL'; pv_sql='NULL'; facts_sql='NULL'; hints_sql='NULL'; check_sql='NULL'; diff_sql='NULL'; eff_sql='NULL'; ask_sql='NULL'; stages_sql='NULL'
      for xfn in "$gapsfn" "$readyfn" "$rolloutfn" "$pvfn" "$factsfn" "$hintsfn" "$checkfn" "$difffn" "$efffn" "$askfn"; do
        [ -n "$xfn" ] || continue
        case "$xfn" in "$pkg".*) : ;; *) warn "advisor '$domain' -> '$xfn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue 2 ;; esac
      done
      [ -n "$gapsfn" ] && gaps_sql="$(_sql_str "$gapsfn")"
      [ -n "$readyfn" ] && ready_sql="$(_sql_str "$readyfn")"
      [ -n "$rolloutfn" ] && rollout_sql="$(_sql_str "$rolloutfn")"
      [ -n "$pvfn" ] && pv_sql="$(_sql_str "$pvfn")"
      [ -n "$factsfn" ] && facts_sql="$(_sql_str "$factsfn")"
      [ -n "$hintsfn" ] && hints_sql="$(_sql_str "$hintsfn")"
      [ -n "$checkfn" ] && check_sql="$(_sql_str "$checkfn")"
      [ -n "$difffn" ] && diff_sql="$(_sql_str "$difffn")"
      [ -n "$efffn" ] && eff_sql="$(_sql_str "$efffn")"; [ -n "$askfn" ] && ask_sql="$(_sql_str "$askfn")"
      # stages (Plan-Gespraech: Teile in Reihenfolge + Etappen) als JSON; die Form prueft der CHECK advisors_stages_check.
      [ "$stages" != "-" ] && stages_sql="$(_sql_str "$stages")::jsonb"
      printf 'INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, learn_notes, own_review_cron, plan_step, gaps_fn, readiness_fn, rollout_fn, plan_validate_fn, section_facts_fn, hints_fn, handoff_check_fn, handoff_diff_fn, entry_effects_fn, ask_data_fn, stages, package, updated_at)\n'
      printf 'VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, now())\n' \
        "$(_sql_str "$domain")" "$(_sql_str "$plan_ctx")" "$(_sql_str "$fn")" "$agent_sql" "$learn" "$owncron" "$planstep" "$gaps_sql" "$ready_sql" "$rollout_sql" "$pv_sql" "$facts_sql" "$hints_sql" "$check_sql" "$diff_sql" "$eff_sql" "$ask_sql" "$stages_sql" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (domain) DO UPDATE SET plan_context=EXCLUDED.plan_context, review_fn=EXCLUDED.review_fn, advisor_agent=EXCLUDED.advisor_agent, learn_notes=EXCLUDED.learn_notes, own_review_cron=EXCLUDED.own_review_cron, plan_step=EXCLUDED.plan_step, gaps_fn=EXCLUDED.gaps_fn, readiness_fn=EXCLUDED.readiness_fn, rollout_fn=EXCLUDED.rollout_fn, plan_validate_fn=EXCLUDED.plan_validate_fn, section_facts_fn=EXCLUDED.section_facts_fn, hints_fn=EXCLUDED.hints_fn, handoff_check_fn=EXCLUDED.handoff_check_fn, handoff_diff_fn=EXCLUDED.handoff_diff_fn, entry_effects_fn=EXCLUDED.entry_effects_fn, ask_data_fn=EXCLUDED.ask_data_fn, stages=EXCLUDED.stages, package=EXCLUDED.package, updated_at=now();\n'
      # Plan-Pruefung (fn(jsonb) -> text): fehlt die fn, WARNING; danach die Anzahl gespeicherter Plaene, die sie nicht bestehen
      # (nur Anzahl, nie Werte). Gekapselt: der Seed ist eine Transaktion, ein werfender Validator darf das Update nicht kippen.
      # Zeilen-Auswahl ohne LIKE-Wildcard ('_' ist eine): Basisname oder Basisname||'__'||person.
      if [ -n "$pvfn" ]; then
        # shellcheck disable=SC2016  # $da$ ist ein literales SQL-Dollar-Quote-Tag, keine Shell-Expansion.
        printf 'DO $da$ DECLARE v_bad int; BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; ELSE EXECUTE format(%s, %s, %s, %s, %s) INTO v_bad; IF v_bad > 0 THEN RAISE WARNING %s, v_bad; END IF; END IF; EXCEPTION WHEN OTHERS THEN RAISE WARNING %s; END $da$;\n' \
          "$(_sql_str "$pvfn(jsonb)")" "$(_sql_str "advisor $domain -> $pvfn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")" \
          "$(_sql_str "SELECT count(*) FROM agent.core_contexts WHERE (name = %L OR left(name, length(%L) + 2) = %L) AND %s(metadata->'facts') IS NOT NULL")" \
          "$(_sql_str "$plan_ctx")" "$(_sql_str "$plan_ctx")" "$(_sql_str "${plan_ctx}__")" "$(_sql_str "$pvfn")" \
          "$(_sql_str "advisor $domain: % gespeicherte Plaene bestehen die Plan-Pruefung nicht (Veroeffentlichen/Wiederherstellen lehnt sie ab, bis korrigiert)")" \
          "$(_sql_str "advisor $domain: Plan-Pruefung beim Seed nicht auswertbar")"
      fi
      # shellcheck disable=SC2016  # $da$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      for xsql in "$gapsfn(text,text)" "$readyfn(text,text)" "$askfn(text,text,text)"; do
        case "$xsql" in "("*) continue ;; esac   # leeres Feld: nur die Signatur ohne fn-Namen
        printf 'DO $da$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $da$;\n' \
          "$(_sql_str "$xsql")" "$(_sql_str "advisor $domain -> $xsql nicht gefunden (Manifest-Typo/Apply-Order?)")"
      done
      # Install-Zeit-Sichtbarkeit: fehlt die Ziel-fn (Manifest-Typo / Apply-Order), WARNING statt stiller
      # Laufzeit-Degradation (der Eval-Wrapper gibt {ok:false,review_fn_missing} zurueck). Signatur (text,text,jsonb)
      # = die Arity, die core.fn_advisor_review_evaluate dispatcht (person-skopiert).
      # shellcheck disable=SC2016  # $da$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      printf 'DO $da$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $da$;\n' \
        "$(_sql_str "$fn(text,text,jsonb)")" "$(_sql_str "advisor $domain -> $fn(text,text,jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
    _seed_reconcile core.advisors domain "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.advisors domain "$all"
}

# --- (4d) core.cron_labels — Chat-Toggle-Registry der opt-in Crons -----
# Jedes Paket deklariert im manifest.json die Liste seiner schaltbaren opt-in Crons:
#   "cron_labels": { "_comment", "list": ["<cron_key>", ...] } ;
# der Host upsertet die Zeile in core.cron_labels (Deklaration vs. Ausfuehrung, analog _seed_advisors —
# das Paket schreibt die Registry nie selbst). Mitgliedschaft = chat-togglability-SoT (core.fn_set_cron_enable
# lehnt jeden Key ab, der nicht hier steht -> always-on Crons stehen nicht drin). Die Toast-/Meldungstexte stehen im
# Textkatalog des Pakets (<pkg>.cron.<key>.*), nicht in der Registry.
# package=<pkg> -> fn_pkg_purge_data raeumt die Zeile beim Uninstall. Kein own-schema-Boundary-Check
# (anders als advisors/validators): die Werte sind reine Daten-Strings, keine fn-Bezeichner.
# "cron_labels.person": { "<key>": { "default_enabled": bool } } = Person-Reminder (scope='person', jede
# Person schaltet ihre Zustellung selbst ueber agent.reminder_prefs); "list" = Haushalts-Schalter (scope='household').
# scope + default_enabled werden bei jedem Seed nachgezogen (ON CONFLICT DO UPDATE), damit ein Update den Wechsel traegt.
_seed_cron_labels() {
  local mf pkg key scope def rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.cron_labels.list // [])[], ((.cron_labels.person // {}) | keys[] | select(. != "_comment")), (.cron_labels.mandatory // [])[]')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    # "mandatory": ["<key>"] = Pflicht-Erinnerung (Haushalt, in /reminders nur Anzeige, nie schaltbar).
    # default_enabled per has() statt `// true`: jq-`//` ersetzt auch ein gesetztes false (sonst waere
    # score_jobs still fuer jede Person an).
    jq -r '.name as $pkg
           | ((.cron_labels.list // [])[] | [$pkg, ., "household", "true", "false"]),
             ((.cron_labels.person // {}) | to_entries[] | select(.key != "_comment")
               | [$pkg, .key, "person", ((if (.value | has("default_enabled")) then .value.default_enabled else true end) | tostring), "false"]),
             ((.cron_labels.mandatory // [])[] | [$pkg, ., "household", "true", "true"])
           | @tsv' "$mf" |
    while IFS=$'\t' read -r pkg key scope def mand; do
      [ -n "$key" ] || continue
      printf 'INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory, updated_at)\n'
      printf 'VALUES (%s, %s, %s, %s, %s, now())\n' "$(_sql_str "$key")" "$(_sql_str "$pkg")" "$(_sql_str "$scope")" "$def" "$mand"
      printf 'ON CONFLICT (cron_key) DO UPDATE SET package=EXCLUDED.package, scope=EXCLUDED.scope, default_enabled=EXCLUDED.default_enabled, mandatory=EXCLUDED.mandatory, updated_at=now();\n'
    done
    _seed_reconcile core.cron_labels cron_key "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.cron_labels cron_key "$all"
}

# --- (4d2) core.ui_languages — die eine Liste der unterstuetzten Sprachen fester Nutzertexte -----
# SoT = Core-Manifest-Block "languages.list" (docs/package-contract.md §3.11). Upsert von Name/Locale/Reihenfolge/
# Aliasen; nie loeschen (eine Person kann den Code tragen — der Validator lehnte sonst jeden family-Write ab).
# core:V027 legt die Basis-Codes vorab an (Backfill + Validator laufen vor dem Seed). Code-Seed (auch --no-seed).
_seed_ui_languages() {
  _seed_skip_pkg core && return 0   # die Sprachliste ist core-eigen
  local mf="$REPO_ROOT/packages/core/manifest.json" code name locale ord aliases dpat
  # Unit-Separator (\x1f) statt Tab: leere aliases duerfen date_pattern nicht nach vorn ziehen (s. _seed_package_config).
  jq -r '(.languages.list // [])[] | [.code, .name, .locale, (.ord|tostring), ((.aliases // []) | join(",")), (.date_pattern // "")] | join("\u001f")' "$mf" |
  while IFS=$'\x1f' read -r code name locale ord aliases dpat; do
    [ -n "$code" ] || continue
    printf 'INSERT INTO core.ui_languages (code, name, locale, ord, aliases, date_pattern)\n'
    printf "VALUES (%s, %s, %s, %s, string_to_array(%s, ','), NULLIF(%s, ''))\n" \
      "$(_sql_str "$code")" "$(_sql_str "$name")" "$(_sql_str "$locale")" "$ord" "$(_sql_str "$aliases")" "$(_sql_str "$dpat")"
    printf 'ON CONFLICT (code) DO UPDATE SET name=EXCLUDED.name, locale=EXCLUDED.locale, ord=EXCLUDED.ord, aliases=EXCLUDED.aliases, date_pattern=EXCLUDED.date_pattern;\n'
  done
}

# --- (4d2b) core.ui_personas — die eine Liste der Bot-Personas je Person -----
# SoT = Core-Manifest-Block "personas.list". Upsert der Reihenfolge; nie loeschen (eine Person kann den Code tragen —
# der Validator lehnte sonst jeden family-Write ab). core:V031 legt die Basis-Codes vorab an. Code-Seed (auch --no-seed).
_seed_ui_personas() {
  _seed_skip_pkg core && return 0   # die Persona-Liste ist core-eigen
  local mf="$REPO_ROOT/packages/core/manifest.json" code ord
  jq -r '(.personas.list // [])[] | "\(.code)\t\(.ord)"' "$mf" |
  while IFS=$'\t' read -r code ord; do
    [ -n "$code" ] || continue
    printf 'INSERT INTO core.ui_personas (code, ord) VALUES (%s, %s)\n' "$(_sql_str "$code")" "$ord"
    printf 'ON CONFLICT (code) DO UPDATE SET ord=EXCLUDED.ord;\n'
  done
}

# --- (4d3) core.ui_texts — Textkatalog fester Nutzertexte (packages/<pkg>/locales/<lang>.json) -----
# Muster Rails/gettext: die getrackten Dateien sind die Wahrheit, die Tabelle ist build-verwaltet -> je Paket
# vollstaendig ersetzen (DELETE + INSERT in der Seed-Transaktion; kein Owner-Edit, kein Conffile-Guard). Die
# Datei-Inhalte gehen per Dollar-Quote ($uitexts$) als ein jsonb-Literal hinein (kein Zeilen-Escaping noetig);
# '_'-Keys (_comment) bleiben draussen. Eine Datei, deren Sprache nicht in core.ui_languages steht, scheitert am
# FK (locale_lint faengt das vorher). Pakete ohne locales/ werden uebersprungen. Code-Seed (auch --no-seed).
# Abbild aller gebuendelten Pakete, unabhaengig vom Installationsstand: Onboarding-Menue und Vermittler nennen auch
# nicht installierte Pakete beim Namen (<pkg>.package.name, <pkg>.onboarding.*) -> der Core-Lauf (SEED_PKG leer
# oder core) seedet jedes Paket im Baum und raeumt Pakete, die das Release verlassen haben; ein Paket-Lauf nur sich
# selbst. Die Purge (core.fn_pkg_purge_data) fasst die Tabelle deshalb nicht an.
_seed_ui_texts() {
  local mf pkg dir f lang bundled=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf")"
    [ -n "$pkg" ] || continue
    bundled="${bundled}${bundled:+,}$(_sql_str "$pkg")"
    [ "${SEED_PKG:-core}" = core ] || [ "$SEED_PKG" = "$pkg" ] || continue
    dir="$REPO_ROOT/packages/$pkg/locales"
    # Erst loeschen, dann (falls vorhanden) neu einfuegen: auch ein Paket, das seine locales/ abgibt, hinterlaesst
    # keine alten Texte (vollstaendig build-verwaltet).
    printf 'DELETE FROM core.ui_texts WHERE package = %s;\n' "$(_sql_str "$pkg")"
    [ -d "$dir" ] || continue
    for f in "$dir"/*.json; do
      [ -f "$f" ] || continue
      lang="$(basename "$f" .json)"
      jq -e 'type == "object"' "$f" >/dev/null 2>&1 || die "locales: $f ist kein JSON-Objekt."
      if grep -q 'uitexts\$' "$f"; then die "locales: $f enthaelt den reservierten Quote-Tag \$uitexts\$."; fi
      printf 'INSERT INTO core.ui_texts (key, lang, text, package)\n'
      printf "SELECT e.key, %s, e.value, %s FROM jsonb_each_text(\$uitexts\$%s\$uitexts\$::jsonb) e WHERE left(e.key, 1) <> '_';\n" \
        "$(_sql_str "$lang")" "$(_sql_str "$pkg")" "$(jq -c . "$f")"
    done
  done
  if [ "${SEED_PKG:-core}" = core ] && [ -n "$bundled" ]; then
    printf 'DELETE FROM core.ui_texts WHERE package NOT IN (%s);\n' "$bundled"
  fi
}

# --- (4e) core.callback_handlers — generische Callback-Dispatch-Registry -----
# Jedes Paket deklariert im manifest.json einen "callback_handlers"-Block { "<prefix>": "<pkg>.<fn>" };
# der Host upsertet die Zeile in core.callback_handlers (Deklaration vs. Ausfuehrung, analog
# _seed_context_validators). Der generische Core-Dispatcher core.fn_dispatch_callback schlaegt das
# callback_data-Prefix hier nach + fuehrt die handler_fn dynamisch aus (kein hartkodierter Paket-Name im Core).
# Boundary (own-schema-scoping wie die Validatoren): handler_fn muss ins eigene Paket-Schema zeigen; der
# Core (privilegiert) darf core.*/agent.* binden. Signatur uniform fn(jsonb)->jsonb.
# package=<pkg> -> fn_pkg_purge_data raeumt die Zeile beim Uninstall (sonst Orphan-handler_fn).
_seed_callback_handlers() {
  local mf pkg prefix fn perm app rk all=''
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    rk="$(_seed_keys "$mf" '(.callback_handlers // {}) | keys[] | select(. != "_comment")')"; all="${all}${all:+${rk:+,}}$rk"
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    # Nested-Schema { "<prefix>": { "handler_fn": "<pkg>.<fn>", "member_permeable": <bool> } } (Muster
    # _seed_context_scopes). member_permeable strikt boolean-getypt: nur exakt jq-true -> "true", jeder
    # andere/fehlende/falsch getypte Wert -> "false" = fail-closed (die Member-Route oeffnet nie versehentlich); app_allowed ebenso.
    jq -r '.name as $pkg | (.callback_handlers // {}) | to_entries[]
           | select(.key != "_comment")
           | [.key, .value.handler_fn, (if (.value.member_permeable // false) == true then "true" else "false" end), (if (.value.app_allowed // false) == true then "true" else "false" end), $pkg]
           | @tsv' "$mf" |
    while IFS=$'\t' read -r prefix fn perm app pkg; do
      [ -n "$prefix" ] || continue
      [ -n "$fn" ] || { warn "callback_handler '$prefix' ($pkg): handler_fn fehlt (nested-Schema {handler_fn, member_permeable}?) — uebersprungen."; continue; }
      if [ "$pkg" = core ]; then
        case "$fn" in core.*|agent.*) : ;; *) warn "callback_handler '$prefix' -> '$fn' zeigt nicht ins Core-Schema (core.*/agent.*) — uebersprungen (Boundary)."; continue ;; esac
      else
        case "$fn" in "$pkg".*) : ;; *) warn "callback_handler '$prefix' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      fi
      printf 'INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed)\n'
      printf 'VALUES (%s, %s, %s, %s, %s)\n' "$(_sql_str "$prefix")" "$(_sql_str "$fn")" "$(_sql_str "$pkg")" "$perm" "$app"
      printf 'ON CONFLICT (prefix) DO UPDATE SET handler_fn=EXCLUDED.handler_fn, package=EXCLUDED.package, member_permeable=EXCLUDED.member_permeable, app_allowed=EXCLUDED.app_allowed, updated_at=now();\n'
      # Install-Zeit-Sichtbarkeit (analog _seed_advisors): fehlt die Ziel-fn -> WARNING statt stiller
      # Laufzeit-Degradation (der Dispatcher gibt {ok:false,handler_fn_missing} zurueck). Signatur (jsonb)!
      # shellcheck disable=SC2016  # $cb$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      printf 'DO $cb$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $cb$;\n' \
        "$(_sql_str "$fn(jsonb)")" "$(_sql_str "callback_handler $prefix -> $fn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
    _seed_reconcile core.callback_handlers prefix "$(jq -r '.name' "$mf")" "$rk"
  done
  _seed_reconcile_unowned core.callback_handlers prefix "$all"
}

# --- (4e2) core.app_screens — Bildschirme der Mini-App „Übersicht“ (docs/package-contract.md §3.12) -----
# Jedes Paket deklariert im manifest.json einen "app_screens"-Block { "<screen>": { handler_fn, ord, icon } };
# der Host ersetzt die Zeilen des Pakets (DELETE + INSERT in der Seed-Transaktion -> ein aus dem Manifest
# entfernter Bildschirm verschwindet, statt als tote Registry-Zeile zu bleiben). core.fn_app_screen dispatcht
# generisch. Boundary wie _seed_callback_handlers (handler_fn im eigenen Schema; core darf core.*/agent.*),
# Signatur fn(jsonb)->jsonb. Bildschirm-Keys sind paket-uebergreifend eindeutig (contract_lint).
_seed_app_screens() {
  local mf pkg screen fn ord icon
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf")"
    _seed_skip_pkg "$pkg" && continue
    printf 'DELETE FROM core.app_screens WHERE package = %s;\n' "$(_sql_str "$pkg")"
    jq -r '.name as $pkg | (.app_screens // {}) | to_entries[]
           | select(.key != "_comment")
           | [.key, (.value.handler_fn // ""), ((.value.ord // 100) | tostring), (.value.icon // ""), $pkg]
           | @tsv' "$mf" |
    while IFS=$'\t' read -r screen fn ord icon pkg; do
      [ -n "$screen" ] || continue
      [ -n "$fn" ] || { warn "app_screen '$screen' ($pkg): handler_fn fehlt — uebersprungen."; continue; }
      if [ "$pkg" = core ]; then
        case "$fn" in core.*|agent.*) : ;; *) warn "app_screen '$screen' -> '$fn' zeigt nicht ins Core-Schema — uebersprungen (Boundary)."; continue ;; esac
      else
        case "$fn" in "$pkg".*) : ;; *) warn "app_screen '$screen' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      fi
      printf '%s' "$ord" | grep -qE '^-?[0-9]{1,9}$' || { warn "app_screen '$screen' ($pkg): ord '$ord' ist keine ganze Zahl -> 100."; ord=100; }
      printf 'INSERT INTO core.app_screens (screen, package, handler_fn, ord, icon)\n'
      printf 'VALUES (%s, %s, %s, %s, %s)\n' "$(_sql_str "$screen")" "$(_sql_str "$pkg")" "$(_sql_str "$fn")" "$ord" "$(_sql_str "$icon")"
      printf 'ON CONFLICT (screen) DO UPDATE SET package=EXCLUDED.package, handler_fn=EXCLUDED.handler_fn, ord=EXCLUDED.ord, icon=EXCLUDED.icon, updated_at=now();\n'
      # shellcheck disable=SC2016  # $as$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      printf 'DO $as$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $as$;\n' \
        "$(_sql_str "$fn(jsonb)")" "$(_sql_str "app_screen $screen -> $fn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
  done
}

# --- (4e3) core.chat_lists — Listen im Chat der Pakete (docs/package-contract.md §3.13) -----
# Muster des Bildschirm-Seeds davor: je Paket DELETE + INSERT (eine entfernte Liste verschwindet), Boundary eigenes
# Schema, to_regprocedure-Warnung. description ist Build-Daten der Werkzeug-Beschreibung (nicht in der DB).
_seed_chat_lists() {
  local mf pkg key fn ord pic
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf")"
    _seed_skip_pkg "$pkg" && continue
    printf 'DELETE FROM core.chat_lists WHERE package = %s;\n' "$(_sql_str "$pkg")"
    jq -r '.name as $pkg | (.chat_lists // {}) | to_entries[]
           | select(.key != "_comment")
           | [.key, (.value.handler_fn // "-"), ((.value.ord // 100) | tostring), ((.value.picture // "") | if . == "" then "-" else . end)]
           | @tsv' "$mf" |
    while IFS=$'\t' read -r key fn ord pic; do
      # Leere Felder kommen als "-": Tab ist IFS-Whitespace, read zoege leere Felder sonst zusammen (Muster Advisor-Seed).
      [ -n "$key" ] || continue
      [ "$fn" = "-" ] && fn=''
      [ "$pic" = "-" ] && pic=''
      [ -n "$fn" ] || { warn "chat_list '$key' ($pkg): handler_fn fehlt — uebersprungen."; continue; }
      case "$fn" in "$pkg".*) : ;; *) warn "chat_list '$key' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      printf '%s' "$ord" | grep -qE '^-?[0-9]{1,9}$' || { warn "chat_list '$key' ($pkg): ord '$ord' ist keine ganze Zahl -> 100."; ord=100; }
      printf 'INSERT INTO core.chat_lists (list_key, package, handler_fn, ord, picture)\n'
      printf 'VALUES (%s, %s, %s, %s, %s)\n' "$(_sql_str "$key")" "$(_sql_str "$pkg")" "$(_sql_str "$fn")" "$ord" "$(_sql_str "$pic")"
      printf 'ON CONFLICT (list_key) DO UPDATE SET package=EXCLUDED.package, handler_fn=EXCLUDED.handler_fn, ord=EXCLUDED.ord, picture=EXCLUDED.picture, updated_at=now();\n'
      # shellcheck disable=SC2016  # $as$ ist ein literales SQL-Dollar-Quote-Tag, keine Shell-Expansion.
      printf 'DO $as$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $as$;\n' \
        "$(_sql_str "$fn(jsonb)")" "$(_sql_str "chat_list $key -> $fn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
  done
}

# --- (4f) core.monitor_acquisition_methods — Monitor-Beschaffungs-Methoden der Pakete -----
# Jedes Paket deklariert im manifest.json einen "monitor_acquisition_methods"-Block, verschachtelt:
#   { "<method>": { "acquire_fn": "<pkg>.<fn>", "validate_fn": "<pkg>.<fn>", "label": "...", "params_description": "..." } }
# der Host upsertet method/acquire_fn/validate_fn/package (label/params_description sind Build-Daten fuer die
# Tool-Beschreibungen, nicht in der DB). Der Core dispatcht generisch (agent.fn_monitor_acquire /
# fn_monitor_validate_params) — kein Paket-Name im Core. Boundary (own-schema, Muster _seed_callback_handlers):
# beide fns muessen ins eigene Paket-Schema zeigen. Upsert fuellt auch einen V020-Platzhalter (package NULL),
# stiehlt aber nie die Methode eines anderen Pakets (WHERE package IS NULL OR package = EXCLUDED.package).
# Signatur uniform fn(jsonb)->jsonb. package=<pkg> -> fn_pkg_purge_data Schritt 3c raeumt Trigger + Zeile.
_seed_monitor_acquisition_methods() {
  local mf pkg method afn vfn
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    jq -r '.name as $pkg | (.monitor_acquisition_methods // {}) | to_entries[]
           | select(.key != "_comment")
           | [$pkg, .key, (.value.acquire_fn // ""), (.value.validate_fn // "")] | @tsv' "$mf" |
    while IFS=$'\t' read -r pkg method afn vfn; do
      [ -n "$method" ] || continue
      [ -n "$afn" ] && [ -n "$vfn" ] || { warn "monitor_acquisition_method '$method' ($pkg): acquire_fn/validate_fn fehlt — uebersprungen."; continue; }
      case "$afn" in "$pkg".*) : ;; *) warn "monitor_acquisition_method '$method' -> acquire_fn '$afn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      case "$vfn" in "$pkg".*) : ;; *) warn "monitor_acquisition_method '$method' -> validate_fn '$vfn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      printf 'INSERT INTO core.monitor_acquisition_methods (method, acquire_fn, validate_fn, package, updated_at)\n'
      printf 'VALUES (%s, %s, %s, %s, now())\n' "$(_sql_str "$method")" "$(_sql_str "$afn")" "$(_sql_str "$vfn")" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (method) DO UPDATE SET acquire_fn=EXCLUDED.acquire_fn, validate_fn=EXCLUDED.validate_fn, package=EXCLUDED.package, updated_at=now()\n'
      printf '  WHERE core.monitor_acquisition_methods.package IS NULL OR core.monitor_acquisition_methods.package = EXCLUDED.package;\n'
      # Install-Zeit-Sichtbarkeit (analog _seed_callback_handlers): fehlt eine Ziel-fn -> WARNING. Signatur (jsonb)!
      # shellcheck disable=SC2016  # $ma$ ist ein literales SQL-Dollar-Quote-Tag, KEINE Shell-Expansion.
      printf 'DO $ma$ BEGIN IF to_regprocedure(%s) IS NULL OR to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $ma$;\n' \
        "$(_sql_str "$afn(jsonb)")" "$(_sql_str "$vfn(jsonb)")" "$(_sql_str "monitor_acquisition_method $method -> $afn(jsonb)/$vfn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
  done
}

# --- (5) core.protected_contexts — paket-deklarierter Loeschschutz-Registry -----
# Jedes Paket deklariert im manifest.json eine "protected_contexts"-Liste von core_contexts.name;
# der Host upsertet sie in core.protected_contexts (Deklaration vs. Ausfuehrung, docs/package-contract.md
# §3.4 — analog _seed_context_validators). Der Core-Lösch-Trigger blockt DELETE fuer registrierte Namen
# (Finalizer-Muster). package = besitzendes Paket (Uninstall-Scope). Paket schreibt die Registry nie selbst
# (Paket-Rollen sind von core ausgesperrt). Single-Trusted-Author -> kein harter own-package-Check (PK = first-writer).
_seed_protected_contexts() {
  local mf pkg name
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    _seed_skip_pkg "$(jq -r '.name // empty' "$mf")" && continue
    jq -r '.name as $pkg | (.protected_contexts // [])[] | [., $pkg] | @tsv' "$mf" |
    while IFS=$'\t' read -r name pkg; do
      [ -n "$name" ] || continue
      printf 'INSERT INTO core.protected_contexts (context_name, package)\n'
      printf 'VALUES (%s, %s)\n' "$(_sql_str "$name")" "$(_sql_str "$pkg")"
      printf 'ON CONFLICT (context_name) DO UPDATE SET package=EXCLUDED.package, updated_at=now();\n'
    done
  done
}

# --- (6) <pkg>.onboarding_state — paket-besessene Onboarding-Sektionen -----
# Jedes Paket deklariert seine Onboarding-Sektionen in packages/<pkg>/onboarding/sections.json
# ([{key,ord,label}]); der Host seedet sie in <schema>.onboarding_state (homogenes Muster; ON CONFLICT
# DO NOTHING -> vorhandene Status bleiben erhalten). Die Tabelle legt der Paket-Init an; gelesen/geschrieben
# wird ueber die Core-Schnittstelle core.fn_onboarding_status / core.fn_set_onboarding_section. Core-'household'
# bleibt in agent.guide_init.sql hardkodiert (Host-Konvenienz, kein packages/core/onboarding noetig).
#
# Per-User (career): traegt ein Paket in seinem context_scopes-Block einen per_user-Context, ist
# <pkg>.onboarding_state pro Person (person_id NOT NULL, composite-PK (section_key, person_id)). Dann wird die
# Owner-Zeile geseedet (person_id aus family role=owner; der Owner existiert hier, weil bootstrap_owner VOR
# pkg_install_one laeuft) als Sektions-Katalog; weitere Personen materialisiert core.fn_ensure_onboarding_person
# lazy daraus. Kein Owner (sollte nicht vorkommen) -> 0 Zeilen statt NOT-NULL-Crash. Die per_user-Ableitung
# spiegelt die fn-Ableitung (context_scopes scope='per_user'), gelesen aus dem Manifest.
_seed_onboarding_sections() {
  # --no-seed (pkg_install_one im Restore-vor-Install-Pfad): nur die nutzerdaten-foermige onboarding_state
  # ueberspringen (der Restore bringt sie); die Code-Seeds (config/ui_languages/ui_texts/contexts/validators/protected/services)
  # laufen immer (nie im Backup-Bundle).
  [ "${SEED_SKIP_ONBOARDING:-0}" = "1" ] && { log "onboarding_state-Seed uebersprungen (--no-seed)."; return 0; }
  local mf pkg schema sf key ord label per_user roles arr r
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name' "$mf")"
    _seed_skip_pkg "$pkg" && continue
    schema="$(jq -r '.schema // .name' "$mf")"
    sf="$REPO_ROOT/packages/$pkg/onboarding/sections.json"
    [ -f "$sf" ] || continue
    # per_user gdw irgendein context_scopes-Eintrag scope='per_user' traegt (Objekt-Werte; _comment ignoriert).
    per_user="$(jq -r '[(.context_scopes // {}) | to_entries[] | select((.value|type=="object") and .value.scope=="per_user")] | length' "$mf")"
    # Label = deutscher Katalog-Text <pkg>.onboarding.<key>: die Spalte ist die Modell-Projektion
    # (Onboarding-Agenten lesen sie); das Menue holt die Labels selbst in der Sprache des Betrachters.
    jq -r '.[] | [.key, (.ord|tostring), ((.for_roles // []) | join(","))] | @tsv' "$sf" |
    while IFS=$'\t' read -r key ord roles; do
      [ -n "$key" ] || continue
      label="$(pkg_text "$pkg" "onboarding.$key")"; label="${label:-$key}"
      if [ "${per_user:-0}" -gt 0 ]; then
        # per_user: Owner-Zeile (person_id aus family role=owner via SQL-Subquery; kein Owner -> 0 Zeilen).
        printf 'INSERT INTO %s.onboarding_state (section_key, ord, label, person_id)\n' "$schema"
        printf "SELECT %s, %s, %s, o.pid FROM (SELECT pp->>'person_id' AS pid FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) pp WHERE c.name='family' AND pp->>'role'='owner' LIMIT 1) o WHERE o.pid IS NOT NULL\n" "$(_sql_str "$key")" "$ord" "$(_sql_str "$label")"
        printf 'ON CONFLICT (section_key, person_id) DO NOTHING;\n'
      else
        printf 'INSERT INTO %s.onboarding_state (section_key, ord, label)\n' "$schema"
        printf 'VALUES (%s, %s, %s)\n' "$(_sql_str "$key")" "$ord" "$(_sql_str "$label")"
        printf 'ON CONFLICT (section_key) DO NOTHING;\n'
      fi
      # Label + ord sind Code-Fakten aus sections.json -> bei jedem Seed auf ALLE Zeilen der Sektion nachziehen
      # (per_user: auch lazy materialisierte Personen-Zeilen). status = Nutzerdaten, bleibt unberuehrt.
      printf 'UPDATE %s.onboarding_state SET label = %s, ord = %s WHERE section_key = %s AND (label IS DISTINCT FROM %s OR ord IS DISTINCT FROM %s);\n' \
        "$schema" "$(_sql_str "$label")" "$ord" "$(_sql_str "$key")" "$(_sql_str "$label")" "$ord"
      # for_roles (fuer welche Rollen der Abschnitt gilt) ist ebenfalls Code-Fakt aus sections.json, einzige Werte-Quelle.
      # Gesetzt -> auf alle Zeilen; fehlt -> NULL (= alle Rollen), aber nur wo die Spalte existiert (nicht jedes Paket hat sie;
      # contract_lint verlangt sie, sobald sections.json for_roles nennt).
      if [ -n "$roles" ]; then
        arr=''
        while IFS= read -r r; do [ -n "$r" ] && arr="${arr}${arr:+, }$(_sql_str "$r")"; done <<< "${roles//,/$'\n'}"
        printf 'UPDATE %s.onboarding_state SET for_roles = ARRAY[%s]::text[] WHERE section_key = %s AND for_roles IS DISTINCT FROM ARRAY[%s]::text[];\n' \
          "$schema" "$arr" "$(_sql_str "$key")" "$arr"
      else
        printf "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = %s AND table_name = 'onboarding_state' AND column_name = 'for_roles') THEN EXECUTE format('UPDATE %%I.onboarding_state SET for_roles = NULL WHERE section_key = %%L AND for_roles IS NOT NULL', %s, %s); END IF; END \$\$;\n" \
          "$(_sql_str "$schema")" "$(_sql_str "$schema")" "$(_sql_str "$key")"
      fi
    done
  done
}

# _collect_workflow_name_ids — TSV (name<TAB>id) aller getrackten Workflow-JSONs: die name->id-Quelle fuer _seed_services
#   (artefakt-deklarierte id; n8n uebernimmt sie id-erhaltend beim Import).
_collect_workflow_name_ids() { { wf_index_rows 2>/dev/null || true; } | awk -F'\037' '$2 != "" && $3 != "" {print $2 "\t" $3}'; }

# wf_index_build — je Workflow-Datei (packages/*/workflows/*.json ohne _*.json) eine Zeile <pfad> <name> <id> <tg 0|1> <__APP_PATH__
#   0|1>, getrennt durch \x1f (ein Tab ist fuer `read` Leerraum: eine leere id verschoebe die Spalten), aus einem jq-Lauf (statt eines
#   Prozessstarts je Datei und Paket-Durchgang); rc != 0 = kein JSON. wf_index_rows liest WF_INDEX_FILE (provision.sh, einmal je
#   Lauf; Unterschalen erben ihn), sonst frisch.
wf_index_build() {
  local f files=()
  for f in "$REPO_ROOT"/packages/*/workflows/*.json; do [ -f "$f" ] && case "${f##*/}" in _*) ;; *) files+=("$f") ;; esac; done
  [ "${#files[@]}" -gt 0 ] || return 0
  jq -r '[input_filename, (.name // "" | tostring), (.id // "" | tostring), (if any(.nodes[]?; .type == "n8n-nodes-base.telegramTrigger")
          then "1" else "0" end), (if any(..; . == "__APP_PATH__") then "1" else "0" end)] | join("\u001f")' "${files[@]}"
}
wf_index_rows() { if [ -n "${WF_INDEX_FILE:-}" ] && [ -r "$WF_INDEX_FILE" ]; then cat "$WF_INDEX_FILE"; else wf_index_build; fi; }

# _seed_fp_inputs <pkg> — die Dateien (relativ zu REPO_ROOT), die der Seed eines Pakets liest, grosszuegig (lieber einmal zu oft
#   einspielen als still veraltet): eigener Paket-Baum samt Migrationen (sie koennen Seed-Zeilen umbauen), Core-Baum, alle Manifeste;
#   der Core-Lauf dazu locales und Migrationen aller Pakete (_seed_ui_texts). Workflows nur ueber name->id. Eine neue Eingabe eines Seeders
#   gehoert hierher (Test: tests/mock_runtime/zweitlauf_cases.sh).
_seed_fp_inputs() {
  local d
  find packages/core -path packages/core/workflows -prune -o -type f -print
  [ "$1" = core ] || find "packages/$1" -path "packages/$1/workflows" -prune -o -type f -print
  for d in packages/*/manifest.json; do [ -f "$d" ] && printf '%s\n' "$d"; done
  if [ "$1" = core ]; then for d in packages/*/locales packages/*/db; do [ -d "$d" ] && find "$d" -type f; done; fi
  return 0
}

# _seed_fingerprint <pkg> -> sha256 der Seed-Eingaben: Code der Seeder (lib/*.sh), _seed_fp_inputs, Workflow name->id und die
#   Schalter, die den Treiber aendern (CRON_DISABLE, SEED_SKIP_ONBOARDING). Leer bei einem Lesefehler (dann wird eingespielt).
_seed_fingerprint() {
  local out
  out="$( { printf 'seed-fp-v1|pkg=%s|cron=%s|skip_onboarding=%s\n' "$1" "${CRON_DISABLE:-}" "${SEED_SKIP_ONBOARDING:-0}"
    ( cd "$_SEED_LIB_DIR" && sha256sum -- *.sh )
    ( cd "$REPO_ROOT" && _seed_fp_inputs "$1" | LC_ALL=C sort -u | tr '\n' '\0' | xargs -0 -r sha256sum -- )
    _collect_workflow_name_ids | LC_ALL=C sort; } | sha256sum)" || return 0
  printf '%s' "${out%% *}"
}

# --- (6) core.services — generischer Service-Alias-Seeder -------------
# Jedes Paket deklariert seine Dienste im manifest.json (provides.services: { <alias>: <workflow-name> });
# der Host materialisiert sie in core.services (alias -> workflow_id + package). Gleiche Deklaration-vs-
# Ausfuehrung-Mechanik wie _seed_context_validators (das Paket schreibt die Registry nie selbst). Die
# Workflow-id kommt artefakt-deklariert aus den getrackten JSONs (n8n uebernimmt sie id-erhaltend beim
# Import) -> kein REST-Read-Back. Declared state: die Deploy-Existenz bestaetigt der Verify post-deploy.
# Per-Paket-Reconcile (ownership-scoped, k8s ownerReference): loescht nur aus diesem Paket-Manifest
# verschwundene Aliase, nie fremde.
# Zwei Formen (docs/package-contract.md §5): Core = String-Form { <alias>: <workflow-name> }, Zeilenname
# unqualifiziert. Nicht-Core-Paket-Tool-Services = Objekt-Form { <alias>: { workflow, description, permission,
# inputs } }, Zeilenname qualifiziert '<pkg>:<alias>' (globaler PK -> keine Kollision zwischen Anbietern; der
# Praefix-CHECK in core.services erzwingt es) + permission/description fuer den Vermittler agent.sub_dispatch_tool.
_seed_services() {
  local nameids; nameids="$(_collect_workflow_name_ids)"
  if [ -z "$nameids" ]; then
    warn "Kein Workflow-Baum gefunden (name->id leer) — core.services-Seed uebersprungen (kein Reconcile)."
    return 0
  fi
  local mf pkg has alias wf_name perm desc row wid aliases
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)" || { warn "Manifest unlesbar: $mf — uebersprungen."; continue; }
    [ -n "$pkg" ] || { warn "Manifest ohne .name: $mf — uebersprungen."; continue; }
    _seed_skip_pkg "$pkg" && continue
    # Deklariert das Paket (noch) Dienste? Gezaehlt werden echte Aliase (Objekt-Keys ohne '_'-Kommentare; eine
    # leere Liste [] = keine). Keine -> ownership-scoped alles dieses Pakets entfernen: ein Paket, das seinen
    # letzten Dienst streicht, hinterlaesst sonst Leichen-Zeilen, die core.fn_resolve_service bei aktivem Paket
    # auf einen nicht mehr existierenden Workflow aufloesen wuerde. Fuer Pakete ohne je
    # einen Dienst ist das DELETE ein No-op.
    has="$(jq -r '(.provides.services // {}) | if type == "object" then ([keys[] | select(startswith("_") | not)] | length) else 0 end > 0' "$mf" 2>/dev/null)"
    if [ "$has" = "false" ]; then
      printf 'DELETE FROM core.services WHERE package = %s;\n' "$(_sql_str "$pkg")"
      continue
    elif [ "$has" != "true" ]; then
      warn "core.services: provides.services von $pkg nicht auswertbar — uebersprungen (kein Reconcile)."; continue
    fi
    # Upsert je (alias, wf_name) mit Map-Treffer; alle deklarierten Aliase fuer den Reconcile sammeln.
    aliases=""
    while IFS=$'\t' read -r alias wf_name perm desc; do
      [ -n "$alias" ] || continue
      if [ "$pkg" = "core" ]; then row="$alias"; else row="$pkg:$alias"; fi
      aliases="${aliases:+$aliases, }$(_sql_str "$row")"
      # Kein `exit` im awk: ein Leser, der vor dem Ende der Eingabe aussteigt, toetet printf per SIGPIPE (pipefail -> 141, set -e
      # bricht den Seed ohne Fehlerzeile ab; Test: tests/mock_runtime/seed_pipe_cases.sh).
      wid="$(printf '%s\n' "$nameids" | awk -F'\t' -v n="$wf_name" '$1==n && !seen {print $2; seen=1}')"
      if [ -z "$wid" ]; then
        warn "core.services: $pkg provides.services '$alias' -> Workflow '$wf_name' nicht im getrackten Baum — Zeile uebersprungen (Manifest-Typo/Build-Drift)."
        continue
      fi
      printf 'INSERT INTO core.services (name, workflow_id, package, permission, description)\n'
      printf 'VALUES (%s, %s, %s, %s, %s)\n' "$(_sql_str "$row")" "$(_sql_str "$wid")" "$(_sql_str "$pkg")" \
        "$(_sql_str "$perm")" "$(_sql_str "$desc")"
      printf 'ON CONFLICT (name) DO UPDATE SET workflow_id=EXCLUDED.workflow_id, package=EXCLUDED.package, permission=EXCLUDED.permission, description=EXCLUDED.description;\n'
    done < <(jq -r '.provides.services | to_entries[] | select(.key | startswith("_") | not)
                    | if (.value | type) == "object"
                      then [.key, .value.workflow, (.value.permission // "owner_only"), (.value.description // "")]
                      else [.key, .value, "owner_only", ""] end | @tsv' "$mf")
    # Per-Paket-Reconcile (ownership-scoped): nur Aliase dieses Pakets, gegen die deklarierte Menge
    # (nicht die Treffer-Teilmenge -> eine declared-but-not-yet-deployed-Zeile bleibt erhalten).
    [ -n "$aliases" ] && \
      printf 'DELETE FROM core.services WHERE package = %s AND name <> ALL (ARRAY[%s]::text[]);\n' \
        "$(_sql_str "$pkg")" "$aliases"
  done
}

seed_data() {
  [ -n "${REPO_ROOT:-}" ]   || die "REPO_ROOT nicht gesetzt."
  [ -n "${N8N_DB_NAME:-}" ] || die "N8N_DB_NAME nicht gesetzt."
  require_su_tools
  require_cmd jq

  # Fingerabdruck (Kopf): nur fuer einen Paket-Lauf; der Voll-Seed (SEED_PKG leer) laeuft immer.
  local fp=''
  [ -z "${SEED_PKG:-}" ] || fp="$(_seed_fingerprint "$SEED_PKG")"
  if [ -n "$fp" ] && [ "${SEED_SKIP_UNCHANGED:-0}" = 1 ] && [ "${LIFEAGENTS_DEPLOY_FULL:-0}" != 1 ] && [ "$fp" = \
       "$(_seed_psql -tA -c "SELECT seed_fingerprint FROM core.package_registry WHERE package = $(_sql_str "$SEED_PKG")" 2>/dev/null || true)" ]; then
    ok "Daten-Seeds '${SEED_PKG}' unverändert seit dem letzten Lauf — nichts einzuspielen."; return 0
  fi

  log "Daten-Seeds laden (ai_models -> config -> instruction contexts -> Manifest-Registries [validators/scopes/renderers/advisors/cron_labels/callbacks/monitor-methods] + protected + onboarding + services) ..."

  local driver; driver="$(mktemp /tmp/seed_data.XXXXXX.sql)"
  chmod 0644 "$driver"   # postgres-User liest den Treiber; alle Inhalte sind PII-frei (Seed-Trennung)
  {
    printf '\\set ON_ERROR_STOP on\n'
    printf 'BEGIN;\n'
    _seed_ai_models       # zuerst (config-Trigger referenziert model_key)
    _seed_package_config  # core.config aus den .config-Bloecken aller Manifeste
    _seed_cron_disable    # Install-Schalter CRON_DISABLE (nur Test-Installationen), direkt nach den Defaults
    _seed_ui_languages    # core.ui_languages aus dem Core-Manifest "languages" (Textkatalog; vor den Texten, FK)
    _seed_ui_personas     # core.ui_personas aus dem Core-Manifest "personas" (Wertevorrat family.persons[].persona)
    _seed_ui_texts        # core.ui_texts aus packages/<pkg>/locales/<lang>.json (Textkatalog, je Paket ersetzt)
    _seed_contexts
    _seed_context_validators   # core.context_validators aus den Paket-Manifesten
    _seed_context_scopes       # core.context_scopes aus den Paket-Manifesten (Scope-/Permission-Registry)
    _seed_context_skeletons       # leere Fakten-Skelette der Pakete (insert-only, nach den Validatoren)
    _seed_context_renderers    # core.context_renderers aus den Paket-Manifesten (Render-Engine)
    _seed_advisors             # core.advisors aus den Paket-Manifesten (Core-Advisor-Engine)
    _seed_cron_labels          # core.cron_labels aus den Paket-Manifesten (Cron-Toggle-Registry)
    _seed_callback_handlers    # core.callback_handlers aus den Paket-Manifesten (Callback-Dispatch-Registry)
    _seed_app_screens          # core.app_screens aus den Paket-Manifesten (Mini-App „Übersicht“, §3.12)
    _seed_chat_lists           # core.chat_lists aus den Paket-Manifesten (Listen im Chat, §3.13)
    _seed_monitor_acquisition_methods  # core.monitor_acquisition_methods aus den Paket-Manifesten (Monitor-Methoden)
    _seed_protected_contexts  # core.protected_contexts aus den Paket-Manifesten (Loeschschutz)
    _seed_onboarding_sections  # <pkg>.onboarding_state aus packages/<pkg>/onboarding/sections.json
    _seed_services             # core.services aus provides.services aller Manifeste + getrackten Workflow-ids
    # Fingerabdruck in derselben Transaktion (scheitert der Seed, bleibt der alte); die Zeile legt register_package vorher an.
    [ -z "$fp" ] || printf 'UPDATE core.package_registry SET seed_fingerprint = %s WHERE package = %s AND seed_fingerprint IS DISTINCT FROM %s;\n' \
      "$(_sql_str "$fp")" "$(_sql_str "$SEED_PKG")" "$(_sql_str "$fp")"
    printf 'COMMIT;\n'
  } > "$driver"

  if _seed_psql -f "$driver"; then
    rm -f "$driver"
    ok "Daten-Seeds geladen (Modelle, Config, Instruktions-Contexts)."
  else
    local rc=$?
    warn "Seed-Treiber zur Fehlersuche behalten: $driver"
    die "Daten-Seed fehlgeschlagen (psql exit $rc) — Fehlerstelle in der Ausgabe oben."
  fi
}

# register_package <pkg> [status]  — ein Paket in core.package_registry registrieren (Upsert aus dem
# Manifest) und optional auf <status> setzen (leer = nur registrieren -> fn_pkg_register setzt bei der
# Erstanlage 'installing', laesst den Status bei Re-Register unangetastet). provision.sh registriert den Core
# ('active') in der Core-Phase; jedes andere Paket registriert+aktiviert der per-Paket-Install
# (pkg_install_one Stage 1 'register' -> Stage 7 'active'). Idempotent. Reads globals: REPO_ROOT, N8N_DB_NAME.
register_package() {
  local pkg="$1" status="${2:-}"
  [ -n "${REPO_ROOT:-}" ]   || die "REPO_ROOT nicht gesetzt."
  [ -n "${N8N_DB_NAME:-}" ] || die "N8N_DB_NAME nicht gesetzt."
  require_cmd jq; require_cmd md5sum
  printf '%s' "$pkg" | grep -qE '^[a-z][a-z0-9_]*$' || { warn "Ungueltiger Paketname '$pkg' — Registrierung uebersprungen."; return 1; }
  # $status wird unten in die SQL interpoliert -> gegen die CHECK-Enum-Werte validieren (Backstop gegen
  # einen Aufrufer, der einen freien String reinreicht -> sonst malformte SQL).
  [ -z "$status" ] || printf '%s' "$status" | grep -qE '^[a-z][a-z_]+$' || { warn "Ungueltiger Status '$status' — Registrierung '$pkg' uebersprungen."; return 1; }
  local mf="$REPO_ROOT/packages/$pkg/manifest.json"
  [ -f "$mf" ] || { warn "Manifest fehlt: $mf — Registrierung '$pkg' uebersprungen."; return 1; }
  local sum payload esc setstatus=""
  sum="$(md5sum "$mf" | awk '{print $1}')"
  # display_name = deutscher Katalog-Name (<pkg>.package.name; Konsole/Modell-Projektion).
  payload="$(jq -c --arg sum "$sum" --arg dn "$(pkg_text "$pkg" package.name)" \
    '{package:.name, version:.version, description:.description, display_name:$dn, core_api:.core_api, requires:(.requires // []), manifest_checksum:$sum}' "$mf")"
  esc="${payload//\'/\'\'}"
  [ -n "$status" ] && setstatus="SELECT core.fn_pkg_set_status(jsonb_build_object('package','$pkg','status','$status'));"
  if _seed_psql -q -c "SELECT core.fn_pkg_register('$esc'::jsonb); $setstatus" >/dev/null; then
    ok "Paket '$pkg' registriert (core.package_registry${status:+, status=$status})."
  else
    warn "Paket-Registrierung '$pkg' fehlgeschlagen."
    return 1
  fi
}
