# wf_publish_order.sh — die Reihenfolge, in der deploy_workflows.sh und activate_inactive_workflows Workflows veroeffentlichen.
# Gesourct von deploy_workflows.sh. Nutzt wf_index_rows (seed_data.sh, Spalte subs von wf_index_build).

# _wf_publish_order <id…> — die Kennungen als Zeilen, jeder aufgerufene Unter-Workflow vor seinem Aufrufer (Spalte subs des
#   Index, wf_index_build). n8n lehnt das Veroeffentlichen ab und protokolliert "Workflow activation failed sub-workflow
#   validation", solange ein aufgerufener Unter-Workflow nicht veroeffentlicht ist; der Import setzt jeden eingespielten
#   Workflow auf unveroeffentlicht, also stehen Aufrufer und Aufgerufener zugleich an. Tiefensuche in Eingabe-Reihenfolge;
#   als Ziel zaehlt nur, was in der Eingabe steht (alles andere ist schon veroeffentlicht); eine Schleife im Aufrufgraphen
#   bricht die Besuchs-Marke. Index nicht lesbar oder Ergebnis unvollstaendig -> Eingabe unveraendert (die Wiederhol-Schleife der
#   Aufrufer faengt es), nie eine Kennung verlieren.
_wf_publish_order() {
  local rows out
  [ "$#" -gt 0 ] || return 0
  rows="$(wf_index_rows)" || { printf '%s\n' "$@"; return 0; }
  out="$({ printf '%s\n' "$rows"; printf '\036%s\n' "$@"; } | awk -F'\037' '
    index($0, "\036") == 1 { want[substr($0, 2)] = 1; order[++n] = substr($0, 2); next }
    { subs[$3] = $6 }
    function visit(id,   k, m, d) {
      if (id in seen) return
      seen[id] = 1
      m = split(subs[id], d, ",")
      for (k = 1; k <= m; k++) if (d[k] in want) visit(d[k])
      print id
    }
    END { for (i = 1; i <= n; i++) visit(order[i]) }')" || out=''
  if [ "$(printf '%s\n' "$out" | grep -c .)" -eq "$(printf '%s\n' "$@" | awk '!seen[$0]++' | wc -l)" ]; then printf '%s\n' "$out"; else printf '%s\n' "$@"; fi
}
