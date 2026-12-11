#Requires -Version 7.6
# ci_tempo_lint_test.ps1 -- Selbsttest von scripts/ci_tempo_lint.ps1: gruen am echten Baum, rot je Regel an einer Kopie der
# schweren Workflows mit genau einer Verletzung.
# Aufruf: .\scripts\dev\ci_tempo_lint_test.ps1     Exit-Code = Anzahl fehlgeschlagener Pruefungen. Kein Netz, kein Docker.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$Repo = git -C $PSScriptRoot rev-parse --show-toplevel
$Lint = Join-Path $Repo 'scripts/ci_tempo_lint.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "  PASS $Name" } else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:failed++ }
}
function Invoke-Lint([string]$Root) {
    $null = & pwsh -NoProfile -File $Lint -Root $Root *>&1
    return $LASTEXITCODE
}

Check 'gruen am echten Baum' ((Invoke-Lint $Repo) -eq 0)

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ci_tempo_lint_test_" + [guid]::NewGuid().ToString('N'))
try {
    # Je Fall: frische Kopie, eine Ersetzung in einer Datei, Lint muss rot werden.
    $cases = @(
        @{ Name = 'gemeinsame Gruppe fehlt';        File = 'free-gates.yml'; From = "format('heavy-feat-{0}', github.workflow)"; To = "format('{0}-{1}', github.workflow, github.ref)" }
        @{ Name = 'integ nicht ausgenommen';        File = 'genericity.yml'; From = " || startsWith(github.ref, 'refs/heads/integ/')"; To = '' }
        @{ Name = 'ci wieder in der Schlange';      File = 'ci.yml';         From = "group: `${{ format('{0}-{1}', github.workflow, github.ref) }}"; To = "group: `${{ format('heavy-feat-{0}', github.workflow) }}" }
        @{ Name = 'ci-Gruppe nicht je Ref';         File = 'ci.yml';         From = "group: `${{ format('{0}-{1}', github.workflow, github.ref) }}"; To = "group: `${{ github.workflow }}" }
        @{ Name = 'ci mit Vorab-Job';               File = 'ci.yml';         From = "`njobs:"; To = "`njobs:`n  seen:`n    runs-on: ubuntu-24.04" }
        @{ Name = 'Vorab-Job fehlt';                File = 'genericity.yml'; From = "`n  seen:"; To = "`n  seen_off:" }
        @{ Name = 'Vorab-Schritt nicht nur main-Push'; File = 'free-gates.yml'; From = "if: github.event_name == 'push' && github.ref == 'refs/heads/main'"; To = "if: github.event_name == 'push'" }
        @{ Name = 'Vorab-Schritt kann rot werden';  File = 'genericity.yml'; From = '        continue-on-error: true   # Fehler = voller Lauf'; To = '' }
        @{ Name = 'Pruef-Job ohne Bedingung';       File = 'free-gates.yml'; From = "needs.plan.outputs.roundtrip == 'true' && needs.seen.outputs.green != 'true'"; To = "needs.plan.outputs.roundtrip == 'true'" }
        @{ Name = 'Pruef-Job ohne needs seen';      File = 'genericity.yml'; From = "    needs: seen`n    if: needs.seen.outputs.green != 'true' && needs.seen.outputs.skip != 'true'`n    runs-on: ubuntu-24.04`n    timeout-minutes: 40"; To = "    if: needs.seen.outputs.green != 'true' && needs.seen.outputs.skip != 'true'`n    runs-on: ubuntu-24.04`n    timeout-minutes: 40" }
        @{ Name = 'job-budget prueft Uebersprungenes'; File = 'genericity.yml'; From = "if: always() && needs.seen.outputs.green != 'true'"; To = 'if: always()' }
        @{ Name = 'Kommentar in Spalte 0 verdeckt Job'; File = 'genericity.yml'; From = "  job-budget:`n    needs: [seen, compose-stack-cold, compose-stack-ops, linux-setup]`n    if: always() && needs.seen.outputs.green != 'true'"; To = "# Abschnitt`n  job-budget:`n    needs: [seen, compose-stack-cold, compose-stack-ops, linux-setup]`n    if: always()" }
        @{ Name = 'PR nach main nicht ausgenommen'; File = 'free-gates.yml'; From = " || github.base_ref == 'main'"; To = '' }
        @{ Name = 'cancel-in-progress nicht false'; File = 'genericity.yml'; From = 'cancel-in-progress: false'; To = "cancel-in-progress: `${{ github.event_name == 'pull_request' }}" }
        @{ Name = 'queue: max fehlt';               File = 'ci.yml';         From = '  queue: max'; To = '' }
        @{ Name = 'queue: max fehlt (gross)';       File = 'free-gates.yml'; From = '  queue: max'; To = '' }
        @{ Name = 'concurrency-Block fehlt';        File = 'genericity.yml'; From = "`nconcurrency:"; To = "`nconcurrency_off:" }
        @{ Name = 'Seed-Praefix ohne Release-Pruefung'; File = 'free-gates.yml'; From = 'if (Test-TestStackReleaseRef $env:GITHUB_REF $env:GITHUB_HEAD_REF $env:GITHUB_BASE_REF)'; To = 'if ($false)' }
        @{ Name = 'restore-keys fest';              File = 'free-gates.yml'; From = 'restore-keys: ${{ steps.key.outputs.prefix }}'; To = 'restore-keys: stack-seed-' }
        @{ Name = '-Incremental in genericity';      File = 'genericity.yml'; From = "`njobs:"; To = "`n# bootstrap_test_stack.ps1 -Reset -Incremental`njobs:" }
        @{ Name = 'Bootstrap ohne Release-Sperre';  File = 'scripts/dev/bootstrap_test_stack.ps1'; From = 'if ($Incremental -and (Test-TestStackReleaseRef $env:GITHUB_REF $env:GITHUB_HEAD_REF $env:GITHUB_BASE_REF)) { throw'; To = 'if ($false) { throw' }
    )
    foreach ($c in $cases) {
        $root = Join-Path $tmp ([guid]::NewGuid().ToString('N'))
        $wfDir = Join-Path $root '.github/workflows'
        New-Item -ItemType Directory -Force $wfDir, (Join-Path $root 'scripts/dev') | Out-Null
        foreach ($f in 'ci.yml', 'free-gates.yml', 'genericity.yml') { Copy-Item (Join-Path $Repo ".github/workflows/$f") $wfDir }
        Copy-Item (Join-Path $Repo 'scripts/dev/bootstrap_test_stack.ps1') (Join-Path $root 'scripts/dev')
        $p = if ($c.File -like '*/*') { Join-Path $root $c.File } else { Join-Path $wfDir $c.File }
        $text = [System.IO.File]::ReadAllText($p, $u8) -replace "`r`n", "`n"
        if (-not $text.Contains($c.From)) { Check "$($c.Name): Vorlage gefunden" $false; continue }
        [System.IO.File]::WriteAllText($p, $text.Replace($c.From, $c.To), $u8)
        Check "rot: $($c.Name)" ((Invoke-Lint $root) -gt 0)
    }
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "ci_tempo_lint_test: $failed rot" -ForegroundColor Red } else { Write-Host 'ci_tempo_lint_test: alles gruen' }
exit $failed
