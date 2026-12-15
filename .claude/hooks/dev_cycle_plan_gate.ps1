#Requires -Version 7.6
# PreToolUse-Hook (ExitPlanMode): drei deterministische Marker, bevor der Owner einen Plan sieht; jeder Plan,
# auch ein kleiner in wenigen Saetzen (Skill /build-feature 2). "Plan-Reviewer: <Ergebnis>" traegt das Ergebnis
# der Pruefung Plan (kurz oder voll), "Vorhandenes: <Fund oder Suche>" nennt, was es im Repo schon gibt; beide mit
# einem Wert in derselben Zeile. Der Hook faengt nur das Vergessen der Zeilen ab und prueft kein Ergebnis; ob es
# stimmt, belegt im Paket der Beleg aus sprint_evidence.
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
# Wert eines Markers in derselben Zeile (fett, Aufzaehlung, Ueberschrift, Tabelle); $null ohne Zeile, '' ohne Wert.
function Get-MarkerValue([string]$Name) {
  $m = [regex]::Match($plan, "(?im)^[ \t\-\*>#|]*$Name\**[ \t]*[:|]\**[ \t]*(.*)$")
  if (-not $m.Success) { return $null }
  return $m.Groups[1].Value.Trim(' ', '*', '|', "`t", "`r")
}
if (-not (Get-MarkerValue 'Plan-Reviewer')) {
  Block-PlanExit 'PLAN OHNE REVIEW-ZEILE: jeder Plan traegt eine Zeile "Plan-Reviewer: <Ergebnis>" mit dem Ergebnis der Pruefung Plan in derselben Zeile (kurz: vier Fragen, eine Runde; voll bei riskanten Plaenen; Skill /review-plan). Pruefung fahren, Zeile ehrlich ergaenzen und erneut vorlegen.'
}
if (-not (Get-MarkerValue 'Vorhandenes')) {
  Block-PlanExit 'PLAN OHNE VORHANDENES: jeder Plan traegt eine Zeile "Vorhandenes: <was im Repo schon da ist und erweitert wird, oder wonach und wo ohne Treffer gesucht wurde>" mit dem Wert in derselben Zeile (Katalog der Analoge im Paket-Vertrag, Katalog der fn-Funktionen, scripts/lib; Skill /build-feature). Zeile ergaenzen und erneut vorlegen.'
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
