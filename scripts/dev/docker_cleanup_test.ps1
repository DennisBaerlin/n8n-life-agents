#Requires -Version 7.6
# Test von scripts/dev/docker_cleanup.ps1: Auswahl-Logik mit erfundenen Listen und Laeufe gegen ein Protokoll-docker im PATH:
# WhatIf ruft kein rm, rmi oder volume rm, -Apply ruft alle drei (Gegenprobe). Kein Docker, nichts wird geloescht.
# Usage:  .\scripts\dev\docker_cleanup_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $repo 'scripts\lib\docker_cleanup_select.ps1')
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}

Write-Host 'Auswahl:'
$lines = @(
    'n8ntest-a|exited|',
    'lifeagents-dbtest-x|exited|',
    'ta-voltest-db|created|',
    'misc-sub|exited|lifeagents.substrate=n8n,foo=bar',
    'desk|dead|io.lifeagents.desktop=1',
    'real-n8n|exited|io.lifeagents.install=lifeagents,com.docker.compose.project=lifeagents',
    'real-anchor|exited|io.lifeagents.install=lifeagents',
    's4x-bridge|exited|io.lifeagents.install=s4x,lifeagents.substrate=n8n-bridge,lifeagents.worktree=C:/wt/x',
    's4x-mock|exited|io.lifeagents.install=s4x,lifeagents.worktree=C:/wt/x',
    'n8ntest-live|running|lifeagents.substrate=n8n',
    'fremd-db|exited|com.example=1',
    'postgres-privat|exited|',
    'nginx|running|'
)
$sel = @(Select-StoppedOwnContainers @($lines | ForEach-Object { ConvertFrom-ContainerLine $_ }) | ForEach-Object Name)
Assert-That 'eigene gestoppte Container gewaehlt' (($sel -join ',') -eq 'n8ntest-a,lifeagents-dbtest-x,ta-voltest-db,misc-sub,s4x-bridge,s4x-mock')
Assert-That 'echte Start-App-Installation (io.lifeagents.install allein) und io.lifeagents.desktop bleiben' ($sel -notcontains 'real-n8n' -and $sel -notcontains 'real-anchor' -and $sel -notcontains 'desk')
Assert-That 'Images: io.lifeagents.install ist kein Eigen-Etikett' ($OwnImageLabels -notcontains 'io.lifeagents.install')
Assert-That 'laufender eigener Container bleibt' ($sel -notcontains 'n8ntest-live')
Assert-That 'fremde Container bleiben' ($sel -notcontains 'fremd-db' -and $sel -notcontains 'postgres-privat' -and $sel -notcontains 'nginx')
$hex = ('ab' * 32)
$v = @(Select-DanglingAnonymousVolumes @($hex, 'pgdata', 'my-volume', ('Z' * 64)))
Assert-That 'nur 64-Hex-Volumes' ($v.Count -eq 1 -and $v[0] -eq $hex)

Write-Host 'WhatIf-Lauf (Protokoll-docker):'
# Ein docker.ps1 vorne im PATH schreibt jeden Aufruf mit und antwortet selbst mit erfundenen eigenen Objekten; nichts erreicht den
# echten Daemon. Echte Zaehlungen vorher/nachher sind kein Beleg: parallele Commit-Haken legen Container an und bauen sie ab.
$shimDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dct_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $shimDir | Out-Null
$log = Join-Path $shimDir 'calls.log'
$hexVol = 'cd' * 32
[System.IO.File]::WriteAllText((Join-Path $shimDir 'docker.ps1'), @"
`$a = @(`$args | ForEach-Object { "`$_" })
[System.IO.File]::AppendAllText('$log', ((`$a -join ' ') + "``n"))
switch (`$a[0]) {
    'ps'     { 'n8ntest-probe|exited|' }
    'images' { 'sha256:0000000000ab' }
    'volume' { if (`$a[1] -eq 'ls') { '$hexVol' } }
}
exit 0
"@, (New-Object System.Text.UTF8Encoding($true)))
$savedPath = $env:PATH
function Invoke-Cleanup([string[]]$CleanupArgs) {
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log }
    $o = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'scripts\dev\docker_cleanup.ps1') @CleanupArgs
    $calls = if (Test-Path -LiteralPath $log) { @([System.IO.File]::ReadAllLines($log)) } else { @() }
    return @{ code = $LASTEXITCODE; out = ($o -join "`n"); calls = $calls; deletes = @($calls | Where-Object { $_ -match '^(rm|rmi|volume rm)\b' }) }
}
try {
    $env:PATH = "$shimDir;$savedPath"
    $r = Invoke-Cleanup @()
    Assert-That 'Protokoll-docker wird benutzt (ps -a im Protokoll)' (@($r.calls | Where-Object { $_ -like 'ps -a*' }).Count -ge 1) ($r.calls -join ' | ')
    Assert-That 'Exit 0 und WhatIf-Hinweis' ($r.code -eq 0 -and $r.out -match 'WhatIf: nichts geloescht') $r.out
    Assert-That 'Standard fasst verwaiste Volumes nicht an' ($r.out -notmatch 'WARNUNG' -and $r.out -match 'IncludeOrphanAnonymousVolumes')
    Assert-That 'WhatIf ruft kein rm, rmi oder volume rm' ($r.deletes.Count -eq 0) ($r.deletes -join ' | ')
    $r = Invoke-Cleanup @('-IncludeOrphanAnonymousVolumes')
    Assert-That 'Schalter warnt' ($r.out -match 'WARNUNG' -and $r.out -match 'WhatIf: nichts geloescht') $r.out
    Assert-That 'Schalter im WhatIf ruft kein rm, rmi oder volume rm' ($r.deletes.Count -eq 0) ($r.deletes -join ' | ')
    # Gegenprobe: ohne WhatIf landen alle drei Loesch-Aufrufe im Protokoll (sonst bewiese das leere Protokoll oben nichts).
    $r = Invoke-Cleanup @('-Apply', '-IncludeOrphanAnonymousVolumes')
    Assert-That 'Gegenprobe -Apply: rm -fv, volume rm und rmi im Protokoll' (
        $r.deletes -contains 'rm -fv n8ntest-probe' -and $r.deletes -contains "volume rm $hexVol" -and $r.deletes -contains 'rmi sha256:0000000000ab') ($r.deletes -join ' | ')
} finally {
    $env:PATH = $savedPath
    Remove-Item -LiteralPath $shimDir -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "docker_cleanup_test: $failed Fehler."
exit $failed
