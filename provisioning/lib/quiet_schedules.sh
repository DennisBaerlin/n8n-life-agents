# quiet_schedules.sh — Test-Installationen spielen Zeitgeber mit Standard-Zeitplan abgeschaltet ein: eine Suite saehe sonst je
# nach Uhrzeit Nachrichten, die sie nicht ausgeloest hat. Gesourct von deploy_workflows.sh; braucht common.sh (env_upsert,
# read_env_value, lifeagents_env_file, pg_su_psql) und N8N_DB_NAME.
# Test: tests/mock_runtime/quiet_schedule_cases.sh; im echten Verbund scripts/infra_test.ps1 (Fall Zeitgeber).
# shellcheck shell=bash disable=SC2016,SC2034  # jq-Variablen in einfachen Quotes; _QUIET_TIMERS_JQ liest deploy_workflows.sh

# jq-Funktion `quiet_timers` (Variable $quiet = Liste der Platzhalter): schaltet im Workflow jeden scheduleTrigger ab, dessen
# Ausdruck in der Liste steht. Vor dem Einsetzen der Zeitplaene anwenden, solange der Knoten noch den Platzhalter traegt.
_QUIET_TIMERS_JQ='def quiet_timers: if ($quiet | length) > 0 and has("nodes") then .nodes |= map(
  if .type == "n8n-nodes-base.scheduleTrigger" and any(.parameters.rule.interval[]?.expression; . as $e | any($quiet[]; . == $e))
  then .disabled = true else . end) else . end;'

# _quiet_schedule_placeholders <scope> — JSON-Liste der Zeitplan-Platzhalter, deren Zeitgeber abgeschaltet (disabled) eingespielt
#   wird; ohne den Schalter SCHEDULE_QUIET_DEFAULTS=1 '[]' ohne DB-Zugriff. Den Schalter setzen nur Test-Installationen
#   (scripts/lib/test_install_env.ps1): Prozess-Env vor core.env, der Core-Deploy merkt ihn dort fuer spaetere CLI-Laeufe. Still
#   ist nur ein Zeitplan, der noch der Standard ist (value = default_value): `lifeagents config set schedule` schaltet ihn gezielt
#   scharf, `config reset` wieder still. Der Testeingang 'Test run' bleibt. rc 1 = Liste nicht lesbar (sonst feuerten die
#   Zeitgeber unbemerkt wieder).
_quiet_schedule_placeholders() {
  local scope="${1:-core}" envf sw out
  envf="$(lifeagents_env_file core)"
  sw="${SCHEDULE_QUIET_DEFAULTS:-}"
  [ -n "$sw" ] || sw="$(read_env_value "$envf" SCHEDULE_QUIET_DEFAULTS 2>/dev/null || true)"
  if [ "$scope" = core ] && [ -n "${SCHEDULE_QUIET_DEFAULTS:-}" ] && [ -d "$(dirname "$envf")" ] \
     && [ "$(read_env_value "$envf" SCHEDULE_QUIET_DEFAULTS 2>/dev/null || true)" != "$sw" ]; then
    env_upsert "$envf" SCHEDULE_QUIET_DEFAULTS "$sw"
  fi
  [ "$sw" = 1 ] || { printf '[]'; return 0; }
  out="$(pg_su_psql -tA -X -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -c \
    "SELECT COALESCE(jsonb_agg('__CFG_SCHEDULE_' || upper(key) || '__'), '[]'::jsonb) FROM core.config WHERE category = 'schedule' AND value IS NOT DISTINCT FROM default_value;" \
    2>/dev/null)" || return 1
  printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "$out"
}
