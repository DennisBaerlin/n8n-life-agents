# deploy_workflows.sh — getrackte Workflow-JSONs auf die Instanz bringen (paket-skopiert).
# Gesourct von provision.sh + der Runtime-CLI (`lifeagents package`). Definiert deploy_workflows [pkg].
#
# Scope: `deploy_workflows core` (Default) deployt die Core-Workflows = alle, die keinem
# Nicht-Core-Paket gehoeren (Orchestrator/monitor/guide + geteilte tool_/sub_-Infra + Harnesses).
# Test-Harnesses (*.test_harness) nur auf Test-Instanzen (TEST_HARNESS_SECRET gesetzt oder Harness-Credential live);
# eine Prod-/Dev-Instanz stagt sie nicht und entfernt vorhandene Live-Kopien (retire_stale).
# `deploy_workflows <pkg>` deployt nur die Workflows dieses Pakets (Wortgrenze-Prefix aus provides.agents,
# wie pkg_teardown — symmetrisch zum Uninstall). Jedes Paket haelt seine Workflows unter
# packages/<pkg>/workflows -> Scope ueber den Namen, nicht das Verzeichnis.
#
# Warum CLI-Import statt REST-POST: `n8n import:workflow` behaelt die ids aus dem JSON (ids = Import-Keys),
# REST-POST vergibt neue -> das dichte executeWorkflow-Referenznetz (Orchestrator->Agenten->Tools->Gate,
# errorWorkflow, load_context/load_config) bliebe zerrissen. CLI-Import = ids stabil.
#
# Credential-Remap per Namens-Aufloesung: inject_credentials setzt die Creds id-stabil (import:credentials-Upsert); hier wird
# jeder `__CRED_*__`-Platzhalter ueber die Platzhalter<->Name-Map (inject_credentials.sh) gegen die Live-Credential-Liste
# (GET, name+type) aufgeloest. Robust fuer Provision-Zeit und Standalone-CLI, kein Remap-File-Handoff.
#
# Kein Deploy-Restart: weil die Credential-id stabil ist (kein DELETE), referenziert ein laufender
# In-Memory-Trigger nie eine geloeschte id -> der Geister-Cron (#21770) kann strukturell nicht
# entstehen. Und ein geaenderter Ausloeser (z. B. ein neuer Zeitplan) laeuft nicht doppelt, weil jeder aktive
# Workflow mit eigenem Ausloeser vor dem Import per REST deaktiviert wird (_deactivate_live_triggers). (Der
# Paket-Uninstall-Restart in pkg_teardown.sh bleibt — echte Workflow-Loeschung = andere Ursache.)
#
# Nur Geaenderte: `import:workflow` vergibt jedem importierten Workflow eine neue versionId, setzt ihn unpublished
# und meldet einen Telegram-Trigger ab (deleteWebhook) — auch bei identischem Inhalt (n8n 2.44.4 import.service).
# Darum merkt sich der Server je Workflow einen Fingerabdruck (sha256 der fertig gepatchten Datei + Deploy-Kontext:
# n8n-Version, WEBHOOK_URL, sha256 des Bot-Tokens) und die versionId nach dem Einspielen (WF_DEPLOY_STATE_FILE).
# Eingespielt wird nur, was neu/geaendert ist, live fehlt oder live eine andere versionId traegt (am Server
# veraendert, DB zurueckgespielt); unveraendert + unpublished -> nur publish; unveraendert + published -> nichts.
# Ausnahme Telegram-Trigger: immer ab- und wieder anmelden (der Installer loescht den Bot-Webhook bei jedem Lauf).
# Ein Bot-/Adress-/Versionswechsel aendert den Kontext -> alles neu (Telegram registriert die Adresse neu).
# Jeder Zweifel (Live-Liste nicht abrufbar, LIFEAGENTS_DEPLOY_FULL=1) = alles einspielen.
#
# Zeitplaene: die Workflows tragen statt eines Cron-Ausdrucks den Platzhalter `__CFG_SCHEDULE_<KEY>__`
# (Build-ScheduleTrigger); der Wert kommt beim Einspielen aus core.config (category 'schedule') — ein per
# `lifeagents config set` geaenderter Zeitplan ueberlebt so jedes Update. Bleibt ein Platzhalter ohne Wert, bricht
# der Deploy mit Klartext ab (nie ein Platzhalter als Cron).
#
# Liest Globals: REPO_ROOT, N8N_URL, N8N_API_KEY, N8N_USER, N8N_ENV_FILE, N8N_DB_NAME, OWNER_CHAT_ID (optional),
#   SCHEDULE_QUIET_DEFAULTS (optional, quiet_schedules.sh),
#   WF_INDEX_FILE/WF_LIVE_FILE (optional: provision.sh liest Dateien und Live-Versionen einmal je Lauf statt je Scope).
# Nutzt (gesourcte Geschwister): _list_existing_creds/_cred_host_placeholder_names/_cred_pkg_placeholder_names
#   (inject_credentials.sh), wf_index_rows (seed_data.sh: Kennzahlen aller Workflow-Dateien aus einem jq-Lauf), _wf_publish_order (wf_publish_order.sh).

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"
# shellcheck source=quiet_schedules.sh
. "$(dirname "${BASH_SOURCE[0]}")/quiet_schedules.sh"
# shellcheck source=wf_publish_order.sh
. "$(dirname "${BASH_SOURCE[0]}")/wf_publish_order.sh"

# activate_inactive_workflows — nach dem Bundle-Loop (provision.sh): Workflows, die ein Deploy-Pass nicht veroeffentlichen
#   konnte, jetzt nachholen: in Aufruf-Reihenfolge (_wf_publish_order), dazu der Fixpunkt als Netz.
#   Non-fatal; was dann noch inaktiv ist (Telegram-Trigger ohne erreichbare Domain), holt das gefuehrte
#   Ende bzw. `lifeagents household pair-owner` nach — fehlt die Adresse ganz, `lifeagents reconfigure`.
activate_inactive_workflows() {
  local ids id n=0 progressed
  local -a pending next
  # Stillgelegtes, das sich noch nicht loeschen liess, bleibt aus: Ein alter Eingang zoege die Nachrichten wieder an sich.
  ids="$({ _wf_live_pages 'active=false' '.data[]?.id' || true; } | grep -vxFf <(jq -r '(.retired_workflows.list // [])[].id' "$REPO_ROOT"/packages/*/manifest.json 2>/dev/null) || true)"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086  # bewusstes Wort-Splitting: n8n-ids sind [A-Za-z0-9]
  mapfile -t pending < <(_wf_publish_order $ids)
  while [ "${#pending[@]}" -gt 0 ]; do
    next=(); progressed=0
    for id in "${pending[@]}"; do
      if n8n_set_published publish "$id" -fsS -o /dev/null 2>/dev/null; then
        n=$((n + 1)); progressed=1
      else next+=("$id"); fi
    done
    pending=("${next[@]}")
    [ "$progressed" -eq 1 ] || break
  done
  if [ "$n" -gt 0 ]; then ok "${n} Workflow(s) nachaktiviert (ihre Sub-Workflows sind jetzt vorhanden)."; fi
  if [ "${#pending[@]}" -gt 0 ]; then
    note "${#pending[@]} Workflow(s) weiterhin inaktiv: ${pending[*]} (Telegram-Trigger ohne erreichbare Internet-Adresse — das Pairing am Ende bzw. 'lifeagents household pair-owner' holt es nach; fehlt die Adresse ganz: 'lifeagents reconfigure')."
  fi
  return 0
}

# _resolve_owner_chat_id  — reale Owner-chat_id (DB nach dem Pairing, sonst OWNER_CHAT_ID-env, sonst '0').
_resolve_owner_chat_id() {
  local v
  v="$(_owner_chat_id_db)"
  [ -n "$v" ] || v="${OWNER_CHAT_ID:-}"
  printf '%s' "$v" | grep -qE '^[0-9]+$' || v='0'
  printf '%s' "$v"
}

# owner_tg_silent -> true|false fuer disable_notification: ausserhalb des Erinnerungs-Fensters kommt jede ungefragte Meldung ohne Ton
#   (docs/reference/ui.md Regel 23). Quelle core.fn_in_reminder_window; antwortet die DB nicht (Ausfall, mitten im Rueckweg), zaehlt
#   die Uhr des Haushalts mit dem Standard-Fenster 10-20, damit ein Ausfall am Tag hoerbar bleibt. Immer rc 0.
owner_tg_silent() {
  local in='' tz h
  if declare -F pg_su_psql >/dev/null; then
    in="$(pg_su_psql -X -tA -d "${N8N_DB_NAME:-}" -c 'SELECT core.fn_in_reminder_window();' 2>/dev/null </dev/null || true)"
  fi
  case "$in" in t) printf false; return 0 ;; f) printf true; return 0 ;; esac
  tz="$(read_env_value "$(lifeagents_env_file core)" HOUSEHOLD_TIMEZONE 2>/dev/null || true)"
  h="$(TZ="${tz:-Europe/Berlin}" date +%H)"
  if [ "$((10#$h))" -ge 10 ] && [ "$((10#$h))" -lt 20 ]; then printf false; else printf true; fi
  return 0
}

# _ingress_id_map <workflow.json> <key> -> JSON-Objekt {Repo-id: Instanz-id} fuer id + webhookId jedes telegramTrigger.
_ingress_id_map() {
  local f="$1" key="$2" v
  jq -r '.nodes[]? | select(.type == "n8n-nodes-base.telegramTrigger") | .id, (.webhookId // empty)' "$f" \
    | while IFS= read -r v; do
        [ -n "$v" ] && printf '%s\t%s\n' "$v" "$(_ingress_uuid "$key" "$v")"
      done \
    | jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add // {}'
}

# _WF_OWN_TRIGGER_JQ — jq-Funktion `own_trigger`: hat der Workflow einen EIGENEN Ausloeser, den n8n beim Aktivieren
#   im laufenden Prozess registriert (Cron/Webhook/Telegram/Error-Trigger)? executeWorkflowTrigger zaehlt nicht
#   (reiner Sub-Workflow-Eingang). Geteilt von _retire_workflow_entries (Neustart noetig?) und _deactivate_live_triggers.
_WF_OWN_TRIGGER_JQ='def own_trigger: [.nodes[]?.type | select((test("Trigger$") and (. != "n8n-nodes-base.executeWorkflowTrigger")) or . == "n8n-nodes-base.webhook")] | length > 0;'

# _schedule_placeholder_map — {"__CFG_SCHEDULE_<KEY>__": "<cron>", …} aus core.config (category 'schedule'; die DB
#   nimmt dort nur gueltige Crons an, trg_config_check_value_type). Leer bei DB-Fehler -> der Rest-Platzhalter-Check
#   in deploy_workflows bricht dann mit Klartext ab.
_schedule_placeholder_map() {
  [ -n "${N8N_DB_NAME:-}" ] || return 0
  pg_su_psql -tA -X -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -c \
    "SELECT COALESCE(jsonb_object_agg('__CFG_' || upper(category || '_' || key) || '__', value), '{}'::jsonb) FROM core.config WHERE category = 'schedule' OR (category = 'general' AND key IN ('reminders_from', 'reminders_until'));" \
    2>/dev/null | head -n1 || true
}

# _hitl_chat_approval <scope> — "true"/"false" fuer den Platzhalter __HITL_CHAT_APPROVAL__ (Telegram-Node chatApproval
#   in New-TelegramSendAndWaitNode): true = Bestaetigungs-Knoepfe antworten im Chat (callback_data, kein Browser). Nur,
#   wenn der Server seinen eigenen /webhook-waiting-telegram ueber die n8n-WEBHOOK_URL erreicht (hitl_chat_reachable,
#   pinnt bei Bedarf /etc/hosts) — sonst verschluckte n8n jeden Tipp still. Sonst false = Link-Knoepfe ueber
#   /webhook-waiting/* (kein Update verschlechtert eine laufende Installation). Entschieden wird nur beim
#   Core-Deploy (Installation/update/reconfigure) und in core.env HITL_CHAT_APPROVAL festgehalten; Paket-Deploys
#   (package install, config set schedule) uebernehmen diesen Wert -> alle Workflows im selben Modus, doctor liest ihn.
#   LIFEAGENTS_HITL_CHAT_APPROVAL=true|false erzwingt den Wert (nur Test-Substrat, bootstrap_test_stack -HitlChatApproval;
#   dort gibt es keinen /etc/hosts-Pin, darum raeumt dieser Zweig bewusst nichts auf).
_hitl_chat_approval() {
  local scope="${1:-core}" envf; envf="$(lifeagents_env_file core)"
  if [ -z "${_HITL_CHAT_APPROVAL_VAL:-}" ] && [ "$scope" != core ] && [ -z "${LIFEAGENTS_HITL_CHAT_APPROVAL:-}" ]; then
    case "$(hitl_chat_state)" in true|false) _HITL_CHAT_APPROVAL_VAL="$(hitl_chat_state)" ;; esac
  fi
  if [ -z "${_HITL_CHAT_APPROVAL_VAL:-}" ]; then
    case "${LIFEAGENTS_HITL_CHAT_APPROVAL:-}" in
      true|false) _HITL_CHAT_APPROVAL_VAL="$LIFEAGENTS_HITL_CHAT_APPROVAL" ;;
      *)
        local wh; wh="$(read_env_value "$N8N_ENV_FILE" WEBHOOK_URL 2>/dev/null || true)"
        [ -n "${TRUSTED_PROXIES:-}" ] || TRUSTED_PROXIES="$(read_env_value "$(lifeagents_env_file core)" TRUSTED_PROXIES 2>/dev/null || true)"
        _HITL_CHAT_APPROVAL_VAL=false
        if [ -n "$wh" ] && [ "$wh" != "https://example.com/" ]; then   # example.com = Dev-Platzhalter (provision.sh)
          if hitl_chat_reachable "$wh"; then _HITL_CHAT_APPROVAL_VAL=true
          else
            warn "Bestätigen im Chat bleibt AUS: ${wh%/}${HITL_ROUTE_SUFFIX} erreicht n8n nicht. Ergänze im Reverse Proxy die Weiterleitung von ${HITL_ROUTE_SUFFIX} (wie /webhook-waiting/*) und führe danach 'lifeagents update' erneut aus. Bis dahin öffnen die Bestätigungs-Knöpfe eine Webseite."
          fi
        else
          hosts_pin_prune ''   # keine echte Domain (mehr) -> ein Pin einer frueheren Adresse ist nur noch Drift
        fi ;;
    esac
    [ "$_HITL_CHAT_APPROVAL_VAL" = true ] && log "Bestätigen im Chat: an (Knöpfe antworten über Telegram)."
    # Festhalten nur beim Core-Deploy (er spielt das HITL-Gate ein); ein Paket-Deploy ohne Eintrag probt nur fuer sich.
    if [ "$scope" = core ] && [ -d "$(dirname "$envf")" ] && [ "$(hitl_chat_state)" != "$_HITL_CHAT_APPROVAL_VAL" ]; then
      env_upsert "$envf" HITL_CHAT_APPROVAL "$_HITL_CHAT_APPROVAL_VAL"
    fi
  fi
  printf '%s' "$_HITL_CHAT_APPROVAL_VAL"
}

# _deactivate_live_triggers <id…> — vor dem Import: jeden Workflow des Deploy-Sets, der live aktiv ist und einen
#   eigenen Ausloeser hat, per REST deaktivieren. Warum: `n8n import:workflow` laeuft in einem eigenen Prozess und
#   meldet den im laufenden n8n registrierten Ausloeser nicht ab; das Aktivieren danach registriert den neuen
#   zusaetzlich -> ein geaenderter Zeitplan liefe bis zum naechsten n8n-Neustart doppelt (alt + neu; n8n-Quellen
#   import.service/workflow.service.activateWorkflow/scheduled-task-manager). Das REST-Deaktivieren laeuft im
#   n8n-Prozess und meldet den Ausloeser dort ab. Telegram-Trigger: Deaktivieren loescht den Webhook, das Aktivieren
#   danach setzt ihn neu; Nachrichten dazwischen haelt Telegram vor (setWebhook ohne drop_pending_updates).
#   Ergebnis: _DEPLOY_DEACTIVATED (ids, fuer die Wieder-Aktivierung bei Import-Fehler) + _DEPLOY_DEACT_FAILED
#   (Anzahl; > 0 -> deploy_workflows startet n8n am Ende einmal neu = der immer korrekte Weg).
_deactivate_live_triggers() {
  _DEPLOY_DEACTIVATED=(); _DEPLOY_DEACT_FAILED=0
  local live id w want
  if ! live="$(_wf_live_pages 'active=true' "${_WF_OWN_TRIGGER_JQ} (.data // [])[] | select(own_trigger) | .id")"; then
    warn "Aktive Workflows nicht abrufbar -> alte Ausloeser werden erst mit einem n8n-Neustart abgemeldet (folgt am Ende)."
    _DEPLOY_DEACT_FAILED=1
    return 0
  fi
  for id in $live; do
    want=0
    for w in "$@"; do if [ "$w" = "$id" ]; then want=1; break; fi; done
    [ "$want" -eq 1 ] || continue
    if n8n_set_published unpublish "$id" -fsS -o /dev/null 2>/dev/null; then
      _DEPLOY_DEACTIVATED+=("$id")
    else
      _DEPLOY_DEACT_FAILED=$((_DEPLOY_DEACT_FAILED + 1))
      warn "Workflow $id liess sich nicht deaktivieren -> n8n wird am Ende einmal neu gestartet (sonst liefe sein alter Ausloeser weiter)."
    fi
  done
  return 0
}

# --- Nur Geaenderte (s. Kopf) ---------------------------------------------------------------------------------------
# Zustand: je Workflow eine Zeile <id>\t<fingerprint>\t<versionId>; neben dem upgrade_guard-Marker (/var/lib/lifeagents).
# Eine fehlende/kaputte Datei heisst nur "alles einspielen" (sicher).
WF_DEPLOY_STATE_FILE="${WF_DEPLOY_STATE_FILE:-/var/lib/lifeagents/workflow_deploy.state}"

# _wf_n8n_version — die n8n-Version des Fingerabdrucks, fuer jeden Einstieg dieselbe (Installer, `lifeagents update`,
#   CLI-Befehle): das Image des laufenden n8n-Containers (compose.yml haelt die eine Adresse; der Pin N8N_VERSION setzt
#   nur provision.sh, ein CLI-Lauf im master kennt ihn nicht und rechnete mit leerer Version -> jeder CLI-Lauf spielte alle
#   Workflows neu ein). Zuletzt der Pin; kein CLI-Start.
_wf_n8n_version() {
  local ver='' img
  img="$(rt_container_image "${LA_N8N_CONTAINER:-${LA_PROJECT}-n8n}" || true)"; img="${img%%@*}"
  case "$img" in *:*) ver="${img##*:}" ;; esac
  [ -n "$ver" ] || ver="${N8N_VERSION:-}"
  printf '%s' "$ver"
}

# _wf_deploy_context — der Teil des Fingerabdrucks, der nicht in der Datei steht, aber eine Neu-Registrierung
#   braucht: n8n-Version (_wf_n8n_version), WEBHOOK_URL, sha256 des Bot-Tokens (owner_tg_token = die eine Token-Quelle).
_wf_deploy_context() {
  local ver wh
  ver="$(_wf_n8n_version)"
  wh="$(read_env_value "$N8N_ENV_FILE" WEBHOOK_URL 2>/dev/null || true)"
  printf 'n8n=%s|webhook=%s|bot=%s' "$ver" "$wh" "$(owner_tg_token | sha256sum | cut -c1-64)"
}

# _wf_live_versions — alle Live-Workflows als <id>|<versionId>|<activeVersionId> (leer = nicht published). '|' statt
#   Tab: read faltet aufeinanderfolgende Tabs (IFS-Whitespace) -> ein leeres Mittelfeld verschoebe die Spalten.
_wf_live_versions() {
  _wf_live_pages 'excludePinnedData=true' '.data[] | [.id, (.versionId // ""), (.activeVersionId // "")] | join("|")'
}

# _wf_state_commit <tsv-datei> — die Zeilen der Datei (<id>\t<fp>\t<versionId>) in den Zustand uebernehmen: direkt vor
#   dem Schreiben neu lesen, nur diese ids ersetzen (andere Scopes bleiben), atomar per mktemp + mv. Nie fatal.
_wf_state_commit() {
  local upd="$1" dir tmp
  [ -s "$upd" ] || return 0
  dir="$(dirname "$WF_DEPLOY_STATE_FILE")"
  if ! { mkdir -p "$dir" && chmod 0700 "$dir"; } 2>/dev/null; then
    warn "Deploy-Zustand nicht schreibbar ($dir) -> naechstes Update spielt alles ein."; return 0
  fi
  tmp="$(mktemp "$dir/.workflow_deploy.XXXXXX" 2>/dev/null)" || { warn "Deploy-Zustand nicht schreibbar ($dir)."; return 0; }
  if { if [ -r "$WF_DEPLOY_STATE_FILE" ]; then awk -F'\t' 'NR==FNR {skip[$1]=1; next} NF==3 && !($1 in skip)' "$upd" "$WF_DEPLOY_STATE_FILE"; fi
       cat "$upd"; } > "$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$WF_DEPLOY_STATE_FILE"; then
    return 0
  fi
  rm -f "$tmp"; warn "Deploy-Zustand nicht geschrieben -> naechstes Update spielt die betroffenen Workflows erneut ein."
  return 0
}

# _reactivate_ids <id…> — best effort (Import gescheitert): die eben deaktivierten Workflows mit ihrem alten Stand
#   wieder einschalten, damit ein abgebrochener Deploy keine Zeitplaene/den Bot stilllegt.
_reactivate_ids() {
  local id
  for id in "$@"; do
    n8n_set_published publish "$id" -fsS -o /dev/null 2>/dev/null || warn "Workflow $id bleibt inaktiv — 'lifeagents update' holt es nach."
  done
}

# _wf_pkg_agents <pkg>  -> provides.agents als CSV aus dem Manifest plus der Paketname selbst als
#   Praefix-Kandidat: Tool- und Cron-Workflows eines Pakets tragen den Scope agent.<pkg>.*, nicht den Agent-Namen agent.<pkg>_advisor — ohne den
#   Kandidaten fielen sie in den Core-Sweep (falscher Credential-Remap-Scope) bzw. blieben beim
#   Uninstall als Waisen (Paritaet zur build-seitigen Get-WorkflowHomeMap-Regel — segment-genau via
#   _wf_name_matches inkl. '_'-Suffix).
_wf_pkg_agents() {
  local mf; mf="$REPO_ROOT/packages/$1/manifest.json"
  [ -r "$mf" ] || return 0
  jq -r --arg pkg "$1" '([$pkg] + [(.provides.agents // [])[] | if type=="object" then .name else . end]) | unique | join(",")' "$mf" 2>/dev/null || true
}

# _wf_name_matches <name> <agents_csv>  -> 0 wenn name == 'agent.<a>' oder startswith 'agent.<a>.'
#   oder startswith 'agent.<a>_' (segment-genaue Wortgrenzen — Paritaet zur build-seitigen
#   Get-WorkflowHomeDir-Regel: ein Paket beansprucht agent.<pkg> exakt, mit '.'- und '_'-Suffix).
_wf_name_matches() {
  local name="$1" csv="$2" a oldifs="$IFS"
  IFS=','
  # shellcheck disable=SC2086  # bewusstes Wort-Splitting (Agent-Namen [a-z0-9_], kein Globbing)
  for a in $csv; do
    [ -n "$a" ] || continue
    if [ "$name" = "agent.$a" ] || [ "${name#agent."$a".}" != "$name" ] || [ "${name#agent."$a"_}" != "$name" ]; then IFS="$oldifs"; return 0; fi
  done
  IFS="$oldifs"; return 1
}

# _wf_noncore_agents  -> CSV aller provides.agents + Paketnamen der Nicht-Core-Pakete (zum Aussondern
#   beim Core-Deploy; symmetrisch zu _wf_pkg_agents — sonst zoege der Core-Sweep agent.<pkg>.*-Workflows).
_wf_noncore_agents() {
  local mf pkg out=""
  for mf in "$REPO_ROOT"/packages/*/manifest.json; do
    [ -r "$mf" ] || continue
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)" || continue
    [ -n "$pkg" ] && [ "$pkg" != core ] || continue
    out="${out:+$out,}$(_wf_pkg_agents "$pkg")"
  done
  printf '%s' "$out"
}

# _build_cred_remap <scope>  -> jq-Objekt {placeholder: live-id} per Namens-Aufloesung gegen die Live-Cred-Liste.
#   scope='core' -> nur Host-Platzhalter; scope='<pkg>' -> Host + die 2 Paket-Platzhalter. Unreferenzierte
#   Platzhalter schaden nicht (jq-walk ersetzt nur vorhandene). Fehlt eine Cred live -> Platzhalter bleibt
#   (dangling Ref; warn). _EXISTING_CREDS_JSON wurde vom Aufrufer via _list_existing_creds geladen.
_build_cred_remap() {
  local scope="$1" ph name typ id obj='{}'
  # Prozess-Substitution (keine Pipe) -> die while-Schleife laeuft in dieser Shell, obj bleibt erhalten.
  while IFS=$'\t' read -r ph name typ; do
    [ -n "$ph" ] || continue
    id="$(printf '%s' "$_EXISTING_CREDS_JSON" | jq -r --arg n "$name" --arg t "$typ" 'map(select(.name==$n and .type==$t)) | (.[0].id // empty)' 2>/dev/null)"
    [ -n "$id" ] && obj="$(jq -cn --argjson o "$obj" --arg p "$ph" --arg i "$id" '$o + {($p): $i}')"
  done < <(_cred_host_placeholder_names; [ "$scope" != core ] && _cred_pkg_placeholder_names "$scope")
  printf '%s' "$obj"
}

# retire_workflows <scope> [staging-ids...]  — stillgelegte Workflows des Scopes von der Instanz entfernen.
#   Quelle: der Manifest-Block `retired_workflows.list: [{id, name, since}]` des besitzenden Pakets (explizite
#   Tombstones, dpkg-`rm_conffile`-Analogon — kein mengen-basiertes Prune: n8n-Workflows tragen kein
#   Ownership-Label, ein Prune ueber Namens-Praefixe waere heuristisch).
#   Je Eintrag: GET /workflows/{id} -> 404 = schon weg (ok); Name != Tombstone-Name -> warn + nicht loeschen
#   (fremde/neu vergebene id); eine id aus dem aktuellen Deploy-Set wird nie geloescht. Laeuft nach dem
#   Import: der Import ersetzt jeden Aufrufer id-erhaltend in place, danach verweist kein getrackter
#   Workflow mehr auf eine retired id (contract_lint) -> das Loeschen kann keinen laufenden Pfad brechen.
#   Hatte ein geloeschter Workflow einen eigenen aktiven Ausloeser (Cron/Webhook/Telegram/Error-Trigger),
#   setzt es _RETIRE_NEEDS_RESTART — retire_stale startet n8n danach einmal neu (single-main raeumt In-Memory-
#   Trigger nur per Neustart, #21770 — Muster pkg_teardown). Non-fatal: Fehler werden nur gewarnt, nie per `die` abgebrochen.
retire_workflows() {
  local scope="$1"; shift
  local mf="$REPO_ROOT/packages/$scope/manifest.json"
  [ -r "$mf" ] || return 0
  local entries; entries="$(jq -r '(.retired_workflows.list // [])[] | [.id, .name] | @tsv' "$mf" 2>/dev/null || true)"
  _retire_workflow_entries "$scope" retired_workflows "$entries" "$@"
}

# _retire_workflow_entries <scope> <label> <entries-tsv: id<TAB>name je Zeile> [staging-ids...]  — die eine Loesch-Schleife mit den
#   Schutzregeln von retire_workflows, auch fuer die Test-Harnesses, die eine Prod-Instanz nicht deployt (retire_stale).
_retire_workflow_entries() {
  local scope="$1" label="$2" entries="$3"; shift 3
  [ -n "$entries" ] || return 0
  local id name wf live_name had_trigger n_del=0 need_restart=0 s skip note='' drain=0
  [ "$scope $label" != 'core retired_workflows' ] || drain=1
  if [ "$label" = retired_workflows ] && jq -e '.runtime == "kern"' "$REPO_ROOT/packages/$scope/manifest.json" >/dev/null 2>&1; then note="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}/kern-takeover.$scope"; fi
  while IFS=$'\t' read -r id name; do
    [ -n "$id" ] || continue
    skip=0
    for s in "$@"; do [ "$s" = "$id" ] && skip=1; done
    if [ "$skip" -eq 1 ]; then warn "$label: $id ($name) ist Teil des aktuellen Deploys -> nicht geloescht (Manifest pruefen)."; continue; fi
    wf="$(n8n_api_curl "$N8N_API_KEY" "$N8N_URL/api/v1/workflows/$id" -sS -w '\n%{http_code}' 2>/dev/null || true)"
    case "$(printf '%s' "$wf" | tail -n1)" in
      404) continue ;;                       # schon weg (frische Instanz / frueherer Lauf)
      200) ;;
      *) warn "$label: GET $id fehlgeschlagen -> uebersprungen (naechster Lauf holt es nach)."; continue ;;
    esac
    wf="$(printf '%s' "$wf" | sed '$d')"
    live_name="$(printf '%s' "$wf" | jq -r '.name // empty' 2>/dev/null)" || live_name=""
    if [ "$live_name" != "$name" ]; then
      warn "$label: $id heisst live '$live_name' statt '$name' -> NICHT geloescht."
      continue
    fi
    had_trigger="$(printf '%s' "$wf" | jq -r "${_WF_OWN_TRIGGER_JQ} (.active // false) and own_trigger" 2>/dev/null || echo false)"
    # Vermerk fuer _kern_takeover (install_kern.sh), vor dem Loeschen: Nach einem Abbruch dazwischen saehe sonst niemand mehr, dass hier etwas in n8n lag.
    if [ -n "$note" ] && ! { mkdir -p "${note%/*}" && : > "$note"; } 2>/dev/null; then warn "Der Umzug von $name hat noch nicht geklappt, es bleibt vorerst in n8n: $note ist nicht schreibbar. Freien Speicherplatz und Rechte von ${note%/*} pruefen, dann 'lifeagents update' erneut starten."; continue; fi
    # Holt der Dienst kern die Nachrichten ab, bricht das Loeschen sonst Antworten ab, an denen der alte Eingang noch arbeitet.
    if [ "$drain" -eq 1 ] && kern_ingress_on; then _kern_drain; fi; drain=0
    if n8n_delete_workflow "$id"; then
      n_del=$((n_del + 1))
      [ "$had_trigger" = "true" ] && need_restart=1
      ok "Workflow entfernt ($label): $name ($id)."
    else
      warn "$label: DELETE $id ($name) fehlgeschlagen -> naechster Lauf versucht es erneut."
    fi
  done <<< "$entries"
  [ "$need_restart" -eq 1 ] && _RETIRE_NEEDS_RESTART=1   # Neustart macht retire_stale einmal am Ende
  [ "$n_del" -eq 0 ] || log "Scope '$scope': $n_del Workflow(s) entfernt ($label)."
  return 0
}

# retire_credentials <scope>  — stillgelegte n8n-Credentials des Scopes entfernen (Manifest-Block
#   `retired_credentials.list[{name, type, env_keys[], since}]`, docs/package-contract.md §2 — Geschwister von
#   retired_workflows, dpkg-rm_conffile-Analog). Laeuft nach retire_workflows (die stillgelegten Workflows
#   referenzierten diese Credentials). Geloescht wird nur bei gleichem Name und Typ (eine gleichnamige fremde
#   Credential bleibt, warn); nicht vorhanden/404 = schon weg. Danach verschwinden genau die gelisteten env_keys
#   aus /etc/lifeagents/<scope>.env (kein Secret als Leiche, z. B. ein Service-Account-PEM). Nie abbrechend:
#   jeder Fehler = warn, der naechste Deploy versucht es erneut (idempotent).
retire_credentials() {
  local scope="$1"
  local mf="$REPO_ROOT/packages/$scope/manifest.json"
  [ -r "$mf" ] || return 0
  local entries; entries="$(jq -r '(.retired_credentials.list // [])[] | [.name, .type, ((.env_keys // []) | join(" "))] | @tsv' "$mf" 2>/dev/null || true)"
  [ -n "$entries" ] || return 0
  local creds envf name type keys cid cname ctype k n_del=0
  if ! creds="$(n8n_list_credentials)"; then
    warn "retired_credentials: GET /credentials fehlgeschlagen -> uebersprungen (naechster Lauf holt es nach)."
    return 0
  fi
  envf="$(lifeagents_env_file "$scope")"
  while IFS=$'\t' read -r name type keys; do
    [ -n "$name" ] || continue
    while IFS=$'\t' read -r cid cname ctype; do
      [ -n "$cid" ] && [ "$cname" = "$name" ] || continue
      if [ "$ctype" != "$type" ]; then
        warn "retired_credentials: '$name' ($cid) hat Typ '$ctype' statt '$type' -> NICHT geloescht."
        continue
      fi
      if n8n_delete_credential "$cid"; then
        n_del=$((n_del + 1)); ok "Stillgelegte Credential entfernt: $name ($cid)."
      else
        warn "retired_credentials: DELETE $cid ($name) fehlgeschlagen -> naechster Lauf versucht es erneut."
      fi
    done <<< "$creds"
    for k in $keys; do
      if env_has_key "$envf" "$k"; then env_remove_key "$envf" "$k"; log "Stillgelegter Schluessel $k aus $(basename "$envf") entfernt."; fi
    done
  done <<< "$entries"
  [ "$n_del" -eq 0 ] || log "Scope '$scope': $n_del stillgelegte Credential(s) entfernt."
  return 0
}

# retire_stale <scope> [staging-ids...]  — ein Einstieg fuer die Stilllegung: Workflows, dann Credentials, dann
#   hoechstens ein n8n-Neustart zuletzt. Der Neustart darf nicht zwischen den Schritten liegen: /healthz meldet
#   gesund, bevor die REST-API antwortet (GET /credentials scheiterte direkt nach dem Neustart).
#   Auch der Deploy-Fall "ein laufender Ausloeser liess sich vor dem Import nicht abmelden" (_DEPLOY_DEACT_FAILED,
#   _deactivate_live_triggers) laeuft ueber diesen einen Neustart-Weg.
#   Test-Harnesses, die deploy_workflows auf einer Prod-Instanz herausgefiltert hat (_DEPLOY_HARNESS_RETIRE), raeumt
#   derselbe Schritt mit denselben Schutzregeln ab.
retire_stale() {
  _RETIRE_NEEDS_RESTART=0
  if [ "${_DEPLOY_DEACT_FAILED:-0}" -gt 0 ]; then _RETIRE_NEEDS_RESTART=1; fi
  retire_workflows "$@"
  _retire_workflow_entries "$1" test_harness "${_DEPLOY_HARNESS_RETIRE:-}" "${@:2}"
  retire_credentials "$1"
  if [ "$_RETIRE_NEEDS_RESTART" -eq 1 ]; then
    log "Alte In-Memory-Ausloeser (entfernter Workflow oder nicht abgemeldeter Zeitplan) -> n8n einmal neu starten (#21770) ..."
    enable_start_unit n8n 0
    if wait_n8n_health; then ok "n8n neu gestartet."; else warn "n8n /healthz antwortet noch nicht — doctor.sh prueft erneut."; fi
  fi
  return 0
}

# _wf_private <modus> <arbeitsordner> <pfad…> — root:n8n mit <modus>; scheitert es, Arbeitsordner (geheime Eingangs-ids) weg und Abbruch.
_wf_private() { local m="$1" c="$2"; shift 2; if ! { chown "root:${N8N_USER:-n8n}" "$@" && chmod "$m" "$@"; }; then rm -rf -- "$c"; die "Rechte von $1 ließen sich nicht setzen (root:n8n $m)."; fi; }

# deploy_workflows [scope]  — scope='core' (Default) | '<pkg>'. Deployt die Workflows des Scopes.
deploy_workflows() {
  local scope="${1:-core}"
  _DEPLOY_DEACTIVATED=(); _DEPLOY_DEACT_FAILED=0; _DEPLOY_HARNESS_RETIRE=''   # kein Rest eines frueheren Aufrufs (retire_stale liest es)
  [ -n "${N8N_API_KEY:-}" ] || die "N8N_API_KEY nicht gesetzt (Owner-Bootstrap)."
  require_cmd jq; require_cmd curl; require_su_tools
  local n8n_bin; n8n_bin="$(n8n_bin_path)"
  [ -n "$n8n_bin" ] || die "n8n-Binary nicht im PATH (install_n8n muss vorher laufen)."

  # Scope-Praedikat aufbauen: package -> dessen agents; core -> alles, was keinem Nicht-Core-Paket gehoert.
  local incl_agents="" excl_agents=""
  if [ "$scope" = core ]; then excl_agents="$(_wf_noncore_agents)"
  else
    incl_agents="$(_wf_pkg_agents "$scope")"
    # Agent-loses Paket: nichts zu deployen -> sauberer No-op. So konvergiert pkg_install_one Stage 6 -> 7
    # (active) auch fuer ein Paket ohne provides.agents.
    if [ -z "$incl_agents" ]; then
      log "Paket '$scope': keine provides.agents -> Workflow-Deploy uebersprungen."
      retire_stale "$scope"
      return 0
    fi
  fi

  # Kennzahlen aller Workflow-Dateien (packages/*/workflows) aus einem jq-Lauf (wf_index_rows, seed_data.sh).
  compgen -G "$REPO_ROOT/packages/*/workflows" >/dev/null || die "Keine Workflow-Verzeichnisse."
  local index; index="$(wf_index_rows)" || die "Workflow-Dateien im Release-Baum nicht lesbar (jq) — Baum beschädigt?"

  # Live-Cred-Liste laden + Remap (Namens-Aufloesung) bauen. _list_existing_creds ist fail-closed (rc1 bei
  # GET-Fehlschlag); deploy bleibt bewusst mild (leere Liste -> Remap ggf. unvollstaendig -> unaufgeloeste
  # Platzhalter werden nur gewarnt, kein Abbruch — anders als inject, das abbricht, weil es sonst blind IDs
  # generieren wuerde).
  local creds_ok=1
  _EXISTING_CREDS_JSON="$(_list_existing_creds)" || { warn "GET /credentials fehlgeschlagen -> Remap ggf. unvollstaendig."; _EXISTING_CREDS_JSON='[]'; creds_ok=0; }
  local remap_json; remap_json="$(_build_cred_remap "$scope")"
  # Test-Harnesses (*.test_harness) nur auf Test-Instanzen: Marker = TEST_HARNESS_SECRET gesetzt (Substrat-Erstlauf)
  # oder die installer-eigene Harness-Credential ('lifeagents test harness auth', inject_credentials.sh; bewusst
  # nicht n8ns Standardname) existiert live (Folge-Deploys ohne das Secret in der Env, z. B. lifeagents update auf
  # dem Substrat). Sonst (Prod/Dev-Instanz) werden sie nicht gestaged und eine Live-Kopie per retire_stale entfernt —
  # aber nur bei erfolgreich geladener Credential-Liste (fail-safe: bei GET-Fehler bleibt alles unveraendert).
  local keep_harness=1
  if [ -z "${TEST_HARNESS_SECRET:-}" ] && [ "$creds_ok" -eq 1 ] \
     && ! printf '%s' "$_EXISTING_CREDS_JSON" | jq -e 'any(.[]; .name == "lifeagents test harness auth" and .type == "httpHeaderAuth")' >/dev/null 2>&1; then
    keep_harness=0
  fi
  [ -n "$remap_json" ] || remap_json='{}'
  # Platzhalter optionaler Paket-Zugaenge (Manifest required:false, nur Knoten ohne Zugangspflicht wie HTTP-Abruf) ohne Schluessel fallen aus
  # dem Knoten, sonst lehnt n8n das Veroeffentlichen ab ("Credential … no longer exists"); nur bei gelesener Zugangsliste, Pflicht bleibt.
  local opt_creds='[]'; [ "$creds_ok" -eq 0 ] || opt_creds="$(jq -c '[(.credentials // {}) | to_entries[] | select(.key != "_comment" and .value.required == false) | .value.placeholder]' "$REPO_ROOT/packages/$scope/manifest.json" 2>/dev/null || printf '[]')"

  local owner_chat; owner_chat="$(_resolve_owner_chat_id)"
  if [ "$owner_chat" = "0" ]; then
    note "Owner-chat_id noch unbekannt -> Platzhalter '0' (das Pairing am Ende der Installation bzw. 'lifeagents household pair-owner' setzt sie)."
  fi

  local cfg_map; cfg_map="$(_schedule_placeholder_map)"
  printf '%s' "$cfg_map" | jq -e 'type == "object"' >/dev/null 2>&1 || cfg_map='{}'
  # Fenster-Stunden stehen mitten im Ausdruck der Sende-Knoten (Resolve-MessageMark) -> sed; ohne Wert bricht der Rest-Check unten ab
  local win_sed; win_sed="$(jq -r 'to_entries[] | select(.key | startswith("__CFG_GENERAL_")) | "s/\(.key)/\(.value | tonumber)/g;"' <<<"$cfg_map" 2>/dev/null | tr -d '\n' || true)"
  local quiet; quiet="$(_quiet_schedule_placeholders "$scope")" \
    || die "SCHEDULE_QUIET_DEFAULTS=1: die stillen Zeitpläne sind aus core.config nicht lesbar — nichts eingespielt."
  # Geheime Telegram-Eingangs-ids je Instanz: secret_token <workflowId>_<nodeId> und Route <webhookId>/webhook stehen im Repo ->
  # id + webhookId jedes telegramTrigger aus INGRESS_ID_KEY (core.env, bootstrap_owner._ensure_ingress_id_key). Ohne Schluessel:
  # Abbruch beim ersten Trigger-Workflow, nie ein Rueckfall auf die oeffentlichen ids.
  local ingress_key; ingress_key="$(read_env_value "${N8N_OWNER_ENV_FILE:-/etc/lifeagents/core.env}" INGRESS_ID_KEY || true)"
  local app_path; app_path="$(_app_path)"

  # Der Ordner traegt die geheimen Eingangs-ids: root:n8n 0750/0640 (n8n liest als n8n, im Verbund uid 1000), sonst niemand.
  local staging; staging="$(mktemp -d "$(n8n_input_dir)/n8n_wf_deploy.XXXXXX")"; _wf_private 0750 "$staging" "$staging"
  log "Workflows patchen (Scope '$scope': Credential-Remap + Zeitplaene + Owner-chat_id) -> $staging ..."
  local f base name wid tg app count=0 ing_maps='{}' files=()
  local -A id_of=() tg_of=()
  while IFS=$'\x1f' read -r f name wid tg app _; do
    [ -n "$f" ] || continue
    base="${f##*/}"
    # Scope-Filter ueber den Namen.
    if [ "$scope" = core ]; then
      [ -n "$excl_agents" ] && _wf_name_matches "$name" "$excl_agents" && continue   # gehoert einem Paket
    else
      _wf_name_matches "$name" "$incl_agents" || continue                            # nur dieses Paket
    fi
    # Test-Harness auf einer Prod-Instanz: nicht stagen, (id, name) aus dem Baum zum Entfernen vormerken.
    if [ "$keep_harness" -eq 0 ]; then
      case "$name" in
        *.test_harness)
          _DEPLOY_HARNESS_RETIRE+="${wid}"$'\t'"${name}"$'\n'
          continue ;;
      esac
    fi
    if [ "$tg" = 1 ]; then
      if [ -z "$ingress_key" ]; then
        rm -rf "$staging"
        die "Eingangs-Schlüssel INGRESS_ID_KEY fehlt in core.env — ohne ihn wäre die Telegram-Eingangsadresse öffentlich ableitbar. Abhilfe: 'lifeagents update' (bzw. provision.sh) erneut ausführen."
      fi
      # Abgeleitete ids nur ueber die Umgebung (nie im argv, s. u.).
      ing_maps="$(WF_M="$ing_maps" WF_V="$(_ingress_id_map "$f" "$ingress_key")" jq -cn --arg b "$base" '($ENV.WF_M | fromjson) + {($b): ($ENV.WF_V | fromjson)}')"
    fi
    if [ -z "$app_path" ] && [ "$app" = 1 ]; then
      rm -rf "$staging"
      die "Eingangs-Schlüssel INGRESS_ID_KEY fehlt in core.env — ohne ihn wäre die Adresse der Übersicht öffentlich ableitbar. Abhilfe: 'lifeagents update' (bzw. provision.sh) erneut ausführen."
    fi
    files+=("$f"); id_of[$base]="$wid"; tg_of[$base]="$tg"
    count=$((count + 1))
  done <<< "$index"
  if [ "$count" -eq 0 ]; then
    # Ein Paket ohne (verbliebene) Workflows ist legitim (z. B. alle stillgelegt) — die Stilllegung muss
    # trotzdem laufen, sonst blieben genau dann die Alt-Workflows/-Creds liegen.
    rm -rf "$staging"; note "Scope '$scope': keine Workflows im Baum."
    retire_stale "$scope"
    return 0
  fi
  local hitl_chat=false; if grep -qF __HITL_CHAT_APPROVAL__ "${files[@]}"; then _hitl_chat_approval "$scope" >/dev/null; hitl_chat="$_HITL_CHAT_APPROVAL_VAL"; fi   # Cache im Eltern-Prozess setzen
  # Ein jq-Lauf je Scope: vor jedem Ergebnis eine Marken-Zeile \x1e<datei> (jq schreibt Steuerzeichen in Strings als \u001e, keine
  # Ausgabezeile beginnt so), awk teilt in Einzeldateien, byteweise wie ein Einzel-jq (sonst spielte das naechste Update alles neu
  # ein; Test tests/mock_runtime/zweitlauf_cases.sh), dazu unter .fp/ je Datei Kontext-Zeile + Inhalt fuer einen sha256sum-Lauf.
  # Zeitplan-Platzhalter nur als exakte Strings (kein sed: ein Cron enthaelt '/'). Eingangs-ids, App-Pfad und Kontext ueber die
  # Umgebung, nie im argv (/proc/<pid>/cmdline ist fuer jeden lesbar, environ nicht).
  local ctx; ctx="$(_wf_deploy_context)"
  mkdir -p "$staging/.fp"
  if ! WF_ING_MAPS="$ing_maps" WF_APP_PATH="$app_path" jq -r --argjson map "$remap_json" --argjson cfg "$cfg_map" --argjson hitl "$hitl_chat" --argjson opt "$opt_creds" --argjson quiet "$quiet" "$_QUIET_TIMERS_JQ"'
      (input_filename | sub("^.*/"; "")) as $base | (($ENV.WF_ING_MAPS | fromjson)[$base] // {}) as $ing | $ENV.WF_APP_PATH as $app
      | quiet_timers | ("\u001e" + $base), (walk(
          if (type == "object") and (has("credentials")) and ((.credentials | type) == "object")
          then (.credentials |= (map_values(
                 if (type == "object") and (.id != null) and ($map[.id] != null)
                 then .id = $map[.id] else . end)
                 | with_entries(select(((.value | type) == "object") and ((.value.id // "") as $i | $opt | index([$i])) | not)))) | if .credentials == {} then del(.credentials) else . end
          elif (type == "string") and ($cfg[.] != null) then $cfg[.]
          elif . == "__HITL_CHAT_APPROVAL__" then $hitl
          elif . == "__APP_PATH__" then $app
          else . end)
        | if has("nodes") then .nodes |= map(
            if .type == "n8n-nodes-base.telegramTrigger"
            then .id = ($ing[.id] // .id) | (if has("webhookId") then .webhookId = ($ing[.webhookId] // .webhookId) else . end)
            else . end) else . end)
    ' "${files[@]}" | sed "${win_sed}s/__OWNER_CHAT_ID__/${owner_chat}/g" \
    | WF_CTX="$ctx" awk -v d="$staging" '
        index($0, "\036") == 1 { if (out != "") { close(out); close(fpf) }; b = substr($0, 2); out = d "/" b; fpf = d "/.fp/" b; print ENVIRON["WF_CTX"] > fpf; next }
        { print > out; print > fpf }'; then
    rm -rf "$staging"
    die "Workflows des Scopes '$scope' ließen sich nicht patchen (jq) — Fehlerstelle in der Ausgabe oben."
  fi
  _wf_private 0640 "$staging" "$staging"/*.json
  # Rest-Platzhalter = Zeitplan ohne Wert in core.config (Seed fehlt/DB nicht lesbar) -> Abbruch vor jeder Live-Aenderung
  local missing; missing="$(grep -oh '__CFG_[A-Z0-9_]*__\|"__APP_PATH__"' "$staging"/*.json 2>/dev/null | sort -u | tr '\n' ' ' || true)"
  if [ -n "$missing" ]; then
    rm -rf "$staging"
    die "Workflow-Einstellung(en) ohne Wert in core.config: ${missing}— die Paket-Einstellungen sind nicht eingespielt (Seed). Abhilfe: 'lifeagents update'."
  fi
  ok "$count Workflow(s) im Scope '$scope' gepatcht."

  # Plan je Workflow (s. Kopf „Nur Geaenderte“): import (auch ohne lesbaren Fingerabdruck) | publish (unveraendert, aber nicht published) | skip.
  # all_ids = das ganze Deploy-Set (Schutzliste fuer retire_stale); id-lose Dateien werden immer importiert.
  # Telegram-Trigger (refresh_ids): auch unveraendert jedes Mal ab- und wieder anmelden — bootstrap_owner::_wire_telegram
  # loescht bei JEDEM Installer-Lauf den Bot-Webhook (deleteWebhook), erst das Aktivieren setzt ihn neu (setWebhook).
  # Live-Versionen aus WF_LIVE_FILE (provision.sh, vor dem ersten Scope; Scopes disjunkt), sonst je Scope frisch.
  local id all_ids=() import_ids=() publish_ids=() refresh_ids=() n_skip=0 full=0 fp h
  local -A st_fp=() st_vid=() lv_vid=() lv_avid=() fp_of=() fp_by_base=()
  local lv_id lv_v lv_a s_id s_fp s_v live
  if [ "${LIFEAGENTS_DEPLOY_FULL:-0}" = 1 ]; then full=1; log "LIFEAGENTS_DEPLOY_FULL=1 -> alle Workflows des Scopes werden neu eingespielt."
  elif [ -n "${WF_LIVE_FILE:-}" ] && [ -r "$WF_LIVE_FILE" ]; then live="$(cat "$WF_LIVE_FILE")"
  elif ! live="$(_wf_live_versions)"; then full=1; warn "Live-Workflow-Liste nicht abrufbar -> alle Workflows des Scopes werden neu eingespielt."
  fi
  if [ "$full" = 0 ]; then
    while IFS='|' read -r lv_id lv_v lv_a; do [ -n "$lv_id" ] && { lv_vid[$lv_id]="$lv_v"; lv_avid[$lv_id]="$lv_a"; }; done <<< "$live"
    if [ -r "$WF_DEPLOY_STATE_FILE" ]; then
      while IFS=$'\t' read -r s_id s_fp s_v; do [ -n "$s_id" ] && [ -n "$s_v" ] && { st_fp[$s_id]="$s_fp"; st_vid[$s_id]="$s_v"; }; done < "$WF_DEPLOY_STATE_FILE"
    fi
  fi
  while read -r h base; do [ -n "$base" ] && fp_by_base[$base]="$h"; done < <(cd "$staging/.fp" && sha256sum -- *)
  rm -rf "$staging/.fp"
  mkdir -p "$staging/import"; _wf_private 0750 "$staging" "$staging/import"
  for f in "$staging"/*.json; do
    base="${f##*/}"; id="${id_of[$base]:-}"
    if [ -z "$id" ]; then mv "$f" "$staging/import/"; continue; fi
    all_ids+=("$id")
    fp="${fp_by_base[$base]:-}"
    fp_of[$id]="$fp"
    if [ "$full" = 1 ] || [ -z "$fp" ] || [ -z "${lv_vid[$id]+x}" ] || [ "${st_fp[$id]:-}" != "$fp" ] \
       || [ -z "${lv_vid[$id]}" ] || [ "${st_vid[$id]:-}" != "${lv_vid[$id]}" ]; then
      import_ids+=("$id"); publish_ids+=("$id"); mv "$f" "$staging/import/"
    elif [ "${tg_of[$base]:-0}" = 1 ]; then
      refresh_ids+=("$id"); publish_ids+=("$id")
    elif [ "${lv_avid[$id]}" != "${lv_vid[$id]}" ]; then
      publish_ids+=("$id")
    else
      n_skip=$((n_skip + 1))
    fi
  done

  # Laufende Ausloeser (Zeitplaene, Bot-Webhook) der neu einzuspielenden Workflows vor dem Import abmelden (s.
  # _deactivate_live_triggers) — sonst liefe ein geaenderter Zeitplan bis zum naechsten n8n-Neustart doppelt.
  # Dazu die Telegram-Trigger (refresh_ids, s. o.): das Aktivieren im Fixpunkt registriert ihren Webhook neu.
  if [ "$(( ${#import_ids[@]} + ${#refresh_ids[@]} ))" -gt 0 ]; then
    _deactivate_live_triggers "${import_ids[@]}" "${refresh_ids[@]}"
    [ "${#_DEPLOY_DEACTIVATED[@]}" -eq 0 ] || log "${#_DEPLOY_DEACTIVATED[@]} laufende(r) Ausloeser vor dem Import abgemeldet."
  fi

  local n_import; n_import="$(find "$staging/import" -maxdepth 1 -name '*.json' | wc -l)"
  if [ "$n_import" -gt 0 ]; then
    log "n8n import:workflow --separate (id-erhaltend, Scope '$scope': $n_import neu/geaendert, $n_skip unveraendert) ..."
    if ! n8n_cli_env "$N8N_ENV_FILE" import:workflow --separate --input="$staging/import"; then
      warn "Staging zur Fehlersuche behalten: $staging"
      [ "${#_DEPLOY_DEACTIVATED[@]}" -eq 0 ] || _reactivate_ids "${_DEPLOY_DEACTIVATED[@]}"
      die "n8n import:workflow fehlgeschlagen."
    fi
  else
    log "Scope '$scope': alle $n_skip Workflow(s) unveraendert -> kein Import."
  fi

  # Aufgerufene vor Aufrufern (_wf_publish_order); die Schleife darunter wiederholt nur, was aus anderem Grund scheitert.
  [ "${#publish_ids[@]}" -le 1 ] || mapfile -t publish_ids < <(_wf_publish_order "${publish_ids[@]}")
  log "Workflows publishen/aktivieren (Aufruf-Reihenfolge, Fixpunkt als Netz) ..."
  local pending=("${publish_ids[@]}") activated=0 pass=0
  while [ "${#pending[@]}" -gt 0 ]; do
    pass=$((pass + 1))
    local next=() progressed=0
    for id in "${pending[@]}"; do
      if n8n_set_published publish "$id" -fsS -o /dev/null 2>/dev/null; then
        activated=$((activated + 1)); progressed=1
      else next+=("$id"); fi
    done
    pending=("${next[@]}")
    [ "$progressed" -eq 1 ] || break
  done

  # Zustand festhalten — nach dem Publish (laesst die versionId stehen), nur bei neuer versionId: griff ein Import still nicht,
  # bleibt der alte Eintrag und der naechste Lauf spielt ihn erneut ein, statt ihn fuer immer zu ueberspringen.
  local upd="$staging/state.tsv" after
  local -A new_vid=()
  : > "$upd"
  if [ "${#import_ids[@]}" -gt 0 ] && after="$(_wf_live_versions)"; then
    while IFS='|' read -r lv_id lv_v lv_a; do [ -n "$lv_id" ] && new_vid[$lv_id]="$lv_v"; done <<< "$after"
    for id in "${import_ids[@]}"; do
      if [ -n "${new_vid[$id]:-}" ] && [ "${new_vid[$id]}" != "${lv_vid[$id]:-}" ]; then
        printf '%s\t%s\t%s\n' "$id" "${fp_of[$id]}" "${new_vid[$id]}" >> "$upd"
      fi
    done
  fi
  _wf_state_commit "$upd"

  rm -rf "$staging"
  # Lief ein Workflow vor dem Import (wir haben ihn deaktiviert) und ist jetzt nicht wieder aktiv, haben wir ihn
  # stillgelegt (z. B. ein Zeitplan-Workflow) -> laut warnen, nicht als erwartbarer Core-Pass-Hinweis verstecken.
  # DEPLOY_STRICT_ACTIVATE=1 (lifeagents config set schedule) macht daraus einen Fehler-Rueckgabewert.
  local lost=() p
  for id in "${pending[@]}"; do
    for p in "${_DEPLOY_DEACTIVATED[@]}"; do if [ "$p" = "$id" ]; then lost+=("$id"); break; fi; done
  done
  if [ "${#lost[@]}" -gt 0 ]; then
    warn "${#lost[@]} vorher laufende(r) Workflow(s) liess(en) sich nicht wieder aktivieren: ${lost[*]} — 'lifeagents doctor' / 'lifeagents update'."
  fi
  if [ "${#pending[@]}" -gt 0 ]; then
    # note statt warn: ein Telegram-Trigger ohne erreichbare Adresse bleibt im Pass inaktiv — provision.sh holt das per
    # activate_inactive_workflows nach; was dann noch fehlt, meldet jenes. Ein Unter-Workflow, der fehlt, zeigt sich hier ebenfalls.
    note "${#pending[@]} Workflow(s) nach $pass Pass/Pässen nicht published (ggf. Sub-Workflows noch nicht da oder Trigger ohne WEBHOOK_URL): ${pending[*]}"
  fi
  ok "Scope '$scope' deployed: $n_import neu eingespielt, $((${#publish_ids[@]} - ${#import_ids[@]})) nur (neu) veröffentlicht, $n_skip unverändert ($activated published/aktiviert)."
  # Kein Deploy-Restart (id-stabile Credentials + Deaktivieren vor dem Import; s. Kopf-Kommentar) — ausser
  # retire_workflows entfernt einen stillgelegten Workflow mit eigenem aktiven Ausloeser, oder ein laufender
  # Ausloeser liess sich vor dem Import nicht abmelden.
  retire_stale "$scope" "${all_ids[@]}"   # startet n8n auch neu, wenn ein Ausloeser nicht abgemeldet werden konnte
  if [ "${DEPLOY_STRICT_ACTIVATE:-0}" = 1 ] && [ "${#lost[@]}" -gt 0 ]; then return 1; fi
  return 0
}

# === Telegram-Befehlsmenue (BotFather setMyCommands) — folgt den aktiven Paketen, je Katalogsprache ===============
# Hier (nicht in bootstrap_owner.sh), weil jeder Arm, der Pakete installiert/schaltet (provision.sh,
# `lifeagents package|household|backup`), deploy_workflows.sh sourct.
#
# Textkatalog (docs/package-contract.md §3.11): Telegram waehlt das Menue im Privatchat in der Reihenfolge
# Chat+language_code -> Chat -> AllPrivateChats(+lc) -> Default+language_code -> Default
# (core.telegram.org/bots/api#determining-list-of-commands). Bei uns anders als „ein Menue je Person": das Menue
# folgt der Sprache des Telegram-Programms (language_code), nicht der Personen-Sprache — n8n hat keine
# setMyCommands-Operation und sein Telegram-Credential kann der HTTP-Node nicht einsetzen (kein `authenticate`),
# ein Menue je Person muesste bei jedem Sprachwechsel/Pairing aus n8n mit dem Bot-Token im Workflow gesetzt werden.
# Darum setzt nur der Host: je Katalogsprache L Default+lc=L und Owner-Chat+lc=L, dazu ohne lc Default + Owner-Chat
# in der Owner-Sprache (Fallback fuer andere App-Sprachen = die Kette Person -> Owner). Chat+lc schlaegt Chat -> kein
# Verschatten. Texte = Katalog-Keys <pkg>.cmd.<name> direkt aus den getrackten locales/<lang>.json (Datei = Wahrheit,
# der Host liest schon die Manifeste; Key fehlt -> en -> Befehlsname).

# _tg_explain <bot-token> <curl-rc> <http-code> <antwort-body> -> Grund eines Fehlschlags in einer Zeile:
#   "HTTP <code> — <description>" bzw. "keine Verbindung (curl <rc>)". Gekuerzt, ohne Bot-Schluessel und ohne URLs
#   (Beschreibungen koennen die App-Adresse nennen). Gemeinsam fuer _tg_post und die Datei-Uploads (multipart).
_tg_explain() {
  local token="$1" rc="$2" code="$3" body="$4" desc
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=''
  desc="$(printf '%s' "$body" | jq -r '.description // empty' 2>/dev/null | tr -d '\r\n' | head -c 200 || true)"
  desc="${desc//"$token"/***}"
  desc="$(printf '%s' "$desc" | sed -E 's#https?://[^[:space:]]+#<URL>#g')"
  if [ -z "$code" ] || [ "$code" = 000 ]; then printf 'keine Verbindung (curl %s)' "$rc"; else printf 'HTTP %s%s' "$code" "${desc:+ — $desc}"; fi
}

# _tg_post <bot-token> <methode> <body-json> [secret] — ein Bot-API-POST mit genau einem Wiederholversuch.
#   Rueckgabe 0 = ok:true. Setzt TG_BODY (Antwort), TG_ERR (Grund des letzten Fehlschlags: "HTTP <code> — <description>"
#   bzw. "keine Verbindung") und TG_RETRIED (Grund des ersten Versuchs, wenn der zweite lief). Bei HTTP 429 wartet er
#   parameters.retry_after, gedeckelt auf LIFEAGENTS_TG_RETRY_MAX (Standard 10 s), sonst 1 s. Grund: eine Runde Telegram-
#   Aufrufe scheitert gelegentlich gesammelt (Rate-Limit, 5xx), die naechste geht durch.
#   Der Grund ist gekuerzt, ohne Bot-Schluessel und ohne URLs (Beschreibungen koennen die App-Adresse nennen).
#   secret=1: Body ueber die curl-Config statt argv (Body mit der je Instanz geheimen App-Adresse).
#   secret=upload (Datei-Versand, siehe _tg_upload): body leer, die weiteren Argumente sind curl-Formularfelder (-F), --max-time 60.
#   Grenze: scheitert ein Upload erst nach dem Senden (Zeitablauf), kann der zweite Versuch eine Doppelkopie erzeugen.
_tg_post() {
  local token="$1" method="$2" body="$3" secret="${4:-}" attempt=1 out rc code ra wait cap
  local -a form=()
  if [ "$#" -ge 4 ]; then shift 4; else shift "$#"; fi
  form=("$@")
  TG_BODY=''; TG_ERR=''; TG_RETRIED=''
  cap="${LIFEAGENTS_TG_RETRY_MAX:-10}"; case "$cap" in ''|*[!0-9]*) cap=10 ;; esac
  while :; do
    rc=0
    if [ "$secret" = upload ]; then
      out="$(tg_api_curl "$token" "$method" -sS --max-time 60 -X POST -w '\n%{http_code}' "${form[@]}" 2>/dev/null)" || rc=$?
    elif [ "$secret" = 1 ]; then
      out="$({ curl_cfg url "${LIFEAGENTS_TELEGRAM_API:-https://api.telegram.org}/bot${token}/${method}"; curl_cfg data "$body"; } |
             curl_secret -sS --max-time 10 -X POST -H 'content-type: application/json' -w '\n%{http_code}' 2>/dev/null)" || rc=$?
    else
      out="$(tg_api_curl "$token" "$method" -sS --max-time 10 -X POST -H 'content-type: application/json' \
             --data "$body" -w '\n%{http_code}' 2>/dev/null)" || rc=$?
    fi
    code="${out##*$'\n'}"
    if [[ "$code" =~ ^[0-9]{3}$ ]]; then TG_BODY="${out%$'\n'*}"; else code=''; TG_BODY="$out"; fi   # Stub ohne -w-Zeile: Antwort = alles
    if [ "$rc" -eq 0 ] && { [ -z "$code" ] || [ "$code" = 200 ]; } && printf '%s' "$TG_BODY" | jq -e '.ok == true' >/dev/null 2>&1; then
      TG_ERR=''; return 0
    fi
    TG_ERR="$(_tg_explain "$token" "$rc" "$code" "$TG_BODY")"
    [ "$attempt" -eq 1 ] || return 1
    ra="$(printf '%s' "$TG_BODY" | jq -r '.parameters.retry_after // empty' 2>/dev/null || true)"
    case "$ra" in ''|*[!0-9]*) wait=1 ;; *) wait="$ra" ;; esac
    [ "$wait" -le "$cap" ] || wait="$cap"
    TG_RETRIED="$TG_ERR"; attempt=2
    sleep "$wait"
  done
}

# _tg_upload <bot-token> <methode> <curl-F-argument>... — Datei-Versand (sendDocument) wie _tg_post: ein Wiederholversuch,
#   TG_BODY/TG_ERR/TG_RETRIED, kein Schluessel im argv. Beispiel: _tg_upload "$t" sendDocument -F chat_id=1 -F "document=@f".
_tg_upload() { local t="$1" m="$2"; shift 2; _tg_post "$t" "$m" '' upload "$@"; }

# _push_bot_commands <bot-token> <cmds-json> <scope-json> <label> [<language_code>] — einen BotCommandScope (+ Sprache)
# setzen + sofort verifizieren (wie inject_credentials::_cred_test). <cmds-json>
# ist die jq-c-Ausgabe (gueltiges kompaktes JSON), <scope-json> ein validiertes JSON-Fragment
# ({"type":"default"} bzw. {"type":"chat","chat_id":N} mit numerisch-validierter N), <language_code> ein validierter
# ISO-639-1-Code oder leer. Body per String-Konkatenation der JSON-Fragmente (kein Re-Parse durch jq -> keine
# Double-Precision auf der chat_id). Leere Liste -> skip (ein leeres commands-Array loescht bei setMyCommands das
# Scope-Menue -> nie senden). Best-effort: jeder curl-Fehler -> warn + weiter, nie die.
_push_bot_commands() {
  local token="$1" cmds="$2" scope="$3" label="$4" lc="${5:-}"
  local count names got lcf=''
  count="$(printf '%s' "$cmds" | jq 'length' 2>/dev/null || printf '0')"
  case "$count" in ''|*[!0-9]*) count=0 ;; esac   # numerisch-Garantie vor dem -gt-Test (set -e: nicht-num. -> [ ] rc2 -> Abbruch)
  [ "$count" -gt 0 ] || { log "Telegram-${label}-Menue: keine Befehle (visibility) -> uebersprungen."; return 0; }
  names="$(printf '%s' "$cmds" | jq -r 'map(.command)|join(", ")' 2>/dev/null || printf '?')"
  if [ -n "$lc" ]; then
    printf '%s' "$lc" | grep -qE '^[a-z]{2}$' || { warn "Telegram-${label}-Menue: ungueltiger language_code '$lc' — uebersprungen."; return 0; }
    lcf=",\"language_code\":\"${lc}\""
  fi

  if _tg_post "$token" setMyCommands "{\"commands\":${cmds},\"scope\":${scope}${lcf}}"; then
    [ -z "$TG_RETRIED" ] || note "Telegram-${label}-Menue: erster Versuch scheiterte (${TG_RETRIED}), zweiter gelungen."
    ok "Telegram-${label}-Menue gesetzt: ${names}."
  else
    warn "Telegram-${label}-Menue (setMyCommands) fehlgeschlagen: ${TG_ERR} — unkritisch, spaeter nachziehbar."
    return 0
  fi

  # Sofort-Verify: denselben Scope (+ Sprache) per getMyCommands zuruecklesen + Befehls-Anzahl abgleichen.
  got="$(tg_api_curl "$token" getMyCommands -fsS --max-time 10 -X POST -H 'content-type: application/json' \
           --data "{\"scope\":${scope}${lcf}}" 2>/dev/null | jq '.result | length' 2>/dev/null || printf '')"
  if [ "$got" = "$count" ]; then
    ok "Telegram-${label}-Menue verifiziert (${got} Befehle gesetzt)."
  else
    warn "Telegram-${label}-Menue-Verifikation: erwartet ${count}, gelesen '${got:-?}' (Cache/Scope/Chat?) — unkritisch."
  fi
}


# _bot_command_manifests — Manifest-Pfade, deren `commands`-Block ins Menue gehoert: core + jedes Paket mit
# core.package_registry.status='active' (ein nicht installiertes/ausgeschaltetes Paket bietet keine Befehle
# an, z. B. /notfall nur mit estate). DB nicht lesbar -> nur core (sicherer Default).
_bot_command_manifests() {
  local p
  printf '%s\n' "$REPO_ROOT/packages/core/manifest.json"
  pg_su_psql -X -tA -d "$N8N_DB_NAME" \
      -c "SELECT package FROM core.package_registry WHERE status = 'active' AND package <> 'core' ORDER BY package" 2>/dev/null |
  while IFS= read -r p; do
    printf '%s' "$p" | grep -qE '^[a-z][a-z0-9_]*$' || continue
    [ -r "$REPO_ROOT/packages/$p/manifest.json" ] && printf '%s\n' "$REPO_ROOT/packages/$p/manifest.json"
  done
}

# _bot_menu_cmds <lang> <visibility-regex> <manifest...> -> kompaktes JSON-Array [{command, description}] (core zuerst,
# dann die Pakete in Registry-Reihenfolge). `command` ohne fuehrenden Slash = Telegram-Form (BotCommand.command);
# description = Katalog-Text <pkg>.cmd.<name> in <lang> (Fallback en, dann der Befehlsname — Telegram lehnt eine
# leere description mit 400 ab; command_lint erzwingt die Keys).
_bot_menu_cmds() {
  local lang="$1" vis="$2"; shift 2
  local mf pkg dir loc en part out='[]'
  for mf in "$@"; do
    pkg="$(jq -r '.name // empty' "$mf" 2>/dev/null)"; [ -n "$pkg" ] || continue
    dir="$(dirname "$mf")/locales"
    loc="$dir/$lang.json"; [ -r "$loc" ] || loc=/dev/null
    en="$dir/en.json";     [ -r "$en" ]  || en=/dev/null
    part="$(jq -c --arg pkg "$pkg" --arg vis "$vis" --slurpfile L "$loc" --slurpfile E "$en" \
      '[(.commands.list // [])[] | select(.visibility | test($vis)) | (.cmd | ltrimstr("/")) as $c
        | {command: $c, description: (($L[0] // {})[$pkg + ".cmd." + $c] // ($E[0] // {})[$pkg + ".cmd." + $c] // $c)}]' \
      "$mf" 2>/dev/null)" || part='[]'
    out="$(jq -cn --argjson a "$out" --argjson b "${part:-[]}" '$a + $b' 2>/dev/null || printf '%s' "$out")"
  done
  printf '%s' "$out"
}

# Rollen-skopiertes BotFather-Menue aus den `commands`-Bloecken (Quelle je Paket-Manifest, Ableitungsregel
# im core commands._comment) von core + aktiven Paketen. Default {type:default} = visibility IN (member,all) fuer
# jeden; Owner {type:chat,chat_id:OWNER} = visibility IN (owner,all) als Override nur fuer den Owner-Chat. Je
# Katalogsprache (Core-Manifest languages.list) mit language_code, plus je ein Fallback ohne language_code in der
# Owner-Sprache zum Zeitpunkt des Setzens (agent.fn_person_lang; DB nicht lesbar -> de) — ein spaeterer /language-
# Wechsel des Owners zieht erst beim naechsten Setzen nach (Update, Paket-Statuswechsel); betrifft nur Telegram-Programme
# in einer Sprache ausserhalb des Katalogs, alle Katalogsprachen haben ihr eigenes Menue. Owner noch nicht gepairt (chat_id '0'/leer/nicht-
# numerisch) -> Owner-Scopes uebersprungen; das Pairing (owner_connect.sh) setzt sie danach.
_set_bot_command_menus() {
  local token="$1"
  # Aufschub (menus_defer_begin): Menue, Bot-Name und Knoepfe setzt der Lauf einmal am Ende (menus_flush).
  [ "${LIFEAGENTS_MENU_DEFER:-0}" != 1 ] || return 0
  need_cmd jq || { warn "jq fehlt -> Telegram-Befehlsmenue uebersprungen."; return 0; }
  local -a mfs=()
  local m lang owner_chat owner_lang owner_ok=0
  while IFS= read -r m; do [ -n "$m" ] && mfs+=("$m"); done < <(_bot_command_manifests)
  [ -r "${mfs[0]:-}" ] || { warn "Core-Manifest fehlt -> Telegram-Befehlsmenue uebersprungen."; return 0; }

  # Owner-chat_id numerisch-validiert (household_cli::_hh_num_ok-Muster), dann direkt ins JSON-Fragment
  # (kein jq-Re-Parse -> keine Double-Precision auf grossen IDs).
  owner_chat="$(_resolve_owner_chat_id)"
  if printf '%s' "$owner_chat" | grep -qE '^[0-9]+$' && [ "$owner_chat" != "0" ]; then owner_ok=1; fi
  owner_lang="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" \
      -c "SELECT agent.fn_person_lang(agent.fn_owner_person_id())->>'lang'" 2>/dev/null || true)"
  printf '%s' "$owner_lang" | grep -qE '^[a-z]{2}$' || owner_lang=de

  for lang in $(jq -r '.languages.list | sort_by(.ord) | .[].code' "${mfs[0]}" 2>/dev/null); do
    printf '%s' "$lang" | grep -qE '^[a-z]{2}$' || continue
    _push_bot_commands "$token" "$(_bot_menu_cmds "$lang" '^(member|all)$' "${mfs[@]}")" '{"type":"default"}' "Default/$lang" "$lang"
    [ "$owner_ok" = 1 ] && _push_bot_commands "$token" "$(_bot_menu_cmds "$lang" '^(owner|all)$' "${mfs[@]}")" \
      "{\"type\":\"chat\",\"chat_id\":${owner_chat}}" "Owner/$lang" "$lang"
  done
  _push_bot_commands "$token" "$(_bot_menu_cmds "$owner_lang" '^(member|all)$' "${mfs[@]}")" '{"type":"default"}' "Default"
  if [ "$owner_ok" = 1 ]; then
    _push_bot_commands "$token" "$(_bot_menu_cmds "$owner_lang" '^(owner|all)$' "${mfs[@]}")" \
      "{\"type\":\"chat\",\"chat_id\":${owner_chat}}" "Owner"
  else
    note "Telegram-Owner-Menue noch nicht gesetzt (Owner noch nicht verbunden) — das Pairing setzt es danach automatisch."
  fi
  _sync_bot_username "$token"
  # Mini-App „Übersicht“ (docs/package-contract.md §3.12): die Menue-Knoepfe haengen an denselben Aufrufern (Install,
  # Update, Pairing, Paket-Statuswechsel) wie das Befehlsmenue. Den Pruef-Schluessel setzt _wire_telegram eigenstaendig.
  _set_bot_menu_buttons "$token"
}

# _sync_bot_username <bot-token> — traegt den Namen aus getMe in core.config ein (core.fn_set_bot_username). Best-effort,
#   nie fatal; hier statt im minuetlichen Menue-Lauf, damit getMe nur bei Install, Update, Pairing und Paket-Wechsel laeuft.
_sync_bot_username() {
  local token="$1" name
  need_cmd jq || return 0
  _tg_post "$token" getMe "{}" || true
  name="$(printf '%s' "$TG_BODY" | jq -r '.result.username // empty' 2>/dev/null || true)"
  # Das Muster sichert auch das Einsetzen in die SQL; [[ =~ ]] statt grep, das eine zweite Zeile durchliesse.
  if [[ ! "$name" =~ ^[A-Za-z0-9_]{5,32}$ ]]; then
    warn "Bot-Name nicht ermittelt (${TG_ERR:-Telegram-Antwort unklar}) — Wert bleibt, nächstes Update prüft neu."
    return 0
  fi
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_set_bot_username('$name')" >/dev/null 2>&1 \
    || warn "Bot-Name konnte nicht gespeichert werden — nächstes Update versucht es neu."
  return 0
}

# _tg_set_menu_button <bot-token> <body-json> — ein setChatMenuButton. Der Body traegt die je Instanz geheime App-Adresse
#   -> URL und Body nur ueber die curl-Config auf stdin (curl_cfg/curl_secret), nie im argv (/proc/<pid>/cmdline).
_tg_set_menu_button() {
  _tg_post "$1" setChatMenuButton "$2" 1
}

# _set_bot_menu_buttons <bot-token> — der dauerhafte Knopf „📊 Übersicht“ links neben dem Eingabefeld
#   (setChatMenuButton mit chat_id, Typ web_app; Text = core.app.menu_button in der Sprache der Person). Nur pro Chat
#   fuer berechtigte Personen (app.enabled, app.audience owner|household, mind. ein Bildschirm eines aktiven Pakets),
#   nie als Standard-Knopf: der waere fuer jeden Fremden sichtbar. Alle anderen bekannten Chats und alle Chats aus der
#   Merkliste $LIFEAGENTS_DIR/app-menu-chats, die nicht mehr im Haushalt sind, bekommen das Befehlsmenue zurueck; ein
#   gescheitertes Zuruecksetzen bleibt auf der Merkliste. URL = WEBHOOK_URL + webhook/<_app_path>, nur https (Telegram
#   verlangt es). Spalten mit '|' getrennt (Tab ist IFS-Leerraum: leere Felder wuerden verschmelzen). Best-effort, nie
#   fatal (immer rc 0, sicher unter set -e in allen Aufrufern).
#   Menue-Auftrag (core.menu_refresh, packages/core/db/core.menu_refresh_init.sql): jeder Lauf uebernimmt vorher die
#   aktuelle Generation (core.fn_menu_refresh_claim) und schliesst sie nur, wenn kein Telegram-Aufruf scheiterte
#   (core.fn_menu_refresh_finish; sonst naechster Versuch des Runners in ~10 Min). Eigene kurze Sperre um den ganzen
#   Lauf: Update und minuetlicher Runner schreiben die Merkliste nie gleichzeitig; die Update-Sperre bleibt dafuer frei
#   (ein Terminal-Update wartet nur 30 s auf sie).
_set_bot_menu_buttons() {
  local lockf="${LIFEAGENTS_MENU_LOCK:-/run/lifeagents-menu.lock}"
  if need_cmd flock && { : >>"$lockf"; } 2>/dev/null; then
    ( flock -w 60 8 || { warn "Übersicht-Knopf: ein anderer Menü-Lauf hängt — übersprungen, nächster Versuch folgt."; exit 0; }
      _set_bot_menu_buttons_run "$1" ) 8>>"$lockf" || true
  else
    _set_bot_menu_buttons_run "$1" || true
  fi
  return 0
}
# _app_intro_announce <token> <chat> <lang> <core_loc> <listed> — einmalige Ankuendigung der Uebersicht mit Animation, nachdem
#   der Knopf gesetzt ist. listed=1: der Chat hatte den Knopf schon, nur merken. Erst senden, dann merken: ein gescheiterter
#   Versand kommt beim naechsten Menue-Lauf nach (rc 1, der Lauf zaehlt ihn als Fehlschlag). Datei aus scripts/dev/render_app_intro.ps1 (H.264-MP4: ein GIF schrumpft Telegram selbst auf ~206 x 320 und komprimiert hart).
_app_intro_announce() {
  local token="$1" tid="$2" lang="$3" core_loc="$4" listed="$5" due file caption
  due="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_app_intro_pending('$tid')" 2>/dev/null || true)"
  [ "$due" = t ] || return 0
  if [ "$listed" != 1 ]; then
    file="${core_loc%/locales}/build/stickers/app_intro_${lang}.mp4"
    [ -r "$file" ] || { lang=en; file="${core_loc%/locales}/build/stickers/app_intro_en.mp4"; }
    [ -r "$file" ] || { warn "Übersicht-Animation fehlt im Installer-Baum — Ankündigung übersprungen."; return 0; }
    caption="$(jq -r '."core.app.intro_caption" // empty' "$core_loc/$lang.json" 2>/dev/null || true)"
    if ! tg_api_curl "$token" sendAnimation -fsS --max-time 60 -F "chat_id=$tid" -F "animation=@$file" -F width=720 -F height=1120 -F duration=5 --form-string "caption=$caption" >/dev/null 2>&1; then
      warn "Ankündigung der Übersicht nicht gesendet — nächster Menü-Lauf versucht es neu."
      return 1
    fi
  fi
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_intro', '$tid')" >/dev/null 2>&1 || true
  return 0
}

# _app_button_legacy <token> <merkliste> <ready> — einmalig beim ersten Lauf: Hatte ein Chat der alten Merkliste bei Telegram schon
#   den Knopf, bleibt er (Bestand mit offener oder beim Update neuer Sektion). Nur einmal, sonst holte er sich den Knopf nach
#   einem Reset zurueck. Der Marker liegt beim Ankuendigungs-Latch (Schluessel nicht numerisch, kann keinen Chat treffen).
#   Ausgabe: proven | failed | none.
_app_button_legacy() {
  local token="$1" state="$2" ready="$3" due tid type rc=none
  due="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_app_intro_pending('legacy_checked')" 2>/dev/null || true)"
  [ "$due" = t ] || { echo none; return 0; }
  if [ "$ready" != true ] && [ -r "$state" ]; then
    while IFS= read -r tid; do
      printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
      type="$({ curl_cfg url "${LIFEAGENTS_TELEGRAM_API:-https://api.telegram.org}/bot${token}/getChatMenuButton"; curl_cfg data "{\"chat_id\":${tid}}"; } |
              curl_secret -fsS --max-time 10 -X POST -H 'content-type: application/json' 2>/dev/null | jq -r '.result.type // empty' 2>/dev/null || true)"
      if [ "$type" = web_app ]; then rc=proven; break; fi
      [ -n "$type" ] || rc=failed
    done < "$state"
  fi
  if [ "$rc" = failed ]; then echo failed; return 0; fi
  [ "$rc" != proven ] || pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_button', 'ready')" >/dev/null 2>&1 || true
  pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_should_notify('app_intro', 'legacy_checked')" >/dev/null 2>&1 || true
  echo "$rc"
}

_set_bot_menu_buttons_run() {
  local token="$1" wh path url enabled audience screens ready prev=' ' rows tid role lang text tj uj body kind ok_n=0 reset_n=0
  local state="${LIFEAGENTS_DIR:-/etc/lifeagents}/app-menu-chats" core_loc keep=' ' seen=' ' got=' ' gen fails=0 listed
  need_cmd jq || return 0
  # Generation vor dem Lesen uebernehmen: was danach markiert wird, bleibt fuer den naechsten Lauf offen.
  gen="$(pg_su_psql -X -tA -d "$N8N_DB_NAME" -c "SELECT core.fn_menu_refresh_claim()->>'gen'" 2>/dev/null || true)"
  case "$gen" in ''|*[!0-9]*) gen='' ;; esac
  wh="$(read_env_value "${N8N_ENV_FILE:-/etc/n8n/n8n.env}" WEBHOOK_URL 2>/dev/null || true)"
  path="$(_app_path)"
  url=''
  case "$wh" in https://*) [ -n "$path" ] && url="${wh%/}/webhook/${path}" ;; esac
  # Ein psql-Aufruf liefert Schalter + Personen (tid|role|lang); DB nicht lesbar -> nichts aendern.
  rows="$(pg_su_psql -X -tA -F '|' -d "$N8N_DB_NAME" -c "
    SELECT 'cfg', COALESCE(core.fn_config_get('core','app','enabled'), ''), COALESCE(core.fn_config_get('core','app','audience'), ''),
           (SELECT count(*) FROM core.app_screens s WHERE core.fn_package_active(s.package))::text, core.fn_app_button_ready()::text
    UNION ALL
    SELECT p->>'telegram_user_id', regexp_replace(COALESCE(p->>'role', ''), '[^a-z_]', '', 'g'),
           COALESCE(agent.fn_person_lang(p->>'person_id')->>'lang', 'en'), '', ''
      FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) p
     WHERE c.name = 'family' AND COALESCE(p->>'telegram_user_id', '') ~ '^[0-9]{1,18}\$'" 2>/dev/null)" || { warn "Übersicht-Knopf: DB nicht lesbar — Knöpfe unverändert."; return 0; }
  enabled="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $2}')"
  audience="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $3}')"
  screens="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $4}')"
  case "$screens" in ''|*[!0-9]*) screens=0 ;; esac
  ready="$(printf '%s\n' "$rows" | awk -F'|' '$1=="cfg"{print $5}')"
  # Wer schon auf der Merkliste steht, hatte den Knopf vorher: keine Ankuendigung (Bestandsnutzer beim Update).
  [ -r "$state" ] && prev=" $(tr '\n' ' ' < "$state") "
  case "$(_app_button_legacy "$token" "$state" "$ready")" in
    proven) ready=true ;;
    failed) fails=$((fails + 1)); warn "Übersicht-Knopf: Bestand bei Telegram nicht prüfbar — neuer Versuch in etwa 10 Minuten." ;;
  esac
  [ -n "$url" ] || [ "$enabled" != true ] || [ "$screens" -eq 0 ] || note "Übersicht-Knopf: keine https-WEBHOOK_URL bzw. kein INGRESS_ID_KEY — nur Befehlsmenüs."
  uj="$(printf '%s' "$url" | jq -Rs '.')"   # Adresse traegt den geheimen App-Pfad: ueber stdin, nie im argv
  core_loc="${REPO_ROOT:-${LIFEAGENTS_LIB:-/usr/local/lib/lifeagents}}/packages/core/locales"
  while IFS='|' read -r tid role lang _; do
    [ "$tid" = cfg ] && continue
    printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
    seen="${seen}${tid} "
    kind=commands
    if [ -n "$url" ] && [ "$enabled" = true ] && [ "$screens" -gt 0 ] && [ "$ready" = true ] && { [ "$audience" = household ] || [ "$role" = owner ]; }; then
      kind=web_app
    fi
    if [ "$kind" = web_app ]; then
      printf '%s' "$lang" | grep -qE '^[a-z]{2}$' || lang=en
      text="$(jq -r '."core.app.menu_button" // empty' "$core_loc/$lang.json" 2>/dev/null)"
      [ -n "$text" ] || text="$(jq -r '."core.app.menu_button" // empty' "$core_loc/en.json" 2>/dev/null)"
      [ -n "$text" ] || text='📊'
      tj="$(jq -Rn --arg t "$text" '$t')"
      body="{\"chat_id\":${tid},\"menu_button\":{\"type\":\"web_app\",\"text\":${tj},\"web_app\":{\"url\":${uj}}}}"
    else
      body="{\"chat_id\":${tid},\"menu_button\":{\"type\":\"commands\"}}"
    fi
    if _tg_set_menu_button "$token" "$body"; then
      if [ "$kind" = web_app ]; then
        ok_n=$((ok_n + 1))
        case "$prev" in *" $tid "*) listed=1 ;; *) listed=0 ;; esac
        # Erst nach gelungener Ankuendigung auf die Merkliste: sonst gaelte der Chat beim Nachholen als Bestand
        if _app_intro_announce "$token" "$tid" "$lang" "$core_loc" "$listed"; then got="${got}${tid} "; else fails=$((fails + 1)); fi
      else
        reset_n=$((reset_n + 1))
      fi
    else
      fails=$((fails + 1))
      case "$prev" in *" $tid "*) got="${got}${tid} " ;; esac
      warn "Übersicht-Knopf für einen Chat nicht gesetzt: ${TG_ERR} — unkritisch, neuer Versuch in etwa 10 Minuten."
    fi
  done <<EOF
$rows
EOF
  # Chats von der Merkliste, die nicht mehr im Haushalt sind -> Befehlsmenue zurueck; gescheitert -> bleibt gemerkt.
  if [ -r "$state" ]; then
    while IFS= read -r tid; do
      printf '%s' "$tid" | grep -qE '^[0-9]{1,18}$' || continue
      case "$seen" in *" $tid "*) continue ;; esac
      if _tg_set_menu_button "$token" "{\"chat_id\":${tid},\"menu_button\":{\"type\":\"commands\"}}"; then
        reset_n=$((reset_n + 1))
      else
        keep="${keep}${tid} "
        fails=$((fails + 1))
        warn "Befehlsmenü für einen früheren Chat nicht zurückgesetzt: ${TG_ERR} — neuer Versuch in etwa 10 Minuten."
      fi
    done < "$state"
  fi
  if [ -d "$(dirname "$state")" ]; then
    # Nur Chats, die den Knopf wirklich haben: ein Chat ohne Knopf bekaeme sonst nie die Ankuendigung.
    # shellcheck disable=SC2086  # numerisch geprüfte ids, Leerzeichen-Liste -> bewusst aufgeteilt
    { printf '%s\n' $got $keep > "$state" && chmod 0600 "$state"; } 2>/dev/null || true
  fi
  if [ -n "$gen" ]; then
    pg_su_psql -X -tA -q -d "$N8N_DB_NAME" \
      -c "SELECT core.fn_menu_refresh_finish(${gen}, $([ "$fails" -eq 0 ] && echo true || echo false))" >/dev/null 2>&1 || true
  fi
  ok "Übersicht-Knopf: ${ok_n} Chat(s) mit Knopf, ${reset_n} mit Befehlsmenü."
}

# refresh_bot_command_menus — Menue nach einem Paket-Statuswechsel neu setzen (pkg_lifecycle.sh). Token aus
# der Prozess-Env (provision.sh) bzw. core.env (CLI); fehlt er -> still ueberspringen. Nie fatal.
refresh_bot_command_menus() {
  local token="${TELEGRAM_BOT_TOKEN:-}"
  [ -n "$token" ] || token="$(read_env_value "$(lifeagents_env_file core)" TELEGRAM_BOT_TOKEN 2>/dev/null || true)"
  [ -n "$token" ] || return 0
  need_cmd curl || return 0
  _set_bot_command_menus "$token" || true
  return 0
}

# menus_defer_begin / menus_flush — Menue, Bot-Name und Knoepfe nur einmal je Lauf setzen. provision.sh schaltet den Aufschub
#   vor dem Owner-Bootstrap ein; waehrend der Paket-Installs (jeder Statuswechsel ruft _pkg_refresh_surfaces) und in
#   _wire_telegram passiert nichts, menus_flush setzt danach einmal fuer den Endstand. Ohne Aufschub (Einzelpaket-Befehle,
#   Pairing) setzt jeder Aufruf sofort. Der Merker ist eine Shell-Variable: Subshells (`( pkg_install_one )`) erben ihn.
#   Der /help-Katalog folgt denselben aktiven Paketen und kommt darum mit (refresh_capabilities_catalog, seed_data.sh).
menus_defer_begin() { LIFEAGENTS_MENU_DEFER=1; }
menus_flush() { LIFEAGENTS_MENU_DEFER=0; refresh_bot_command_menus; if declare -F refresh_capabilities_catalog >/dev/null; then refresh_capabilities_catalog; fi; return 0; }
