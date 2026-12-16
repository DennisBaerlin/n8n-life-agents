#Requires -Version 7.6
# sprint_approval_test.ps1 -- prueft, dass scripts/dev/sprint_approval.ps1 nie halb aussteigt: ein abgeschnittener Aufruf schreibt
# Freigabe und Tagebuch-Zeile, eine scheiternde Zeile nennt den Befehl zum Nachtragen. Wegwerf-Repo als Haupt-Checkout, kein Docker,
# kein Netz. Die Regeln der Freigabe selbst prueft scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_approval_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Lead = 'local_aaaa0001'; $S = 's7'; $P = 'p1'

# -Pipe haengt hinter den Aufruf, im selben Prozess: nur dort bricht Select-Object das Skript ab.
function Invoke-Approval([string]$Plan, [string]$Pipe = '') {
    $cmd = "& '$(Join-Path $PSScriptRoot 'sprint_approval.ps1')' -Sprint $S -Paket $P -Plan $Plan -MainRoot '$sandbox'$Pipe; exit `$LASTEXITCODE"
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
}
function New-Plan([string]$Body) {
    $f = Join-Path $root 'plan.md'
    [IO.File]::WriteAllText($f, "$Body`nVorhandenes: nichts gefunden in scripts/lib`nFällt zuerst weg: nichts`nKosten: keine`nAbweichung: keine`n", $Utf8)
    return (Save-SprintPlan $sandbox $S $P $f).Sha.Substring(0, 12)
}
function Get-ApprovalFile([string]$Sha) { return (Join-Path $sandbox ".claude\sprint\belege\$S\$P\freigabe-$Sha.json") }
function Get-ApprovalRows([string]$Sha) {
    $f = Get-JournalPath $sandbox
    if (-not [IO.File]::Exists($f)) { return @() }
    return @([IO.File]::ReadAllText($f, $Utf8).Split([char]10) | Where-Object { $_ -cmatch "\| Freigabe \| $S-$P $Sha " })
}

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_approval_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'main'
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    foreach ($kv in @(@('user.name', 'Test'), @('user.email', 'test@example.com'))) { & git -C $sandbox config $kv[0] $kv[1] }
    Write-SandboxFile '.gitignore' ".claude/`n.env`n.local/`n"
    Write-SandboxFile 'config/process.json' ([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\config\process.json'), $Utf8))
    Write-SandboxFile 'scripts/dev/tool_a.ps1' "# a`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $proc = Join-Path $sandbox 'config\process.json'
    Write-SandboxFile '.env' "TEST_HARNESS_SECRET=erfunden-0007`n"
    $null = Register-SprintLead $sandbox $Lead $S
    $wordingFile = Join-Path $root 'wort.md'; [IO.File]::WriteAllText($wordingFile, "Baue es.`n", $Utf8)
    $taskFile = Join-Path $root 'auf.md'; [IO.File]::WriteAllText($taskFile, "Aufgabe X.`n", $Utf8)
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $null = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket $P -ProcessFile $proc -InUse @()

    $sha = New-Plan 'Erster Plan (erfunden).'
    $r = Invoke-Approval $sha ' | Select-Object -First 1'
    Assert-That ($r.Out -match 'Ja des Owners festgehalten' -and [IO.File]::Exists((Get-ApprovalFile $sha)) -and @(Get-ApprovalRows $sha).Count -eq 1) 'abgeschnittener_aufruf_freigabe_und_zeile'

    $sha2 = New-Plan 'Zweiter Plan (erfunden).'
    $diary = Get-JournalPath $sandbox
    $had = [IO.File]::Exists($diary)
    if ($had) { Move-Item -LiteralPath $diary -Destination "$diary.weg" }
    New-Item -ItemType Directory -Force $diary | Out-Null
    $r = Invoke-Approval $sha2
    Assert-That ($r.Code -eq 2 -and $r.Out -match 'Tagebuch-Zeile fehlt' -and $r.Out -match 'journal_add\.ps1 -Nachtragen' -and [IO.File]::Exists((Get-ApprovalFile $sha2))) 'zeile_scheitert_nennt_nachtragen'
    Remove-Item -LiteralPath $diary -Recurse -Force
    if ($had) { Move-Item -LiteralPath "$diary.weg" -Destination $diary }
    $null = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'journal_add.ps1') -Nachtragen -MainRoot $sandbox
    Assert-That ($LASTEXITCODE -eq 0 -and @(Get-ApprovalRows $sha2).Count -eq 1) 'nachtragen_holt_die_zeile'

    $r = Invoke-Approval 'ffffffffffff'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'andere Fassung') 'ablehnung_bleibt_exit_1'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_approval_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_approval_test: gruen' -ForegroundColor Green }
exit $script:failed
