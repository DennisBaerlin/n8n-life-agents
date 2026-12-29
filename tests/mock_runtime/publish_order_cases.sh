# publish_order_cases.sh — Faelle PO*: der Installer veroeffentlicht Workflows so, dass jeder aufgerufene Unter-Workflow vor seinem
# Aufrufer dran ist (n8n lehnt sonst ab und schreibt "Workflow activation failed sub-workflow validation" ins Protokoll).
# Eingebunden von cases.sh (dieselben Attrappen, $W, $ROOT, eq). Echt sind Index (wf_index_build), Ordnung (_wf_publish_order),
# deploy_workflows und activate_inactive_workflows; ersetzt ist nur der Veroeffentlichen-Aufruf: po_publish lehnt wie n8n ab, wenn ein
# Unter-Workflow nicht veroeffentlicht ist, und zaehlt die Ablehnungen. Die Verweise liest die Attrappe mit einem eigenen jq-Ausdruck
# aus der Workflow-Datei (po_refs), nicht aus dem Index des Produktivcodes.
# real-path-test: .github/workflows/genericity.yml (compose-stack-cold, Schritt "Assert the stack": das n8n-Protokoll der Erstinstallation
# enthaelt keine Zeile "failed sub-workflow validation")
# shellcheck shell=bash disable=SC2030,SC2031,SC2034,SC2154,SC2329,SC2016  # Attrappen-Funktionen ruft der Lib-Code; fails/W/ROOT setzt cases.sh

# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/seed_data.sh"
# shellcheck source=/dev/null
. "$ROOT/provisioning/lib/deploy_workflows.sh"

PO="$W/po"; rm -rf "$PO"; mkdir -p "$PO"
PO_REPO="$PO/repo"; mkdir -p "$PO_REPO/packages/core/workflows"

#   p = source parameter (nicht aus der Datenbank), b = source leer (zaehlt wie database), t = Agenten-Werkzeug (toolWorkflow, prueft n8n nicht)
#   p = source parameter (nicht aus der Datenbank), t = Agenten-Werkzeug (toolWorkflow, prueft n8n nicht)
po_node() {
  local kind="$1" ref="$2" n="$3" type='n8n-nodes-base.executeWorkflow' extra='' wid
  case "$kind" in
    v) wid="{\"__rl\":true,\"value\":\"$ref\",\"mode\":\"id\"}" ;;
    s) wid="\"$ref\"" ;;
    e) wid='{"__rl":true,"value":"={{ $json.workflow_id }}","mode":"id"}' ;;
    d) wid="\"$ref\""; extra=',"disabled":true' ;;
    p) extra=",\"parameters\":{\"source\":\"parameter\",\"workflowId\":\"$ref\"}" ;;
    b) extra=",\"parameters\":{\"source\":\"\",\"workflowId\":\"$ref\"}" ;;
    t) wid="{\"__rl\":true,\"value\":\"$ref\",\"mode\":\"id\"}"; type='@n8n/n8n-nodes-langchain.toolWorkflow' ;;
  esac
  if [ "$kind" = p ] || [ "$kind" = b ]; then printf '{"id":"n%s","name":"c%s","type":"%s"%s}' "$n" "$n" "$type" "$extra"
  else printf '{"id":"n%s","name":"c%s","type":"%s","parameters":{"workflowId":%s}%s}' "$n" "$n" "$type" "$wid" "$extra"; fi
}
# po_wf <ordner> <id> <name> [art:ziel ...] — <id>-<name>.json mit je einem Aufruf-Knoten je Angabe
po_wf() {
  local d="$1" id="$2" name="$3" nodes='' i=0 k; shift 3
  for k in "$@"; do i=$((i + 1)); nodes="${nodes}${nodes:+,}$(po_node "${k%%:*}" "${k#*:}" "$i")"; done
  printf '{"id":"%s","name":"%s","nodes":[%s]}' "$id" "$name" "$nodes" > "$d/$id-$name.json"
}
# Die festen Unter-Workflow-Kennungen, die n8n beim Veroeffentlichen prueft (nur executeWorkflow, nicht ausgeschaltet, source leer
# oder database, kein Ausdruck); eigener Ausdruck, damit der Test nicht denselben Fehler teilt wie wf_index_build.
PO_REFS_JQ='.nodes[]? | select(.type == "n8n-nodes-base.executeWorkflow" and .disabled != true and ((.parameters.source // "") | . == "" or . == "database"))
  | (.parameters.workflowId.value? // .parameters.workflowId) | strings | select(startswith("=") | not)'
# po_load <ziel-datei> <verzeichnis-glob> — "<id>\t<ziel,ziel>" je Workflow-Datei (ein jq-Lauf; Dateien mit _ vorn zaehlen nicht)
po_load() {
  local out="$1" f files=()
  # shellcheck disable=SC2231  # $2 ist ein Glob mit Platzhaltern im Pfad, darf nicht gequotet werden
  for f in $2/*.json; do case "${f##*/}" in _*) ;; *) [ -f "$f" ] && files+=("$f") ;; esac; done
  jq -r '.id + "\t" + ([ '"$PO_REFS_JQ"' ] | join(","))' "${files[@]}" > "$out"
}
# po_publish <publish|unpublish> <id> … — Attrappe von n8n_set_published; Zustand in Dateien (die Faelle laufen in Unterschalen).
#   PO_REFSFILE = Ergebnis von po_load. Eine Kennung ohne Datei gilt als nicht vorhanden (n8n: Ziel existiert nicht).
po_publish() {
  [ "$1" = publish ] || return 0
  local id="$2" refs ref
  refs="$(awk -F'\t' -v i="$id" '$1 == i { f = 1; print $2 } END { exit !f }' "$PO_REFSFILE")" || { echo "$id" >> "$PO/rejected"; return 1; }
  for ref in ${refs//,/ }; do
    [ "$ref" = "$id" ] && continue
    if ! grep -qx "$ref" "$PO/pub"; then echo "$id" >> "$PO/rejected"; return 1; fi
  done
  echo "$id" >> "$PO/pub"
  return 0
}
po_reset() { : > "$PO/pub"; : > "$PO/rejected"; }
po_n() { wc -l < "$PO/$1" | tr -d ' '; }

# Feindlicher Mini-Baum: Die Reihenfolge der Dateinamen (Byte-Reihenfolge) bringt jeden Aufrufer vor seinen Unter-Workflow.
po_wf "$PO_REPO/packages/core/workflows" a1Top core.main_top v:b1Mid
po_wf "$PO_REPO/packages/core/workflows" a2Top core.cron_x v:c1Leaf s:b1Mid
po_wf "$PO_REPO/packages/core/workflows" b1Mid core.sub_mid v:c1Leaf
po_wf "$PO_REPO/packages/core/workflows" c1Leaf core.sub_leaf
po_wf "$PO_REPO/packages/core/workflows" d1Free core.cron_free
PO_REFSFILE="$PO/refs.mini"; po_load "$PO_REFSFILE" "$PO_REPO/packages/*/workflows"

# Die Attrappe hat Zaehne: in Dateireihenfolge lehnt sie ab, in Aufruf-Reihenfolge nicht.
po_try() ( po_reset; local id; for id in "$@"; do po_publish publish "$id" || true; done; printf '%s|%s' "$(po_n rejected)" "$(po_n pub)" )
eq PO.attrappe-lehnt-ab 'a1Top' "$(po_try a1Top >/dev/null; cat "$PO/rejected")"
eq PO.attrappe-dateireihenfolge '3|2' "$(po_try a1Top a2Top b1Mid c1Leaf d1Free)"
eq PO.attrappe-aufruf-reihenfolge '0|5' "$(po_try c1Leaf b1Mid a1Top a2Top d1Free)"

# --- Index: Spalte 6 (subs) ---------------------------------------------------------------------------------------------------
PO_IX="$PO/ix"; mkdir -p "$PO_IX/packages/core/workflows"
po_wf "$PO_IX/packages/core/workflows" wfA core.a v:wfB s:wfC e:x d:wfD p:wfE t:wfF v:wfB b:wfG
po_wf "$PO_IX/packages/core/workflows" wfB core.b
printf '{"id":"wfZ","name":"core.skipped","nodes":[]}' > "$PO_IX/packages/core/workflows/_wfZ-core.skipped.json"
po_ix() ( REPO_ROOT="$PO_IX"; unset WF_INDEX_FILE; wf_index_build | awk -F'\037' '{print $2 "|" $3 "|" $4 "|" $5 "|" $6}' )
eq PO.index-spalten-und-subs $'core.a|wfA|0|0|wfB,wfC,wfG\ncore.b|wfB|0|0|' "$(po_ix)"
po_ix_ids() ( REPO_ROOT="$PO_IX"; unset WF_INDEX_FILE; _collect_workflow_name_ids | paste -sd, )
eq PO.index-name-id-liste-unveraendert $'core.a	wfA,core.b	wfB' "$(po_ix_ids)"

# --- Ordnung ------------------------------------------------------------------------------------------------------------------
# Index von Hand: <pfad> <name> <id> <tg> <app> <subs>, getrennt durch \x1f
po_idx_file() {   # po_idx_file <id=subs>... -> Index-Datei
  local f="$PO/idx.rows" row; : > "$f"
  for row in "$@"; do printf 'p/%s.json\037n.%s\037%s\0370\0370\037%s\n' "${row%%=*}" "${row%%=*}" "${row%%=*}" "${row#*=}" >> "$f"; done
  printf '%s' "$f"
}
po_order() ( WF_INDEX_FILE="$(po_idx_file "${PO_ROWS[@]}")"; _wf_publish_order "$@" | paste -sd' ' )
PO_ROWS=(A=B B=C C=); eq PO.ordnung-kette-in-aufruf-reihenfolge 'C B A' "$(po_order A B C)"
eq PO.ordnung-kette-umgekehrt-eingegeben 'C B A' "$(po_order C B A)"
eq PO.ordnung-kette-gemischt 'C B A' "$(po_order B A C)"
PO_ROWS=("A=B,C" B=D C=D D=); eq PO.ordnung-raute 'D B C A' "$(po_order A B C D)"
PO_ROWS=("A=X,B" B=); eq PO.ordnung-ziel-ausserhalb-der-menge-zaehlt-nicht 'B A' "$(po_order A B)"
PO_ROWS=(A=B B=); eq PO.ordnung-unbekannte-kennung-bleibt 'Z B A' "$(po_order Z A B)"
PO_ROWS=(P=Q Q=P); eq PO.ordnung-schleife-endet-jede-kennung-einmal 'Q P' "$(po_order P Q)"
PO_ROWS=(S=S); eq PO.ordnung-selbstaufruf 'S' "$(po_order S)"
PO_ROWS=(I1= I2= I3=); eq PO.ordnung-ohne-kanten-bleibt-eingabe 'I3 I1 I2' "$(po_order I3 I1 I2)"
PO_ROWS=(A=B B=); eq PO.ordnung-leere-eingabe-nichts '' "$(po_order)"
PO_ROWS=(A=B B=); eq PO.ordnung-doppelte-kennung-bleibt-geordnet 'B A' "$(po_order A B A)"
eq PO.ordnung-index-unlesbar-eingabe-bleibt 'A B' "$( wf_index_rows() { return 1; }; _wf_publish_order A B | paste -sd' ' )"

# --- Aufrufer: deploy_workflows und activate_inactive_workflows -------------------------------------------------------------------
po_deploy() (   # -> "<abgelehnt>|<veroeffentlicht>"
  local r="$PO/dep"; rm -rf "$r"; mkdir -p "$r/in"; po_reset; rm -f "$PO/hitl"
  printf 'INGRESS_ID_KEY=test-fake-ingress-key\n' > "$r/core.env"; : > "$ZL/jq.log"
  zl_deploy_stubs "$r"; _hitl_chat_approval() { : > "$PO/hitl"; _HITL_CHAT_APPROVAL_VAL=true; }
  REPO_ROOT="${1:-$PO_REPO}"
  _wf_live_versions() { :; }; n8n_cli_env() { return 0; }
  n8n_set_published() { po_publish "$@"; }
  deploy_workflows core >> "$PO/log" 2>&1
  printf '%s|%s' "$(po_n rejected)" "$(po_n pub)"
)
eq PO.deploy-ohne-abgelehnten-versuch '0|5' "$(po_deploy)"
# Ob Bestätigungen den Server erreichen, prüft und bemängelt der Installer nur, wenn ein Ablauf noch welche stellt.
eq H.ohne-platzhalter-keine-warnung nein "$([ -e "$PO/hitl" ] && echo ja || echo nein)"
PO_HI="$PO/hi"; mkdir -p "$PO_HI/packages/core/workflows"; printf '{"id":"h1","name":"core.main_h","nodes":[{"id":"n1","parameters":{"chatApproval":"__HITL_CHAT_APPROVAL__"}}]}' > "$PO_HI/packages/core/workflows/h1-core.main_h.json"
po_deploy "$PO_HI" >/dev/null; eq H.mit-platzhalter-geprueft ja "$([ -e "$PO/hitl" ] && echo ja || echo nein)"

po_activate() (   # -> "<abgelehnt>|<veroeffentlicht>"
  po_reset
  REPO_ROOT="$PO_REPO"; unset WF_INDEX_FILE
  _wf_live_pages() { printf '%s\n' a1Top a2Top b1Mid c1Leaf d1Free; }
  n8n_set_published() { po_publish "$@"; }
  activate_inactive_workflows >> "$PO/log" 2>&1
  printf '%s|%s' "$(po_n rejected)" "$(po_n pub)"
)
eq PO.activate-ohne-abgelehnten-versuch '0|5' "$(po_activate)"
# Ein stillgelegter Ablauf, den n8n noch nicht löschen ließ, bleibt aus: Der alte Verteiler zöge sonst die Nachrichten wieder an sich.
printf '{"name":"core","retired_workflows":{"list":[{"id":"a1Top","name":"core.main_top"}]}}' > "$PO_REPO/packages/core/manifest.json"
eq PO.activate-laesst-stillgelegtes-aus '0|4|0' "$(po_activate)|$(grep -c a1Top "$PO/pub")"; rm "$PO_REPO/packages/core/manifest.json"

# --- Echter Baum (Erstinstallation: jede Datei, auch Test-Harnesses) --------------------------------------------------------------
# Faengt eine Verweisform, die der Index nicht sieht, und eine Schleife im Aufrufgraphen. Ohne Dateien (Kopierliste von
# scripts/dev/runtime_test.ps1) wuerde der Fall leer gruen: darum die Mindestzahl.
PO_REAL_N="$(find "$ROOT"/packages -path "*/workflows/*.json" ! -name "_*" -type f 2>/dev/null | wc -l | tr -d " ")"
# Stehen in doubleForm die Abläufe, die in n8n bleiben, gilt genau diese Liste.
PO_SOLL="$(jq -r '(.doubleForm // [])[]' "$ROOT/scripts/build/layout_lint_allowlist.json" 2>/dev/null | LC_ALL=C sort | paste -sd,)"
if [ -n "$PO_SOLL" ]; then eq PO.echter-baum-genau-die-liste "$PO_SOLL" "$(jq -r .name "$ROOT"/packages/*/workflows/[!_]*.json | LC_ALL=C sort | paste -sd,)"
elif [ "$PO_REAL_N" -ge 50 ]; then pass PO.echter-baum-dateien-vorhanden; else fail PO.echter-baum-dateien-vorhanden "nur $PO_REAL_N Workflow-Dateien unter $ROOT/packages/*/workflows (>= 50 erwartet)"; fi
po_real() (   # po_real <dateireihenfolge|ordnung> -> "<abgelehnt>|<veroeffentlicht>|<dateien>"
  po_reset
  REPO_ROOT="$ROOT"; unset WF_INDEX_FILE; PO_REFSFILE="$PO/refs.real"; po_load "$PO_REFSFILE" "$ROOT/packages/*/workflows"
  local ids id
  ids="$(wf_index_build | awk -F'\037' '{n = split($1, p, "/"); print p[n] "\t" $3}' | LC_ALL=C sort | cut -f2)"
  # shellcheck disable=SC2086  # Kennungen sind [A-Za-z0-9], Wort-Splitting gewollt
  if [ "$1" = ordnung ]; then ids="$(_wf_publish_order $ids)"; fi
  for id in $ids; do po_publish publish "$id" || true; done
  printf '%s|%s' "$(po_n rejected)" "$(po_n pub)"
)
PO_REAL_ALT="$(po_real dateireihenfolge)"
if [ "${PO_REAL_ALT%%|*}" -gt 0 ]; then pass PO.echter-baum-dateireihenfolge-wird-abgelehnt; else fail PO.echter-baum-dateireihenfolge-wird-abgelehnt "Attrappe lehnt nie ab: '$PO_REAL_ALT'"; fi
PO_REAL_NEU="$(po_real ordnung)"
eq PO.echter-baum-ohne-abgelehnten-versuch "0|${PO_REAL_NEU#*|}" "$PO_REAL_NEU"
eq PO.echter-baum-alle-veroeffentlicht "$PO_REAL_N" "${PO_REAL_NEU#*|}"

# Erstinstallation in Scopes wie provision.sh: erst `deploy_workflows core`, dann je Paket; Aufgerufene aus frueheren Scopes sind schon
# veroeffentlicht. Der Scope folgt dem Namen (_wf_name_matches), nicht dem Verzeichnis. Haelt die Annahme, dass ein Core-Workflow keinen
# Paket-Workflow aufruft (sonst lehnte n8n im Core-Durchgang ab).
po_scopes() (   # -> "<abgelehnt>|<veroeffentlicht>"
  po_reset
  REPO_ROOT="$ROOT"; unset WF_INDEX_FILE; PO_REFSFILE="$PO/refs.real"; po_load "$PO_REFSFILE" "$ROOT/packages/*/workflows"
  local rows mf pkg noncore; noncore="$(_wf_noncore_agents)"
  rows="$(wf_index_build | awk -F'\037' '{n = split($1, p, "/"); print p[n] "\t" $2 "\t" $3}' | LC_ALL=C sort | cut -f2-)"
  po_scope() {   # po_scope <agents-csv|-> — die Workflows dieses Scopes (- = Core: keinem Paket gehoerig), geordnet veroeffentlichen
    local ids='' nm i
    while IFS=$'\t' read -r nm i; do
      if [ "$1" = - ]; then _wf_name_matches "$nm" "$noncore" || ids="$ids $i"
      else _wf_name_matches "$nm" "$1" && ids="$ids $i"; fi
    done <<< "$rows"
    # shellcheck disable=SC2086  # Kennungen sind [A-Za-z0-9], Wort-Splitting gewollt
    for i in $(_wf_publish_order $ids); do po_publish publish "$i" || true; done
  }
  po_scope -
  for mf in "$ROOT"/packages/*/manifest.json; do
    pkg="$(jq -r '.name // empty' "$mf")"; { [ -n "$pkg" ] && [ "$pkg" != core ]; } || continue
    po_scope "$(_wf_pkg_agents "$pkg")"
  done
  printf '%s|%s' "$(po_n rejected)" "$(po_n pub)"
)
PO_SCOPES="$(po_scopes)"
eq PO.echter-baum-in-scopes-ohne-abgelehnten-versuch "0|$PO_REAL_N" "$PO_SCOPES"
