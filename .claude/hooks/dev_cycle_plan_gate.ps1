#Requires -Version 7.6
# PreToolUse-Hook (ExitPlanMode): drei deterministische Marker, bevor der Owner einen Plan sieht; jeder Plan,
# auch ein kleiner in wenigen Saetzen (Skill /build-feature 2). "Plan-Reviewer: <Ergebnis>" traegt das Ergebnis
# der Pruefung Plan (kurz oder voll); ein Wert, der mit nicht/ausstehend/kein/offen/fehlt/todo/tbd/- beginnt, ist kein
# Ergebnis, ausser in der Form eines Ergebnisses ohne Fund ("Keine Meldung", "Keine offenen Funde", "Kein Befund", "Offene
# Funde: 0", "nichts gefunden") ohne Nachsatz wie "bisher" oder "noch". Ein frei erfundenes Ergebnis erkennt der Hook nicht.
# "Vorhandenes: <Fund oder Suche>" nennt, was es im Repo schon gibt. Jeder Wert steht in derselben Zeile wie sein Marker.
# Fehlt etwas -> deny: Claude bekommt den Grund als Tool-Fehler, ergaenzt die Zeile ehrlich und legt erneut vor.
# deny statt ask: ein Hook-'ask' wird in der VS-Code-Erweiterung unter bypassPermissions still
# durchgewinkt (GH #77212); 'deny' gilt laut Doku in jedem Modus.
# Zusaetzlich eine Zeile "Denkstufe: medium|high - <Grund>" (high nur mit Grund).
# Plan-Quelle: Claude Code speist den Plan-Text vor dem Hook-Aufruf als tool_input.plan ein (+ planFilePath).
# Fehlt plan, liest der Hook planFilePath; fehlt beides -> deny (Waechter stirbt nie still - Muster doc_lint
# Selbst-Asserts). Marker-Formen: "Plan-Reviewer: x", "**Plan-Reviewer:** x", "**Plan-Reviewer**: x",
# "## Plan-Reviewer: x", Bullet/Blockquote, Tabellenzelle "| Plan-Reviewer | x |".
# Kein jq -> native ConvertFrom-Json. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
$ErrorActionPreference = 'Stop'
function Block-PlanExit([string]$Reason) {
  $out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } } | ConvertTo-Json -Compress -Depth 5
  Write-Output $out
  exit 0
}
$raw = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()
try { $j = $raw | ConvertFrom-Json } catch { exit 0 }
$plan = ''
if ($j.tool_input -and $j.tool_input.plan) { $plan = [string]$j.tool_input.plan }
if (-not $plan -and $j.tool_input -and $j.tool_input.planFilePath) {
  $p = [string]$j.tool_input.planFilePath
  if (Test-Path $p) { try { $plan = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) } catch { } }
}
if (-not $plan) {
  Block-PlanExit 'PLAN-GATE: Plan-Text nicht lesbar (weder tool_input.plan noch planFilePath nutzbar) - Hook-Eingabe hat sich geaendert; .claude/hooks/dev_cycle_plan_gate.ps1 an die aktuelle ExitPlanMode-Eingabe anpassen statt das Gate zu umgehen.'
}
$rv = [regex]::Match($plan, '(?im)^[ \t\-\*>#|]*Plan-Reviewer\**[ \t]*[:|]\**[ \t]*(\S.*)$')          # Marker (fett/Bullet/Heading/Tabelle)
if (-not $rv.Success) {
  Block-PlanExit 'PLAN OHNE REVIEW-ZEILE: jeder Plan traegt eine Zeile "Plan-Reviewer: <Ergebnis>" mit dem Ergebnis der Pruefung Plan (kurz: vier Fragen, eine Runde; voll bei riskanten Plaenen; Skill /review-plan). Pruefung fahren, Zeile ehrlich ergaenzen und erneut vorlegen.'
}
$val = $rv.Groups[1].Value.Trim(' ', '*', '|', "`t")
# Ergebnis-Form ohne Fund, aber ohne Nachsatz, der sie zum Platzhalter macht (bisher, noch, laeuft, ausstehend).
$isResult = $val -match '^(?i)(keine?\s+(offenen?\s+)?(meldung(en)?|funde?|befunde?)\b|offene\s+(funde|punkte)\s*:\s*(0|keine)\b|nichts\s+(gefunden|auff\S{1,2}llig)\S*)' -and
  $val -notmatch '(?i)\b(bisher|noch|l\S{1,2}uft|ausstehend)\b'
if ($val -match '^(?i)(nicht|ausstehend|kein(e|er)?\b|offen|fehlt|todo|tbd|[-\u2013\u2014])' -and -not $isResult) {
  Block-PlanExit 'KEIN PRUEF-ERGEBNIS: "Plan-Reviewer:" traegt das Ergebnis der Pruefung Plan, keinen Platzhalter (nicht, ausstehend, kein, offen, fehlt, todo, tbd). Jeder Plan durchlaeuft mindestens die kurze Pruefung (Skill /review-plan); Ergebnis eintragen und erneut vorlegen.'
}
if ($plan -notmatch '(?im)^[ \t\-\*>#|]*Vorhandenes\**[ \t]*[:|]\**[ \t]*\S') {
  Block-PlanExit 'PLAN OHNE VORHANDENES: jeder Plan traegt eine Zeile "Vorhandenes: <was im Repo schon da ist und erweitert wird, oder wonach und wo ohne Treffer gesucht wurde>" (Katalog der Analoge im Paket-Vertrag, Katalog der fn-Funktionen, scripts/lib; Skill /build-feature). Zeile ergaenzen und erneut vorlegen.'
}
# Denkstufe: die Leitung stellt die bauende Session bei der Plan-Abnahme danach ein (Skill /build-feature, /sprint-lead).
$dk = [regex]::Match($plan, '(?im)^[\s\-\*>#|]*Denkstufe\**\s*[:|]\**\s*(medium|high)\b(.*)$')
if (-not $dk.Success) {
  Block-PlanExit 'PLAN OHNE DENKSTUFE: jeder Plan traegt eine Zeile "Denkstufe: medium" oder "Denkstufe: high - <Grund>" (Skill /build-feature). Zeile ergaenzen und erneut vorlegen.'
}
if ($dk.Groups[1].Value -ieq 'high' -and $dk.Groups[2].Value -notmatch '[A-Za-z]{3}') {
  Block-PlanExit 'DENKSTUFE HIGH OHNE GRUND: "Denkstufe: high - <Grund>" nennt den Grund, den der Plan belegt (Skill /build-feature). Grund ergaenzen oder medium waehlen.'
}
exit 0
