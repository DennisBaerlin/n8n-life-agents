#Requires -Version 7.6
# Rot/Gruen-Faelle fuer den Waechter "Knoten-Bezug" (scripts/lib/workflow_lint_node_refs.ps1, Check in workflow_lint.ps1):
# `$('X').first()/last()/all()` ohne Ausgangs-Nummer ist rot, wenn der Knoten ueber mehrere Ausgaenge von X erreichbar ist
# (n8n nimmt den naechsten, bei Erfolg oft den leeren Fehler-Ausgang) oder X eine Variable ist; mit Nummer, bei genau einem
# Weg und in Schleifen-Rumpf bzw. IF-Zweig bleibt er gruen. Erfundene Mini-Workflows, kein Docker, kein Netz.
# Der Versuch, der die Falle in n8n 2.49.9 belegt: Ausgang 1 von X leer, `.first()` -> undefined, `.first(0)` -> Daten.
# Usage: .\scripts\dev\workflow_lint_node_refs_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\workflow_lint_node_refs.ps1')
$fails = 0

# $Edges: 'Quelle:Ausgang>Ziel' (Ausgang 0 darf fehlen); $Nodes: Name -> jsCode (Code-Node) oder '=...' (Set-Node mit Ausdruck).
function New-Wf([hashtable]$Nodes, [string[]]$Edges) {
    $conn = [ordered]@{}
    foreach ($e in $Edges) {
        $e -match '^(?<s>[^:>]+)(:(?<o>\d+))?>(?<t>.+)$' | Out-Null
        $o = if ($Matches['o']) { [int]$Matches['o'] } else { 0 }
        if (-not $conn.Contains($Matches['s'])) { $conn[$Matches['s']] = @{ main = @() } }
        $m = @($conn[$Matches['s']].main)
        while ($m.Count -le $o) { $m += , @() }
        $m[$o] = @($m[$o]) + @(@{ node = $Matches['t']; type = 'main'; index = 0 })
        $conn[$Matches['s']].main = $m
    }
    $list = foreach ($k in $Nodes.Keys) {
        if ("$($Nodes[$k])".StartsWith('=')) { [pscustomobject]@{ name = $k; type = 'n8n-nodes-base.set'; parameters = [pscustomobject]@{ v = $Nodes[$k] } } }
        else { [pscustomobject]@{ name = $k; type = 'n8n-nodes-base.code'; parameters = [pscustomobject]@{ jsCode = $Nodes[$k] } } }
    }
    return ([pscustomobject]@{ name = 'test.wf'; nodes = @($list); connections = ($conn | ConvertTo-Json -Depth 10 | ConvertFrom-Json) })
}
function Test-Case([string]$Name, $Wf, [bool]$ExpectRed, [string]$ExpectText = '') {
    $hits = @(Find-NodeRefBranchTraps $Wf)
    $ok = (($hits.Count -gt 0) -eq $ExpectRed) -and (-not $ExpectText -or (($hits -join "`n") -match [regex]::Escape($ExpectText)))
    if ($ok) { Write-Host "  PASS $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL $Name : $($hits -join ' | ')" -ForegroundColor Red; $script:fails++ }
}

# Der Fall aus dem Orchestrator: X hat Erfolgs-Ausgang 0 (ueber Set -> Compose) und Fehler-Ausgang 1 (direkt -> Compose).
$both = @('X>Set fol', 'Set fol>Compose', 'X:1>Compose')
$nodes = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = "try { const a = `$('X').first().json; } catch (e) {}" }
Test-Case 'Erfolgs- und Fehler-Ausgang laufen in denselben Knoten: .first() rot' (New-Wf $nodes $both) $true "ueber die Ausgaenge 0, 1 von 'X'"
foreach ($m in 'last', 'all') {
    $n = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = "const a = `$('X').$m();" }
    Test-Case ".$m() ohne Nummer rot" (New-Wf $n $both) $true
}
$n = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = "const a = `$('X').first(0).json;" }
Test-Case 'mit ausdruecklicher Nummer gruen' (New-Wf $n $both) $false
$n = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = "const a = `$(`"X`").first( ).json;" }
Test-Case 'Leerzeichen und doppelte Anfuehrungszeichen aendern nichts' (New-Wf $n $both) $true
$n = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = "const a = `$('X').item.json; const i = `$('X').isExecuted;" }
Test-Case '.item und .isExecuted sind nicht betroffen' (New-Wf $n $both) $false

# Ausdruck in einem Nicht-Code-Knoten gilt genauso.
$n = @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = '={{ $(''X'').first().json.output }}' }
Test-Case 'Ausdruck in einem Set-Knoten: rot' (New-Wf $n $both) $true

# Ein Weg: gruen (Fehler-Zweig am Ausgang 1, Erfolg am Ausgang 0, Schleifen-Rumpf am Ausgang 1, Knoten ohne Verbindung).
$n = @{ 'X' = 'return [];'; 'Err' = "const a = `$('X').first().json;" }
Test-Case 'nur der Fehler-Ausgang fuehrt zum Knoten: gruen' (New-Wf $n @('X:1>Err')) $false
$n = @{ 'X' = 'return [];'; 'Ok' = "const a = `$('X').first().json;" }
Test-Case 'nur Ausgang 0 fuehrt zum Knoten: gruen' (New-Wf $n @('X>Ok')) $false
$n = @{ 'Loop' = 'return [];'; 'Body' = "const a = `$('Loop').first().json;"; 'Done' = 'return [];' }
Test-Case 'Schleife: Rumpf am Ausgang 1, Rueckkante, Ende am Ausgang 0: gruen' (New-Wf $n @('Loop>Done', 'Loop:1>Body', 'Body>Loop')) $false
$n = @{ 'X' = 'return [];'; 'Other' = 'return [];'; 'Far' = "const a = `$('X').first().json;" }
Test-Case 'Knoten ohne Verbindung zu X (n8n nimmt 0): gruen' (New-Wf $n @('Other>Far')) $false

# Variable statt Knotenname: nicht aufloesbar -> immer die Nummer verlangen.
$n = @{ 'X' = 'return [];'; 'Shape' = "const m = (node) => `$(node).first().json; m('X');" }
Test-Case 'Variable ohne Nummer: rot' (New-Wf $n @('X>Shape')) $true 'mit Variable'
$n = @{ 'X' = 'return [];'; 'Shape' = "const m = (node) => `$(node).first(0).json; m('X');" }
Test-Case 'Variable mit Nummer: gruen' (New-Wf $n @('X>Shape')) $false

$n = @{ 'X' = 'return [];'; 'Shape' = "const r = `$(pick('X')).first().json;" }
Test-Case 'Variable als verschachtelter Aufruf ohne Nummer: rot' (New-Wf $n @('X>Shape')) $true 'mit Variable'
$n = @{ 'Loop' = 'return [];'; 'Body' = 'return [];'; 'After' = "const a = `$('Loop').first().json;" }
Test-Case 'Knoten nach der Schleife (Rueckkante des Rumpfs zaehlt nicht): gruen' (New-Wf $n @('Loop>After', 'Loop:1>Body', 'Body>Loop')) $false
$wf = New-Wf @{ 'X' = 'return [];'; 'Set fol' = '=1'; 'Compose' = 'x' } $both
$tc = $wf.nodes | Where-Object name -eq 'Compose'
$tc.type = 'n8n-nodes-langchain.toolCode'; $tc.parameters = [pscustomobject]@{ jsCode = "const a = `$('X').first();" }
Test-Case 'jsCode eines anderen Knotentyps (toolCode) wird mitgeprueft: rot' $wf $true

if ($fails) { Write-Host "$fails Fall/Faelle fehlgeschlagen." -ForegroundColor Red } else { Write-Host 'workflow_lint_node_refs_test: alle Faelle gruen.' -ForegroundColor Green }
exit $fails
