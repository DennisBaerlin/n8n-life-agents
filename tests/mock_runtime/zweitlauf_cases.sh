# zweitlauf_cases.sh — Faelle ZL*: ein Zweitlauf ohne Aenderung (Update ohne Paket-Aenderung, Test-Reset) wiederholt keine Arbeit.
# Daten-Seed (lib/seed_data.sh): ein Fingerabdruck der Seed-Eingaben steht je Paket in core.package_registry.seed_fingerprint; ist er
# gleich, schreibt seed_data nichts. Gegenfaelle: eine geaenderte Seed-Datei spielt genau ihr Paket neu ein, eine zurueckgespielte DB
# (Fingerabdruck fehlt oder ist alt) alles Betroffene, ohne den Schalter SEED_SKIP_UNCHANGED (Abgleich nach einem Restore) immer.
# Workflow-Deploy (lib/deploy_workflows.sh): jq startet nicht je Workflow-Datei, jede gepatchte Datei gleicht byteweise einem
# jq-Einzelaufruf (`jq .` + Owner-chat_id), sonst spielte das erste Update danach jeden Workflow neu ein.
# Eingebunden von cases.sh (dieselben Attrappen, $W, pass/fail/eq). Ersetzt sind die Datenbank (pg_su_psql: Fingerabdruck-Tabelle als
# Datei, zaehlt die Seed-Treiber), ein Zaehler vor jq (PATH) und auf der Deploy-Seite Zugangsliste/Remap, Owner-chat_id, Zeitplaene,
# HITL-Modus, App-Pfad, Deploy-Kontext, Live-Versionen, Import/Veroeffentlichen und Stilllegung; echt sind Kennzahlen, Patchen,
# Fingerabdruck und Planung.
# real-path-test: .github/workflows/genericity.yml (compose-stack-cold, Schritt "Second run is a no-op": echte DB, echtes n8n, Dauer im Log)
# shellcheck shell=bash disable=SC2030,SC2031,SC2034,SC2154,SC2329,SC2016  # Attrappen-Funktionen ruft der Lib-Code; fails/W/ROOT setzt cases.sh

# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/seed_data.sh"
# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/deploy_workflows.sh"

ZL="$W/zl"; rm -rf "$ZL"; mkdir -p "$ZL/bin"
ZL_REALJQ="$(command -v jq)"
printf '#!/bin/sh\necho x >> "$ZL_JQ_LOG"\nexec %q "$@"\n' "$ZL_REALJQ" > "$ZL/bin/jq"; chmod +x "$ZL/bin/jq"

# Kleiner Baum: core + ein Paket demo mit je Manifest, Context, Locale und Workflows.
zl_tree() {
  local r="$ZL/repo"; rm -rf "$r"
  mkdir -p "$r/packages/core/contexts" "$r/packages/core/locales" "$r/packages/core/workflows" \
           "$r/packages/demo/contexts" "$r/packages/demo/locales" "$r/packages/demo/workflows" "$r/packages/demo/db"
  printf '{"name":"core","languages":{"list":[{"code":"de","ord":1}]}}' > "$r/packages/core/manifest.json"
  printf '{"name":"demo","provides":{"agents":["demo_agent"]}}' > "$r/packages/demo/manifest.json"
  printf -- '---\ndescription: c\n---\nCore body\n' > "$r/packages/core/contexts/core_x.md"
  printf -- '---\ndescription: d\n---\nDemo body\n' > "$r/packages/demo/contexts/demo_x.md"
  printf '{"core.a":"A"}' > "$r/packages/core/locales/de.json"
  printf '{"demo.a":"A"}' > "$r/packages/demo/locales/de.json"
  printf 'SELECT 1;\n' > "$r/packages/demo/db/V001__x.sql"
  mkdir -p "$r/packages/core/seed/capabilities_catalog"; printf '# Hilfe\n\n## Kategorie\n' > "$r/packages/core/seed/capabilities_catalog/de.md"
  printf '{"id":"wfC","name":"core.main_c","nodes":[]}' > "$r/packages/core/workflows/wfC-core.main_c.json"
  printf '{"id":"wfD","name":"agent.demo_agent","nodes":[]}' > "$r/packages/demo/workflows/wfD-agent.demo_agent.json"
}

# Datenbank-Attrappe: Fingerabdruecke als "<pkg> <fp>" in $ZL/db, jeder Seed-Treiber (psql -f) als "<pkg>" in $ZL/applied.
zl_seed() (   # zl_seed <pkg> [VAR=wert …] -> Seed-Lauf des Pakets; Ausgabe nur ins Protokoll
  local pkg="$1"; shift
  # hand-injected: REPO_ROOT/N8N_DB_NAME setzt im echten Weg provision.sh; der Fall prueft nur die Entscheidung "einspielen oder nicht"
  export REPO_ROOT="$ZL/repo" N8N_DB_NAME=n8n
  require_su_tools() { :; }
  pg_su_psql() {
    local a sql='' file=''
    while [ $# -gt 0 ]; do case "$1" in -c) sql="$2"; shift ;; -f) file="$2"; shift ;; esac; shift; done
    if [ -n "$file" ]; then
      local f p; f="$(sed -n "s/^UPDATE core.package_registry SET seed_fingerprint = '\([0-9a-f]*\)' WHERE package = '\([a-z]*\)'.*/\2 \1/p" "$file")"
      p="${f%% *}"; printf '%s\n' "${p:-ohne-fingerabdruck}" >> "$ZL/applied"
      if [ -n "$f" ]; then { grep -v "^$p " "$ZL/db" 2>/dev/null || true; printf '%s\n' "$f"; } > "$ZL/db.new"; mv "$ZL/db.new" "$ZL/db"; fi
      cat "$file" > "$ZL/last_driver"
      return 0
    fi
    case "$sql" in
      *'SELECT seed_fingerprint FROM core.package_registry'*)
        a="$(printf '%s' "$sql" | sed -n "s/.*package = '\([a-z]*\)'.*/\1/p")"
        awk -v p="$a" '$1 == p {print $2}' "$ZL/db" 2>/dev/null ;;
    esac
    return 0
  }
  for a in "$@"; do export "${a?}"; done
  SEED_PKG="$pkg" seed_data >> "$ZL/log" 2>&1
)
zl_applied() { if [ -s "$ZL/applied" ]; then paste -sd, "$ZL/applied"; else printf 'nichts'; fi; : > "$ZL/applied"; }

zl_tree; : > "$ZL/db"; : > "$ZL/applied"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-erstlauf-spielt-ein-und-merkt-sich 'core,demo' "$(zl_applied)"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-zweitlauf-schreibt-nichts 'nichts' "$(zl_applied)"
printf -- '---\ndescription: d\n---\nDemo body neu\n' > "$ZL/repo/packages/demo/contexts/demo_x.md"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-geaenderte-datei-nur-ihr-paket 'demo' "$(zl_applied)"
printf 'SELECT 2;\n' > "$ZL/repo/packages/demo/db/V001__x.sql"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-geaenderte-migration-spielt-ihr-paket-ein 'core,demo' "$(zl_applied)"
printf '{"core.a":"B"}' > "$ZL/repo/packages/core/locales/de.json"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-core-datei-spielt-alle-ein 'core,demo' "$(zl_applied)"
# DB zurueckgespielt: der Fingerabdruck fehlt bzw. ist veraltet.
grep -v '^demo ' "$ZL/db" > "$ZL/db.new"; mv "$ZL/db.new" "$ZL/db"
sed -i 's/^core .*/core 0000/' "$ZL/db"
zl_seed core SEED_SKIP_UNCHANGED=1; zl_seed demo SEED_SKIP_UNCHANGED=1
eq ZL.seed-db-zurueckgespielt-spielt-ein 'core,demo' "$(zl_applied)"
zl_seed core; zl_seed demo
eq ZL.seed-ohne-schalter-immer 'core,demo' "$(zl_applied)"
zl_seed demo SEED_SKIP_UNCHANGED=1 LIFEAGENTS_DEPLOY_FULL=1
eq ZL.seed-alles-neu-schalter 'demo' "$(zl_applied)"
zl_seed demo SEED_SKIP_UNCHANGED=1 CRON_DISABLE=demo_cron
eq ZL.seed-cron-schalter-gehoert-zum-fingerabdruck 'demo' "$(zl_applied)"
# Der Katalog (/help) liest den Paket-Zustand aus der Registry und laeuft darum nach der Paket-Schleife, nicht im Seed je Paket.
zl_seed demo
eq ZL.seed-ohne-hilfe-katalog 0 "$(grep -c 'core.help_catalog' "$ZL/last_driver")"

# Rahmen eines Deploy-Falls (in dessen Unterschale rufen): Umgebung und Attrappen fuer alles, was deploy_workflows ausserhalb der
# Workflow-Dateien liest. Der Fall setzt danach selbst n8n_set_published, _wf_live_versions und n8n_cli_env (Veroeffentlichen, Live-Stand,
# Import). Funktionen lesen $LIFEAGENTS_DIR statt einer lokalen Variable, die nach dem Aufruf nicht mehr gilt.
zl_deploy_stubs() {   # zl_deploy_stubs <arbeitsordner mit core.env, in/, repo/>
  # hand-injected: die Umgebung des Deploy-Schritts ist die Eingabe des Falls; geprueft werden Zahl der jq-Starts und die Dateien
  export PATH="$ZL/bin:$PATH" ZL_JQ_LOG="$ZL/jq.log" N8N_API_KEY=x REPO_ROOT="$1/repo" N8N_OWNER_ENV_FILE="$1/core.env" N8N_USER=n8n \
    N8N_ENV_FILE=/dev/null WF_DEPLOY_STATE_FILE="$ZL/state" LIFEAGENTS_DIR="$1" N8N_DB_NAME=n8n
  # cases.sh ersetzt lifeagents_env_file vorher global durch eine feste Datei: hier wieder je Lauf core.env unter LIFEAGENTS_DIR (wie
  # common.sh), sonst truege ein Lauf seinen Stand in den naechsten.
  lifeagents_env_file() { printf '%s/%s.env' "$LIFEAGENTS_DIR" "$1"; }
  require_cmd() { :; }; require_su_tools() { :; }; n8n_bin_path() { printf /bin/true; }; _wf_noncore_agents() { :; }
  _list_existing_creds() { printf '[]'; }; _build_cred_remap() { printf '{}'; }; _resolve_owner_chat_id() { printf 4242; }
  _schedule_placeholder_map() { local none='{}'; printf '%s' "${ZL_SCHED_MAP:-$none}"; }
  _app_path() { printf 'test-fake-app-path-77'; }; _deactivate_live_triggers() { _DEPLOY_DEACTIVATED=(); }
  _wf_deploy_context() { printf 'ctx-test'; }; n8n_input_dir() { printf '%s' "$LIFEAGENTS_DIR/in"; }
  retire_stale() { :; }
}

# Workflow-Deploy: Anzahl jq-Starts haengt nicht an der Zahl der Workflow-Dateien.
zl_deploy() (   # zl_deploy <anzahl-dateien> -> Anzahl jq-Starts; gepatchte Dateien in $ZL/out, Zustandsdatei $ZL/state
  local n="$1" i r="$ZL/dep"; rm -rf "$r" "$ZL/out" "$ZL/state"; mkdir -p "$r/in" "$r/repo/packages/core/workflows" "$ZL/out"
  for i in $(seq 1 "$n"); do
    printf '{"id":"wf%s","name":"core.cron_%s","nodes":[{"id":"n1","parameters":{"chat":"__OWNER_CHAT_ID__","a":[1,{"b":null}]}}]}' "$i" "$i" \
      > "$r/repo/packages/core/workflows/wf$i-core.cron_$i.json"
  done
  [ -z "${ZL_EXTRA:-}" ] || printf '%s' "$ZL_EXTRA" > "$r/repo/packages/core/workflows/wfT-core.main_t.json"
  printf 'INGRESS_ID_KEY=test-fake-ingress-key\n' > "$r/core.env"
  : > "$ZL/jq.log"
  zl_deploy_stubs "$r"
  n8n_set_published() { return 0; }
  # Live-Versionen erst nach dem Attrappen-Import (Veroeffentlichen und Zustand laufen durch); Import-Ordner -> $ZL/out fuer die Byte-Pruefung.
  _wf_live_versions() { if [ -s "$ZL/out/.done" ]; then for i in $(seq 1 "$n"); do printf 'wf%s|v2|v2\n' "$i"; done; fi; }
  n8n_cli_env() { cp "$(ls -d "$r"/in/n8n_wf_deploy.*)"/import/*.json "$ZL/out/"; echo 1 > "$ZL/out/.done"; return 0; }
  ( deploy_workflows core ) >> "$ZL/log" 2>&1
  wc -l < "$ZL/jq.log" | tr -d ' '
)
ZL_J3="$(zl_deploy 3)"; ZL_J12="$(zl_deploy 12)"
eq ZL.deploy-jq-nicht-je-datei "$ZL_J3" "$ZL_J12"
# Gepatcht = Ausgabe von jq (Standard-Einrueckung) mit eingesetzter Owner-chat_id.
zl_want="$("$ZL_REALJQ" . "$ZL/dep/repo/packages/core/workflows/wf7-core.cron_7.json" | sed 's/__OWNER_CHAT_ID__/4242/g')"
eq ZL.deploy-datei-wie-jq-einzelaufruf "$zl_want" "$(cat "$ZL/out/wf7-core.cron_7.json")"
eq ZL.deploy-fingerabdruck-wie-jq-einzelaufruf "$({ printf 'ctx-test\n'; printf '%s\n' "$zl_want"; } | sha256sum | cut -c1-64)" \
  "$(awk -F'\t' '$1 == "wf7" {print $2}' "$ZL/state")"
eq ZL.deploy-alle-dateien-eingespielt 12 "$(find "$ZL/out" -name '*.json' | wc -l | tr -d ' ')"
# Datei ohne id mit Telegram-Eingang: leere Felder der Kennzahl-Zeile verschieben keine Spalte (Trenner kein Leerraum) -> der
# Eingang bekommt die abgeleiteten ids, die Datei wird id-los eingespielt und landet nicht im Zustand.
ZL_EXTRA='{"name":"core.main_t","nodes":[{"id":"n1","type":"n8n-nodes-base.telegramTrigger","webhookId":"w1"}]}' zl_deploy 2 >/dev/null
eq ZL.datei-ohne-id-eingang-abgeleitet "$(_ingress_uuid test-fake-ingress-key n1)" \
  "$("$ZL_REALJQ" -r '.nodes[0].id' "$ZL/out/wfT-core.main_t.json" 2>/dev/null)"
eq ZL.datei-ohne-id-nicht-im-zustand 'wf1,wf2' "$(cut -f1 "$ZL/state" | sort | paste -sd,)"

# Erinnerungs-Fenster im Ausdruck der Sende-Knoten ("ohne Ton" ausserhalb): die Stunden stehen mitten im Text, nicht als ganzer Wert.
# shellcheck disable=SC2016  # n8n-Ausdruck, keine Shell-Variable
ZL_WIN='{"id":"wfT","name":"core.main_t","nodes":[{"id":"a","parameters":{"q":"={{ $now.hour < __CFG_GENERAL_REMINDERS_FROM__ || $now.hour >= __CFG_GENERAL_REMINDERS_UNTIL__ }}"}}]}'
zl_win() { ZL_EXTRA="$ZL_WIN" ZL_SCHED_MAP="$1" zl_deploy 1 >/dev/null
  if [ -f "$ZL/out/wfT-core.main_t.json" ]; then "$ZL_REALJQ" -r '.nodes[0].parameters.q' "$ZL/out/wfT-core.main_t.json"; else printf 'nichts eingespielt'; fi; }
# shellcheck disable=SC2016  # n8n-Ausdruck, keine Shell-Variable
eq ZL.fenster-stunden-im-ausdruck '={{ $now.hour < 9 || $now.hour >= 21 }}' "$(zl_win '{"__CFG_GENERAL_REMINDERS_FROM__":"9","__CFG_GENERAL_REMINDERS_UNTIL__":"21"}')"
eq ZL.fenster-ohne-wert-bricht-ab 'nichts eingespielt' "$(zl_win '{"__CFG_GENERAL_REMINDERS_FROM__":"9"}')"

# Eine geaenderte Fenster-Stunde geht an alle Pakete (welches neu eingespielt wird: RK.fenster-spielt-core-neu-ein); jede andere general-Einstellung nicht.
# shellcheck disable=SC2329  # die Ersatz-Funktionen ruft config_cli.sh
zl_cfg() ( # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/config_cli.sh"; _cfg_psql() { printf 'core\nfinance\n'; }; _cfg_redeploy_pkg() { printf '%s ' "$1"; }
  _cfg_apply_schedule "$1" "$2" )
eq ZL.fenster-geaendert-alle-pakete 'core finance ' "$(zl_cfg general reminders_from)"
eq ZL.andere-einstellung-nichts '' "$(zl_cfg general monitor_pause_days)"
