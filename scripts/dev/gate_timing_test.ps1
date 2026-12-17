#Requires -Version 7.6
# Urteile von scripts/dev/gate_timing_report.ps1 an erfundenen Laeufen und Jobs (scripts/lib/gate_timing.ps1): Wanduhr,
# laengster Job, Wartezeit auf Maschinen, Ausreisser ueber der Grenze oder ueber Faktor x Median der eigenen Vorgeschichte,
# Matrix-Jobs je Name, laufende Jobs zaehlen nicht. Dazu die Setup-Zeit je Job und ihr Urteil. Kein Netz, kein Token.
# Usage: .\scripts\dev\gate_timing_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$t0 = [datetime]::new(2026, 1, 1, 10, 0, 0, [DateTimeKind]::Utc)
function T([int]$Sec) { $t0.AddSeconds($Sec).ToString('yyyy-MM-ddTHH:mm:ssZ') }
function New-FakeRun([long]$Id, [string]$Wf, [int]$StartSec, [int]$EndSec) {
    [pscustomobject]@{ id = $Id; name = "Titel $Id"; path = ".github/workflows/$Wf.yml"; head_branch = 'main'; status = 'completed'
        conclusion = 'success'; event = 'push'; display_title = 'x'; run_started_at = (T ($Id * 10000 + $StartSec)); created_at = (T ($Id * 10000 + $StartSec)); updated_at = (T ($Id * 10000 + $EndSec)) }
}
function New-FakeJob([string]$Name, [int]$Created, [int]$Start, [int]$End) {
    $j = [pscustomobject]@{ name = $Name; status = 'completed'; created_at = (T $Created); started_at = (T $Start); completed_at = (T $End) }
    if ($End -lt 0) { $j.status = 'in_progress'; $j.completed_at = $null }
    $j
}

# Einzelner Lauf: Wanduhr, laengster Job, Wartezeit
$r = Get-GateRunTiming -Run (New-FakeRun 1 'free-gates' 0 1600) -Jobs @((New-FakeJob 'db' 0 2 230), (New-FakeJob 'suite (a,b)' 0 600 1300), (New-FakeJob 'backup-roundtrip' 0 3 1590))
Check 'Wanduhr = updated_at - run_started_at' ($r.WallSec -eq 1600) "$($r.WallSec)"
Check 'laengster Job nach Laufzeit (nicht nach Ende)' ($r.LongestJob -eq 'backup-roundtrip' -and $r.LongestSec -eq 1587) "$($r.LongestJob) $($r.LongestSec)"
Check 'Wartezeit = laengstes Warten eines Jobs auf seine Maschine' ($r.QueueSec -eq 600) "$($r.QueueSec)"
Check 'Workflow-Name aus path, nicht aus dem Titel' ($r.Workflow -eq 'free-gates') $r.Workflow
$r = Get-GateRunTiming -Run (New-FakeRun 2 'ci' 0 100) -Jobs @((New-FakeJob 'prek' 0 1 90), (New-FakeJob 'wizard' 0 1 -1))
Check 'laufender Job zaehlt nicht' ($r.LongestJob -eq 'prek' -and @($r.Jobs).Count -eq 1) "$($r.LongestJob) $(@($r.Jobs).Count)"

# pwsh 7: Invoke-RestMethod liefert die Zeiten als DateTime; unter deutscher Einstellung darf das nicht am Text-Umweg scheitern.
$prevCulture = [Threading.Thread]::CurrentThread.CurrentCulture
try {
    [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('de-DE')
    $dtRun = New-FakeRun 3 'ci' 0 100; $dtJob = New-FakeJob 'prek' 0 1 90
    foreach ($o in @($dtRun, $dtJob)) { foreach ($k in 'run_started_at', 'created_at', 'updated_at', 'started_at', 'completed_at') { if ($o.PSObject.Properties[$k] -and $o.$k) { $o.$k = [datetime]::Parse($o.$k, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) } } }
    $r = Get-GateRunTiming -Run $dtRun -Jobs @($dtJob)
    Check 'Zeiten als DateTime unter de-DE: Dauer stimmt' ($r.WallSec -eq 100 -and $r.LongestSec -eq 89) "$($r.WallSec) $($r.LongestSec)"
} finally { [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture }

# Befunde: Grenze und Faktor x Median
$hist = @(
    (Get-GateRunTiming -Run (New-FakeRun 13 'genericity' 0 700) -Jobs @((New-FakeJob 'ops' 0 1 600), (New-FakeJob 'cold' 0 1 300))),
    (Get-GateRunTiming -Run (New-FakeRun 12 'genericity' 0 700) -Jobs @((New-FakeJob 'ops' 0 1 610), (New-FakeJob 'cold' 0 1 290))),
    (Get-GateRunTiming -Run (New-FakeRun 11 'genericity' 0 700) -Jobs @((New-FakeJob 'ops' 0 1 590), (New-FakeJob 'cold' 0 1 310))),
    (Get-GateRunTiming -Run (New-FakeRun 10 'genericity' 0 700) -Jobs @((New-FakeJob 'ops' 0 1 600), (New-FakeJob 'cold' 0 1 300))))
$now = Get-GateRunTiming -Run (New-FakeRun 14 'genericity' 0 1000) -Jobs @((New-FakeJob 'ops' 0 1 950), (New-FakeJob 'cold' 0 1 320))
$f = @(Get-GateTimingFindings -Timings (@($now) + $hist) -LimitMin 20 -Factor 1.5)
Check 'Job ueber 1,5 x Median der Vorlaeufe = Befund (trend)' (@($f | Where-Object { $_.Kind -eq 'trend' -and $_.Job -eq 'ops' }).Count -eq 1) ($f | Out-String)
Check 'Job im Rahmen = kein Befund' (@($f | Where-Object { $_.Job -eq 'cold' }).Count -eq 0) ($f | Out-String)
Check 'unter der Grenze kein Grenz-Befund' (@($f | Where-Object { $_.Kind -eq 'limit' }).Count -eq 0) ($f | Out-String)
Check 'nur der juengste Lauf je Workflow wird beurteilt' (@($f | Where-Object { $_.RunId -ne 14 }).Count -eq 0) ($f | Out-String)

$long = Get-GateRunTiming -Run (New-FakeRun 20 'free-gates' 0 1700) -Jobs @((New-FakeJob 'backup-roundtrip' 0 1 1612), (New-FakeJob 'db' 0 1 226))
$f = @(Get-GateTimingFindings -Timings @($long) -LimitMin 13 -Factor 1.5)
Check 'Job ueber der Grenze = Befund (limit) mit Minuten' (@($f | Where-Object { $_.Kind -eq 'limit' -and $_.Job -eq 'backup-roundtrip' -and [math]::Abs($_.Minutes - 26.85) -lt 0.01 }).Count -eq 1) ($f | Out-String)
Check 'Wanduhr ueber der Grenze = Befund (wall)' (@($f | Where-Object { $_.Kind -eq 'wall' -and $_.Workflow -eq 'free-gates' }).Count -eq 1) ($f | Out-String)
Check 'ohne Vorgeschichte kein Trend-Befund' (@($f | Where-Object { $_.Kind -eq 'trend' }).Count -eq 0) ($f | Out-String)

# Warten auf Maschinen als eigener Befund (alle Plaetze belegt)
$q = Get-GateRunTiming -Run (New-FakeRun 30 'free-gates' 0 900) -Jobs @((New-FakeJob 'suite (x)' 0 400 800), (New-FakeJob 'db' 0 1 200))
$f = @(Get-GateTimingFindings -Timings @($q) -LimitMin 13 -Factor 1.5 -QueueLimitMin 5)
Check 'Warten auf Maschinen ueber der Grenze = Befund (queue)' (@($f | Where-Object { $_.Kind -eq 'queue' }).Count -eq 1) ($f | Out-String)

# Nur zwei Vorlaeufe: zu wenig fuer einen Median-Vergleich
$f = @(Get-GateTimingFindings -Timings (@($now) + $hist[0..1]) -LimitMin 20 -Factor 1.5)
Check 'weniger als drei Vorlaeufe des Jobs = kein Trend-Befund' (@($f | Where-Object { $_.Kind -eq 'trend' }).Count -eq 0) ($f | Out-String)

# Job-Budget eines einzelnen Laufs (Schluss-Job in jedem Workflow, scripts/ci_job_budget.ps1)
$b = Get-GateRunTiming -Run (New-FakeRun 40 'free-gates' 0 2000) -Jobs @((New-FakeJob 'kurz' 0 1 200), (New-FakeJob 'mittel' 0 1 400), (New-FakeJob 'lang' 0 1 800), (New-FakeJob 'job-budget' 0 1 -1))
$v = Get-GateBudgetVerdict -Timing $b -WarnMin 5 -FailMin 15
Check 'Budget: Job unter der Warn-Grenze ist still' (@($v.Warn + $v.Fail | Where-Object { $_.Name -eq 'kurz' }).Count -eq 0) ($v | Out-String)
Check 'Budget: Job ueber der Warn-Grenze warnt' (@($v.Warn | Where-Object { $_.Name -eq 'mittel' }).Count -eq 1 -and @($v.Warn | Where-Object { $_.Name -eq 'lang' }).Count -eq 1) ($v.Warn | Out-String)
Check 'Budget: unter der Sperr-Grenze nicht rot' ($v.Fail.Count -eq 0) ($v.Fail | Out-String)
$v = Get-GateBudgetVerdict -Timing $b -WarnMin 5 -FailMin 15 -ExcludeJob 'lang'
Check 'Budget: ausgenommener Job zaehlt nicht' (@($v.Warn | Where-Object { $_.Name -eq 'lang' }).Count -eq 0) ($v.Warn | Out-String)
$v = Get-GateBudgetVerdict -Timing $b -WarnMin 5 -FailMin 10
Check 'Budget: ueber der Sperr-Grenze rot (und nicht doppelt als Warnung)' (@($v.Fail).Count -eq 1 -and $v.Fail[0].Name -eq 'lang' -and @($v.Warn | Where-Object { $_.Name -eq 'lang' }).Count -eq 0) ($v | Out-String)

# Die Grenzen der Urteile haben keine Standardwerte in der Bibliothek: ohne sie wirft der Aufruf, und jeder Aufruf im Repo gibt sie an.
# Gepruefte Aufrufer: alle Skripte ausser diesem Test und der Bibliothek selbst. Der Scan liest zeilenweise: ein Aufruf ueber mehrere
# Zeilen oder mit Splatting gilt als ohne Grenzen, und eine Zahl ueber eine Variable (-LimitMin $cap mit $cap = 10) faengt er nicht.
# Den Hook-Filter loest nur eine Aenderung an den Dateien aus, die er nennt; ein neuer Aufrufer in einem anderen Skript faellt erst im
# vollen Lauf auf.
$limits = [ordered]@{ 'Get-GateBudgetVerdict' = @('WarnMin', 'FailMin'); 'Get-GateSetupVerdict' = @('WarnSec', 'FailSec'); 'Get-GateTimingFindings' = @('LimitMin') }
$bareCalls = @{
    'Get-GateBudgetVerdict'  = { Get-GateBudgetVerdict -Timing $b }
    'Get-GateSetupVerdict'   = { Get-GateSetupVerdict -Timing $b }
    'Get-GateTimingFindings' = { Get-GateTimingFindings -Timings @() }
}
$partCalls = @{
    'Get-GateBudgetVerdict'  = { Get-GateBudgetVerdict -Timing $b -WarnMin 5 }
    'Get-GateSetupVerdict'   = { Get-GateSetupVerdict -Timing $b -WarnSec 120 }
}
foreach ($fn in $limits.Keys) {
    $msg = ''; try { [void](& $bareCalls[$fn]) } catch { $msg = $_.Exception.Message }
    Check "Grenzen: $fn ohne Grenze wirft die Grenzen-Meldung (kein Standardwert in der Bibliothek)" ($msg -match 'Grenze angeben') $msg
    if ($partCalls.ContainsKey($fn)) {
        $msg = ''; try { [void](& $partCalls[$fn]) } catch { $msg = $_.Exception.Message }
        Check "Grenzen: $fn mit nur einer von zwei Grenzen wirft die Grenzen-Meldung" ($msg -match 'Grenze angeben') $msg
    }
}
$repo = Join-Path $PSScriptRoot '..\..'
$calls = @(Get-ChildItem -LiteralPath (Join-Path $repo 'scripts') -Recurse -Filter '*.ps1' | Where-Object { $_.Name -notin 'gate_timing_test.ps1', 'gate_timing.ps1' } | ForEach-Object {
        $f = $_
        foreach ($l in [System.IO.File]::ReadAllLines($f.FullName)) {
            foreach ($fn in $limits.Keys) { if ($l -match "^[^#]*\b$fn\b") { [pscustomobject]@{ File = $f.Name; Path = $f.FullName; Fn = $fn; Line = $l } } }
        }
    })
Check 'Grenzen: es gibt Aufrufer ausser diesem Test und der Bibliothek (sonst prueft der naechste Fall nichts)' (@($calls | Select-Object -ExpandProperty Fn -Unique).Count -eq $limits.Count) ((@($calls | ForEach-Object Fn | Select-Object -Unique)) -join ',')
$bare = @($calls | Where-Object { $c = $_; @($limits[$c.Fn] | Where-Object { $c.Line -notmatch "-$_\s" }).Count })
Check 'Grenzen: jeder Aufruf im Repo gibt seine Grenzen an' (-not $bare) (($bare | ForEach-Object { "$($_.File): $($_.Line.Trim())" }) -join ' | ')

# Die Zahlen stehen nur in der Parameterliste von scripts/ci_job_budget.ps1: kein anderer Aufrufer traegt eine eigene (weder als
# Standardwert eines Parameters noch als Zahl hinter einer Grenze), er darf sie nur ueberschreiben lassen.
$ownLimit = '(?m)^[^#\r\n]*(\$(WarnMin|FailMin|WarnSetupSec|FailSetupSec|LimitMin)\s*=\s*\d|-(WarnMin|FailMin|WarnSec|FailSec|LimitMin)\s+\d)'
$ownFiles = @($calls | Where-Object { $_.File -ne 'ci_job_budget.ps1' } | Select-Object -ExpandProperty Path -Unique | Where-Object { [System.IO.File]::ReadAllText($_) -match $ownLimit })
Check 'Grenzen: kein Aufrufer ausser ci_job_budget.ps1 traegt eine eigene Zahl' (-not $ownFiles) ($ownFiles -join ' | ')
Check 'Grenzen: Gegenprobe, ein Standardwert im Parameter wird als eigene Zahl gefunden' ('param([double]$LimitMin = 10)' -match $ownLimit) ''
Check 'Grenzen: Gegenprobe, eine Zahl hinter -LimitMin wird als eigene Zahl gefunden' ('$f = Get-GateTimingFindings -Timings $t -LimitMin 10' -match $ownLimit) ''
Check 'Grenzen: Gegenprobe, eine Variable hinter -LimitMin und eine Kommentarzeile sind keine eigene Zahl' (('$f = Get-GateTimingFindings -Timings $t -LimitMin $LimitMin' -notmatch $ownLimit) -and ('# Beispiel: -LimitMin 10' -notmatch $ownLimit)) ''
$budgetFile = Join-Path $repo 'scripts\ci_job_budget.ps1'
$budgetText = [System.IO.File]::ReadAllText($budgetFile)
foreach ($name in 'WarnMin', 'FailMin', 'WarnSetupSec', 'FailSetupSec') {
    $literal = [double][regex]::Match($budgetText, "\[(?:double|int)\]\`$$name\s*=\s*(\d+(?:\.\d+)?)").Groups[1].Value
    Check "Grenzen: Get-GateJobBudgetLimit $name liest den Standardwert aus ci_job_budget.ps1 ($literal)" ((Get-GateJobBudgetLimit $name) -eq $literal) "$(Get-GateJobBudgetLimit $name)"
}
$reportText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\gate_timing_report.ps1'))
Check 'Grenzen: gate_timing_report.ps1 liest die Wanduhr-Grenze aus ci_job_budget.ps1 (FailMin), wenn -LimitMin fehlt' ($reportText -match "(?m)^if \(-not \`$PSBoundParameters\.ContainsKey\('LimitMin'\)\) \{ \`$LimitMin = Get-GateJobBudgetLimit 'FailMin' \}\s*$") ''

# Setup-Zeit: nur die Schritte, die besorgen oder aufbauen (auch ihr Nachlauf "Post ..."), nicht die Pruefung selbst
function New-FakeStep([string]$Name, [int]$Start, [int]$End) { [pscustomobject]@{ name = $Name; started_at = (T $Start); completed_at = (T $End) } }
$withSteps = New-FakeJob 'shard-job (a)' 0 1 600
$withSteps | Add-Member -NotePropertyName steps -NotePropertyValue @(
    (New-FakeStep 'Set up job' 1 3), (New-FakeStep 'Checkout' 3 13), (New-FakeStep 'Cache pinned programs (prek, squawk)' 13 15), (New-FakeStep 'Install prek (pinned)' 15 18),
    (New-FakeStep 'Restore hook environments' 18 28), (New-FakeStep 'Prepare hook environments (this part)' 28 58), (New-FakeStep 'prek run (commit- and manual-stage hooks, one part)' 58 590),
    (New-FakeStep 'Install like the setup wizard (a test step, not setup)' 60 200),
    (New-FakeStep 'Post Cache pinned programs (prek, squawk)' 590 593), (New-FakeStep 'Complete job' 593 600))
$plain = New-FakeJob 'ohne-schritte' 0 1 50
$t = Get-GateRunTiming -Run (New-FakeRun 50 'ci' 0 700) -Jobs @($withSteps, $plain)
$one = @($t.Jobs | Where-Object { $_.Name -like 'shard-job*' })[0]
Check 'Setup-Zeit = Summe der Besorge-Schritte samt Post, ohne die Pruefung' ($one.SetupSec -eq 60) "$($one.SetupSec)"
Check 'Job ohne Schritt-Liste hat Setup 0' (@($t.Jobs | Where-Object { $_.Name -eq 'ohne-schritte' })[0].SetupSec -eq 0) ''
$sv = Get-GateSetupVerdict -Timing $t -WarnSec 30 -FailSec 100
Check 'Setup ueber der Warn-Grenze warnt, nicht rot' (@($sv.Warn).Count -eq 1 -and @($sv.Fail).Count -eq 0 -and $sv.Total -eq 60) ($sv | Out-String)
$sv = Get-GateSetupVerdict -Timing $t -WarnSec 20 -FailSec 50
Check 'Setup ueber der Sperr-Grenze rot (und nicht doppelt als Warnung)' (@($sv.Fail).Count -eq 1 -and @($sv.Warn).Count -eq 0) ($sv | Out-String)
$sv = Get-GateSetupVerdict -Timing $t -WarnSec 20 -FailSec 50 -ExcludeJob 'shard-job'
Check 'Setup: ausgenommener Job zaehlt nicht' (@($sv.Fail).Count -eq 0 -and $sv.Total -eq 0) ($sv | Out-String)

# Echte Workflows: der Schluss-Job job-budget wartet auf jeden anderen Job (sonst liefe er vor einem neuen Job und saehe ihn nie).
$wfDir = Join-Path $PSScriptRoot '..\..\.github\workflows'
foreach ($wf in 'ci', 'free-gates', 'genericity') {
    $text = [System.IO.File]::ReadAllText((Join-Path $wfDir "$wf.yml"), (New-Object System.Text.UTF8Encoding($false)))
    $jobs = @([regex]::Matches(($text -split '(?m)^jobs:\s*$', 2)[1], '(?m)^  ([a-z][a-z0-9-]*):\s*$') | ForEach-Object { $_.Groups[1].Value })
    $needs = [regex]::Match($text, '(?ms)^  job-budget:\s*$.*?^    needs:\s*\[([^\]]*)\]')
    $got = @($needs.Groups[1].Value -split '\s*,\s*' | Where-Object { $_ } | Sort-Object)
    # Ausgenommen sind Jobs, die selbst auf job-budget warten (Sammel-Jobs <workflow>-result): Sie laufen danach, nicht davor.
    $after = @($jobs | Where-Object { [regex]::IsMatch($text, ('(?ms)^  ' + [regex]::Escape($_) + ':\s*$(?:(?!^  \S).)*?^    needs:\s*\[[^\]]*\bjob-budget\b')) })
    $want = @($jobs | Where-Object { $_ -ne 'job-budget' -and $after -notcontains $_ } | Sort-Object)
    Check "$wf.yml: job-budget wartet auf alle Jobs" ($needs.Success -and ($got -join ',') -ceq ($want -join ',')) "needs=$($got -join ',') jobs=$($want -join ',')"
}

# Kurzer Job (unter 2 Min) verdoppelt seine Dauer: Schwankung, kein Trend-Befund
$shortHist = @(10, 11, 12, 13 | ForEach-Object { Get-GateRunTiming -Run (New-FakeRun $_ 'ci' 0 100) -Jobs @((New-FakeJob 'job-budget' 0 1 13)) })
$shortNow = Get-GateRunTiming -Run (New-FakeRun 14 'ci' 0 100) -Jobs @((New-FakeJob 'job-budget' 0 1 31))
$f = @(Get-GateTimingFindings -Timings (@($shortNow) + $shortHist) -LimitMin 20 -Factor 1.5)
Check 'kurzer Job (unter 2 Min) ohne Trend-Befund' (@($f | Where-Object { $_.Kind -eq 'trend' }).Count -eq 0) ($f | Out-String)

Check 'Median gerader Anzahl = Mittel der beiden mittleren' ((Get-GateMedian @(1, 2, 3, 10)) -eq 2.5) "$(Get-GateMedian @(1, 2, 3, 10))"

if ($fails) { Write-Host "gate_timing_test: $fails FAIL" -ForegroundColor Red } else { Write-Host 'gate_timing_test: alles gruen' -ForegroundColor Green }
exit $fails
