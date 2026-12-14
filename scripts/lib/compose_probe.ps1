#Requires -Version 7.6
# compose_probe.ps1 -- Wegwerf-Verbuende aus busybox fuer Tests des Verbund-Abbaus: Etiketten wie ein echter Verbund
# (io.lifeagents.install, lifeagents.substrate, lifeagents.worktree), Netz und anchor-Container, keine Ports, kein Pull.
# Dot-sourcen. Nutzer: scripts/dev/substrate_reservation_test.ps1, scripts/dev/stop_test_containers_test.ps1.

# Exit-Code eines docker-Aufrufs, Ausgabe verworfen.
function Invoke-D([string[]]$a) {
    & docker @a 2>&1 | Out-Null
    return $LASTEXITCODE
}
function Test-DExists([string]$kind, [string]$name) { return ((Invoke-D @($kind, 'inspect', $name)) -eq 0) }
# Ohne $worktree kein Traeger-Volume: zaehlt dann nicht als Substrat (wie eine eigene Installation).
function New-Probe([string]$proj, [string]$worktree, [string]$stateDir) {
    $lab = @('--label', "io.lifeagents.install=$proj")
    if ($worktree) {
        [void](Invoke-D (@('volume', 'create') + $lab + @('--label', 'lifeagents.substrate=n8n', '--label', "lifeagents.worktree=$worktree", "${proj}_pgdata")))
    }
    [void](Invoke-D (@('volume', 'create') + $lab + @("${proj}_var_la")))
    [void](Invoke-D (@('network', 'create') + $lab + @("${proj}_internal")))
    [void](Invoke-D (@('run', '-d', '--name', "$proj-anchor") + $lab + @('--network', "${proj}_internal", 'busybox:latest', 'sleep', '600')))
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    Set-Content -LiteralPath (Join-Path $stateDir "n8ntest_state.$proj.json") -Value '{}'
}
function Remove-Probe([string]$proj) {
    [void](Invoke-D @('rm', '-fv', "$proj-anchor")); [void](Invoke-D @('network', 'rm', "${proj}_internal"))
    foreach ($v in 'pgdata', 'var_la') { [void](Invoke-D @('volume', 'rm', "${proj}_$v")) }
}
# Namens-Anfang je Lauf: Zwei Tests im selben Commit (gleiche Haken-Prioritaet laeuft parallel) oder zwei Sessions zugleich sehen
# sonst die Wegwerf-Verbuende und Worktree-Etiketten des anderen, eine Zaehlung wird falsch, ein Abbau trifft fremde.
function New-ProbePrefix { 's4t5' + [guid]::NewGuid().ToString('N').Substring(0, 6) }
# $true, wenn Docker laeuft und busybox:latest lokal liegt (kein Pull).
function Test-ProbeDocker {
    try { & docker image inspect busybox:latest *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}
