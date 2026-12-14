#Requires -Version 7.6
# sprint_integ_worktree_test.ps1 -- prueft scripts/dev/sprint_integ_worktree.ps1 in einem Wegwerf-Repo als Haupt-Checkout mit
# erfundener .env. Kein Docker, kein Netz.
# gate: manual (Verdrahtung mit G1; dann entfaellt diese Zeile)
# Usage: .\scripts\dev\sprint_integ_worktree_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path

function Invoke-Cli([string[]]$CliArgs) {
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sprint_integ_worktree.ps1') @CliArgs -MainRoot $sandbox 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
}
function Get-Head([string]$Dir, [string]$Ref = 'HEAD') { return "$(& git -C $Dir rev-parse $Ref)".Trim() }
function Get-Dir([string]$Sprint) { return (Join-Path $sandbox ".claude\worktrees\integ-$Sprint") }
function Get-Base64([string]$Path) { return [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path)) }

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_integ_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'main'
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile '.gitignore' ".claude/`n.env`n"
    Write-SandboxFile 'README.md' "erfunden`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'wurzel')
    $first = Get-Head $sandbox
    Write-SandboxFile 'README.md' "erfunden, zweite Fassung`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'zweite')
    $mainHead = Get-Head $sandbox

    $r = Invoke-Cli @('-Sprint', 's7')
    Assert-That ($r.Code -eq 1 -and $r.Out -match '\.env fehlt' -and -not (Test-Path -LiteralPath (Get-Dir 's7'))) 'ohne_env_kein_ordner'
    Assert-That (-not (& git -C $sandbox branch --list 'integ/s7')) 'ohne_env_kein_zweig'

    $envFile = Join-Path $sandbox '.env'
    [IO.File]::WriteAllText($envFile, "TEST_HARNESS_SECRET=erfunden-0001`nDBTEST_PG_PORT=55499`n", $Utf8)
    $r = Invoke-Cli @('-Sprint', 's7')
    $d = Get-Dir 's7'
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Sammel-Ordner angelegt' -and (Get-Head $d) -eq $mainHead -and "$(& git -C $d branch --show-current)".Trim() -eq 'integ/s7') 'angelegt_ab_main'
    Assert-That ([IO.File]::Exists((Join-Path $d '.env')) -and (Get-Base64 (Join-Path $d '.env')) -eq (Get-Base64 $envFile)) 'env_kopiert'
    Assert-That (-not @(& git -C $d status --porcelain).Count) 'ordner_sauber'

    $r = Invoke-Cli @('-Sprint', 's7')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'gibt es schon') 'zweiter_aufruf_abgelehnt'

    # Ordner schon da (etwa von Hand angelegt), mit eigener .env: bleibt Byte fuer Byte.
    $d9 = Get-Dir 's9'
    New-Item -ItemType Directory -Force $d9 | Out-Null
    [IO.File]::WriteAllText((Join-Path $d9 '.env'), "TEST_HARNESS_SECRET=erfunden-0009`n", $Utf8)
    $before = Get-Base64 (Join-Path $d9 '.env')
    $r = Invoke-Cli @('-Sprint', 's9')
    Assert-That ($r.Code -eq 1 -and (Get-Base64 (Join-Path $d9 '.env')) -eq $before -and @(Get-ChildItem -LiteralPath $d9 -Force).Count -eq 1) 'ordner_da_nichts_angefasst'
    Assert-That (-not (& git -C $sandbox branch --list 'integ/s9')) 'ordner_da_kein_zweig'

    # Zweig in einem anderen Ordner ausgecheckt.
    $other = Join-Path $root 'anderswo'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'integ/s10', $other, $first)
    $r = Invoke-Cli @('-Sprint', 's10')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'schon in .*ausgecheckt' -and -not (Test-Path -LiteralPath (Get-Dir 's10'))) 'zweig_anderswo_kein_ordner'

    # Zweig da, nirgends ausgecheckt: Der Ordner zeigt seinen Stand, nicht den von main.
    Invoke-SandboxGit @('branch', 'integ/s11', $first)
    $r = Invoke-Cli @('-Sprint', 's11')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'ausgecheckt' -and (Get-Head (Get-Dir 's11')) -eq $first -and (Get-Head $sandbox 'refs/heads/integ/s11') -eq $first) 'vorhandener_zweig_genutzt'

    $r = Invoke-Cli @('-Sprint', 's12', '-From', $first)
    Assert-That ($r.Code -eq 0 -and (Get-Head (Get-Dir 's12')) -eq $first) 'neu_ab_from'

    # Zweig nur bei origin (frischer Checkout): Der lokale entsteht von dort statt ab main; -From wird abgelehnt.
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/integ/s13', $first)
    $r = Invoke-Cli @('-Sprint', 's13', '-From', $mainHead)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'bei origin' -and -not (Test-Path -LiteralPath (Get-Dir 's13'))) 'origin_mit_from_abgelehnt'
    $r = Invoke-Cli @('-Sprint', 's13')
    Assert-That ($r.Code -eq 0 -and (Get-Head (Get-Dir 's13')) -eq $first -and (Get-Head $sandbox 'refs/heads/integ/s13') -eq $first) 'origin_zweig_genutzt'
    $r = Invoke-Cli @('-Sprint', 's14', '-From', $first)
    Invoke-SandboxGit @('worktree', 'remove', '--force', (Get-Dir 's14'))
    $r = Invoke-Cli @('-Sprint', 's14', '-From', $mainHead)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'gibt es schon' -and (Get-Head $sandbox 'refs/heads/integ/s14') -eq $first) 'vorhandener_zweig_mit_from_abgelehnt'

    # Lokal und bei origin: Liegt der lokale Zweig hinter origin, fehlte dort schon Eingespieltes; liegt er vorn, ist das normal.
    Invoke-SandboxGit @('branch', 'integ/s15', $first)
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/integ/s15', $mainHead)
    $r = Invoke-Cli @('-Sprint', 's15')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'enthält origin/integ/s15 nicht' -and -not (Test-Path -LiteralPath (Get-Dir 's15'))) 'lokal_hinter_origin_abgelehnt'
    Invoke-SandboxGit @('branch', 'integ/s16', $mainHead)
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/integ/s16', $first)
    $r = Invoke-Cli @('-Sprint', 's16')
    Assert-That ($r.Code -eq 0 -and (Get-Head (Get-Dir 's16')) -eq $mainHead) 'lokal_vor_origin_genutzt'

    # git scheitert (Ausgangsstand gibt es nicht): Fehler, Exit 2, kein Ordner.
    $r = Invoke-Cli @('-Sprint', 's17', '-From', 'gibt-es-nicht')
    Assert-That ($r.Code -eq 2 -and $r.Out -match 'FEHLER' -and -not (Test-Path -LiteralPath (Get-Dir 's17'))) 'git_fehler_exit2'

    $r = Invoke-Cli @('-Sprint', 'S7x')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ungültig') 'sprint_ungueltig'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_integ_worktree_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_integ_worktree_test: gruen' -ForegroundColor Green }
exit $script:failed
