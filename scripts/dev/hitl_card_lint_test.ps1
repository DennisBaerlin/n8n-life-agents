#Requires -Version 7.6
# hitl_card_lint_test.ps1 -- Rot/Gruen-Test des Waechters "Bestaetigungs-Karten nur ueber New-HitlCardWait"
# (scripts/lib/workflow_lint_hitl_card.ps1). Erfundene Workflows, kein Docker, kein Netz.
# Usage:  .\scripts\dev\hitl_card_lint_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\workflow_lint_hitl_card.ps1')
$script:fails = 0
function Assert-Case([string]$Name, $Got, [string]$Want) {
    $text = @($Got) -join ' | '
    $ok = if ($Want) { $text -match $Want } else { -not $text }
    if ($ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { $script:fails++; Write-Host "  FAIL $Name -- erwartet '$(if ($Want) { $Want } else { 'kein Fund' })', bekommen '$text'" -ForegroundColor Red }
}

function New-Pg([string]$Name, [string]$Fn) { @{ name = $Name; type = 'n8n-nodes-base.postgres'; parameters = @{ query = "=SELECT agent.$Fn(`$1::jsonb) AS r;" } } }
function New-Wait([string]$Name, [string]$Suffix, [bool]$Limit = $true, [string]$Resume = 'webhook') {
    @{ name = $Name; type = 'n8n-nodes-base.wait'; parameters = @{ resume = $Resume; limitWaitTime = $Limit; options = @{ webhookSuffix = $Suffix } } }
}
# -Edges 'A>B','A>C': Kanten am Ausgang 0.
function New-Wf([string]$Name, [object[]]$Nodes, [string[]]$Edges) {
    $c = [ordered]@{}
    foreach ($e in $Edges) { $a, $b = $e.Split('>'); if (-not $c.Contains($a)) { $c[$a] = @{ main = @(, @()) } }; $c[$a].main[0] += @{ node = $b; type = 'main'; index = 0 } }
    @{ name = $Name; nodes = $Nodes; connections = $c } | ConvertTo-Json -Depth 20 | ConvertFrom-Json
}
$start = @{ name = 'Start'; type = 'n8n-nodes-base.executeWorkflowTrigger'; parameters = @{} }
$return = @{ name = 'Return'; type = 'n8n-nodes-base.set'; parameters = @{} }
$ask = @{ name = 'Ask'; type = 'n8n-nodes-base.telegram'; parameters = @{ operation = 'sendAndWait' } }
function New-TwoStages([object]$Wait1, [object]$Wait2) {
    New-Wf 'x.gate' @($start, (New-Pg 'Open1' 'fn_open_hitl_card'), $Wait1, (New-Pg 'Close1' 'fn_close_hitl_card'),
        (New-Pg 'Open2' 'fn_open_hitl_card'), $Wait2, (New-Pg 'Close2' 'fn_close_hitl_card'), $return) `
        @('Start>Open1', 'Open1>W1', 'W1>Close1', 'Close1>Open2', 'Open2>W2', 'W2>Close2', 'Close2>Return')
}

Write-Host 'Warten ueber n8n-Karten (a):'
Assert-Case 'sendAndWait in einem fremden Workflow ist rot' (Get-HitlCardViolation (New-Wf 'x.other' @($start, $ask) @('Start>Ask')) @('x.cron')) 'sendAndWait'
Assert-Case 'sendAndWait eines anderen Dienstes ist rot' (Get-HitlCardViolation (New-Wf 'x.mail' @(@{ name = 'Mail'; type = 'n8n-nodes-base.gmail'; parameters = @{ operation = 'sendAndWait' } }) @()) @()) 'sendAndWait'
Assert-Case 'Ausnahme ist gruen' (Get-HitlCardViolation (New-Wf 'x.cron' @($start, $ask) @('Start>Ask')) @('x.cron')) ''
Assert-Case 'toter Ausnahme-Eintrag ist rot' (Get-HitlCardDeadAllow @((New-Wf 'x.cron' @($start, $return) @('Start>Return'))) @('x.cron')) 'x\.cron'
Assert-Case 'Ausnahme ohne Workflow ist rot' (Get-HitlCardDeadAllow @() @('x.gone')) 'x\.gone'
Assert-Case 'genutzte Ausnahme ist gruen' (Get-HitlCardDeadAllow @((New-Wf 'x.cron' @($start, $ask) @('Start>Ask'))) @('x.cron')) ''

Write-Host 'Wait-Knoten (b):'
Assert-Case 'zwei Stufen mit eigenem Suffix sind gruen' (Get-HitlCardViolation (New-TwoStages (New-Wait 'W1' 'member') (New-Wait 'W2' 'co')) @()) ''
Assert-Case 'ohne Suffix ist rot' (Get-HitlCardViolation (New-TwoStages (New-Wait 'W1' '') (New-Wait 'W2' 'co')) @()) 'W1.*webhookSuffix'
Assert-Case 'zweimal derselbe Suffix ist rot' (Get-HitlCardViolation (New-TwoStages (New-Wait 'W1' 'co') (New-Wait 'W2' 'co')) @()) 'webhookSuffix .co. doppelt'
Assert-Case 'ohne Wartegrenze ist rot' (Get-HitlCardViolation (New-TwoStages (New-Wait 'W1' 'member' $false) (New-Wait 'W2' 'co')) @()) 'W1.*limitWaitTime'
Assert-Case 'Formular-Wait unterliegt denselben Regeln' (Get-HitlCardViolation (New-TwoStages (New-Wait 'W1' '' $true 'form') (New-Wait 'W2' 'co')) @()) 'W1.*webhookSuffix'
Assert-Case 'ohne Karten-Zeile davor ist rot' (Get-HitlCardViolation (New-Wf 'x.a' @($start, (New-Wait 'W1' 's'), (New-Pg 'Close1' 'fn_close_hitl_card')) @('Start>W1', 'W1>Close1')) @()) 'W1.*fn_open_hitl_card'
Assert-Case 'ein Weg an der Karten-Zeile vorbei ist rot' (Get-HitlCardViolation (New-Wf 'x.b' @($start, (New-Pg 'Open1' 'fn_open_hitl_card'), (New-Wait 'W1' 's'), (New-Pg 'Close1' 'fn_close_hitl_card')) @('Start>Open1', 'Start>W1', 'Open1>W1', 'W1>Close1')) @()) 'W1.*fn_open_hitl_card'
Assert-Case 'zweite Stufe ohne eigene Karten-Zeile ist rot' (Get-HitlCardViolation (New-Wf 'x.c' @($start, (New-Pg 'Open1' 'fn_open_hitl_card'), (New-Wait 'W1' 's'), (New-Pg 'Close1' 'fn_close_hitl_card'), (New-Wait 'W2' 't'), (New-Pg 'Close2' 'fn_close_hitl_card')) @('Start>Open1', 'Open1>W1', 'W1>Close1', 'Close1>W2', 'W2>Close2')) @()) 'W2.*fn_open_hitl_card'
Assert-Case 'ein Zweig dahinter ohne Schliessen ist rot' (Get-HitlCardViolation (New-Wf 'x.d' @($start, (New-Pg 'Open1' 'fn_open_hitl_card'), (New-Wait 'W1' 's'), (New-Pg 'Close1' 'fn_close_hitl_card'), $return) @('Start>Open1', 'Open1>W1', 'W1>Close1', 'W1>Return')) @()) 'W1.*Return.*fn_close_hitl_card'
Assert-Case 'nichts dahinter ist rot' (Get-HitlCardViolation (New-Wf 'x.e' @($start, (New-Pg 'Open1' 'fn_open_hitl_card'), (New-Wait 'W1' 's')) @('Start>Open1', 'Open1>W1')) @()) 'W1.*fn_close_hitl_card'
Assert-Case 'Zeit-Wait (Build-WaitSeconds) ist frei' (Get-HitlCardViolation (New-Wf 'x.f' @($start, @{ name = 'Pace'; type = 'n8n-nodes-base.wait'; parameters = @{ amount = 1.2; unit = 'seconds' } }) @('Start>Pace')) @()) ''
Assert-Case 'Schliessen allein (core.sub_error_notify) ist gruen' (Get-HitlCardViolation (New-Wf 'core.sub_error_notify' @($start, (New-Pg 'Close cards' 'fn_close_hitl_card')) @('Start>Close cards')) @()) ''

Write-Host 'Aufrufer von core.sub_hitl_send (d):'
$callSend = @{ name = 'Send card'; type = 'n8n-nodes-base.executeWorkflow'; parameters = @{ workflowId = @{ value = 'SENDID0123456789'; cachedResultName = 'core.sub_hitl_send' } } }
$callById = @{ name = 'Send card'; type = 'n8n-nodes-base.executeWorkflow'; parameters = @{ workflowId = @{ value = 'SENDID0123456789' } } }
$asTool = @{ name = 'tool_x'; type = '@n8n/n8n-nodes-langchain.toolWorkflow'; parameters = @{ workflowId = @{ value = 'SENDID0123456789' } } }
foreach ($ok in 'agent.tool_human_approval', 'core.sub_hitl_tap') { Assert-Case "$ok darf senden" (Get-HitlCardViolation (New-Wf $ok @($start, $callSend) @('Start>Send card')) @() 'SENDID0123456789') '' }
Assert-Case 'fremder Aufrufer ist rot' (Get-HitlCardViolation (New-Wf 'x.other' @($start, $callSend) @('Start>Send card')) @() 'SENDID0123456789') 'x\.other.*core\.sub_hitl_send'
Assert-Case 'fremder Aufrufer nur ueber die id ist rot' (Get-HitlCardViolation (New-Wf 'x.other' @($start, $callById) @('Start>Send card')) @() 'SENDID0123456789') 'core\.sub_hitl_send'
Assert-Case 'als Agenten-Werkzeug auch im Gate rot' (Get-HitlCardViolation (New-Wf 'agent.tool_human_approval' @($asTool) @()) @() 'SENDID0123456789') 'Agenten-Werkzeug'

Write-Host 'Build-Quellen (c):'
$open = '$q = "=SELECT agent.fn_open_hitl_card(`$1::jsonb) AS r;"'
Assert-Case 'Karten-Zeile ausserhalb von hitl.ps1 ist rot' (Get-HitlCardSourceViolation @{ 'fremd/y.ps1' = $open }) 'y\.ps1.*fn_open_hitl_card'
Assert-Case 'resume webhook ausserhalb von hitl.ps1 ist rot' (Get-HitlCardSourceViolation @{ 'fremd/y.ps1' = '$p = @{ resume = ''webhook'' }' }) 'y\.ps1.*resume'
Assert-Case 'resume webhook in doppelten Anfuehrungszeichen ist rot' (Get-HitlCardSourceViolation @{ 'fremd/z.ps1' = '$p = @{ resume="webhook" }' }) 'z\.ps1.*resume'
Assert-Case 'hitl.ps1 selbst ist gruen' (Get-HitlCardSourceViolation @{ 'scripts/build/lib/hitl.ps1' = "$open`n`$p = @{ resume = 'webhook' }" }) ''
Assert-Case 'Kommentar und Sticky mit fn-Namen sind gruen' (Get-HitlCardSourceViolation @{ 'fremd/y.ps1' = "# =SELECT agent.fn_open_hitl_card(x), resume = 'webhook'`n`$s = 'Open card (agent.fn_open_hitl_card) legt die Zeile an'" }) ''
Assert-Case 'Schliessen ist ueberall frei' (Get-HitlCardSourceViolation @{ 'packages/core/build/workflows/core.sub_error_notify.ps1' = '$q = "=SELECT agent.fn_close_hitl_card(`$1::jsonb) AS r;"' }) ''

if ($script:fails) { Write-Host "hitl_card_lint_test: $($script:fails) Fehler." -ForegroundColor Red } else { Write-Host 'hitl_card_lint_test: alles gruen.' -ForegroundColor Green }
exit $script:fails
