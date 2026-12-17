#Requires -Version 7.6
# Selbsttest von scripts/ci_prek_shard.ps1: die Teile 1..n zusammen sind genau die Commit- und Voll-Haken (jeder einmal), kein Teil leer,
# jeder Haken der Stufe manual laeuft in einem Teil oder in dem Job, den $Elsewhere nennt, ein ungueltiger Teil wirft. Dazu: Haken mit eigener
# Umgebung in Teil 1, kein --dry-run, -Fingerprint folgt dem Inhalt von PREK_HOME. Das Modell (-Model) haelt zwei Grenzen: kein Teil ueber der
# Warngrenze des Job-Waechters und kein Teil laenger als der schwerste einzelne Haken (Regressions-Test, kein Ziel). Jeder Haken, der einen Test startet, hat ein Gewicht
# (-Weights), samt Gegenprobe, und kein Teil hat mehr als einen schweren Haken (solange es genug Teile gibt). Jeder -Part von privacy_review_hook_test.ps1 hat genau einen
# Haken in der Konfiguration (samt Gegenprobe). Braucht prek im PATH; startet keinen Haken.
# Usage:  .\scripts\dev\ci_prek_shard_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script = Join-Path $PSScriptRoot '..\ci_prek_shard.ps1'
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$cfg = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.pre-commit-config.yaml'))
# Die Zahl der Teile steht einmal: in der Matrix von ci.yml. Hier und im Modell hangt alles andere daran.
$ci = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\ci.yml'))
$matrix = @([regex]::Matches(([regex]::Match($ci, '(?m)^\s+shard:\s*\[([^\]]*)\]').Groups[1].Value), "(\d+)/(\d+)") | ForEach-Object { , @([int]$_.Groups[1].Value, [int]$_.Groups[2].Value) })
$n = if ($matrix.Count) { $matrix[0][1] } else { 0 }
Check 'die Matrix von ci.yml nennt die Teile 1/n bis n/n lueckenlos' ($n -ge 1 -and $matrix.Count -eq $n -and (@(0..($n - 1) | Where-Object { $matrix[$_][0] -ne $_ + 1 -or $matrix[$_][1] -ne $n }).Count -eq 0)) "$($matrix.Count) Eintraege, n=$n"
if ($n -lt 1) { Write-Host 'ci_prek_shard_test: keine Matrix gefunden (erwartet: eine einzeilige Liste shard: [...] in ci.yml)' -ForegroundColor Red; exit 1 }
$parts = @(1..$n | ForEach-Object { , @(((& $script -Shard "$_/$n" -List | Out-String).Trim() | ConvertFrom-Json)) })
# Das Modell des Skripts (Anlauf + gerechnete Zeit des Teils) hoechstens so lang wie die Warngrenze des Job-Waechters: es rechnet mit der
# mittleren Maschine, ein Teil darueber wird auf einer 1,8-mal langsameren Maschine rot (rote Grenze 10 min, Teil mit Anlauf 5 min x 1,8 = 9 min).
# Das Modell ist eine Rechnung aus den festen Gewichten, keine Messung: rot wird der Fall nur, wenn n sinkt, ein Gewicht steigt oder ein
# Haken dazukommt (dann braucht es einen weiteren Teil); langsamer werdende Haken sieht erst ci_job_budget je Lauf. Gelesen wird der
# Standardwert von $WarnMin (die eine Adresse der Grenze), weil ci.yml keinen eigenen Wert uebergibt.
$warnMin = [double][regex]::Match([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\ci_job_budget.ps1')), '\[double\]\$WarnMin\s*=\s*([0-9.]+)').Groups[1].Value
Check 'die Warngrenze des Job-Waechters ist lesbar und ci.yml ruft ihn ohne eigenen -WarnMin auf' ($warnMin -gt 0 -and $ci -notmatch 'ci_job_budget\.ps1[^\r\n]*-WarnMin') "$warnMin"
$model = @((& $script -Shard "1/$n" -Model | Out-String).Trim() | ConvertFrom-Json)
Check "das Modell nennt $n Teile" ($model.Count -eq $n) "$($model.Count)"
$over = @($model | Where-Object { $_.sec -gt $warnMin * 60 })
Check "kein Teil liegt laut Modell ueber $warnMin min" (-not $over -and $model.Count -gt 0) ((($model | ForEach-Object { "$($_.part):$($_.sec)s" }) -join ' ') + '; das Modell sinkt, wenn ein Haken nach neuer Messung leichter wird oder die Matrix von ci.yml einen Teil mehr hat')
$all = @($parts | ForEach-Object { $_ })
Check 'kein Teil leer' (-not @($parts | Where-Object { $_.Count -eq 0 }).Count) (($parts | ForEach-Object { $_.Count }) -join '/')
Check 'jeder Haken genau einmal' (@($all | Group-Object | Where-Object { $_.Count -gt 1 }).Count -eq 0) (($all | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object Name) -join ',')
Check 'die Teile enthalten die Commit-Haken (Stichproben aus der Konfiguration)' ((@('end-of-file-fixer', 'ps-lint', 'gate-timing-test') | Where-Object { $_ -notin $all }).Count -eq 0) ($all -join ',')
$modelWeights = @($model | ForEach-Object { [double]$_.weight })
# Nur ein Teil installiert Umgebungen: jeder Haken mit eigener Sprache (und der Wegwerf-Repo-Test, der eine braucht) liegt in Teil 1.
$noEnv = @('system', 'script', 'pygrep', 'fail', 'docker', 'docker_image', 'docker-image')
$listed = @(foreach ($stage in 'pre-commit', 'manual') {
        $hooks = (@(& prek list --hook-stage $stage --output-format json) -join "`n") | ConvertFrom-Json
        $hooks
    })
# Jeder Haken, der einen Test startet (entry: ... *_test.ps1), hat ein Gewicht in der Tabelle des Skripts: ohne Eintrag zaehlt er 2 und die
# Verteilung sieht ihn nicht (so riss ein ungewogener Test einen Teil ueber die rote Grenze). Gepruft wird nur, dass der Eintrag da ist, nicht
# dass die Zahl stimmt; die Zahl wird nur durch neues Messen richtig. Haken aus $Elsewhere laufen in einem eigenen Job und brauchen keins.
function Get-UnweightedTestHooks([string]$ConfigText, [string[]]$HookIds, $WeightTable, [string[]]$Skip) {
    $found = @()
    foreach ($b in ([regex]::Split($ConfigText, '(?m)^\s+- id:\s*') | Select-Object -Skip 1)) {
        $id = ($b -split "\r?\n", 2)[0].Trim()
        $entry = [regex]::Match($b, '(?m)^\s+entry:\s*(.+)$').Groups[1].Value
        if ($HookIds -contains $id -and $Skip -notcontains $id -and $entry -match '_test\.ps1' -and -not $WeightTable.ContainsKey($id)) { $found += $id }
    }
    return @($found | Select-Object -Unique)
}
$wt = @{}; foreach ($p in ((& $script -Weights | Out-String) | ConvertFrom-Json).PSObject.Properties) { $wt[$p.Name] = [int]$p.Value }
$listedIds = @($listed | ForEach-Object { $_.id })
$skipIds = @(((& $script -Elsewhere | Out-String) | ConvertFrom-Json).PSObject.Properties.Name)
Check 'die Tabelle der Gewichte ist lesbar und nicht leer' ($wt.Count -ge 50) "$($wt.Count)"
# Regressions-Test (kein Ziel): Kein Teil ist laut Modell (Rechnung des Skripts, mittlere Maschine) laenger als der schwerste einzelne Haken, der
# Untergrenze jedes Teils. Er wird rot, wenn die Verteilung leichte Haken zum schwersten legt, die ihn verlaengern, zum Beispiel einen
# Haken einer spaeteren Rangzahl-Gruppe (30 oder 31): der laeuft erst, wenn die Gruppe des schwersten fertig ist, und haengt sich hinten an. Er begrenzt nicht, wie
# schwer der schwerste Haken wird; das tut nur die Warngrenze oben: waechst der Test, waechst die Untergrenze mit, bis der Teil sie erreicht.
# Das Modell kennt die Streuung der Maschinen je Teil nicht; die gemessene Streuung eines Laufs zeigt der Job-Waechter, nicht dieser Test.
function Test-ModelFloor([double[]]$Walls, [double]$Floor) {
    if ($Walls.Count -eq 0 -or $Floor -le 0) { return $false }
    return (($Walls | Measure-Object -Maximum).Maximum -le $Floor)
}
$floor = [double](@($all | Where-Object { $wt.ContainsKey($_) } | ForEach-Object { $wt[$_] }) | Measure-Object -Maximum).Maximum
Check 'Regressions-Test: kein Teil laut Modell laenger als der schwerste einzelne Haken' ($floor -gt 0 -and (Test-ModelFloor $modelWeights $floor)) ("Boden $floor; " + (($model | ForEach-Object { "$($_.part):$($_.weight)" }) -join ' '))
Check 'Gegenprobe: ein Teil am Boden ist erlaubt, einer darueber wird gefunden' ((Test-ModelFloor @(272, 119) 272) -and -not (Test-ModelFloor @(300, 119) 272)) ''
# Ein in Teilen geteilter Test (privacy_review_hook_test.ps1 -Part) laeuft nur ganz, wenn jeder Teil einen Haken hat: ein fehlender Haken
# liesse seine Faelle still weg. Die Teile stehen im ValidateSet des Tests (ohne 'all').
$partSrc = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'privacy_review_hook_test.ps1'))
$partNumbers = @([regex]::Matches([regex]::Match($partSrc, 'ValidateSet\(([^)]*)\)').Groups[1].Value, "'(\d+)'") | ForEach-Object { $_.Groups[1].Value })
function Get-PartHooks([string]$ConfigText) {
    return @([regex]::Matches($ConfigText, '(?m)^\s+entry:\s*pwsh\b.*privacy_review_hook_test\.ps1 -Part (\d+)\s*$') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
}
$partHooks = Get-PartHooks $cfg
Check 'jeder Teil von privacy_review_hook_test hat genau einen Haken' ($partNumbers.Count -ge 2 -and (($partNumbers | Sort-Object) -join ',') -eq ($partHooks -join ',')) "Teile: $($partNumbers -join ',') Haken: $($partHooks -join ',')"
$cfgMissing = [regex]::Replace($cfg, '(?m)^(\s+entry:\s*pwsh\b.*privacy_review_hook_test\.ps1) -Part 2\s*$', '$1 -Part 7')
Check 'Gegenprobe: eine Konfiguration ohne den Haken eines Teils wird gefunden' ($partNumbers.Count -ge 2 -and (($partNumbers | Sort-Object) -join ',') -ne ((Get-PartHooks $cfgMissing) -join ',')) ''
# Mehrere schwere Haken in einem Teil laufen zugleich und bremsen sich (gemessen 1,5-2,0 gegen die Gewichte); die Rechnung des Modells gilt
# nur mit hoechstens einem je Teil, solange es genug Teile gibt.
$heavy = [double][regex]::Match([System.IO.File]::ReadAllText($script), '\$HeavyWeight\s*=\s*([0-9]+)').Groups[1].Value
function Get-CrowdedParts($PartLists, $WeightTable, [double]$Limit) {
    $out = @(); $i = 0
    foreach ($ids in $PartLists) { $i++; if (@($ids | Where-Object { $WeightTable.ContainsKey($_) -and $WeightTable[$_] -ge $Limit }).Count -gt 1) { $out += $i } }
    return $out
}
$heavyHooks = @($wt.Keys | Where-Object { $wt[$_] -ge $heavy -and $_ -in $all })
Check 'die Schwelle fuer schwere Haken ist lesbar' ($heavy -gt 0 -and $heavyHooks.Count -gt 1) "$heavy / $($heavyHooks.Count)"
Check 'hoechstens ein schwerer Haken je Teil (solange es genug Teile gibt)' ($heavyHooks.Count -gt $n -or -not (Get-CrowdedParts $parts $wt $heavy)) ((Get-CrowdedParts $parts $wt $heavy) -join ',')
Check 'Gegenprobe: zwei schwere Haken in einem Teil werden gefunden' ((Get-CrowdedParts @(, @($heavyHooks[0], $heavyHooks[1])) $wt $heavy) -contains 1) ''
$noWeight = Get-UnweightedTestHooks $cfg $listedIds $wt $skipIds
Check 'jeder Haken, der einen Test startet, hat ein Gewicht' (-not $noWeight) ($noWeight -join ',')
# Gegenprobe: dieselbe Pruefung muss einen erfundenen Test-Haken ohne Gewicht finden, und mit Gewicht nicht mehr.
$fakeCfg = $cfg + "`n      - id: zz-fake-test`n        stages: [manual]`n        entry: pwsh -NoProfile -File scripts/dev/zz_fake_test.ps1`n"
$fakeIds = $listedIds + 'zz-fake-test'
Check 'Gegenprobe: ein erfundener Test-Haken ohne Gewicht wird gefunden' ((Get-UnweightedTestHooks $fakeCfg $fakeIds $wt $skipIds) -contains 'zz-fake-test') ''
$wt2 = $wt.Clone(); $wt2['zz-fake-test'] = 5
Check 'Gegenprobe: derselbe Haken mit Gewicht wird nicht gemeldet' ((Get-UnweightedTestHooks $fakeCfg $fakeIds $wt2 $skipIds) -notcontains 'zz-fake-test') ''
$someTest = @($wt.Keys | Where-Object { $_ -match '-test$' -and $_ -in $listedIds } | Select-Object -First 1)[0]
$wt3 = $wt.Clone(); $wt3.Remove($someTest)
Check 'Gegenprobe: ein aus der Tabelle gestrichenes Gewicht eines echten Test-Hakens wird gefunden' ($someTest -and (Get-UnweightedTestHooks $cfg $listedIds $wt3 $skipIds) -contains $someTest) "$someTest"
$envIds = @($listed | Where-Object { $noEnv -notcontains $_.language } | ForEach-Object { $_.id }) + @('shellcheck-full-test') | Select-Object -Unique
Check 'es gibt Haken mit eigener Umgebung (sonst prueft der naechste Fall nichts)' (@($envIds).Count -ge 5) "$(@($envIds).Count)"
$outside = @($envIds | Where-Object { $_ -notin $parts[0] })
Check 'alle Haken mit eigener Umgebung liegen in Teil 1' (-not $outside) ($outside -join ',')
$src = [System.IO.File]::ReadAllText($script)
Check 'Teile ohne --dry-run (der installiert alle Umgebungen)' ($src -notmatch '(?m)^[^#]*&\s*prek\s[^\r\n]*--dry-run') ''

# Kennung des Zwischenspeichers: gleich bei gleichem Inhalt, anders, sobald eine Umgebung dazukommt.
$prevHome = $env:PREK_HOME
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ci_prek_shard_test_' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'repos\a'), (Join-Path $tmp 'hooks\python-x') | Out-Null
    $env:PREK_HOME = $tmp
    $f1 = "$(& $script -Fingerprint)"; $f2 = "$(& $script -Fingerprint)"
    New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'hooks\node-y') | Out-Null
    $f3 = "$(& $script -Fingerprint)"
    Check 'Kennung stabil bei gleichem Inhalt' ($f1 -match '^[0-9a-f]{16}$' -and $f1 -eq $f2) "$f1 $f2"
    Check 'Kennung aendert sich mit neuer Umgebung' ($f1 -ne $f3) "$f1 $f3"
} finally { $env:PREK_HOME = $prevHome; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
$else = (& $script -Elsewhere | Out-String) | ConvertFrom-Json
# Der Filter des Hakens trifft jede Datei, die dieser Test liest (auch die Workflows von $Elsewhere): sonst laeuft er bei einer Aenderung nur
# daran nicht (pre_push_check, gefilterter Lauf). Der Ausschnitt endet am naechsten `- id:`, damit ein fehlender Filter nicht den eines anderen Hakens liest.
$hookFiles = [regex]::Match($cfg, '(?ms)^\s+- id: ci-prek-shard-test\s*$(?:(?!^\s+- id:).)*?^\s+files:\s*(\S+)').Groups[1].Value
$readFiles = @('scripts/ci_prek_shard.ps1', 'scripts/lib/ci_retry.ps1', 'scripts/dev/ci_prek_shard_test.ps1', 'scripts/dev/privacy_review_hook_test.ps1', 'scripts/ci_job_budget.ps1', '.pre-commit-config.yaml') +
    @($else.PSObject.Properties | ForEach-Object { ".github/workflows/$($_.Value.Workflow)" }) + '.github/workflows/ci.yml' | Select-Object -Unique
$missed = @($readFiles | Where-Object { -not $hookFiles -or $_ -notmatch $hookFiles })
Check 'der files-Filter des Hakens ci-prek-shard-test trifft jede Datei, die der Test liest' ($hookFiles -and -not $missed) (($missed -join ',') + " (Filter: $hookFiles)")
foreach ($p in $else.PSObject.Properties) {
    Check "$($p.Name) steht in keinem Teil" ($p.Name -notin $all -and $cfg -match "id: $([regex]::Escape($p.Name))\b") ''
    $wf = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\..\.github\workflows\$($p.Value.Workflow)"))
    Check "$($p.Name) laeuft stattdessen in $($p.Value.Workflow) ($($p.Value.Script))" ($wf.Contains($p.Value.Script.Replace('scripts/', './scripts/')) -or $wf.Contains($p.Value.Script)) ''
}
# Jeder Haken, der nicht vor dem Push laeuft, laeuft auf GitHub: Stufe manual heisst Teil oder $Elsewhere.
$manual = @([regex]::Matches($cfg, '(?m)^\s+- id:\s*(\S+)\s*\r?\n(?:(?!\s+- id:).*\r?\n)*?\s+stages:\s*\[manual\]') | ForEach-Object { $_.Groups[1].Value })
Check 'jeder manual-Haken laeuft auf GitHub (Teil oder eigener Job)' (@($manual | Where-Object { $_ -notin $all -and -not $else.PSObject.Properties[$_] }).Count -eq 0) (($manual | Where-Object { $_ -notin $all -and -not $else.PSObject.Properties[$_] }) -join ',')
$threw = $false; try { [void](& $script -Shard '5/4' -List) } catch { $threw = $true }
Check "Teil '5/4' wirft" $threw ''
if ($fails) { Write-Host "ci_prek_shard_test: $fails FAIL" -ForegroundColor Red } else { Write-Host 'ci_prek_shard_test: alles gruen' -ForegroundColor Green }
exit $fails
