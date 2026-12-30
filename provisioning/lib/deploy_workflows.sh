# deploy_workflows.sh — getrackte Workflow-JSONs auf die Instanz bringen (paket-skopiert).
# Gesourct von provision.sh + der Runtime-CLI (`lifeagents package`). Definiert deploy_workflows [pkg].
#
# Scope: `deploy_workflows core` (Default) deployt die Core-Workflows = alle, die keinem
# Nicht-Core-Paket gehoeren.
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
#   WF_INDEX_FILE/WF_LIVE_FILE (optional: provision.sh liest Dateien und Live-Versionen einmal je Lauf statt je Scope).
# Nutzt (gesourcte Geschwister): _list_existing_creds/_cred_host_placeholder_names/_cred_pkg_placeholder_names
#   (inject_credentials.sh), wf_index_rows (seed_data.sh: Kennzahlen aller Workflow-Dateien aus einem jq-Lauf), _wf_publish_order (wf_publish_order.sh).

DB_SUPERUSER="${DB_SUPERUSER:-postgres}"
# shellcheck source=wf_publish_order.sh
. "$(dirname "${BASH_SOURCE[0]}")/wf_publish_order.sh"
# Stirbt ein Lauf zwischen Baum- und CLI-Tausch, laedt die alte CLI noch diese Datei: Ohne das Menue bliebe jede Nachricht an den Owner still aus.
# shellcheck source=telegram_cli.sh
. "$(dirname "${BASH_SOURCE[0]}")/telegram_cli.sh"

# activate_inactive_workflows — nach dem Bundle-Loop (provision.sh): Workflows, die ein Deploy-Pass nicht veroeffentlichen
#   konnte, jetzt nachholen: in Aufruf-Reihenfolge (_wf_publish_order), dazu der Fixpunkt als Netz.
#   Non-fatal; was dann noch inaktiv ist, versucht der naechste Lauf
#   (`lifeagents update`) erneut.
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
    note "${#pending[@]} Workflow(s) weiterhin inaktiv: ${pending[*]} — die Übersicht lädt vielleicht nicht. Noch einmal versuchen: 'lifeagents update'; was fehlt, zeigt 'lifeagents doctor'."
  fi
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
#   (reiner Sub-Workflow-Eingang). Geteilt von retire_workflows (Neustart noetig?) und _deactivate_live_triggers.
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
  [ -n "$entries" ] || return 0
  local id name wf live_name had_trigger n_del=0 need_restart=0 s skip note=''
  if jq -e '.runtime == "kern"' "$REPO_ROOT/packages/$scope/manifest.json" >/dev/null 2>&1; then note="${UPGRADE_STATE_DIR:-/var/lib/lifeagents}/kern-takeover.$scope"; fi
  while IFS=$'\t' read -r id name; do
    [ -n "$id" ] || continue
    skip=0
    for s in "$@"; do [ "$s" = "$id" ] && skip=1; done
    if [ "$skip" -eq 1 ]; then warn "retired_workflows: $id ($name) ist Teil des aktuellen Deploys -> nicht geloescht (Manifest pruefen)."; continue; fi
    wf="$(n8n_api_curl "$N8N_API_KEY" "$N8N_URL/api/v1/workflows/$id" -sS -w '\n%{http_code}' 2>/dev/null || true)"
    case "$(printf '%s' "$wf" | tail -n1)" in
      404) continue ;;                       # schon weg (frische Instanz / frueherer Lauf)
      200) ;;
      *) warn "retired_workflows: GET $id fehlgeschlagen -> uebersprungen (naechster Lauf holt es nach)."; continue ;;
    esac
    wf="$(printf '%s' "$wf" | sed '$d')"
    live_name="$(printf '%s' "$wf" | jq -r '.name // empty' 2>/dev/null)" || live_name=""
    if [ "$live_name" != "$name" ]; then
      warn "retired_workflows: $id heisst live '$live_name' statt '$name' -> NICHT geloescht."
      continue
    fi
    had_trigger="$(printf '%s' "$wf" | jq -r "${_WF_OWN_TRIGGER_JQ} (.active // false) and own_trigger" 2>/dev/null || echo false)"
    # Vermerk fuer _kern_takeover (install_kern.sh), vor dem Loeschen: Nach einem Abbruch dazwischen saehe sonst niemand mehr, dass hier etwas in n8n lag.
    if [ -n "$note" ] && ! { mkdir -p "${note%/*}" && : > "$note"; } 2>/dev/null; then warn "Der Umzug von $name hat noch nicht geklappt, es bleibt vorerst in n8n: $note ist nicht schreibbar. Freien Speicherplatz und Rechte von ${note%/*} pruefen, dann 'lifeagents update' erneut starten."; continue; fi
    if n8n_delete_workflow "$id"; then
      n_del=$((n_del + 1))
      [ "$had_trigger" = "true" ] && need_restart=1
      ok "Workflow entfernt (retired_workflows): $name ($id)."
    else
      warn "retired_workflows: DELETE $id ($name) fehlgeschlagen -> naechster Lauf versucht es erneut."
    fi
  done <<< "$entries"
  [ "$need_restart" -eq 1 ] && _RETIRE_NEEDS_RESTART=1   # Neustart macht retire_stale einmal am Ende
  [ "$n_del" -eq 0 ] || log "Scope '$scope': $n_del Workflow(s) entfernt (retired_workflows)."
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
retire_stale() {
  _RETIRE_NEEDS_RESTART=0
  if [ "${_DEPLOY_DEACT_FAILED:-0}" -gt 0 ]; then _RETIRE_NEEDS_RESTART=1; fi
  retire_workflows "$@"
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
  _DEPLOY_DEACTIVATED=(); _DEPLOY_DEACT_FAILED=0   # kein Rest eines frueheren Aufrufs (retire_stale liest es)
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
  # Ein jq-Lauf je Scope: vor jedem Ergebnis eine Marken-Zeile \x1e<datei> (jq schreibt Steuerzeichen in Strings als \u001e, keine
  # Ausgabezeile beginnt so), awk teilt in Einzeldateien, byteweise wie ein Einzel-jq (sonst spielte das naechste Update alles neu
  # ein; Test tests/mock_runtime/zweitlauf_cases.sh), dazu unter .fp/ je Datei Kontext-Zeile + Inhalt fuer einen sha256sum-Lauf.
  # Zeitplan-Platzhalter nur als exakte Strings (kein sed: ein Cron enthaelt '/'). Eingangs-ids, App-Pfad und Kontext ueber die
  # Umgebung, nie im argv (/proc/<pid>/cmdline ist fuer jeden lesbar, environ nicht).
  local ctx; ctx="$(_wf_deploy_context)"
  mkdir -p "$staging/.fp"
  if ! WF_ING_MAPS="$ing_maps" WF_APP_PATH="$app_path" jq -r --argjson map "$remap_json" --argjson cfg "$cfg_map" --argjson opt "$opt_creds" '
      (input_filename | sub("^.*/"; "")) as $base | (($ENV.WF_ING_MAPS | fromjson)[$base] // {}) as $ing | $ENV.WF_APP_PATH as $app
      | ("\u001e" + $base), (walk(
          if (type == "object") and (has("credentials")) and ((.credentials | type) == "object")
          then (.credentials |= (map_values(
                 if (type == "object") and (.id != null) and ($map[.id] != null)
                 then .id = $map[.id] else . end)
                 | with_entries(select(((.value | type) == "object") and ((.value.id // "") as $i | $opt | index([$i])) | not)))) | if .credentials == {} then del(.credentials) else . end
          elif (type == "string") and ($cfg[.] != null) then $cfg[.]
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
    # note statt warn: Ein Unter-Workflow kann erst mit einem spaeteren Paket kommen — provision.sh holt das per
    # activate_inactive_workflows nach; was dann noch fehlt, meldet jenes.
    note "${#pending[@]} Workflow(s) nach $pass Pass/Pässen nicht published (ggf. Sub-Workflows noch nicht da): ${pending[*]}"
  fi
  ok "Scope '$scope' deployed: $n_import neu eingespielt, $((${#publish_ids[@]} - ${#import_ids[@]})) nur (neu) veröffentlicht, $n_skip unverändert ($activated published/aktiviert)."
  # Kein Deploy-Restart (id-stabile Credentials + Deaktivieren vor dem Import; s. Kopf-Kommentar) — ausser
  # retire_workflows entfernt einen stillgelegten Workflow mit eigenem aktiven Ausloeser, oder ein laufender
  # Ausloeser liess sich vor dem Import nicht abmelden.
  retire_stale "$scope" "${all_ids[@]}"   # startet n8n auch neu, wenn ein Ausloeser nicht abgemeldet werden konnte
  if [ "${DEPLOY_STRICT_ACTIVATE:-0}" = 1 ] && [ "${#lost[@]}" -gt 0 ]; then return 1; fi
  return 0
}
