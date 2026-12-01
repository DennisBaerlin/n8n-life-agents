#Requires -Version 7.6
# ci_suite_paths_lint_test.ps1 -- Selbsttest der Suiten-Auswahl fuer feat-Branches: Muster-Uebersetzung, Auswahl
# (scripts/lib/ci_suite_paths.ps1 Get-CiAffectedSuites ueber scripts/ci_affected_suites.ps1) und der Waechter
# scripts/ci_suite_paths_lint.ps1 gruen am Baum, rot je Regel an einer veraenderten Kopie von config/ci_suite_paths.json.
# Aufruf: .\scripts\dev\ci_suite_paths_lint_test.ps1     Exit-Code = Anzahl fehlgeschlagener Pruefungen. Kein Netz, kein Docker.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$Repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $Repo 'scripts/lib/ci_suite_paths.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "  PASS $Name" } else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:failed++ }
}

# Muster
Check '** trifft null Ordner' ('a.md' -cmatch (ConvertTo-CiGlobRegex '**/*.md'))
Check '** trifft tiefe Ordner' ('x/y/z.md' -cmatch (ConvertTo-CiGlobRegex '**/*.md'))
Check '* bleibt im Ordner' (-not ('d/e/a.ps1' -cmatch (ConvertTo-CiGlobRegex 'd/*')))
Check 'Punkt ist woertlich' (-not ('configXui' -cmatch (ConvertTo-CiGlobRegex 'config.ui')))

# Auswahl (dasselbe Skript wie der Plan-Job)
$sel = Join-Path $Repo 'scripts/ci_affected_suites.ps1'
function Select-Suites([string]$Changed) { return ((& pwsh -NoProfile -File $sel -Changed $Changed) -join '').Trim() }
Check 'nur Doku -> keine Suite' ((Select-Suites 'docs/reference/tests.md') -eq 'NONE')
Check 'Treiber -> nur seine Suite' ((Select-Suites 'scripts/dev/cron_text_test.ps1') -eq 'cron_text')
Check 'Fall-Daten von backup -> backup' ((Select-Suites 'tests/backup/cases.sh') -eq 'backup')
Check 'Paket -> alle' ((Select-Suites 'packages/core/manifest.json') -eq 'ALL')
Check 'unbekannte Datei -> alle (lieber zu viel)' ((Select-Suites 'neu/datei.txt') -eq 'ALL')

# Waechter
$lint = Join-Path $Repo 'scripts/ci_suite_paths_lint.ps1'
function Invoke-Lint([string]$MapPath) {
    $a = @('-NoProfile', '-File', $lint); if ($MapPath) { $a += @('-MapPath', $MapPath) }
    $null = & pwsh @a *>&1
    return $LASTEXITCODE
}
Check 'Waechter gruen am Baum' ((Invoke-Lint '') -eq 0)
$orig = [System.IO.File]::ReadAllText((Join-Path $Repo 'config/ci_suite_paths.json'), $u8)
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ci_suite_paths_" + [guid]::NewGuid().ToString('N') + '.json')
try {
    $cases = @(
        @{ Name = 'Datei ohne Zuordnung';      From = '    "docs/**",'; To = '' }
        @{ Name = 'Allesfresser in none';      From = '    "tests/db/**",'; To = '    "**",' }
        @{ Name = 'unbekannte Suite';          From = '"backup": ['; To = '"backupx": [' }
        @{ Name = 'Treiber laedt Fremdes';     From = '    "scripts/dev/test_n8n_state.ps1",'; To = '' }
        @{ Name = 'totes Muster';              From = '    "tests/db/**",'; To = '    "tests/db/**", "tests/gibtsnicht/**",' }
    )
    foreach ($c in $cases) {
        if (-not $orig.Contains($c.From)) { Check "$($c.Name): Vorlage gefunden" $false; continue }
        [System.IO.File]::WriteAllText($tmp, $orig.Replace($c.From, $c.To), $u8)
        Check "rot: $($c.Name)" ((Invoke-Lint $tmp) -gt 0)
    }
} finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "ci_suite_paths_lint_test: $failed rot" -ForegroundColor Red } else { Write-Host 'ci_suite_paths_lint_test: alles gruen' }
exit $failed
