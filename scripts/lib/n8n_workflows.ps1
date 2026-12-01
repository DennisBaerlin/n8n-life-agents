#Requires -Version 7.6
# Alle Workflows einer n8n-Instanz ueber alle Seiten der API (limit hoechstens 250, weiter per nextCursor). Eine einzelne Seite
# schneidet still ab, sobald es mehr Workflows gibt: ein Workflow hinter der Seitengrenze fehlt dann (Symptom "<name> nicht im
# Substrat", obwohl er deployt ist). Dieselbe Mechanik wie provisioning/lib/common.sh _wf_live_pages. Dot-sourcen.
# Test: scripts/dev/n8n_workflows_test.ps1 (auch der Waechter, dass kein Skript die Liste mit einer einzelnen Seite holt).

# -Get: Scriptblock, der einen Pfad relativ zu /api/v1/ abruft und die geparste Antwort liefert (Invoke-N8nGet oder
# Invoke-RestMethod mit eigener Adresse). -Query: weitere Filter (z. B. 'active=false'). Rueckgabe: @{ data = <alle Workflows> }
# wie eine Seite der API, damit Aufrufer weiter .data lesen.
function Get-N8nWorkflowList {
    param([Parameter(Mandatory)][scriptblock]$Get, [string]$Query = '', [int]$MaxPages = 100)
    $all = New-Object System.Collections.Generic.List[object]
    $cursor = $null
    for ($page = 1; ; $page++) {
        if ($page -gt $MaxPages) { throw "n8n-Workflow-Liste: mehr als $MaxPages Seiten (nextCursor endet nicht)." }
        $path = 'workflows?' + $(if ($Query) { "$Query&" } else { '' }) + 'limit=250' +
                $(if ($cursor) { '&cursor=' + [uri]::EscapeDataString([string]$cursor) } else { '' })
        $r = & $Get $path
        foreach ($w in @($r.data)) { if ($null -ne $w) { $all.Add($w) } }
        $cursor = $r.nextCursor
        if (-not $cursor) { break }
    }
    return [pscustomobject]@{ data = $all.ToArray() }
}
