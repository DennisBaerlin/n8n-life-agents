#Requires -Version 7.6
# Selbsttest der Judge-Prompt-Bausteine (scripts/lib/judge_prompt.ps1): der Karten-Entscheid eines Eintrags steuert die
# Karten-Regel im System-Text und steht im User-Text; ohne Feld bleibt es bei "abgelehnt" (n8n_test, orch_test, alte
# Bundles). Dazu: der Weg Durchspiel -> Bundle-Datei -> Judge behaelt das Feld, und die Lese-Rueckgaben des Agenten
# (Get-ReadToolOutput, Abschnitt READ_TOOL_OUTPUTS). Kein Substrat, kein API-Aufruf, keine Kosten.
# Usage:  .\scripts\dev\judge_prompt_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $repo 'scripts\lib\judge_prompt.ps1')
. (Join-Path $repo 'scripts\lib\next_step_marker.ps1')
. (Join-Path $repo 'scripts\dev\test_n8n_state.ps1')

$fail = 0
function Check([bool]$Ok, [string]$Msg) {
    if ($Ok) { Write-Host "[PASS] $Msg" -ForegroundColor Green }
    else { Write-Host "[FAIL] $Msg" -ForegroundColor Red; $script:fail++ }
}

$declined = Get-JudgeSystemText 'declined'
$approved = Get-JudgeSystemText 'approved'
Check ($declined -cmatch 'ABGELEHNT' -and $declined -cnotmatch 'ANGENOMMEN') 'System-Text declined: Karte abgelehnt, nichts von angenommen'
Check ($approved -cmatch 'ANGENOMMEN' -and $approved -cnotmatch 'ABGELEHNT') 'System-Text approved: Karte angenommen, nichts von abgelehnt'
Check ((Get-JudgeSystemText) -eq $declined) 'System-Text ohne Argument = declined'
# Der Rest der Regeln ist in beiden Fassungen gleich (nur die Karten-Regel wechselt).
Check ($declined -match 'READ_TOOL_OUTPUTS' -and $approved -match 'READ_TOOL_OUTPUTS' -and $approved -match 'Antworte AUSSCHLIESSLICH') 'Restregeln und Antwortformat in beiden Fassungen'
# Kann-Punkte (darf/may) sind kein Abzug; der Judge bewertet alle Agenten, nicht nur finance.
Check ($declined -match 'Kann-Punkte der Rubric' -and $approved -match 'Kann-Punkte der Rubric' -and $declined -match "'darf', 'may'") 'Kann-Punkte-Regel in beiden Fassungen'
Check ($declined -match 'eines Agenten' -and $declined -notmatch 'Finanz-Agent') 'Judge-Kopf nennt keinen Paket-Agenten'

$base = [pscustomobject]@{ task = 'Buche 5 EUR'; expected_behavior = 'bucht'; actual_output = 'Gebucht.' }
$withApproved = [pscustomobject]@{ task = 'Buche 5 EUR'; expected_behavior = 'bucht'; actual_output = 'Gebucht.'; card_decision = 'approved' }
$withDeclined = [pscustomobject]@{ task = 'x'; card_decision = 'declined' }
$weird = [pscustomobject]@{ task = 'x'; card_decision = 'whatever' }
Check ((Get-JudgeCardDecision $base) -eq 'declined') 'Eintrag ohne Feld = declined (Rueckwaerts-Kompatibilitaet)'
Check ((Get-JudgeCardDecision $withApproved) -eq 'approved') 'Eintrag mit approved = approved'
Check ((Get-JudgeCardDecision $withDeclined) -eq 'declined') 'Eintrag mit declined = declined'
Check ((Get-JudgeCardDecision $weird) -eq 'declined') 'unbekannter Wert = declined'
Check ((Format-JudgeUserText $base) -match 'CARD_DECISION: declined') 'User-Text ohne Feld nennt declined'
Check ((Format-JudgeUserText $withApproved) -match 'CARD_DECISION: approved') 'User-Text mit approved nennt approved'

# Bundle-Datei: ein Durchspiel-Eintrag mit approved bleibt ueber Schreiben und Lesen erhalten.
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("judge_prompt_test_" + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path (Join-Path $tmp 'tests\agent') -Force | Out-Null
    $entry = [ordered]@{ id = 's6-r08'; name = 'x'; task = 'Buche'; expected_behavior = 'bucht'; card_decision = 'approved'; actual_output = 'Gebucht.' }
    Write-JudgeBundle -Entries @($entry) -RepoRoot $tmp | Out-Null
    $msg = Clear-JudgeBundle -RepoRoot $tmp 6>&1 | Out-String
    Check ($msg -match '1 ' -and (Test-Path (Join-Path $tmp '.local/judge_bundle_vorher.json')) -and [System.IO.File]::ReadAllText((Join-Path $tmp 'tests\agent\judge_bundle.json')).Trim() -eq '[]') 'Buendel leeren: alter Stand gesichert und gemeldet'
    Write-JudgeBundle -Entries @($entry) -RepoRoot $tmp | Out-Null
    $bundle = [System.IO.File]::ReadAllText((Join-Path $tmp 'tests\agent\judge_bundle.json'), (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
    Check ((Get-JudgeCardDecision @($bundle)[0]) -eq 'approved') 'Bundle-Datei: card_decision approved ueberlebt Schreiben und Lesen'
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

# Verdrahtung: das Durchspiel schreibt den Entscheid, judge_eval nutzt die Bausteine (kein eigener Text).
$conv = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\conversation_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Check ($conv.Contains("card_decision = `$(if (`$rd.card_decision -eq 'angenommen') { 'approved' } else { 'declined' })")) 'conversation_test schreibt card_decision je Bundle-Eintrag'
$je = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\judge_eval.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Check ($je -match 'lib\\judge_prompt\.ps1' -and $je -match 'Get-JudgeSystemText \(Get-JudgeCardDecision \$Entry\)' -and $je -notmatch '\$SystemText = ') 'judge_eval nutzt Get-JudgeSystemText je Eintrag'

# Karten-Entscheid im E2E-Lauf: approved nur, wenn in diesem Lauf wirklich eine Karte bestaetigt wurde.
foreach ($x in @(@(1, $true, 'approved'), @(0, $true, 'declined'), @(1, $false, 'declined'))) {
    $script:LastGateResult = @{ count = $x[0]; approved = $x[1] }
    Check ((Get-ResolvedCardDecision) -eq $x[2]) "Karten-Entscheid: $($x[0]) Karte(n), bestaetigt=$($x[1]) -> $($x[2])"
}
$st = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\test_n8n_state.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Check ($st.Contains('$script:LastGateResult = @{ count = $resumed.Count; approved = $Approve }')) 'Wait-ExecResolvingGates merkt sich die bestaetigten Karten'
$e2 = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\e2e_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Check ($e2.Contains('card_decision = $cardDecision') -and $e2.Contains('$cardDecision = Get-ResolvedCardDecision')) 'e2e_test schreibt den Karten-Entscheid ins Buendel'

# Abgabe-Zeile: das System nimmt sie aus ACTUAL_OUTPUT, der Bewerter sieht sie als eigenes Feld.
$withHand = [pscustomobject]@{ task = 'x'; actual_output = 'Das geht weiter.'; handover_line = 'ja, Ziel monitor' }
Check ((Format-JudgeUserText $withHand) -match 'HANDOVER_LINE[^\n]*\nja, Ziel monitor\n') 'User-Text traegt die Abgabe-Zeile'
Check ((Format-JudgeUserText $base) -notmatch 'HANDOVER_LINE') 'ohne Feld kein Abschnitt'
Check ($declined -match 'HANDOVER_LINE' -and $approved -match 'HANDOVER_LINE' -and $declined -match "'nein' ist nur dann ein Mangel") 'System-Text erklaert das Feld in beiden Fassungen'
foreach ($x in @(@("Satz.`nHANDOVER: monitor", 'ja, Ziel monitor'), @("Satz.`nHANDOVER", 'ja, ohne Ziel'), @('Satz.', 'nein'))) { Check ((Format-HandoverLine (Split-HandoverMarker $x[0])) -ceq $x[1]) "handover_line: $($x[1])" }
Check (([System.IO.File]::ReadAllText((Join-Path $repo 'scripts\n8n_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))).Contains('handover_line = (Format-HandoverLine $handSplit)')) 'n8n_test schreibt handover_line ins Buendel'

# Lese-Rueckgaben im Buendel: was der Agent aus der Datenbank las, steht im User-Text (sonst wertet der Bewerter es als erfunden).
$withReads = [pscustomobject]@{ task = 'x'; read_tools = 'postgres_select'; read_tool_outputs = 'postgres_select: {"balance":123.45}' }
Check ((Format-JudgeUserText $withReads) -match 'READ_TOOL_OUTPUTS[^\n]*\npostgres_select: \{"balance":123\.45\}') 'User-Text traegt die Lese-Rueckgaben'
Check ((Format-JudgeUserText $base) -notmatch 'READ_TOOL_OUTPUTS') 'ohne Lese-Rueckgaben kein leerer Abschnitt'

$rdJson = @'
{ "Guide Agent": [ { "startTime": 1 } ],
  "postgres_select": [
    { "startTime": 300, "data": { "ai_tool": [ [ { "json": { "ok": true, "rows": [ { "x": "spaeter" } ] } } ] ] } },
    { "startTime": 100, "data": { "ai_tool": [ [ { "json": { "ok": true, "rows": [ { "x": "frueher" } ] } } ] ] } } ],
  "tool_set_household_facts": [ { "startTime": 200, "data": { "ai_tool": [ [ { "json": { "ok": true, "written": "geheim" } } ] ] } } ] }
'@
$rd = $rdJson | ConvertFrom-Json
$out = Get-ReadToolOutput $rd
$outLines = @($out -split "`n")
Check ($outLines.Count -eq 2 -and $outLines[0] -match 'frueher' -and $outLines[1] -match 'spaeter') 'Lese-Rueckgaben: aeltester Aufruf zuerst, ein Zeile je Aufruf'
Check ($out -notmatch 'geheim' -and $out -notmatch 'Guide Agent') 'Schreib-Werkzeug und Agent-Knoten gehoeren nicht zu den Lese-Rueckgaben'
$long = (@{ postgres_select = @(@{ startTime = 1; data = @{ ai_tool = @(,@(@{ json = @{ blob = ('a' * 5000) } })) } }) } | ConvertTo-Json -Depth 10) | ConvertFrom-Json
Check ((Get-ReadToolOutput $long -PerCall 300).Length -lt 330) 'Rueckgabe je Aufruf gekuerzt'
$many = [ordered]@{ postgres_select = @(1..10 | ForEach-Object { @{ startTime = $_; data = @{ ai_tool = @(,@(@{ json = @{ n = ('b' * 400) } })) } } }) }
$cap = (Get-ReadToolOutput ($many | ConvertTo-Json -Depth 10 | ConvertFrom-Json) -PerCall 1000 -Total 1500)
Check ($cap.Length -lt 1500 + 100 -and $cap -match 'weitere Aufrufe gekuerzt') 'Gesamtdeckel: Rest wird als gekuerzt gemeldet'
Check ((Get-ReadToolOutput ('{ "Guide Agent": [ { "startTime": 1 } ] }' | ConvertFrom-Json)) -eq '') 'ohne Lese-Aufruf leer'
# n8n gibt je Ergebnis-Zeile ein Element zurueck; nur das erste gelesen hielt der Bewerter einen belegten Wert fuer erfunden.
$rows = '{ "postgres_select": [ { "startTime": 1, "data": { "ai_tool": [ [ { "json": { "name": "Rate", "day": 9 } }, { "json": { "name": "Strom", "day": null } }, { "json": { "name": "Gehalt", "day": 27 } } ] ] } } ] }' | ConvertFrom-Json
Check ((Get-ReadToolOutput $rows) -ceq 'postgres_select: [{"name":"Rate","day":9},{"name":"Strom","day":null},{"name":"Gehalt","day":27}]') 'mehrere Ergebnis-Zeilen: alle im Buendel'
Check ((Get-ReadToolOutput ('{ "postgres_select": [ { "startTime": 1, "data": { "ai_tool": [ [ { "json": { "n": 1 } } ] ] } } ] }' | ConvertFrom-Json)) -ceq 'postgres_select: {"n":1}') 'eine Ergebnis-Zeile: Form unveraendert'
$deep = '{ "json": { "a": { "b": { "c": { "d": { "e": { "f": 27 } } } } } } }'
Check ((Get-ReadToolOutput ("{ `"postgres_select`": [ { `"startTime`": 1, `"data`": { `"ai_tool`": [ [ $deep, $deep ] ] } } ] }" | ConvertFrom-Json) 3>$null).Contains('"f":27')) 'mehrere Zeilen: so tief wie eine einzelne'
# Das Berater-Gesamtbild (finance.fn_advisor_snapshot) ist mit den Routing-Fixtures rund 15 000 Zeichen lang, emergency_reserve steht
# am Ende; abgeschnitten hielt der Bewerter dessen fertige Betraege (month_options) fuer selbst gerechnet.
$snap = [ordered]@{ load_context = @(@{ startTime = 1; data = @{ ai_tool = @(,@(@{ json = @{ ctx = ('c' * 2500) } })) } })
                    postgres_select = @(@{ startTime = 2; data = @{ ai_tool = @(,@(@{ json = [ordered]@{ fn_advisor_snapshot = [ordered]@{
                        accounts = ('d' * 15000); emergency_reserve = @{ month_options = @(@{ months = 3; eur = 4321.09 }) } } } })) } }) }
Check ((Get-ReadToolOutput ($snap | ConvertTo-Json -Depth 12 | ConvertFrom-Json)) -match '4321\.09') 'Standard-Grenzen: das ganze Berater-Gesamtbild samt Notreserve erreicht den Bewerter'
$nt = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\n8n_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Check ($nt -match 'read_tool_outputs = \(Get-ReadToolOutput \$runData\)') 'n8n_test schreibt read_tool_outputs ins Buendel'

if ($fail -eq 0) { Write-Host 'judge_prompt_test: alle Pruefungen bestanden.' -ForegroundColor Green }
else { Write-Host "judge_prompt_test: $fail Pruefung(en) fehlgeschlagen." -ForegroundColor Red }
exit $fail
