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
Check 'nur Doku -> keine Suite' ((Select-Suites 'docs/reference/scripts.md') -eq 'NONE')
Check 'Treiber -> nur seine Suite' ((Select-Suites 'scripts/dev/cron_text_test.ps1') -eq 'cron_text')
Check 'Fall-Daten von backup -> backup' ((Select-Suites 'tests/backup/cases.sh') -eq 'backup')
Check 'Paket -> alle' ((Select-Suites 'packages/core/manifest.json') -eq 'ALL')
Check 'unbekannte Datei -> alle (lieber zu viel)' ((Select-Suites 'neu/datei.txt') -eq 'ALL')
Check 'Gegenfall: -Changed a,b sind zwei Dateien' ((Select-Suites 'tests/backup/cases.sh,docs/reference/scripts.md') -eq 'backup')  # lint-ignore: zwei Namen in einem -Changed-Wert

# Basis des Plan-Jobs: gezielte Probelaeufe rechnen gegen main, nie gegen einen Zweig, den der Workflow erst suchen muesste.
$fgText = [System.IO.File]::ReadAllText((Join-Path $Repo '.github/workflows/free-gates.yml'), $u8)
Check 'Plan-Job: Basis ist origin/main' ($fgText.Contains("`$base = 'origin/main'") -and $fgText.Contains('ci_affected_suites.ps1 -Base $base'))
Check 'Plan-Job: kein Abruf eines Zweig-Namens fuer die Basis' (-not $fgText.Contains('for-each-ref --sort=-committerdate'))

# Git-Weg: Namen kommen woertlich (scripts/lib/git_names.ps1), ein Komma gehoert zum Namen; mehrere Namen bleiben mehrere Dateien
# (sonst traf der erste Name allein das Muster: eine Doku-Datei vorn machte NONE).
. (Join-Path $Repo 'scripts/lib/git_sandbox.ps1')
Clear-GitEnvironment
function Select-SuitesGit([string[]]$Files) {
    $sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ci_affected_" + [guid]::NewGuid().ToString('N').Substring(0, 12))
    try {
        New-Item -ItemType Directory -Force $sandbox | Out-Null
        Initialize-GitSandbox $sandbox
        Write-SandboxFile 'basis.txt' "b`n"  # lint-ignore: erfundene Pfade
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'eins'); Invoke-SandboxGit @('branch', 'basis')
        foreach ($f in $Files) { Write-SandboxFile $f "x`n" }
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'zwei')
        return ((& pwsh -NoProfile -File $sel -Base basis -GitDir $sandbox) -join '').Trim()
    } finally { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}
$got = Select-SuitesGit @('tests/backup/a,b.sh')  # lint-ignore: erfundene Pfade
Check "Git-Weg: Komma im Namen bleibt eine Datei ($got)" ($got -eq 'backup')
# Die Namen von git diff --name-only 0cc4195bc a254554fc: Der Lauf 51021880787 dazu fuhr keine Suite.
$importNames = @('docs/fn_catalog.md', 'packages/finance/build/workflows/agent.finance.ps1', 'packages/finance/build/workflows/import_tool_specs.ps1',
    'packages/finance/build/workflows/tools/import_bank_export.ps1', 'packages/finance/db/finance.import_init.sql', 'packages/finance/db/migrations/R__fn_statement_prepare.sql',
    'packages/finance/db/migrations/R__fn_user_value_origin.sql', 'packages/finance/locales/de.json', 'packages/finance/locales/en.json', 'packages/finance/locales/ko.json',
    'packages/finance/workflows/7SjtZ60SOvtX1pDL-agent.finance.tool_import_bank_export.json', 'packages/finance/workflows/S4gO9s0FAm6oFQYr-agent.finance.json',
    'scripts/mock_lint.ps1', 'tests/agent/cross/conversation_cases_import.json', 'tests/db/cross/test_role_permissions.sql', 'tests/db/finance/test_bank_statement_bondora.sql',
    'tests/db/finance/test_bank_statement_csv.sql', 'tests/db/finance/test_bank_statement_pool.sql', 'tests/db/finance/test_fn_user_value_origin.sql', 'tests/mock_llm/scenarios_import.json')
$got = Select-SuitesGit $importNames
Check "Git-Weg: Liste von a254554fc wie -Changed ($got)" ($got -eq 'ALL' -and $got -eq (Select-Suites ($importNames -join ',')))
$got = Select-SuitesGit @('docs/reference/scripts.md', 'tests/agent/cross/conversation_cases_import.json')
Check "Git-Weg: Doku vorn, Fall-Datei dahinter -> alle ($got)" ($got -eq 'ALL')
$got = Select-SuitesGit @('docs/reference/scripts.md', 'docs/reference/ui.md', 'README.md')
Check "Git-Weg: nur Doku, mehrere Dateien -> keine Suite ($got)" ($got -eq 'NONE')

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
