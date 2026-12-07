# seed_chat_registries.sh — Seeder der Registries der Pakete (Listen im Chat, Wechselkurs-Anbieter, Arten der offenen Frage).
# Gesourct von seed_data.sh (eigene Datei, damit seed_data.sh unter seiner Groessen-Decke bleibt); nutzt dessen Helfer
# (_seed_skip_pkg, _seed_keys, _sql_str, warn) und REPO_ROOT. Aufgerufen in seed_data() in der Seed-Reihenfolge.
# Kein _seed_reconcile hier: seed_reconcile_lint liest dessen Aufrufe nur in seed_data.sh (beide Seeder ersetzen bzw. raeumen selbst).

# --- (4e3) core.chat_lists — Listen im Chat der Pakete (docs/package-contract.md §3.13) -----
# Muster des Bildschirm-Seeds (_seed_app_screens in seed_data.sh): je Paket DELETE + INSERT (eine entfernte Liste verschwindet), Boundary eigenes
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

# --- (4e2) core.rate_providers — Wechselkurs-Anbieter der Pakete (docs/package-contract.md §3.14) -------------------
# Ein Paket mit Kursen deklariert im manifest.json einen "rate_providers"-Block { "rate_fn": "<pkg>.<fn>" } (Signatur
# (text, text, date) -> TABLE(rate, as_of)); der Host ersetzt die Zeile des Pakets (Muster _seed_chat_lists). core.fn_currency_rate
# ruft rate_fn dynamisch auf (to_regprocedure-Guard + fn_package_active). Boundary wie _seed_callback_handlers: rate_fn im
# eigenen Paket-Schema.
_seed_rate_providers() {
  local mf pkg fn
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf")"
    _seed_skip_pkg "$pkg" && continue
    printf 'DELETE FROM core.rate_providers WHERE package = %s;\n' "$(_sql_str "$pkg")"
    fn="$(jq -r '(.rate_providers.rate_fn // empty)' "$mf")"
    [ -n "$fn" ] || continue
    case "$fn" in "$pkg".*) : ;; *) warn "rate_providers ($pkg): rate_fn '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
    printf 'INSERT INTO core.rate_providers (package, rate_fn) VALUES (%s, %s)\n' "$(_sql_str "$pkg")" "$(_sql_str "$fn")"
    printf 'ON CONFLICT (package) DO UPDATE SET rate_fn=EXCLUDED.rate_fn, updated_at=now();\n'
    # shellcheck disable=SC2016  # $as$ ist ein literales SQL-Dollar-Quote-Tag, keine Shell-Expansion.
    printf 'DO $as$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $as$;\n'       "$(_sql_str "$fn(text,text,date)")" "$(_sql_str "rate_providers $pkg -> $fn(text,text,date) nicht gefunden (Manifest-Typo/Apply-Order?)")"
  done
}

# --- (4e1) core.prompt_kinds — Paket-Arten der offenen Frage (agent.chat_prompts, docs/package-contract.md prompt_kinds) ----
# Jedes Paket deklariert im manifest.json einen "prompt_kinds"-Block { "<kind>": { "answer_fn": "<pkg>.<fn>", "on_reply":
# "resend"|"supersede" } }; der Host upsertet die Zeile (die Core-Arten seedet agent.chat_prompts_init.sql, darum laeuft der
# Core hier nicht mit). core.fn_answer_chat_prompt fuehrt answer_fn(jsonb) generisch aus. Boundary wie _seed_callback_handlers:
# answer_fn im eigenen Paket-Schema.
_seed_prompt_kinds() {
  local mf pkg kind fn reply rk
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -f "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf")"
    [ "$pkg" = core ] && continue
    _seed_skip_pkg "$pkg" && continue
    rk="$(_seed_keys "$mf" '(.prompt_kinds // {}) | keys[] | select(. != "_comment")')"
    jq -r '(.prompt_kinds // {}) | to_entries[] | select(.key != "_comment")
           | [.key, (.value.answer_fn // ""), (if .value.on_reply == "supersede" then "supersede" else "resend" end)] | @tsv' "$mf" |
    while IFS=$'	' read -r kind fn reply; do
      [ -n "$kind" ] || continue
      case "$fn" in "$pkg".*) : ;; *) warn "prompt_kind '$kind' -> '$fn' zeigt nicht ins Paket-Schema '$pkg' — uebersprungen (Boundary)."; continue ;; esac
      printf 'INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
'
      printf 'VALUES (%s, %s, %s, %s)
' "$(_sql_str "$kind")" "$(_sql_str "$fn")" "$(_sql_str "$pkg")" "$(_sql_str "$reply")"
      printf 'ON CONFLICT (kind) DO UPDATE SET answer_fn=EXCLUDED.answer_fn, package=EXCLUDED.package, on_reply=EXCLUDED.on_reply, updated_at=now();
'
      # shellcheck disable=SC2016  # $pk$ ist ein literales SQL-Dollar-Quote-Tag, keine Shell-Expansion.
      printf 'DO $pk$ BEGIN IF to_regprocedure(%s) IS NULL THEN RAISE WARNING %s; END IF; END $pk$;
'         "$(_sql_str "$fn(jsonb)")" "$(_sql_str "prompt_kind $kind -> $fn(jsonb) nicht gefunden (Manifest-Typo/Apply-Order?)")"
    done
    # Bewusst nicht ueber _seed_reconcile (Muster monitor_acquisition_methods): agent.chat_prompts.kind zeigt per FK auf die
    # Art; erst die Fragen einer entfernten Art, dann die Art, sonst kippte der DELETE den ganzen Seed.
    local cond
    cond="k.package = $(_sql_str "$pkg")${rk:+ AND k.kind <> ALL (ARRAY[$rk]::text[])}"
    printf 'DELETE FROM agent.chat_prompts c USING core.prompt_kinds k WHERE k.kind = c.kind AND %s;
' "$cond"
    printf 'DELETE FROM core.prompt_kinds k WHERE %s;
' "$cond"
  done
}
