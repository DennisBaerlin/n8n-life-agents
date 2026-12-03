#Requires -Version 7.6
# Dot-gesourct von scripts/workflow_lint.ps1 und scripts/dev/hitl_card_lint_test.ps1.
# Waechter "Bestaetigungs-Karten nur ueber New-HitlCardWait" (scripts/build/lib/hitl.ps1). Das Gate darf nur mit einer in der
# Datenbank vermerkten Wahl schreiben; ein eigener Warte-Knoten daneben umginge Empfaenger, ersten Tipp und Ablauf.
#   Get-HitlCardViolation        je gebautem Workflow: (a) kein sendAndWait ausser -Allow; (b) jeder Wait mit resume webhook/form hat
#                                Wartegrenze und einen im Workflow einmaligen webhookSuffix (n8n prueft sein Token je Ausfuehrung, nicht je
#                                Stufe), auf jedem Weg davor fn_open_hitl_card und direkt dahinter nur fn_close_hitl_card;
#                                (d) core.sub_hitl_send (-SendId) rufen nur das Gate und core.sub_hitl_tap, nie ein Agent.
#   Get-HitlCardDeadAllow        Ausnahmen, die kein sendAndWait mehr decken.
#   Get-HitlCardSourceViolation  (c) Build-Quellen (Pfad -> Text): SQL-Aufruf von fn_open_hitl_card und resume = 'webhook' nur in hitl.ps1;
#                                Kommentare zaehlen nicht. fn_close_hitl_card ist frei, Schliessen gibt nie etwas frei.
. (Join-Path $PSScriptRoot 'workflow_lint_node_refs.ps1')   # Get-WorkflowReverseEdges

$script:HitlCardHome = 'scripts/build/lib/hitl.ps1'
$script:HitlSendCallers = @('agent.tool_human_approval', 'core.sub_hitl_tap')

function Get-HitlCardViolation {
    param([Parameter(Mandatory)]$Workflow, [string[]]$Allow = @(), [string]$SendId = '')
    $nodes = @($Workflow.nodes)
    $calls = { param($name, $fn) @($nodes | Where-Object { $_.name -eq $name -and "$($_.parameters.query)" -match "\bagent\.$fn\s*\(" }).Count -gt 0 }
    if ($Allow -notcontains "$($Workflow.name)") {
        foreach ($n in $nodes) { if ("$($n.parameters.operation)" -eq 'sendAndWait') { "$($Workflow.name) :: $($n.name): sendAndWait statt New-HitlCardWait" } }
    }
    foreach ($n in $nodes) {
        $wid = $n.parameters.workflowId
        $target = if ($wid -is [string]) { $wid } else { [string]$wid.value }
        if ("$($wid.cachedResultName)" -ne 'core.sub_hitl_send' -and -not ($SendId -and $target -eq $SendId)) { continue }
        if ($n.type -ne 'n8n-nodes-base.executeWorkflow') { "$($Workflow.name) :: $($n.name): core.sub_hitl_send ist kein Agenten-Werkzeug" }
        elseif ($script:HitlSendCallers -notcontains "$($Workflow.name)") { "$($Workflow.name) :: $($n.name): core.sub_hitl_send rufen nur $($script:HitlSendCallers -join ' und ')" }
    }
    $waits = @($nodes | Where-Object { $_.type -eq 'n8n-nodes-base.wait' -and "$($_.parameters.resume)" -in @('webhook', 'form') })
    if (-not $waits.Count) { return }
    $rev = Get-WorkflowReverseEdges $Workflow
    foreach ($g in @($waits | Group-Object { "$($_.parameters.options.webhookSuffix)" } | Where-Object { $_.Name -and $_.Count -gt 1 })) {
        "$($Workflow.name) :: $($g.Group.name -join ', '): webhookSuffix '$($g.Name)' doppelt"
    }
    foreach ($w in $waits) {
        $at = "$($Workflow.name) :: $($w.name)"
        if (-not "$($w.parameters.options.webhookSuffix)".Trim()) { "${at}: webhookSuffix fehlt" }
        if ($w.parameters.limitWaitTime -ne $true) { "${at}: limitWaitTime fehlt" }

        # Rueckwaerts bis zur naechsten Karten-Zeile; ein Eingang des Workflows oder ein anderer Wait davor heisst: ein Weg ohne eigene Zeile.
        $seen = [System.Collections.Generic.HashSet[string]]::new()
        $todo = [System.Collections.Generic.Queue[string]]::new()
        $todo.Enqueue($w.name)
        $bare = $false
        while ($todo.Count -and -not $bare) {
            $cur = $todo.Dequeue()
            if (-not $seen.Add($cur)) { continue }
            if (& $calls $cur 'fn_open_hitl_card') { continue }
            if (-not $rev.ContainsKey($cur) -or ($cur -ne $w.name -and @($waits.name) -contains $cur)) { $bare = $true; continue }
            foreach ($p in $rev[$cur]) { $todo.Enqueue($p) }
        }
        if ($bare) { "${at}: ein Weg davor ohne fn_open_hitl_card" }

        $next = @(foreach ($out in @($Workflow.connections.PSObject.Properties[$w.name].Value.main)) { foreach ($t in @($out)) { if ($t) { $t.node } } })
        if (-not $next.Count) { "${at}: dahinter fehlt fn_close_hitl_card" }
        foreach ($t in $next) { if (-not (& $calls $t 'fn_close_hitl_card')) { "${at}: -> $t laeuft vor fn_close_hitl_card" } }
    }
}

function Get-HitlCardDeadAllow {
    param([object[]]$Workflows = @(), [string[]]$Allow = @())
    foreach ($a in $Allow) {
        $used = @($Workflows | Where-Object { $_.name -eq $a } | ForEach-Object { $_.nodes } | Where-Object { "$($_.parameters.operation)" -eq 'sendAndWait' })
        if (-not $used.Count) { "sendAndWaitAllow: '$a' deckt kein sendAndWait mehr, Eintrag entfernen" }
    }
}

function Get-HitlCardSourceViolation {
    param([Parameter(Mandatory)][hashtable]$Files)
    foreach ($path in ($Files.Keys | Sort-Object)) {
        if ($path.Replace('\', '/') -eq $script:HitlCardHome) { continue }
        $tokens = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput([string]$Files[$path], [ref]$tokens, [ref]$null)
        $code = (@($tokens | Where-Object { $_.Kind -ne 'Comment' } | ForEach-Object { $_.Text }) -join ' ')
        if ($code -match 'SELECT\s+agent\.fn_open_hitl_card') { "${path}: SQL-Aufruf fn_open_hitl_card nur in $($script:HitlCardHome)" }
        if ($code -match "\bresume\s*=\s*['""](webhook|form)['""]") { "${path}: Wait mit resume webhook/form nur in $($script:HitlCardHome)" }
    }
}
