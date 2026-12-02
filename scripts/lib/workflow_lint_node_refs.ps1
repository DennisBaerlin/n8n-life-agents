#Requires -Version 7.6
# Dot-gesourct von scripts/workflow_lint.ps1 und scripts/dev/workflow_lint_node_refs_test.ps1.
# Falle `$('X').first()/last()/all()` ohne Ausgangs-Nummer (n8n 2.49.9, workflow-data-proxy): Ohne Argument liest der
# Aufruf den Ausgang von X, ueber den der aufrufende Knoten statisch erreichbar ist (Workflow.getNodeConnectionIndexes,
# Breitensuche ueber die Kanten, nicht ueber den gelaufenen Weg; nur ohne Verbindung gilt 0). Ist er ueber mehrere Ausgaenge
# von X erreichbar (z. B. Erfolgs-Ausgang 0 und Fehler-Ausgang 1 laufen beide in denselben Knoten), gewinnt der naechste -
# oft der Fehler-Ausgang, der bei Erfolg leer ist: der Aufruf liefert undefined bzw. [] ohne Meldung, ein try/catch darum
# verschluckt den Folgefehler (Beleg: Relay compose im Orchestrator, net_runs 0 trotz gelaufenem Knoten). Eindeutig ist der
# Aufruf nur, wenn genau ein Ausgang von X zum Knoten fuehrt (Schleifen-Rumpf am Ausgang 1, IF-Zweig). Der Waechter verlangt
# bei mehreren Ausgaengen die Nummer ausdruecklich (`.first(0)`); `$(<Variable>)` laesst sich nicht aufloesen, sie braucht
# immer eine ausdrueckliche Nummer.

# Vorgaenger-Namen je Knoten (Rueckwaerts-Kanten der main-Verbindungen).
function Get-WorkflowReverseEdges {
    param([Parameter(Mandatory)]$Workflow)
    $rev = @{}
    if ($null -eq $Workflow.connections) { return $rev }
    foreach ($src in $Workflow.connections.PSObject.Properties) {
        foreach ($out in @($src.Value.main)) {
            foreach ($t in @($out)) {
                if ($null -eq $t) { continue }
                if (-not $rev.ContainsKey($t.node)) { $rev[$t.node] = [System.Collections.Generic.List[string]]::new() }
                $rev[$t.node].Add($src.Name)
            }
        }
    }
    return $rev
}

# Ausgaenge von $Parent, ueber die $Node statisch erreichbar ist (alle Wege). Leer: keine Verbindung.
function Get-ReachingOutputs {
    param([Parameter(Mandatory)]$Workflow, [Parameter(Mandatory)]$Reverse, [Parameter(Mandatory)][string]$Node, [Parameter(Mandatory)][string]$Parent)
    $up = [System.Collections.Generic.HashSet[string]]::new()
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Node)
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        if (-not $up.Add($cur)) { continue }
        if ($cur -eq $Parent) { continue }   # hinter X zaehlt nichts mehr (Schleifen-Rueckkante, Folge-Knoten nach der Schleife)
        if ($Reverse.ContainsKey($cur)) { foreach ($p in $Reverse[$cur]) { if (-not $up.Contains($p)) { $queue.Enqueue($p) } } }
    }
    $outs = [System.Collections.Generic.SortedSet[int]]::new()
    $mainOuts = @($Workflow.connections.$Parent.main)
    for ($oi = 0; $oi -lt $mainOuts.Count; $oi++) {
        foreach ($t in @($mainOuts[$oi])) { if ($null -ne $t -and $up.Contains($t.node)) { [void]$outs.Add($oi) } }
    }
    return @($outs)
}

function Get-NodeRefTexts {
    param($Value)
    if ($null -eq $Value) { return }
    if ($Value -is [string]) { $Value; return }
    if ($Value -is [System.ValueType]) { return }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $Value.PSObject.Properties) { Get-NodeRefTexts $p.Value }
        return
    }
    if ($Value -is [System.Collections.IEnumerable]) { foreach ($e in $Value) { Get-NodeRefTexts $e } }
}

# Alle Stellen eines Workflows mit der Falle: Code-Nodes (jsCode) und Ausdruecke ('=...') in allen Node-Parametern.
# Ein Fund je Stelle: "<Knoten> :: <Aufruf> <Grund>".
function Find-NodeRefBranchTraps {
    param([Parameter(Mandatory)]$Workflow)
    $found = [System.Collections.Generic.List[string]]::new()
    $rev = Get-WorkflowReverseEdges $Workflow
    $literalRx = [regex]'\$\(\s*(?<q>[''"`])(?<name>(?:(?!\k<q>).)+)\k<q>\s*\)\s*\.\s*(?<m>first|last|all)\(\s*\)'
    $dynStartRx = [regex]'\$\(\s*(?![''"`\s)])'
    $dynTailRx = [regex]'^\s*\.\s*(?<m>first|last|all)\(\s*\)'
    foreach ($n in @($Workflow.nodes)) {
        $texts = @(Get-NodeRefTexts $n.parameters | Where-Object { $_.StartsWith('=') })
        if ($n.parameters.jsCode) { $texts += "$($n.parameters.jsCode)" }
        foreach ($t in $texts) {
            foreach ($m in $literalRx.Matches($t)) {
                $parent = $m.Groups['name'].Value
                if (-not $Workflow.connections.PSObject.Properties[$parent]) { continue }
                $outs = Get-ReachingOutputs $Workflow $rev $n.name $parent
                if ($outs.Count -gt 1) {
                    $found.Add("$($n.name) :: `$('$parent').$($m.Groups['m'].Value)() ohne Nummer, der Knoten ist aber ueber die Ausgaenge $($outs -join ', ') von '$parent' erreichbar - Loesung: die Nummer setzen, bei Daten aus Ausgang 0 .$($m.Groups['m'].Value)(0)")
                }
            }
            foreach ($m in $dynStartRx.Matches($t)) {
                $depth = 1; $i = $m.Index + $m.Length
                while ($i -lt $t.Length -and $depth -gt 0) { if ($t[$i] -eq '(') { $depth++ } elseif ($t[$i] -eq ')') { $depth-- }; $i++ }
                if ($depth -ne 0) { continue }
                $tail = $dynTailRx.Match($t.Substring($i))
                if (-not $tail.Success) { continue }
                $arg = $t.Substring($m.Index + 2, $i - $m.Index - 3).Trim()
                $found.Add("$($n.name) :: `$($arg).$($tail.Groups['m'].Value)() mit Variable statt Knotennamen - Loesung: die Nummer setzen, bei Daten aus Ausgang 0 .$($tail.Groups['m'].Value)(0)")
            }
        }
    }
    return @($found)
}
