# zweitlauf_cases.sh — Faelle ZL*: ein Zweitlauf ohne Aenderung (Update ohne Paket-Aenderung, Test-Reset) wiederholt keine Arbeit.
# Daten-Seed (lib/seed_data.sh): ein Fingerabdruck der Seed-Eingaben steht je Paket in core.package_registry.seed_fingerprint; ist er
# gleich, schreibt seed_data nichts. Gegenfaelle: eine geaenderte Seed-Datei spielt genau ihr Paket neu ein, eine zurueckgespielte DB
# (Fingerabdruck fehlt oder ist alt) alles Betroffene, ohne den Schalter SEED_SKIP_UNCHANGED (Abgleich nach einem Restore) immer.
# Eingebunden von cases.sh (dieselben Attrappen, $W, pass/fail/eq). Ersetzt ist nur die Datenbank (pg_su_psql: Fingerabdruck-Tabelle als Datei,
# zaehlt die Seed-Treiber).
# real-path-test: .github/workflows/genericity.yml (compose-stack-cold, Schritt "Second run is a no-op": echte DB, Dauer im Log)
# shellcheck shell=bash disable=SC2030,SC2031,SC2034,SC2154,SC2329,SC2016  # Attrappen-Funktionen ruft der Lib-Code; fails/W/ROOT setzt cases.sh

# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/seed_data.sh"

ZL="$W/zl"; rm -rf "$ZL"; mkdir -p "$ZL"

# Kleiner Baum: core + ein Paket demo mit je Manifest, Context und Locale.
zl_tree() {
  local r="$ZL/repo"; rm -rf "$r"
  mkdir -p "$r/packages/core/contexts" "$r/packages/core/locales" \
           "$r/packages/demo/contexts" "$r/packages/demo/locales" "$r/packages/demo/db"
  printf '{"name":"core","languages":{"list":[{"code":"de","ord":1}]}}' > "$r/packages/core/manifest.json"
  printf '{"name":"demo","provides":{"agents":["demo_agent"]}}' > "$r/packages/demo/manifest.json"
  printf -- '---\ndescription: c\n---\nCore body\n' > "$r/packages/core/contexts/core_x.md"
  printf -- '---\ndescription: d\n---\nDemo body\n' > "$r/packages/demo/contexts/demo_x.md"
  printf '{"core.a":"A"}' > "$r/packages/core/locales/de.json"
  printf '{"demo.a":"A"}' > "$r/packages/demo/locales/de.json"
  printf 'SELECT 1;\n' > "$r/packages/demo/db/V001__x.sql"
  mkdir -p "$r/packages/core/seed/capabilities_catalog"; printf '# Hilfe\n\n## Kategorie\n' > "$r/packages/core/seed/capabilities_catalog/de.md"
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
