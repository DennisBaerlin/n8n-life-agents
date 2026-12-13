#Requires -Version 7.6
# knowledge_check_test.ps1 -- prueft scripts/dev/knowledge_check.ps1 (Wissens-Pruefung, scripts/lib/process_words.ps1) in einem
# Wegwerf-Repo mit der echten Ablauf-Datei: neuer Ablauf-Satz in Wissen, umformulierter Satz, Zone und Dateien ausserhalb von
# knowledge, -Staged, Diff-Zeilen, die wie ein Datei-Kopf aussehen. Kein Docker, kein Netz.
# Die zwei gemessenen Fehltreffer-Formen (Installer-Rueckfrage, Herkunft "Entscheid der Leitung") stehen als Faelle mit ihrem
# heutigen Ergebnis da: Fund. Aendert sich das Netz, zeigt der Test es hier.
# gate: manual (Verdrahtung in .pre-commit-config.yaml erst nach Freigabe der geschuetzten Zone; dann entfaellt diese Zeile)
# Usage: .\scripts\dev\knowledge_check_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$Exe = (Get-Process -Id $PID).Path
$Proc = Join-Path $PSScriptRoot '..\..\config\process.json'

function Invoke-Check([string[]]$CliArgs) {
    Push-Location $sandbox
    try { $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'knowledge_check.ps1') @CliArgs -ProcessFile $Proc 2>&1 | Out-String } finally { Pop-Location }
    return @{ Out = $out; Code = $LASTEXITCODE }
}
function Get-Head { return "$(& git -C $sandbox rev-parse HEAD)".Trim() }
# -Remove loescht per git rm.
function Test-Change([hashtable]$Files, [string[]]$Remove = @()) {
    $before = Get-Head
    foreach ($k in $Files.Keys) { Write-SandboxFile $k $Files[$k] }
    foreach ($k in $Remove) { Invoke-SandboxGit @('rm', '-q', $k) }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'aenderung')
    return (Invoke-Check @('-Range', "$before..$(Get-Head)"))
}

Clear-GitEnvironment
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('knowledge_check_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'docs/reference/werkzeug.md' "# Werkzeug`nDer Bau laeuft mit build.ps1.`nDie Leitung startet den Lauf.`n"  # lint-ignore: erfundener Pfad
    Write-SandboxFile 'docs/reference/sessions.md' "# Sessions`n"
    Write-SandboxFile 'scripts/CLAUDE.md' "# Scripts`n"
    Write-SandboxFile 'docs/notiz.md' "# Notiz`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')

    $r = Test-Change @{ 'docs/reference/werkzeug.md' = "# Werkzeug`nDer Bau laeuft mit build.ps1.`nDie Leitung startet den Lauf.`nVor dem Mergen braucht es das Owner-Wort.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 2 -and $r.Out -match "docs/reference/werkzeug\.md:4 Ablauf-Wort 'Mergen'" -and $r.Out -match "werkzeug\.md:4 Ablauf-Wort 'Owner-Wort'") '01_neuer_satz_datei_zeile_wort'  # lint-ignore: erfundener Pfad
    $r = Test-Change @{ 'docs/reference/werkzeug.md' = "# Werkzeug`nDer Bau laeuft mit build.ps1.`nDen Lauf startet die Leitung.`nVor dem Mergen braucht es das Owner-Wort.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0 -and -not $r.Out.Trim()) '02_umformuliert_gleiches_wort'
    $r = Test-Change @{ 'docs/reference/werkzeug.md' = "# Werkzeug`nDer Bau laeuft mit build.ps1.`nDen Lauf startet die Leitung, danach prueft die Leitung.`nVor dem Mergen braucht es das Owner-Wort.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 1 -and $r.Out -match "werkzeug\.md:3 Ablauf-Wort 'Leitung'") '03_zweites_vorkommen_neu'
    $r = Test-Change @{ 'docs/reference/sessions.md' = "# Sessions`nDie Leitung pusht nach dem Owner-Wort.`n"; 'scripts/CLAUDE.md' = "# Scripts`nUnter-Sessions pushen nie.`n" }
    Assert-That ($r.Code -eq 0) '04_zone_nicht_geprueft'
    $r = Test-Change @{ 'docs/notiz.md' = "# Notiz`nDie Leitung pusht nach dem Owner-Wort.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0) '05_ausserhalb_knowledge_nicht_geprueft'
    $r = Test-Change @{ 'docs/reference/neu.md' = "# Neu`nDer Installer fragt nach Rückfrage erneut.`nEntscheid der Leitung aus der Planung.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 2 -and $r.Out -match "neu\.md:2 Ablauf-Wort 'nach Rückfrage'" -and $r.Out -match "neu\.md:3 Ablauf-Wort 'Leitung'") '06_fehltreffer_formen_dokumentiert'
    $r = Test-Change @{ 'docs/reference/kopf.md' = "# Kopf`n++ Die Leitung mergt.`n--- ein Trennstrich`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 1 -and $r.Out -match "kopf\.md:2 Ablauf-Wort 'Leitung'") '07_zeile_wie_datei_kopf'
    $r = Test-Change @{ 'docs/reference/rolle.md' = "# Rolle`nDie Sprint-Leitung verteilt die Arbeit.`nDer sprint-lead verteilt die Arbeit.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Out -match "rolle\.md:2 Ablauf-Wort 'Sprint-Leitung'" -and $r.Out -match "rolle\.md:3 Ablauf-Wort 'sprint-lead'") '12_rolle_deutsch_und_skill_name'
    $r = Test-Change @{ 'docs/reference/neue seite.md' = "# Seite`nVor dem Hochladen fragt die Session.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 1 -and $r.Out -match "neue seite\.md:2 Ablauf-Wort 'Hochladen'") '07b_pfad_mit_leerzeichen'
    # diff.mnemonicPrefix wirkt nur gegen Index oder Arbeitsbaum (Koepfe c/ und i/), darum -Staged.
    Invoke-SandboxGit @('config', 'diff.mnemonicPrefix', 'true')
    Write-SandboxFile 'docs/reference/neue seite.md' "# Seite`nVor dem Hochladen fragt die Session.`nNach dem Mergen schliesst sie.`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A')
    $r = Invoke-Check @('-Staged')
    Assert-That ($r.Code -eq 1 -and $r.Out -match "neue seite\.md:3 Ablauf-Wort 'Mergen'") '07c_git_einstellung_mit_anderem_kopf'
    Invoke-SandboxGit @('commit', '-q', '-m', 'aenderung')
    Invoke-SandboxGit @('config', '--unset', 'diff.mnemonicPrefix')
    $r = Test-Change @{} @('docs/reference/kopf.md')  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0) '08_datei_geloescht'
    $r = Test-Change @{ 'docs/reference/werkzeug.md' = "# Werkzeug`nDer Bau laeuft mit build.ps1.`nDen Lauf startet die Leitung, danach prueft die Leitung.`nVor dem Mergen braucht es das Owner-Wort.`nDie Prüfung Code läuft vor dem Hochladen.`n" }  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 2 -and $r.Out -match "'Prüfung Code'" -and $r.Out -match "'Hochladen'" -and $r.Out -match 'knowledge_check: 2 Funde') '09_pruefung_und_hochladen'
    Write-SandboxFile 'docs/reference/werkzeug.md' "# Werkzeug`nClaude darf hier nur lesen.`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A')
    $r = Invoke-Check @('-Staged')
    Assert-That ($r.Code -eq 1 -and $r.Out -match "werkzeug\.md:2 Ablauf-Wort 'Claude darf'") '10_staged'
    $r = Invoke-Check @('-Staged', '-Range', 'HEAD~1..HEAD')
    Assert-That ($r.Code -eq 126 -and $r.Out -match 'Genau eines') '11_fehlbedienung'
} finally { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue }

if ($script:failed) { Write-Host "knowledge_check_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'knowledge_check_test: gruen' -ForegroundColor Green }
exit $script:failed
