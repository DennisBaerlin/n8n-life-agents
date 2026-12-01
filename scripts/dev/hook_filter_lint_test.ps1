#Requires -Version 5.1
# Fehl- und Gutfaelle von scripts/hook_filter_lint.ps1 in einem Wegwerf-Baum (-Root): ein zu enger files-Filter eines Pruef-Hakens, eine fehlende
# Bibliothek (auch in Anfuehrungszeichen und eine Stufe tiefer eingebunden), ein ungedeckter Pfad, ls-files ohne Vermerk, ein fehlender -full-Zwilling
# bei -Staged, ein doppelter Zwilling ohne -Staged, verwaiste Ausnahmen und ein Haken ohne priority neben anderen mit priority sind rot. Kein Docker, kein git.
# Usage: .\scripts\dev\hook_filter_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\hook_filter_lint.ps1'
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText) {
    Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText
}

# Pfade zusammengesetzt: doc_lint liest ausgeschriebene Repo-Pfade als Verweise auf echte Dateien.
$cfg = '.pre-commit-config.yaml'
$D = 'scripts'
$S = "$D/dev/neu.ps1"
# --- Dateifilter der Pruef-Haken ---
# Zusammengesetzt wie oben, auch fuer Eintraege und erwartete Meldungsteile.
$DocX = 'docs' + '/x.md'; $SqlX = 'packages/core/db' + '/x.sql'; $LibX = "$D/lib/hilfe.ps1"; $Probe = "$D/probe_lint.ps1"
$L = "$D/probe_lint.ps1"
$twin = "      - id: probe-lint-full`n        entry: pwsh -NoProfile -File $L`n        always_run: true`n        stages: [manual]`n"
function New-Cfg([string]$Files, [string]$Notes = '', [string]$Twin = '') {
    "      - id: probe-lint`n$Notes        entry: pwsh -NoProfile -File $L`n        files: $Files`n`n$Twin"
}
$reads = "`$a = Join-Path `$Root 'packages'`n"
$tree = @{ $L = $reads; 'packages/core/manifest.json' = '{}'; $SqlX = 'select 1;' }
function Test-Filter([string]$Name, [string]$Config, [bool]$ExpectRed, [string]$ExpectText, [hashtable]$Extra = @{}) {
    $files = $tree.Clone(); $files[$cfg] = $Config
    foreach ($k in $Extra.Keys) { $files[$k] = $Extra[$k] }
    Test-Case $Name $files $ExpectRed $ExpectText
}
$wide = '^(packages/|scripts/probe_lint\.ps1$|scripts/lib/)'
Test-Filter 'Filter deckt alles Gelesene: gruen' (New-Cfg $wide) $false ''
Test-Filter 'zu enger Filter (eine gelesene Datei fehlt) ist rot' (New-Cfg '^(packages/core/db/|scripts/probe_lint\.ps1$)') $true "liest 'packages'"
Test-Filter 'Filter ohne das Lint-Skript selbst ist rot' (New-Cfg '^packages/') $true "$Probe nicht"
Test-Filter 'eingebundene Bibliothek ausserhalb des Filters ist rot' (New-Cfg '^(packages/|scripts/probe_lint\.ps1$)') $true "$LibX nicht" @{ $L = ($reads + ". (Join-Path `$PSScriptRoot 'lib\hilfe.ps1')`n"); "$D/lib/hilfe.ps1" = "`$x = 1`n" }
Test-Filter 'Einbindung in Anfuehrungszeichen mit $PSScriptRoot (ohne ..) wird verfolgt' (New-Cfg '^(packages/|scripts/probe_lint\.ps1$)') $true "$LibX nicht" @{ $L = ($reads + ". `"`$PSScriptRoot\lib\hilfe.ps1`"`n"); "$D/lib/hilfe.ps1" = "`$x = 1`n" }
Test-Filter 'zweite Stufe der Einbindung wird verfolgt' (New-Cfg '^(packages/|scripts/(probe_lint|lib/a)\.ps1$)') $true "$D/lib/b.ps1 nicht" @{ $L = ($reads + ". `"`$PSScriptRoot\lib\a.ps1`"`n"); "$D/lib/a.ps1" = ". (Join-Path `$PSScriptRoot 'b.ps1')`n"; "$D/lib/b.ps1" = "`$x = 1`n" }
Test-Filter 'Datei, die nur die Bibliothek nennt, zaehlt' (New-Cfg $wide) $true "liest 'config/werte.json'" @{ $L = ($reads + ". (Join-Path `$PSScriptRoot 'lib\hilfe.ps1')`n"); "$D/lib/hilfe.ps1" = "`$f = 'config\werte.json'`n"; 'config/werte.json' = '{}' }
Test-Filter 'verschachteltes Join-Path ergibt einen Pfad, nicht den Oberordner' (New-Cfg $wide) $true "liest 'config/build/a.json'" @{ $L = "`$a = Join-Path (Join-Path (Join-Path `$Root 'config') 'build') 'a.json'`n"; 'config/build/a.json' = '{}'; 'config/andere.json' = '{}' }
Test-Filter 'Muster mit Stern wird aufgeloest' (New-Cfg '^(packages/core/manifest\.json$|scripts/)') $true "liest 'packages/*/db/*.sql'" @{ $L = "`$f = 'packages\*\db\*.sql'`n" }
Test-Filter 'Meldungstext mit Leerzeichen ist kein Lesen' (New-Cfg $wide) $false '' @{ $L = ($reads + "Write-Host '$DocX fehlt'`n"); $DocX = 'x' }
Test-Filter 'Eigenschaftsname und Hashtable-Schluessel sind kein Lesen' (New-Cfg $wide) $false '' @{ $L = ($reads + "`$v = `$m.config.model; `$h = @{ docs = 1 }`n"); 'config/a.json' = '{}'; $DocX = 'x' }
$ex = @{ $L = ($reads + "`$d = 'docs'`n"); $DocX = 'x' }
Test-Filter 'read-ok mit Grund ist gruen' (New-Cfg $wide "        # read-ok: docs -- nur in der Meldung`n") $false '' $ex
Test-Filter 'read-ok ohne Grund ist rot' (New-Cfg $wide "        # read-ok: docs`n") $true 'ohne Grund' $ex
Test-Filter 'verwaistes read-ok ist rot' (New-Cfg $wide "        # read-ok: packages -- alt`n") $true 'verwaist'
Test-Filter 'ls-files ohne Vermerk ist rot' (New-Cfg $wide) $true 'ls-files-ok' @{ $L = ($reads + "`$t = git ls-files`n") }
Test-Filter 'ls-files mit Vermerk ist gruen' (New-Cfg $wide "        # ls-files-ok: Filter deckt die Endungen`n") $false '' @{ $L = ($reads + "`$t = git ls-files`n") }
# Zwilling: den vollen Lauf macht die CI (--all-files); nur ein -Staged-Aufruf braucht einen (Stufe manual) oder no-full.
function New-StagedCfg([string]$Notes = '', [string]$Twin = '') { (New-Cfg $wide $Notes $Twin) -replace '(entry: [^\n]*probe_lint\.ps1)\n        files', "`$1 -Staged`n        files" }
Test-Filter 'ohne -Staged: Zwilling doppelt den CI-Lauf, rot' (New-Cfg $wide '' $twin) $true 'doppelt den CI-Lauf'
Test-Filter 'ohne -Staged: no-full ist verwaist' (New-Cfg $wide "        # no-full: eigener CI-Job`n") $true 'verwaist'
Test-Filter '-Staged ohne Zwilling rot' (New-StagedCfg) $true 'probe-lint-full'
Test-Filter '-Staged mit Zwilling in der Stufe manual gruen' (New-StagedCfg '' $twin) $false ''
Test-Filter '-Staged: no-full mit Grund ersetzt den Zwilling' (New-StagedCfg "        # no-full: ohne Gestagtes prueft das Skript alles`n") $false ''
Test-Filter 'Zwilling mit Stufe pre-push ist rot' (New-StagedCfg '' ($twin -replace 'manual', 'pre-push')) $true 'Zwilling braucht'
function New-ManualCfg([string]$Files, [string]$Twin = '') { (New-Cfg $Files '' $Twin) -replace '(        files: [^\n]*\n)', "`$1        stages: [manual]`n" }
Test-Filter 'Stufe manual: Filter deckt alles Gelesene, gruen' (New-ManualCfg $wide) $false ''
Test-Filter 'Stufe manual: zu enger Filter bleibt rot' (New-ManualCfg '^(packages/core/db/|scripts/probe_lint\.ps1$)') $true "liest 'packages'"
Test-Filter 'Stufe manual: Zwilling doppelt die CI, rot' (New-ManualCfg $wide $twin) $true 'doppelt sie'
Test-Filter 'always_run-Haken braucht keinen Zwilling' "      - id: probe-lint`n        entry: pwsh -NoProfile -File $L`n        always_run: true`n" $false ''
Test-Filter 'Test-Haken (kein Pruef-Skript) bleibt unberuehrt' "      - id: probe-test`n        entry: pwsh -NoProfile -File $S`n        files: ^nichts$`n" $false '' @{ $S = $reads }
Test-Filter 'Zwilling mit anderen Argumenten ist rot' (New-StagedCfg '' ($twin -replace 'probe_lint\.ps1', 'probe_lint.ps1 -Nur')) $true 'Zwilling braucht'
Test-Filter 'Datei in der Wurzel zaehlt' (New-Cfg $wide) $true "liest '.env.example'" @{ $L = ($reads + "`$f = '.env.example'`n"); '.env.example' = 'A=1' }
Test-Filter '$PSScriptRoot ist der Skriptordner, nicht die Wurzel' (New-Cfg $wide) $true "liest 'scripts/build/x.json'" @{ $L = ($reads + "`$f = Join-Path `$PSScriptRoot 'build\x.json'`n"); "$D/build/x.json" = '{}' }
Test-Filter 'Filter mit falscher Gross-/Kleinschreibung ist rot' (New-Cfg '^(Packages/|scripts/probe_lint\.ps1$)') $true "liest 'packages'"
Test-Filter 'Filter als YAML-Block ist rot' (New-Cfg "|`n          (?x)^( packages/ )") $true 'in einer Zeile'
$lib = @{ $L = ($reads + ". (Join-Path `$PSScriptRoot 'lib\hilfe.ps1')`n"); "$D/lib/hilfe.ps1" = "`$f = 'docs'; `$t = git ls-files`n"; $DocX = 'x' }
Test-Filter 'skip-lib: Pfade und ls-files einer Bibliothek zaehlen nicht' (New-Cfg $wide "        # skip-lib: scripts/lib/hilfe.ps1 -- nur eine andere Funktion genutzt`n") $false '' $lib
Test-Filter 'skip-lib ohne Grund ist rot' (New-Cfg $wide "        # skip-lib: scripts/lib/hilfe.ps1`n") $true 'ohne Grund' $lib
Test-Filter 'verwaistes skip-lib ist rot' (New-Cfg $wide "        # skip-lib: scripts/lib/weg.ps1 -- alt`n") $true 'verwaist'
Test-Filter 'skip-lib deckt die Bibliotheksdatei selbst nicht' (New-Cfg '^(packages/|scripts/probe_lint\.ps1$)' "        # skip-lib: scripts/lib/hilfe.ps1 -- nur eine andere Funktion genutzt`n") $true "$LibX nicht" $lib

# --- (2) Parallel-Lauf: hat ein Haken eine priority, braucht jeder eine ---
$pA = "      - id: a`n        priority: 0`n        entry: x`n"; $pB = "      - id: b`n        priority: 10`n        entry: x`n"; $pC = "      - id: c`n        entry: x`n"
Test-Case 'jeder Haken mit priority ist gruen' @{ $cfg = $pA + $pB } $false ''
Test-Case 'ein Haken ohne priority neben anderen mit priority ist rot' @{ $cfg = $pA + $pC } $true 'Haken c: keine priority'

if ($fails -eq 0) { Write-Host 'PASS hook_filter_lint_test' -ForegroundColor Green } else { Write-Host "FAIL hook_filter_lint_test ($fails)" -ForegroundColor Red }
exit $fails
