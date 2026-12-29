#Requires -Version 7.6
# Selbsttest der Bausteine der Verteiler-Faelle (scripts/lib/router_history.ps1): Agenten-Gedaechtnis aus router_history, echte Werkzeug-Eingabe
# fuer den Bewerter, Wiederholungen samt Zusammenfassung; dazu die Verdrahtung in conversation_test und e2e_test (Quarantaene, Buendel leeren).
# Kein Substrat, keine Kosten.
# Usage:  .\scripts\dev\router_history_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$utf8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $repo 'scripts/lib/router_history.ps1')
. (Join-Path $repo 'scripts/lib/config_reads.ps1')   # Get-KernSources
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')   # Assert-That
function Read-Repo([string]$Path) { [System.IO.File]::ReadAllText((Join-Path $repo $Path), $utf8) }
function ConvertTo-Turn([string]$Json) { $Json | ConvertFrom-Json }

Write-Host 'Auftrag des Abgabe-Netzes wie im Betrieb'
$tc196 = (Read-Repo 'tests/agent/finance/finance_cases_handover.json' | ConvertFrom-Json) | Where-Object { $_.id -eq 'tc196' }
$adv = 'Ich würde den VWCE Bestandsplan zum Monatsende beenden: Das Geld brauchst du ab dem nächsten Monat für den Notgroschen. Soll ich das so eintragen?'
$task = Get-HandoverNetTask -Message 'Ja, trag das ein.' -Sentence 'Das trägt jetzt die Buchhaltung ein: der VWCE Bestandsplan endet zum Monatsende.' -PrevAgent 'agent.finance_advisor' -PrevReply $adv
Assert-That ($task -ceq $tc196.task) 'gleich dem Auftrag in tc196'

Write-Host 'Agenten-Gedaechtnis aus router_history'
$m = @(Get-AgentMemoryHistory (ConvertTo-Turn '{"human":"Frage A","agent":"agent.finance_advisor","output":"Antwort A"}'))
Assert-That ($m.Count -eq 1 -and $m[0].table -ceq 'finance_advisor_chat_memory' -and ($m[0].messages.type -join ',') -ceq 'human,ai' -and $m[0].messages[0].content -ceq 'Frage A' -and $m[0].messages[1].content -ceq 'Antwort A') 'ein Zug: der Agent, der sprach'
$m = @(Get-AgentMemoryHistory @((ConvertTo-Turn '{"human":"Eins","agent":"agent.finance","output":"A1"}'), (ConvertTo-Turn '{"human":"Zwei","agent":"agent.monitor","output":"A2"}'), (ConvertTo-Turn '{"human":"Drei","agent":"agent.finance","output":"A3"}')))
$fin = $m | Where-Object { $_.table -ceq 'finance_chat_memory' }; $mon = $m | Where-Object { $_.table -ceq 'monitor_chat_memory' }
Assert-That ($m.Count -eq 2 -and $fin.messages.Count -eq 4 -and $fin.messages[3].content -ceq 'A3') 'mehrere Zuege: je Agent eine Tabelle, Reihenfolge bleibt'
Assert-That ($mon.messages[0].content.StartsWith('Zwei') -and $mon.messages[0].content.Contains('came from agent.finance.') -and $mon.messages[0].content.Contains('"A1"')) 'Agenten-Wechsel: der Auftrag traegt den Block der vorigen Antwort'
Assert-That ($fin.messages[0].content -ceq 'Eins') 'erster Zug ohne Block'
foreach ($k in 'handover', 'net') {
    $m = @(Get-AgentMemoryHistory (ConvertTo-Turn ('{"human":"Bitte X.","agent":"agent.finance_advisor","output":"Ich gebe X weiter.\nHANDOVER: monitor","' + $k + '":{"agent":"agent.monitor","output":"Wann?"}}')))
    $mon = $m | Where-Object { $_.table -ceq 'monitor_chat_memory' }; $a = $m | Where-Object { $_.table -ceq 'finance_advisor_chat_memory' }
    Assert-That ($m.Count -eq 2 -and $a.messages[1].content -ceq "Ich gebe X weiter.`nHANDOVER: monitor") "${k}: der Abgebende behaelt seine Antwort samt Abgabe-Zeile"
    Assert-That ($mon.messages[0].content -ceq (Get-HandoverNetTask -Message 'Bitte X.' -Sentence 'Ich gebe X weiter.') -and $mon.messages[1].content -ceq 'Wann?') "${k}: das Ziel hat Auftrag und Antwort"
}
$m = @(Get-AgentMemoryHistory (ConvertTo-Turn '{"button":true,"agent":"agent.guide","output":"Menue"}'))
Assert-That ($m[0].table -ceq 'guide_chat_memory' -and $m[0].messages[0].content -ceq '[Button tap]') 'Knopf-Zug: Platzhalter statt des unbekannten Auftrags'
$m = @(Get-AgentMemoryHistory @((ConvertTo-Turn '{"human":"Saldo?","agent":"agent.finance","output":"100"}'), (ConvertTo-Turn '{"button":true,"agent":"agent.guide","output":"Menue"}')))
Assert-That (($m | Where-Object table -ceq 'guide_chat_memory').messages[0].content -ceq '[Button tap]') 'Knopf nach Agenten-Wechsel: kein Block (Previous specialist laeuft dort nicht)'
$threw = $false; try { [void](Get-AgentMemoryHistory (ConvertTo-Turn '{"button":true,"agent":"agent.finance_advisor","output":"x","net":{"agent":"agent.finance","output":"y"}}')) } catch { $threw = $true }
Assert-That $threw 'Knopf zusammen mit handover/net: klare Ablehnung'
Assert-That ((Get-PrevSpecialistBlock 'agent.finance' "NO_REPLY`nCHOICES a | b") -ceq '' -and (Get-PrevSpecialistBlock 'agent.finance' ('a' * 2000 + 'ENDE')).Contains('"' + ('a' * 1496) + 'ENDE"')) 'Block wie im Betrieb: nur System-Zeilen = keiner, sonst die letzten 1500 Zeichen'
$names = (@(Get-ChildItem (Join-Path $repo 'packages/*/build/workflows/agent.*.ps1') | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $utf8) }) +
    @(Get-ChildItem (Join-Path $repo 'packages') -Directory | ForEach-Object { Get-KernSources $_.FullName 'agents' } | ForEach-Object { "agent.$([regex]::Match($_.Text, "memory: \{ name: '(\w+)'").Groups[1].Value)_chat_memory" })) -join "`n"
$all = @(Get-ChildItem (Join-Path $repo 'tests/agent/core') -Filter 'orch_cases*.json' | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json } | Where-Object { $_.router_history })
$tables = @($all | ForEach-Object { Get-AgentMemoryHistory $_.router_history } | ForEach-Object { $_.table } | Sort-Object -Unique)
Assert-That ($tables.Count -ge 3 -and @($tables | Where-Object { -not $names.Contains("agent.$_") }).Count -eq 0) "jede Tabelle der Faelle steht in einem Agenten-Bauplan ($($tables -join ', '))"

Write-Host 'Werkzeug-Eingabe fuer den Bewerter'
$rd = '{ "Call ''agent.finance''": [ { "startTime": 2, "inputOverride": { "ai_tool": [[ { "json": { "input": "Modell-Text zwei" } } ]] }, "metadata": { "subExecution": { "executionId": "15" } }, "data": { "ai_tool": [[ { "json": { "output": "x" } } ]] } }, { "startTime": 1, "inputOverride": { "ai_tool": [[ { "json": { "input": "Modell-Text eins" } } ]] }, "data": { "ai_tool": [[ { "json": { "output": "y" } } ]] } } ], "Andere": [ { "startTime": 1 } ] }' | ConvertFrom-Json
$sub = '{ "data": { "resultData": { "runData": { "Start": [ { "data": { "main": [[ { "json": { "task": "Trag 12 Euro ein.", "chat_id": "1" } } ]] } } ] } } } }' | ConvertFrom-Json
$in = Get-RouterToolInput $rd { param($id) if ($id -eq '15') { $sub } else { throw 'unbekannt' } }
Assert-That ($in -ceq "Call 'agent.finance': {`"input`":`"Modell-Text eins`"}`nCall 'agent.finance': {`"task`":`"Trag 12 Euro ein.`"}") "aelteste zuerst, Auftrag aus der Sub-Execution, sonst die Modell-Eingabe (got $in)"
Assert-That ((Get-RouterToolInput $rd { param($id) throw 'weg' }).Contains('Modell-Text zwei')) 'Sub-Execution nicht lesbar: Modell-Eingabe statt leer'
$card = '{ "Agent input": [ { "data": { "main": [[ { "json": { "chat_message": "Trag 12 Euro ein." } } ]] } } ], "Call ''agent.finance''": [ { "startTime": 1, "inputOverride": { }, "metadata": { "subExecution": { "executionId": "9" } } } ] }' | ConvertFrom-Json
Assert-That ((Get-RouterToolInput $card { param($id) throw 'weg' }) -ceq "Call 'agent.finance': {`"task`":`"Trag 12 Euro ein.`"}") 'nach einer Karte (inputOverride leer), Sub-Execution nicht lesbar: die Nachricht, die das Werkzeug weiterreicht'
Assert-That ((Get-RouterToolInput ('{ "Andere": [ { "startTime": 1 } ] }' | ConvertFrom-Json) { }) -ceq '') 'kein Spezialist gerufen: leer'

Write-Host 'Weg ueber einen abgebenden Agenten (expected_route_via)'
$agents = @('finance', 'finance_advisor', 'monitor' | ForEach-Object { [pscustomobject]@{ Name = $_ } })
function Test-Via([string[]]$Called, [string]$ViaText = "Ich gebe das weiter.`nHANDOVER", [string]$Via = 'finance_advisor', [string]$Expected = 'finance') {
    $runs = @{}
    foreach ($c in $Called) { $runs["Call 'agent.$c'"] = @(@{ startTime = 1; data = @{ ai_tool = @(, @(@{ json = @{ output = $(if ($c -ceq 'finance_advisor') { $ViaText } else { 'Karte.' }) } })) } }) }
    $data = ConvertTo-Json -Depth 12 -InputObject $runs | ConvertFrom-Json
    Test-RouteVia -RunData $data -Tools @($Called | ForEach-Object { "Call 'agent.$_'" }) -Expected $Expected -Via $Via -RouteAgents $agents
}
Assert-That (Test-Via 'finance_advisor', 'finance') 'Berater gibt ab, dann der richtige Agent: erlaubt'
Assert-That (Test-Via 'finance_advisor', 'finance', 'finance') 'der richtige Agent zweimal hintereinander: erlaubt wie ohne das Feld'
Assert-That (-not (Test-Via 'finance_advisor')) 'nur der Berater: rot'
Assert-That (-not (Test-Via 'finance_advisor', 'monitor')) 'Berater und falscher Agent: rot'
Assert-That (-not (Test-Via 'finance_advisor', 'finance', 'monitor')) 'ein dritter Agent: rot'
Assert-That (-not (Test-Via 'monitor', 'finance')) 'anderer erster Agent: rot'
Assert-That (-not (Test-Via 'finance', 'finance_advisor')) 'umgekehrte Reihenfolge: rot'
Assert-That (-not (Test-Via 'finance_advisor', 'finance' -ViaText 'Der Plan passt zu deinem Ziel.')) 'Berater antwortet ohne Abgabe-Zeile: rot'
Assert-That (-not (Test-Via 'finance_advisor', 'finance' -Via '')) 'ohne das Feld bleibt der Weg rot'
Assert-That (-not (Test-Via 'finance_advisor', 'finance' -Via 'finance_adviser')) 'Tippfehler im Feld: rot'
$via = @(Get-ChildItem (Join-Path $repo 'tests/agent/core') -Filter 'orch_cases*.json' | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json } | Where-Object { $_.expected_route_via } | ForEach-Object { "$($_.id):$($_.expected_route_via)" } | Sort-Object)
Assert-That (($via -join ',') -ceq 'oc76:finance_advisor,oc79:finance_advisor') "nur freigegebene Faelle tragen das Feld (got $($via -join ','))"

Write-Host 'Wiederholungen'
$cs = @([pscustomobject]@{ id = 'a'; task = 't' }, [pscustomobject]@{ id = 'b'; task = 'u' })
Assert-That (((Expand-RepeatedCase $cs 1).id -join ',') -ceq 'a,b') 'ohne Wiederholung unveraendert'
$ex = @(Expand-RepeatedCase $cs 3)
Assert-That (($ex.id -join ',') -ceq 'a#1,b#1,a#2,b#2,a#3,b#3' -and $cs[0].id -ceq 'a') 'reihum statt blockweise, Original bleibt'
$sum = @(Get-RepeatSummary @([pscustomobject]@{ id = 'a#1'; pass = $true; route = 'x' }, [pscustomobject]@{ id = 'a#2'; pass = $false; route = 'y' }, [pscustomobject]@{ id = 'b#1'; pass = $true; route = 'x' }) @('a#1', 'b#1', 'a#2', 'b#2'))
Assert-That (($sum -join '|') -ceq 'a: richtig 1/2 (x 1, y 1)|b: richtig 1/2 ((Abbruch) 1, x 1)') "Zusammenfassung je Fall (got $($sum -join '|'))"

Write-Host 'Verdrahtung'
$ct = Read-Repo 'scripts/conversation_test.ps1'
Assert-That ($ct.Contains('Get-AgentMemoryHistory $tc.router_history') -and $ct.Contains('Set-TestChatHistory')) 'conversation_test fuellt das Agenten-Gedaechtnis'
Assert-That ($ct.Contains('tool_input = (Get-RouterToolInput ') -and $ct.Contains('actual_tool_input = $rd.tool_input')) 'conversation_test gibt die Werkzeug-Eingabe weiter'
$counts = $ct.IndexOf("`$counts = -not (Test-HasField `$tc 'quarantined')")
Assert-That ($counts -gt 0 -and $counts -lt $ct.IndexOf('$judgeBundle += ') -and $ct.Contains('$rd.rubric -and $counts')) 'conversation_test: Quarantaene vor Wertung und Buendel'
Assert-That ($ct.Contains('Test-ExpectedRoute -Routed $routed -Expected $want -RouteAgents $RouteAgents) -or') -and $ct.Contains('-Via "$($Oc.expected_route_via)"')) 'conversation_test: strenge Route, der Weg ueber einen anderen nur mit Feld'
Assert-That ($ct.Contains('Expand-RepeatedCase $cases $Repeat') -and $ct.Contains('Get-RouteCaseSummary $cases $results')) 'conversation_test: -Repeat wiederholt die Faelle reihum und fasst Verteiler-Faelle zusammen'
Assert-That ($ct.Contains('$ForceAbortId = "$ForceAbortId#1"')) 'conversation_test: -ForceAbortId wirkt auch mit -Repeat'
$et = Read-Repo 'scripts/e2e_test.ps1'
$clear = $et.IndexOf('Clear-JudgeBundle -RepoRoot')
Assert-That ($clear -gt 0 -and $clear -lt $et.IndexOf('foreach ($tc in $cases)')) 'e2e_test leert das Buendel vor dem ersten Fall'

if ($failed -eq 0) { Write-Host 'router_history_test: alles gruen.' -ForegroundColor Green } else { Write-Host "router_history_test: $failed Fehler." -ForegroundColor Red }
exit $failed
