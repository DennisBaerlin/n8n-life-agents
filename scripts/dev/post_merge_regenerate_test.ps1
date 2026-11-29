#Requires -Version 5.1
# Test der Auswahl in scripts/post_merge_regenerate.ps1: welche Quellen-Dateien welchen Generator anstossen (Tokens, Site, fn-Katalog,
# Einstellungs-Uebersicht) und dass .gitattributes die erzeugten Kataloge ohne Konflikt zusammenfuehrt;
# dazu -Commit/-Plan gegen echte Merges in einem Wegwerf-Repo (braucht git) und die Warnung statt Erfolgsmeldung, wenn ein Generator
# scheitert (Stand-in mit Exit 3). Baut nichts Echtes.
# Usage:  .\scripts\dev\post_merge_regenerate_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$script = Join-Path $repo 'scripts\post_merge_regenerate.ps1'
$failed = 0
function Test-Case($name, [string[]]$files, $expect) {
    $out = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $script -Files $files) -join ''
    if ($out -eq $expect) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name (erwartet '$expect', war '$out')" -ForegroundColor Red; $script:failed++ }
}
Test-Case 'keine relevante Datei'             @('README.md', 'docs/config_catalog.md') 'Tokens=False Site=False FnCatalog=False ConfigCatalog=False'
Test-Case 'Token-Quelle: Tokens und Site'    @('config/ui.tokens.json')                       'Tokens=True Site=True FnCatalog=False ConfigCatalog=False'
Test-Case 'Token-Skript mit Windows-Pfad'    @('scripts\build_ui_tokens.ps1')                  'Tokens=True Site=True FnCatalog=False ConfigCatalog=False'
Test-Case 'Site-Quelle: nur Site'            @('docs/site/layouts/partials/mark.html')                'Tokens=False Site=True FnCatalog=False ConfigCatalog=False'
Test-Case 'Site-Output allein loest nichts'  @('docs/site/public/index.html')                  'Tokens=False Site=False FnCatalog=False ConfigCatalog=False'
Test-Case 'Site-Skript'                       @('scripts/build_site.ps1')                       'Tokens=False Site=True FnCatalog=False ConfigCatalog=False'
Test-Case 'fn-Quelle: nur fn-Katalog'         @('packages/finance/db/migrations/R__fn_account_confirmed_until.sql') 'Tokens=False Site=False FnCatalog=True ConfigCatalog=True'
Test-Case 'fn-Generator mit Windows-Pfad'   @('scripts\gen_fn_catalog.ps1')                 'Tokens=False Site=False FnCatalog=True ConfigCatalog=False'
Test-Case 'Katalog-Output allein loest nichts' @('docs/fn_catalog.md')                       'Tokens=False Site=False FnCatalog=False ConfigCatalog=False'
Test-Case 'Versions-Migration ist keine fn-Quelle' @('packages/finance/db/migrations/V001__rename_loan_payout_to_disbursement.sql') 'Tokens=False Site=False FnCatalog=False ConfigCatalog=False'
Test-Case 'Manifest: nur Einstellungs-Uebersicht'  @('packages/finance/manifest.json')                'Tokens=False Site=False FnCatalog=False ConfigCatalog=True'
Test-Case 'Workflow und Shell-Leser'          @('packages/core/workflows/Wm3rT8kZq5Lp2VxN-core.sub_send_reminders_menu.json', 'provisioning/lib/backup_cli.sh') 'Tokens=False Site=False FnCatalog=False ConfigCatalog=True'
Test-Case 'Uebersichts-Generator'             @('scripts\gen_config_catalog.ps1')             'Tokens=False Site=False FnCatalog=False ConfigCatalog=True'
# Echter Git-Ablauf im Wegwerf-Repo (-Plan baut nichts). Ohne die GIT_*-Variablen wuerde jedes git hier das Repo des Aufrufers
# treffen, wenn der Test aus einem Git-Hook laeuft.
Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { Set-Item "Env:$($_.Name)" $null }
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pmr_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
# Git schreibt Hinweise nach stderr; unter ErrorActionPreference=Stop macht PS 5.1 daraus einen Abbruch.
function Invoke-Git {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & git -C $tmp -c user.email=t@example.org -c user.name=t -c commit.gpgsign=false -c core.autocrlf=false -c core.hooksPath=NUL @args *> $null
    $ErrorActionPreference = $prev
}
function Test-Plan($name, [string[]]$extra, $expect) {
    Push-Location $tmp
    try { $out = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $script @extra -Plan) -join '' } finally { Pop-Location }
    if ($out -eq $expect) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name (erwartet '$expect', war '$out')" -ForegroundColor Red; $script:failed++ }
}
try {
    Invoke-Git init -q -b main
    $page = Join-Path $tmp 'docs\site\content\page.md'
    New-Item -ItemType Directory -Path (Split-Path $page) | Out-Null
    [System.IO.File]::WriteAllText($page, "eins`ntwo`ndrei`n")
    Invoke-Git add -A; Invoke-Git commit -q -m base
    Invoke-Git checkout -q -b side
    [System.IO.File]::WriteAllText($page, "eins`nside`ndrei`n"); Invoke-Git commit -qam side
    Invoke-Git checkout -q main
    [System.IO.File]::WriteAllText($page, "eins`nmain`ndrei`n"); Invoke-Git commit -qam main
    # Konflikt-Merge: git ruft post-merge nicht; nach der Aufloesung schliesst `git commit` ihn ab.
    Invoke-Git merge side
    [System.IO.File]::WriteAllText($page, "eins`nbeide`ndrei`n"); Invoke-Git add -A; Invoke-Git commit -q -m 'merge side'
    Test-Plan 'Konflikt-Merge-Commit: -Commit findet die Site-Quelle' @('-Commit') 'Tokens=False Site=True FnCatalog=False ConfigCatalog=False'
    # Ein gewoehnlicher Commit loest nichts aus, auch wenn ORIG_HEAD vom Merge noch auf einen Site-Stand zeigt.
    [System.IO.File]::WriteAllText((Join-Path $tmp 'notes.txt'), "x`n"); Invoke-Git add -A; Invoke-Git commit -q -m plain
    Test-Plan 'gewoehnlicher Commit: -Commit tut nichts' @('-Commit') ''
    # Sauberer Merge ohne Konflikt: der post-merge-Weg (ORIG_HEAD..HEAD) findet die Quelle.
    Invoke-Git checkout -q -b other main~1
    $layout = Join-Path $tmp 'docs\site\layouts\x.html'
    New-Item -ItemType Directory -Path (Split-Path $layout) | Out-Null
    [System.IO.File]::WriteAllText($layout, "<p>x</p>`n"); Invoke-Git add -A; Invoke-Git commit -q -m layout
    Invoke-Git checkout -q main
    Invoke-Git merge --no-ff -m 'merge other' other
    Test-Plan 'sauberer Merge: ORIG_HEAD..HEAD findet die Site-Quelle' @() 'Tokens=False Site=True FnCatalog=False ConfigCatalog=False'
    # Scheitert der Generator (Stand-in mit Ausgabe UND Exit 3), steht die Warnung da, nicht die Erfolgsmeldung.
    $stub = Join-Path $tmp 'scripts\build_site.ps1'
    New-Item -ItemType Directory -Path (Split-Path $stub) | Out-Null
    [System.IO.File]::WriteAllText($stub, "Write-Output 'zeile eins'`nWrite-Output 'zeile zwei'`nexit 3`n")
    Push-Location $tmp
    try { $log = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $script 2>&1 | Out-String) } finally { Pop-Location }
    if ($log -match 'build_site.ps1 ist fehlgeschlagen \(Exit 3\)' -and $log -notmatch 'Ergebnis steht als Aenderung') { Write-Host '  [PASS] Generator scheitert: Warnung statt Erfolgsmeldung' }
    else { Write-Host "  [FAIL] Generator scheitert: Warnung statt Erfolgsmeldung (Ausgabe: $log)" -ForegroundColor Red; $failed++ }
    # Erzeugte Kataloge (.gitattributes des Repos): beide Zweige aendern dieselbe Zeile, der Merge laeuft trotzdem durch und
    # post-merge sieht die fn-Quelle zum Neu-Erzeugen.
    Copy-Item (Join-Path $repo '.gitattributes') (Join-Path $tmp '.gitattributes')
    $cats = @('docs\fn_catalog.md', 'docs\config_catalog.md') | ForEach-Object { Join-Path $tmp $_ }
    $fnSql = Join-Path $tmp 'packages\x\db\migrations\R__fn_y.sql'
    New-Item -ItemType Directory -Path (Split-Path $fnSql) -Force | Out-Null
    foreach ($c in $cats) { [System.IO.File]::WriteAllText($c, "kopf`nzeile`nfuss`n") }
    Invoke-Git add -A; Invoke-Git commit -q -m catalogs
    Invoke-Git checkout -q -b fnside
    foreach ($c in $cats) { [System.IO.File]::WriteAllText($c, "kopf`nseite`nfuss`n") }
    [System.IO.File]::WriteAllText($fnSql, "-- y`n"); Invoke-Git add -A; Invoke-Git commit -q -m fnside
    Invoke-Git checkout -q main
    foreach ($c in $cats) { [System.IO.File]::WriteAllText($c, "kopf`nhaupt`nfuss`n") }
    Invoke-Git commit -qam fnmain
    Invoke-Git merge --no-ff -m 'merge fnside' fnside
    foreach ($c in $cats) {
        $text = [System.IO.File]::ReadAllText($c)
        $name = Split-Path $c -Leaf
        if ($text -match 'haupt' -and $text -match 'seite' -and $text -notmatch '<<<<<<<') { Write-Host "  [PASS] $name`: dieselbe Zeile auf beiden Seiten, Merge ohne Konflikt" }
        else { Write-Host "  [FAIL] $name`: Merge mit Konflikt ($text)" -ForegroundColor Red; $failed++ }
    }
    Test-Plan 'Katalog-Merge: post-merge findet die fn-Quelle' @() 'Tokens=False Site=False FnCatalog=True ConfigCatalog=True'
    # Eine Summenzeile aendert sich in jedem Zweig, der eine Funktion hinzufuegt.
    $tracked = [System.IO.File]::ReadAllText((Join-Path $repo 'docs\fn_catalog.md'))
    if ($tracked -notmatch '(?m)^Umfang:') { Write-Host '  [PASS] fn-Katalog ohne Summenzeile' }
    else { Write-Host '  [FAIL] fn-Katalog ohne Summenzeile' -ForegroundColor Red; $failed++ }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Host "post_merge_regenerate_test: $failed Fehler."
exit $failed
