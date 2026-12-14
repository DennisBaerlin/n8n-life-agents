#Requires -Version 7.6
# stop_test_containers_test.ps1 -- prueft scripts/dev/stop_test_containers.ps1 -ComposeOnly an Wegwerf-Verbuenden aus busybox
# (scripts/lib/compose_probe.ps1, kein Pull, keine Ports): Der Verbund des genannten Worktrees samt State-Datei ist danach weg, ein
# fremder bleibt. Ohne Docker oder busybox:latest entfaellt der Lauf. Die Auswahl selbst prueft scripts/dev/substrate_reservation_test.ps1.
# Usage: .\scripts\dev\stop_test_containers_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\compose_probe.ps1')
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}

Write-Host 'stop_test_containers.ps1 -ComposeOnly (Verbund-Zweig):'
if (-not (Test-ProbeDocker)) {
    Write-Host '  [SKIP] kein Docker oder busybox:latest nicht lokal vorhanden'
    exit 0
}
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('stop_test_containers_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$state = Join-Path $sandbox 'local'
$stopper = Join-Path $PSScriptRoot 'stop_test_containers.ps1'
$probe = New-ProbePrefix
$swt = "C:\${probe}-stop-worktree"
try {
    New-Probe "${probe}s" $swt $state
    New-Probe "${probe}t" "C:\${probe}-fremder-worktree" $state
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $stopper -ComposeOnly -Worktree $swt -StateDir $state *> $null
    $stopCode = $LASTEXITCODE
    Assert-That 'stop_test_containers -ComposeOnly: Verbund dieses Worktrees weg' (-not (Test-DExists 'container' "${probe}s-anchor") -and -not (Test-DExists 'network' "${probe}s_internal") -and -not (Test-DExists 'volume' "${probe}s_pgdata"))
    Assert-That 'stop_test_containers -ComposeOnly: Exit 0 und State-Datei weg' ($stopCode -eq 0 -and -not (Test-Path (Join-Path $state "n8ntest_state.${probe}s.json")))
    Assert-That 'stop_test_containers -ComposeOnly: fremder Verbund bleibt' ((Test-DExists 'container' "${probe}t-anchor") -and (Test-DExists 'volume' "${probe}t_pgdata"))
} finally {
    foreach ($proj in "${probe}s", "${probe}t") { Remove-Probe $proj }
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "stop_test_containers_test: $failed Fehler."
exit $failed
