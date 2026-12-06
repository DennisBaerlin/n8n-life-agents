# shellcheck shell=bash
# PreToolUse-Tor vor den Shell- und Datei-Waechtern. Laden per `source` aus .claude/settings.json (die Bash, die das Hook-
# Kommando ohnehin ausfuehrt, entscheidet; kein zweiter Prozess). Argument: shell (Bash|PowerShell) oder edit (Edit|Write|
# NotebookEdit). ASCII-only.
# Warum: der PowerShell-Start ist der teure Teil eines Hook-Aufrufs (Messung: scripts/dev/hook_timing.ps1). Das Tor ueberspringt
# nur Aufrufe, die nachweislich keinen Waechter betreffen; sonst startet es eine PowerShell (lib/guard_dispatch.ps1), die die
# Waechter mit unveraenderter Logik nacheinander fragt. Vor der Entscheidung laeuft kein externes Programm (read, [[ =~ ]],
# Parameter-Ersetzung).
# Ein shell-Aufruf wird nur uebersprungen, wenn alles gilt:
#   (1) Eingabe unter 8000 Zeichen, kein \u-Escape, genau ein JSON-Schluessel "command" mit String-Wert. Nur er zaehlt: jede
#       Sperre der Waechter beginnt beim Befehlstext; ohne lesbares JSON pruefen sie den rohen Text, dann volle Pruefung.
#   (2) der Befehl hat nur Zeichen aus [A-Za-z0-9 _./:=,#'|;<>-] und die JSON-Escapes \\ \" \n \r \t \/. Damit fallen
#       Variablen, & und &&, $(...), Verkettung mit +, Klammern, Globs, Here-Strings, Backtick und Nicht-ASCII (auch die
#       Zeichen, die .NET bei -match wie ASCII-Buchstaben faltet) immer in die volle Pruefung; ohne ~ auch Windows-
#       Kurznamen (NO_PUS~1.TXT), mit denen eine Umleitung sonst ein geschuetztes Ziel ohne Schluesselwort erreicht.
#       ; | < > bleiben erlaubt: jedes Ziel einer Umleitung und jedes Programm hinter | prueft (3) wie den Rest des Befehls.
#   (3) ohne Escapes, Quotes und Backslashes (das loest gi''t, g\it, Zeilenfortsetzung auf) kein Wort aus GG_WORDS,
#       ohne Gross-/Kleinschreibung, auch mitten im Wort. Lieber zu oft voll pruefen als einmal zu wenig.
# Ein edit-Aufruf wird uebersprungen, wenn tool_name Edit/Write/NotebookEdit ist und ausserhalb von transcript_path und cwd
#   weder "app" noch "grant" noch "stamp" noch ein Kurzname (~1) vorkommt: jede Sperre von enforce_app_window und
#   dev_cycle_guard (Pruefstempel) fuer diese Werkzeuge braucht eins davon.
#   Andere Eingaben laufen wie shell. (Die Woerter archiv, handover, lead_session und leitung-stand stehen fuer die Sprint-Ende-Sperre
#   sprint_end_guard.ps1; leitung-stand fuer die Zeile "Sprint:" des Stands, ein Sprint zur Zeit.)
# Startet der Verteiler nicht oder endet er mit Fehler: deny (fail-closed). Test: scripts/dev/guard_gate_test.ps1.

IFS= read -r -d '' GG_IN
GG_MODE=${1:-shell}
GG_DIR=${BASH_SOURCE[0]%[/\\]*}
[[ $GG_DIR == "${BASH_SOURCE[0]}" ]] && GG_DIR=.
GG_WORDS='git|gh|push|tag|commit|stamp|scp|sftp|ftp|rsync|pscp|plink|curl|wget|invoke|irm|iwr|iex|icm|grant|sh|bash|cmd|com|bat|vbs|wsf|wscript|cscript|exe|ps1|psm1|py|js|powershell|pwsh|wsl|node|perl|ruby|php|docker|npm|npx|pnpm|yarn|make|eval|exec|source|xargs|env|start|alias|function|base64|encod|n8n_test|orch_test|e2e_test|judge_eval|multiturn_test|monitor_probe|llm_pause_probe|reset_dev_instance|conversation_test|build|app|locales|manifest|archiv|handover|lead_session|leitung-stand'

# Exit 0 = sicher harmlos (ueberspringen), sonst volle Pruefung.
gg_skip() {
  local LC_ALL=C raw=$1 rest cmd norm n=0
  local str='"(([^"\\]|\\.)*)"'
  local edit_tool='[{,][[:space:]]*"tool_name"[[:space:]]*:[[:space:]]*"(Edit|Write|NotebookEdit)"'
  local paths='[{,][[:space:]]*"(transcript_path|cwd)"[[:space:]]*:[[:space:]]*'"$str"
  local key='[{,][[:space:]]*"command"[[:space:]]*:'
  local safe='^([A-Za-z0-9 _./:=,#|;<>'"'"'-]|\\[\\"nrt/])*$'
  local bs2=$'\\\\'
  (( ${#raw} < 8000 )) || return 1
  # Ein Hintergrund-Aufruf (Wache?) wird nie uebersprungen: die Wach-Sperre (enforce_wait_bound) erkennt Wartebefehle auch ohne Schluesselwort ('sleep 600').
  [[ $raw == *run_in_background* ]] && return 1
  # \u-Escape erst nach Entfernen der \\-Paare suchen und mit Gross-/Kleinschreibung: C:\\Users ist keins.
  rest=${raw//"$bs2"/}
  [[ $rest == *'\u'* ]] && return 1
  shopt -s nocasematch
  if [[ $GG_MODE == edit && $raw =~ $edit_tool ]]; then
    while [[ $raw =~ $paths ]]; do raw=${raw/"${BASH_REMATCH[0]}"/,}; done
    [[ $raw =~ app|grant|stamp|archiv|handover|lead_session|leitung-stand|~[0-9] ]] && return 1
    return 0
  fi
  rest=$raw
  while [[ $rest =~ $key ]]; do n=$((n + 1)); rest=${rest#*"${BASH_REMATCH[0]}"}; done
  (( n == 1 )) || return 1
  [[ $raw =~ ${key}[[:space:]]*${str} ]] || return 1
  cmd=${BASH_REMATCH[1]}
  [[ $cmd =~ $safe ]] || return 1
  # Escapes von links nach rechts: zuerst die \\-Paare, dann die uebrigen; Quotes zuletzt.
  norm=${cmd//"$bs2"/}
  norm=${norm//'\n'/}; norm=${norm//'\r'/}; norm=${norm//'\t'/}; norm=${norm//'\"'/}; norm=${norm//'\/'/}
  norm=${norm//\'/}
  [[ $norm =~ $GG_WORDS ]] && return 1
  return 0
}

if gg_skip "$GG_IN"; then exit 0; fi
# Der Verteiler schreibt immer etwas ('{}' = keine Entscheidung). Leer heisst: er lief nicht zu Ende (ein exit 0 vor der
# Ausgabe). Die Ausgabe allein reicht nicht: pwsh -File mit fehlender Datei schreibt seine Hilfe auf stdout und endet mit 64.
GG_OUT=''
[[ -f $GG_DIR/lib/guard_dispatch.ps1 ]] && GG_OUT=$(pwsh -NoProfile -ExecutionPolicy Bypass -File "$GG_DIR/lib/guard_dispatch.ps1" "$GG_MODE" <<<"$GG_IN")
GG_RC=$?
if (( GG_RC != 0 )) || [[ -z $GG_OUT ]]; then
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Die Sperr-Pruefung (.claude/hooks/lib/guard_dispatch.ps1) ist nicht gelaufen (Exit %s). Ohne Pruefung keine Freigabe: der Leitung melden, nicht umgehen."}}' "$GG_RC"
  exit 0
fi
[[ $GG_OUT == '{}' ]] || printf '%s' "$GG_OUT"
exit 0
