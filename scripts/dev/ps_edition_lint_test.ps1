#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/ps_edition_lint.ps1 in einem Wegwerf-Baum (-Root), je Regel rot und gruen:
#   start    der alte Start in .ps1, .sh, .cmd, .js, .rs, Workflow, Commit-Haken-Konfiguration, settings.json, launch.json und Skill;
#            `pwsh`, der Werkzeugname "PowerShell" gross, ein Typ in eckigen Klammern, der Sprachname hinter Backticks und der Skill-Kopf bleiben gruen
#   requires fehlendes, falsches oder zu spaetes `#Requires -Version 7.6`
#   edition  Weiche auf die Edition rot, Vergleich mit der Mindest-Version gruen
#   muster   Markierung in derselben und in der Zeile davor gruen, verwaiste Markierung rot
# Dazu der Aufruf wie pre-commit (Dateien als Argumente) und der echte Baum (muss gruen sein, sobald der Haken eingehaengt ist).
# Kein Docker, kein git. Usage: .\scripts\dev\ps_edition_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\ps_edition_lint.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText = '') {
    Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText
}
# Die Namen sind zusammengesetzt, damit dieser Test sich nicht selbst trifft.
$old = 'power' + 'shell'
$Ed = 'PSEd' + 'ition'
$Maj = 'Maj' + 'or'
$req = "#Requires -Version 7.6`n"
$dd = 'do' + 'cs'
$mk = '# ps-edition: ' + 'muster'
$mkJs = '// ps-edition: ' + 'muster'
$mkMd = '<!-- ps-edition: ' + 'muster -->'

# --- start: Dateiarten ---
Test-Case 'ps1: Start mit Schalter ist rot' @{ 'a.ps1' = "$req& $old -NoProfile -File x.ps1`n" } $true 'a.ps1:2'
Test-Case 'ps1: .exe mit Schalter ist rot' @{ 'a.ps1' = "$req$old.exe -File x.ps1`n" } $true
Test-Case 'ps1: .exe in Anfuehrungszeichen ist rot' @{ 'a.ps1' = "${req}`$p = 'C:\Windows\System32\$old.exe'`n" } $true
Test-Case 'ps1: Name in Anfuehrungszeichen ist rot' @{ 'a.ps1' = "${req}Start-Process '$old'`n" } $true
Test-Case 'ps1: Name am Zeilenende ist rot' @{ 'a.ps1' = "${req}Start-Process $old`n" } $true
Test-Case 'ps1: Ordner der alten Edition ist rot' @{ 'a.ps1' = "${req}`$p = 'C:\Windows\System32\Windows$old\v1.0\x'`n" } $true
Test-Case 'ps1: pwsh ist gruen' @{ 'a.ps1' = "$req& pwsh -NoProfile -File x.ps1`n" } $false
Test-Case 'ps1: Werkzeugname gross ist gruen' @{ 'a.ps1' = "${req}`$t = 'PowerShell'; if (`$t -eq 'PowerShell') { 1 }`n" } $false
Test-Case 'ps1: PowerShell mit -match im Satz ist gruen' @{ 'a.ps1' = "$req# gilt fuer PowerShell -match und grep`n" } $false
Test-Case 'ps1: Typ in eckigen Klammern ist gruen' @{ 'a.ps1' = "${req}`$s = [$old]::Create()`n" } $false
Test-Case 'ps1: Zusammensetzung mit Bindestrich ist gruen' @{ 'a.ps1' = "$req# der $old-Block bleibt`n" } $false
Test-Case 'ps1: Namensliste in einem Regex ist gruen' @{ 'a.ps1' = "${req}`$rx = '(?:$old|pwsh|cmd)'`n" } $false
Test-Case 'sh: Start ist rot' @{ 'x.sh' = "#!/bin/bash`n$old.exe -File x.ps1`n" } $true
Test-Case 'sh: pwsh ist gruen' @{ 'x.sh' = "#!/bin/bash`npwsh -File x.ps1`n" } $false
Test-Case 'cmd: Start ist rot' @{ 'x.cmd' = "@echo off`n$old -NoProfile -File x.ps1`n" } $true
Test-Case 'js: Start ist rot' @{ 'x.js' = "spawn('$old', ['-File', 'x.ps1']);`n" } $true
Test-Case 'js: pwsh ist gruen' @{ 'x.js' = "spawn('pwsh', ['-File', 'x.ps1']);`n" } $false
Test-Case 'rs: Start ist rot' @{ 'x.rs' = "let c = Command::new(`"$old`");`n" } $true
Test-Case 'rs: pwsh ist gruen' @{ 'x.rs' = "let c = Command::new(`"pwsh`");`n" } $false
Test-Case 'Workflow: shell mit dem alten Namen ist rot' @{ '.github/workflows/a.yml' = "jobs:`n  j:`n    steps:`n      - run: x`n        shell: $old`n" } $true
Test-Case 'Workflow: shell pwsh ist gruen' @{ '.github/workflows/a.yml' = "jobs:`n  j:`n    steps:`n      - run: x`n        shell: pwsh`n" } $false
Test-Case 'Workflow: run mit dem alten Start ist rot' @{ '.github/workflows/a.yml' = "      - run: $old -File x.ps1`n" } $true
Test-Case 'Commit-Haken: entry mit dem alten Start ist rot' @{ '.pre-commit-config.yaml' = "      - id: a`n        entry: $old -NoProfile -File x.ps1`n" } $true
Test-Case 'Commit-Haken: entry pwsh ist gruen' @{ '.pre-commit-config.yaml' = "      - id: a`n        entry: pwsh -NoProfile -File x.ps1`n" } $false
Test-Case 'settings.json: Hook-Kommando mit dem alten Start ist rot' @{ '.claude/settings.json' = "{`"hooks`":{`"x`":[{`"command`":`"$old -NoProfile -File a.ps1`"}]}}`n" } $true
Test-Case 'settings.json: Kommando pwsh und Matcher mit Werkzeugname sind gruen' @{ '.claude/settings.json' = "{`"hooks`":{`"x`":[{`"matcher`":`"Bash|PowerShell`",`"command`":`"pwsh -NoProfile -File a.ps1`"}]}}`n" } $false
Test-Case 'launch.json: runtimeExecutable mit dem alten Namen ist rot' @{ '.claude/launch.json' = "{`"configurations`":[{`"runtimeExecutable`":`"$old`"}]}`n" } $true
Test-Case 'launch.json: runtimeExecutable pwsh ist gruen' @{ '.claude/launch.json' = "{`"configurations`":[{`"runtimeExecutable`":`"pwsh`"}]}`n" } $false
Test-Case 'Datei ohne Befehle (Markdown ausserhalb der Skills) wird nicht gelesen' @{ "$dd/a.md" = "Starte $old -File x.ps1`n" } $false
Test-Case 'erzeugte Site wird nicht gelesen' @{ "$dd/site/public/a.js" = "spawn('$old');`n" } $false

# --- start: Skills (Markdown) ---
$skillHead = "---`nname: x`nshell: $old`n---`n"
Test-Case 'Skill-Kopf shell mit dem Werkzeugnamen ist gruen' @{ '.claude/skills/x/SKILL.md' = "$skillHead# Titel`n" } $false
Test-Case 'Skill: shell im Text nach dem Kopf ist rot' @{ '.claude/skills/x/SKILL.md' = "$skillHead# Titel`nshell: $old`n" } $true
Test-Case 'Skill: shell im Kopf einer anderen Datei ist rot' @{ '.claude/skills/x/anders.md' = "$skillHead# Titel`n" } $true
Test-Case 'Skill: Sprachname hinter den Backticks (Play-Knopf) ist gruen' @{ '.claude/skills/x/SKILL.md' = "# Titel`n``````$old`n.\scripts\a.ps1`n```````n" } $false
Test-Case 'Skill: Name in Backticks im Satz ist gruen' @{ '.claude/skills/x/SKILL.md' = "# Titel`nein ``$old``-Block`n" } $false
Test-Case 'Skill: Start mit Schalter im Beispiel ist rot' @{ '.claude/skills/x/SKILL.md' = "# Titel`n``$old -File x.ps1```n" } $true
Test-Case 'Agent: Start mit Schalter ist rot' @{ '.claude/agents/x.md' = "# Titel`n$old -File x.ps1`n" } $true

# --- requires ---
Test-Case 'requires: #Requires 7.6 in Zeile 1 ist gruen' @{ 'a.ps1' = "${req}`$a = 1`n" } $false
Test-Case 'requires: nach einer Kommentarzeile (Zeile 3) ist gruen' @{ 'a.ps1' = "# a`n# b`n${req}`$a = 1`n" } $false
Test-Case 'requires: fehlt ist rot' @{ 'a.ps1' = "`$a = 1`n" } $true 'a.ps1:1'
Test-Case 'requires: 5.1 ist rot' @{ 'a.ps1' = "#Requires -Version 5.1`n`$a = 1`n" } $true '5.1'
Test-Case 'requires: 7.4 ist rot' @{ 'a.ps1' = "#Requires -Version 7.4`n`$a = 1`n" } $true '7.4'
Test-Case 'requires: 7.6 und zusaetzlich 5.1 ist rot' @{ 'a.ps1' = "$req#Requires -Version 5.1`n" } $true '5.1'
Test-Case 'requires: erst in Zeile 6 ist rot' @{ 'a.ps1' = "# 1`n# 2`n# 3`n# 4`n# 5`n${req}" } $true
Test-Case 'requires: .psm1 ohne ist rot' @{ 'm.psm1' = "function F { }`n" } $true
Test-Case 'requires: mit BOM ist gruen' @{ 'a.ps1' = [string][char]0xFEFF + "${req}`$a = 1`n" } $false

# --- edition ---
Test-Case 'edition: Weiche auf die Edition ist rot' @{ 'a.ps1' = "${req}if (`$PSVersionTable.$Ed -eq 'Desktop') { 1 }`n" } $true '[edition]'
Test-Case 'edition: Edition als Variable ist rot' @{ 'a.ps1' = "${req}`$e = `$$Ed`n" } $true
Test-Case 'edition: Teil Major der Version ist rot' @{ 'a.ps1' = "${req}if (`$PSVersionTable.PSVersion.$Maj -lt 6) { 1 }`n" } $true
Test-Case 'edition: in .sh ebenso rot' @{ 'x.sh' = "pwsh -Command `"`$PSVersionTable.$Ed`"`n" } $true
Test-Case 'edition: Vergleich mit der Mindest-Version ist gruen' @{ 'a.ps1' = "${req}if (`$PSVersionTable.PSVersion -lt [version]'7.6') { exit 1 }`n" } $false
Test-Case 'edition: Version ausgeben ist gruen' @{ 'a.ps1' = "${req}`$v = `$PSVersionTable.PSVersion`n" } $false

# --- mention: Erwaehnung der alten Edition in Kommentaren und Doku ---
$short = 'P' + 'S 5.1'
$why = ' -- Nutzer-Doku erklaert, warum pwsh noetig ist'
Test-Case 'mention: Windows vor dem Namen im Kommentar ist rot' @{ 'a.ps1' = "$req# gilt nur unter Windows $old nicht`n" } $true '[mention]'
Test-Case 'mention: Name mit Versionsnummer 5.1 im Kommentar ist rot' @{ 'a.ps1' = "$req# $old 5.1 reicht das Array nicht durch`n" } $true '[mention]'
Test-Case 'mention: Kurzform mit Versionsnummer ist rot' @{ 'a.ps1' = "$req# $short stellt ein BOM davor`n" } $true '[mention]'
Test-Case 'mention: Kurzform ohne Leerzeichen und ohne Punkt ist rot' @{ 'a.ps1' = "$req# unter $($short -replace '[ .1]', '') anders`n" } $true '[mention]'
Test-Case 'mention: kleines ps-5 in einer SQL-Rechnung ist gruen' @{ 'a.sql' = "-- Fenster [ps-5, pe+1] und [ps-1, pe+5]`n" } $false
Test-Case 'mention: Programmname mit .exe in einer Doku ist rot' @{ "$dd/x.md" = "Der Aufruf ueber $old.exe -File ist weg.`n" } $true '[mention]'
Test-Case 'mention: Doku-Satz mit Windows und Name ist rot' @{ "$dd/x.md" = "Das mit Windows $old ausgelieferte Programm wird nicht genutzt.`n" } $true '[mention]'
Test-Case 'mention: SQL-Kommentar ist rot' @{ "$dd/../x.sql" = "-- $old 5.1 sieht das anders`nselect 1;`n" } $true '[mention]'
Test-Case 'mention: .editorconfig ist rot' @{ '.editorconfig' = "# $short faellt auf Windows-1252 zurueck`n" } $true '[mention]'
Test-Case 'mention: .psd1 ist rot' @{ 'config/a.psd1' = "@{ # Windows $old kennt das Verb nicht`n}`n" } $true '[mention]'
Test-Case 'mention: Satz ueber pwsh 7 ist gruen' @{ 'a.ps1' = "$req# $old 7 und pwsh 7.6 sind dasselbe Programm, PS 7 ebenso`n" } $false
Test-Case 'mention: Windows allein und PowerShell allein sind gruen' @{ 'a.ps1' = "$req# unter Windows und in $old-Skripten`n" } $false
Test-Case 'mention: Markierung mit Grund in derselben Zeile ist gruen' @{ 'a.ps1' = "$req# gilt nicht fuer Windows $old   $mk$why`n" } $false
Test-Case 'mention: Markierung mit Grund in der Zeile davor ist gruen' @{ 'a.ps1' = "$req$mk$why`n# Windows $old nicht`n" } $false
Test-Case 'mention: Markdown-Markierung mit Grund ist gruen' @{ "$dd/x.md" = "<!-- ps-edition: " + "muster$why -->`nWindows $old wird nicht genutzt.`n" } $false
Test-Case 'mention: Markierung ohne Grund ist rot' @{ 'a.ps1' = "$req$mk`n# Windows $old nicht`n" } $true 'ohne Grund'
Test-Case 'mention: Markierung nur mit Bindestrichen am Ende ist ohne Grund' @{ "$dd/x.md" = "$mkMd`nWindows $old wird nicht genutzt.`n" } $true 'ohne Grund'
Test-Case 'mention: erzeugte Site wird nicht gelesen' @{ "$dd/site/public/x.md" = "Windows $old 5.1`n" } $false
Test-Case 'mention: Skill-Kopf bleibt auch mit Erwaehnungsregel gruen' @{ '.claude/skills/x/SKILL.md' = "$skillHead# Titel`n" } $false
Test-Case 'mention: Skill-Text mit Versionsnummer ist rot' @{ '.claude/skills/x/SKILL.md' = "# Titel`nunter $old 5.1 ging das nicht`n" } $true '[mention]'

# --- muster ---
Test-Case 'muster: Markierung in derselben Zeile ist gruen' @{ 'a.ps1' = "${req}`$c = '$old -File x'   $mk`n" } $false
Test-Case 'muster: Markierung in der Zeile davor ist gruen' @{ 'a.ps1' = "${req}$mk`n`$c = '$old -File x'`n" } $false
Test-Case 'muster: Markierung gilt nur fuer die naechste Zeile' @{ 'a.ps1' = "${req}$mk`n`$a = 1`n`$c = '$old -File x'`n" } $true
Test-Case 'muster: Markierung in .sh (Raute) ist gruen' @{ 'x.sh' = "$mk`n$old -File x.ps1`n" } $false
Test-Case 'muster: Markierung in .js (Schraegstriche) ist gruen' @{ 'x.js' = "spawn('$old'); $mkJs`n" } $false
Test-Case 'muster: Markierung in einem Skill (Kommentar-Klammer) ist gruen' @{ '.claude/skills/x/SKILL.md' = "$mkMd`n$old -File x.ps1`n" } $false
Test-Case 'muster: verwaiste Markierung ist rot' @{ 'a.ps1' = "${req}$mk`n`$a = 1`n" } $true 'ohne Treffer'
Test-Case 'muster: Markierung gilt nicht fuer ein fehlendes Requires' @{ 'a.ps1' = "$mk`n`$a = 1`n" } $true
Test-Case 'muster: Markierung deckt auch ein Edition-Muster (Waechter, Testdaten)' @{ 'a.ps1' = "${req}`$e = `$$Ed   $mk`n" } $false

# --- Aufruf wie pre-commit: mehrere Dateien als Argumente, die rote zuletzt ---
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pel_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $dir 'a.ps1'), "${req}`$a = 1`n", $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'b.ps1'), "${req}$old -File x.ps1`n", $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'c.txt'), "$old -File x.ps1`n", $u8)
    $shell = (Get-Process -Id $PID).Path
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $lint (Join-Path $dir 'a.ps1') (Join-Path $dir 'b.ps1') (Join-Path $dir 'c.txt')) -join "`n"
    if ($LASTEXITCODE -eq 1 -and $out -match 'b\.ps1:2' -and $out -notmatch 'c\.txt') { Write-Host '  PASS Dateien als Argumente: jede wird geprueft, nur Befehls-Dateien' -ForegroundColor Green }
    else { Write-Host "  FAIL Dateien als Argumente (Exit $LASTEXITCODE): $out" -ForegroundColor Red; $fails++ }
} finally { Remove-Item -Recurse -Force $dir }

if ($fails -eq 0) { Write-Host 'PASS ps_edition_lint_test' -ForegroundColor Green } else { Write-Host "FAIL ps_edition_lint_test ($fails)" -ForegroundColor Red }
exit $fails
