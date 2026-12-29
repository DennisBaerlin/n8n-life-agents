# quiet_schedule_cases.sh — Faelle QS*: eine Test-Installation (SCHEDULE_QUIET_DEFAULTS=1) spielt Zeitgeber mit Standard-Zeitplan
# abgeschaltet ein (lib/quiet_schedules.sh), damit keine Suite je nach Uhrzeit eine fremde Nachricht sieht. Ohne den Schalter
# bleibt jede Datei wie bisher.
# Eingebunden von cases.sh nach zweitlauf_cases.sh (nutzt dessen zl_deploy und Attrappen). Ersetzt ist zusaetzlich die Liste der
# stillen Platzhalter (pg_su_psql); echt sind Schalter, Merken in core.env und das Patchen.
# real-path-test: scripts/dev/bootstrap_test_stack.ps1 (spielt jeden Test-Verbund mit dem Schalter ein; zaehlt die stillen Zeitgeber nicht nach)
# shellcheck shell=bash disable=SC2030,SC2031,SC2034,SC2154

QS_WF='{"id":"wfT","name":"core.main_t","nodes":[
 {"id":"a","name":"quiet","type":"n8n-nodes-base.scheduleTrigger","parameters":{"rule":{"interval":[{"field":"cronExpression","expression":"__CFG_SCHEDULE_A__"}]}}},
 {"id":"b","name":"armed","type":"n8n-nodes-base.scheduleTrigger","parameters":{"rule":{"interval":[{"field":"cronExpression","expression":"__CFG_SCHEDULE_B__"}]}}},
 {"id":"c","name":"testrun","type":"n8n-nodes-base.executeWorkflowTrigger","parameters":{}},
 {"id":"d","name":"started","type":"n8n-nodes-base.n8nTrigger","parameters":{}}]}'
QS_MAP='{"__CFG_SCHEDULE_A__":"10 10 * * *","__CFG_SCHEDULE_B__":"* * * * *"}'
# qs_nodes -> je Knoten "name=aus|an" der gepatchten Datei, "keine Datei" wenn nichts eingespielt wurde.
qs_nodes() {
  [ -f "$ZL/out/wfT-core.main_t.json" ] || { printf 'keine Datei'; return 0; }
  "$ZL_REALJQ" -r '[.nodes[] | .name + "=" + (if .disabled then "aus" else "an" end)] | join(",")' "$ZL/out/wfT-core.main_t.json"
}
qs_deploy() { rm -f "$ZL/psql.log"; ZL_EXTRA="$QS_WF" ZL_SCHED_MAP="$QS_MAP" ZL_QUIET='["__CFG_SCHEDULE_A__"]' zl_deploy 1 >/dev/null; }

# Schalter fehlt = unveraendert: so laeuft jede echte Installation und jedes Update. Soll ist die Datei, wie sie ohne diese Mechanik
# entsteht (nur Zeitplaene eingesetzt, jq-Standardform), byte-genau; dazu keine DB-Abfrage und kein neuer Eintrag in core.env.
qs_deploy
qs_want="$(printf '%s' "$QS_WF" | sed 's/__CFG_SCHEDULE_A__/10 10 * * */; s/__CFG_SCHEDULE_B__/* * * * */' | "$ZL_REALJQ" .)"
eq QS.schalter-fehlt-datei-unveraendert "$qs_want" "$(cat "$ZL/out/wfT-core.main_t.json")"
eq QS.schalter-fehlt-keine-db-abfrage 'nein' "$([ -f "$ZL/psql.log" ] && echo ja || echo nein)"
eq QS.schalter-fehlt-core-env-unveraendert 'INGRESS_ID_KEY=test-fake-ingress-key' "$(grep -v '^$' "$ZL/dep/core.env")"

SCHEDULE_QUIET_DEFAULTS=1 qs_deploy
eq QS.schalter-nur-standard-zeitplan-aus 'quiet=aus,armed=an,testrun=an,started=an' "$(qs_nodes)"
eq QS.core-deploy-merkt-den-schalter 'SCHEDULE_QUIET_DEFAULTS=1' "$(grep '^SCHEDULE_QUIET_DEFAULTS=' "$ZL/dep/core.env" 2>/dev/null)"
# Frische Installation danach ohne Schalter: nichts vom vorigen Lauf darf haengen bleiben (sonst waeren die Faelle unten wertlos).
qs_deploy
eq QS.kein-uebertrag-in-den-naechsten-lauf 'quiet=an,armed=an,testrun=an,started=an' "$(qs_nodes)"

# Spaeterer CLI-Lauf (config set, Update): der Schalter steht nur noch in core.env.
ZL_ENV_LINE='SCHEDULE_QUIET_DEFAULTS=1' qs_deploy
eq QS.schalter-aus-core-env 'quiet=aus,armed=an,testrun=an,started=an' "$(qs_nodes)"

SCHEDULE_QUIET_DEFAULTS=1 ZL_QUIET_FAIL=1 qs_deploy
eq QS.liste-nicht-lesbar-nichts-eingespielt 'keine Datei' "$(qs_nodes)"

# Erinnerungs-Fenster im Ausdruck der Sende-Knoten ("ohne Ton" ausserhalb): die Stunden stehen mitten im Text, nicht als ganzer Wert.
# shellcheck disable=SC2016  # n8n-Ausdruck, keine Shell-Variable
QS_WIN='{"id":"wfT","name":"core.main_t","nodes":[{"id":"a","parameters":{"q":"={{ $now.hour < __CFG_GENERAL_REMINDERS_FROM__ || $now.hour >= __CFG_GENERAL_REMINDERS_UNTIL__ }}"}}]}'
qs_win() { ZL_EXTRA="$QS_WIN" ZL_SCHED_MAP="$1" zl_deploy 1 >/dev/null
  if [ -f "$ZL/out/wfT-core.main_t.json" ]; then "$ZL_REALJQ" -r '.nodes[0].parameters.q' "$ZL/out/wfT-core.main_t.json"; else printf 'nichts eingespielt'; fi; }
# shellcheck disable=SC2016  # n8n-Ausdruck, keine Shell-Variable
eq QS.fenster-stunden-im-ausdruck '={{ $now.hour < 9 || $now.hour >= 21 }}' "$(qs_win '{"__CFG_GENERAL_REMINDERS_FROM__":"9","__CFG_GENERAL_REMINDERS_UNTIL__":"21"}')"
eq QS.fenster-ohne-wert-bricht-ab 'nichts eingespielt' "$(qs_win '{"__CFG_GENERAL_REMINDERS_FROM__":"9"}')"

# Eine geaenderte Fenster-Stunde steckt in den Workflows aller Pakete -> alle neu einspielen; jede andere general-Einstellung nicht.
# shellcheck disable=SC2329  # die Ersatz-Funktionen ruft config_cli.sh
qs_cfg() ( # shellcheck source=/dev/null
  . "$ROOT/provisioning/lib/config_cli.sh"; _cfg_psql() { printf 'core\nfinance\n'; }; _cfg_redeploy_pkg() { printf '%s ' "$1"; }
  _cfg_apply_schedule "$1" "$2" )
eq QS.fenster-geaendert-alle-pakete 'core finance ' "$(qs_cfg general reminders_from)"
eq QS.andere-einstellung-nichts '' "$(qs_cfg general monitor_pause_days)"
