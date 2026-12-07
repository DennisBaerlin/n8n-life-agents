#Requires -Version 7.6
# Lints, die ihre Dateiliste aus git lesen, muessen rot enden, wenn git scheitert: eine leere Liste hiesse sonst "nichts zu
# pruefen" und der Lauf waere gruen. Jeder Lint laeuft in einem eigenen Prozess, in dem GIT_INDEX_FILE auf eine kaputte Datei zeigt:
# rev-parse geht dann noch, ls-files endet mit Exit 128. (Faellt git ganz aus, bricht schon die Suche nach der Repo-Wurzel ab.)
# Kein Docker, kein Netz.
# Usage: .\scripts\dev\lint_git_fail_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$fails = 0
$shell = (Get-Process -Id $PID).Path
$lints = 'ci_suite_paths_lint', 'hook_filter_lint', 'layout_lint', 'ps_edition_lint', 'ps_glue_lint', 'secret_stdin_lint', 'size_lint', 'skill_ref_lint'
$before = $env:GIT_INDEX_FILE
$bad = Join-Path ([System.IO.Path]::GetTempPath()) ('kein_index_' + [guid]::NewGuid().ToString('N'))
[System.IO.File]::WriteAllText($bad, 'kein Index')
try {
    $env:GIT_INDEX_FILE = $bad
    foreach ($l in $lints) {
        $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "..\$l.ps1") *>&1 | ForEach-Object { "$_" }) -join "`n"
        if ($LASTEXITCODE -ne 0 -and $out -match 'git .* nicht lesbar') { Write-Host "  PASS ${l}: git-Fehler ist rot" -ForegroundColor Green }
        else { Write-Host "  FAIL ${l}: git-Fehler ist rot (Exit $LASTEXITCODE): $($out.Substring(0, [Math]::Min(300, $out.Length)))" -ForegroundColor Red; $fails++ }
    }
} finally { if ($null -eq $before) { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue } else { $env:GIT_INDEX_FILE = $before }; Remove-Item -LiteralPath $bad -ErrorAction SilentlyContinue }
if ($fails -eq 0) { Write-Host 'PASS lint_git_fail_test' -ForegroundColor Green } else { Write-Host "FAIL lint_git_fail_test ($fails)" -ForegroundColor Red }
exit $fails
