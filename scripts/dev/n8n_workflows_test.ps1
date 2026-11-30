#Requires -Version 5.1
# Get-N8nWorkflowList (scripts/lib/n8n_workflows.ps1) mit einer API-Attrappe: alle Seiten ueber nextCursor, Cursor maskiert,
# Filter bleibt erhalten, endloser Cursor bricht ab. Dazu der Waechter ueber den Baum: kein Skript (scripts/, provisioning/,
# .claude/hooks/) holt die Workflow-Liste mit nur einer Seite. Erlaubt sind der Helfer selbst, eine Zeile, die den Cursor fuehrt
# (Blaetter-Schleife in bash), und limit=1 (Erreichbarkeits-Probe). Kein Netz, kein Docker.
# Usage: .\scripts\dev\n8n_workflows_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\n8n_workflows.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}

# Drei Seiten: der zweite Cursor enthaelt Zeichen, die in einer URL maskiert werden muessen.
$script:calls = @()
$pages = @{
    ''         = [pscustomobject]@{ data = @([pscustomobject]@{ name = 'a' }, [pscustomobject]@{ name = 'b' }); nextCursor = 'c1' }
    'c1'       = [pscustomobject]@{ data = @([pscustomobject]@{ name = 'c' }); nextCursor = 'x/y+z=' }
    'x/y+z='   = [pscustomobject]@{ data = @([pscustomobject]@{ name = 'core.sub_show_thinking' }); nextCursor = $null }
}
$fake = {
    param($p)
    $script:calls += $p
    $c = if ($p -match '[?&]cursor=([^&]+)') { [uri]::UnescapeDataString($Matches[1]) } else { '' }
    $pages[$c]
}
$r = Get-N8nWorkflowList -Get $fake
Check 'alle drei Seiten gelesen' ($script:calls.Count -eq 3) "$($script:calls.Count) Aufrufe"
Check 'alle Workflows in .data, auch der hinter der Seitengrenze' ((@($r.data | ForEach-Object { $_.name }) -join ',') -eq 'a,b,c,core.sub_show_thinking') (@($r.data | ForEach-Object { $_.name }) -join ',')
Check 'jede Seite mit limit=250' (@($script:calls | Where-Object { $_ -notmatch 'limit=250' }).Count -eq 0) ($script:calls -join ' | ')
Check 'Cursor maskiert' ($script:calls[2] -match 'cursor=x%2Fy%2Bz%3D') $script:calls[2]

$script:calls = @()
$r = Get-N8nWorkflowList -Get $fake -Query 'active=false'
Check 'Filter steht in jeder Seite' (@($script:calls | Where-Object { $_ -notmatch '^workflows\?active=false&limit=250' }).Count -eq 0) ($script:calls -join ' | ')

$one = Get-N8nWorkflowList -Get { param($p) [pscustomobject]@{ data = @([pscustomobject]@{ name = 'nur' }) } }
Check 'eine Seite ohne nextCursor: ein Workflow' (@($one.data).Count -eq 1) "$(@($one.data).Count)"
$none = Get-N8nWorkflowList -Get { param($p) [pscustomobject]@{ data = @() } }
Check 'leere Instanz: leere Liste' (@($none.data).Count -eq 0) "$(@($none.data).Count)"
$threw = $false
try { [void](Get-N8nWorkflowList -Get { param($p) [pscustomobject]@{ data = @(); nextCursor = 'immer' } } -MaxPages 3) } catch { $threw = $true }
Check 'endloser Cursor bricht ab' $threw ''

# --- Waechter: keine Einzelseiten-Abfrage der Workflow-Liste im Baum ---------------------------------------------------------
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel)
$self = @('scripts/lib/n8n_workflows.ps1', 'scripts/dev/n8n_workflows_test.ps1')
$hits = New-Object System.Collections.Generic.List[string]
foreach ($rel in @(git -C $repo ls-files -- 'scripts/*.ps1' 'provisioning/*.sh' 'provisioning/*.tpl' '.claude/hooks/*.ps1')) {
    if ($self -contains $rel) { continue }
    $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $repo $rel))) {
        $n++
        if ($line -notmatch 'workflows\?[^''"\s]*limit=(\d+)') { continue }
        if ($Matches[1] -eq '1' -or $line -match 'cursor') { continue }
        $hits.Add("${rel}:$n")
    }
}
Check 'kein Skript holt die Workflow-Liste mit nur einer Seite (Get-N8nWorkflowList bzw. _wf_live_pages)' ($hits.Count -eq 0) ($hits -join ', ')

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
