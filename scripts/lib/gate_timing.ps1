#Requires -Version 7.6
# gate_timing.ps1 -- Dauer-Urteile ueber GitHub-Laeufe, getrennt vom Netz-Abruf (Test: scripts/dev/gate_timing_test.ps1,
# Nutzer: scripts/dev/gate_timing_report.ps1, scripts/ci_job_budget.ps1, scripts/ci_download_lint.ps1). Dot-sourcen.

# Zeitpunkt -> UTC. Invoke-RestMethod liefert die Zeiten der GitHub-API schon als DateTime, gespeicherte JSON-Dateien als ISO-Text; ein
# DateTime als Text waere kulturabhaengig ("11/29/2026 ...") und liesse sich unter deutscher Einstellung nicht zurueckparsen.
function ConvertTo-GateUtc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [datetime]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}
function Get-GateSeconds($From, $To) { [int]((ConvertTo-GateUtc $To) - (ConvertTo-GateUtc $From)).TotalSeconds }

# Schritte, die vor der eigentlichen Pruefung nur besorgen oder aufbauen, an ihrem Namen (GitHub nennt Nachlauf-Schritte
# "Post <Name>"). In den Workflows aus (N) heisst jeder Download-, Cache- und Spiegel-Schritt so, sonst saehe ihn die Setup-Zeit nicht
# (scripts/ci_download_lint.ps1 (N)).
# "Install" nur mit "(pinned" danach: Pruefschritte heissen auch "Install ..." (die Installation ist dort der Gegenstand).
$script:GateSetupStepPattern = '^(Post )?(Set up job$|Checkout|Install [\w-]+ \(pinned|Prepare |Restore |Save |Cache[ -]|Cargo-|Paket |Docker Hub mirror)'
function Test-GateSetupStep([string]$Name) { return $Name -cmatch $script:GateSetupStepPattern }

# Sekunden der Setup-Schritte eines Jobs der Jobs-API (steps[] mit started_at/completed_at).
function Get-GateSetupSeconds($Job) {
    $sum = 0
    foreach ($s in @($Job.steps)) {
        if ($s -and $s.started_at -and $s.completed_at -and (Test-GateSetupStep "$($s.name)")) { $sum += Get-GateSeconds $s.started_at $s.completed_at }
    }
    return $sum
}

# Standardwert eines Parameters aus der Parameterliste von scripts/ci_job_budget.ps1, der die eine Adresse dieser Zahlen ist.
function Get-GateJobBudgetLimit([Parameter(Mandatory)][ValidateSet('WarnMin', 'FailMin', 'WarnSetupSec', 'FailSetupSec')][string]$Name) {
    $path = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\ci_job_budget.ps1')).Path
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $p = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq $Name })[0]
    if (-not $p -or -not $p.DefaultValue) { throw "ci_job_budget.ps1: kein Standardwert fuer -$Name in der Parameterliste." }
    return [double]$p.DefaultValue.SafeGetValue()
}

function Get-GateMedian([double[]]$Values) {
    $v = @($Values | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [math]::Floor($v.Count / 2)
    if ($v.Count % 2) { return $v[$m] }
    return ($v[$m - 1] + $v[$m]) / 2
}

# Get-GateRunTiming -Run <Lauf aus actions/runs> -Jobs <jobs des Laufs> -> Wanduhr, laengster Job, Wartezeit, Setup-Zeit je Job.
# Workflow aus path: mit run-name traegt name den Titel des Laufs. Wartezeit = laengstes Warten eines Jobs zwischen Anlage und
# Start; bei vollem Kontingent (20 Jobs gleichzeitig) waechst sie, auch wenn kein Job selbst langsamer wird.
function Get-GateRunTiming {
    param([Parameter(Mandatory)]$Run, [object[]]$Jobs)
    $done = @($Jobs | Where-Object { $_ -and "$($_.status)" -eq 'completed' -and $_.started_at -and $_.completed_at } | ForEach-Object {
            [pscustomobject]@{ Name = "$($_.name)"; Sec = (Get-GateSeconds $_.started_at $_.completed_at); QueueSec = (Get-GateSeconds $_.created_at $_.started_at); SetupSec = (Get-GateSetupSeconds $_) }
        })
    $longest = $done | Sort-Object Sec -Descending | Select-Object -First 1
    $start = if ($Run.run_started_at) { $Run.run_started_at } else { $Run.created_at }
    [pscustomobject]@{
        Workflow   = [System.IO.Path]::GetFileNameWithoutExtension("$($Run.path)")
        RunId      = [long]$Run.id
        Branch     = "$($Run.head_branch)"
        Started    = ConvertTo-GateUtc $start
        WallSec    = (Get-GateSeconds $start $Run.updated_at)
        LongestJob = $(if ($longest) { $longest.Name } else { '' })
        LongestSec = $(if ($longest) { $longest.Sec } else { 0 })
        QueueSec   = $(if ($done) { ($done | Measure-Object QueueSec -Maximum).Maximum } else { 0 })
        Jobs       = $done
    }
}

# Die Grenzen der Urteile (Job, Setup, Wanduhr -LimitMin) haben keinen Standardwert in der Bibliothek, jeder Aufrufer gibt sie an (Test:
# scripts/dev/gate_timing_test.ps1); Faktor, Warte-Grenze und Trend-Mindestzeit der Befunde behalten ihren Standard.
function Assert-GateLimits($Bound, [string]$Function, [string[]]$Names) {
    $missing = @($Names | Where-Object { -not $Bound.ContainsKey($_) })
    if ($missing) { throw "$Function`: Grenze angeben: -$($missing -join ', -')" }
}

# Get-GateBudgetVerdict -Timing <ein Lauf> -> @{ Warn; Fail }: Jobs ueber -WarnMin bzw. -FailMin (ein Job steht nur in einer Liste).
# Urteil des Schluss-Jobs je Workflow (scripts/ci_job_budget.ps1); -ExcludeJob nimmt Jobs per Namensanfang aus (der Schluss-Job selbst).
function Get-GateBudgetVerdict {
    param([Parameter(Mandatory)]$Timing, [double]$WarnMin, [double]$FailMin, [string[]]$ExcludeJob = @())
    Assert-GateLimits $PSBoundParameters 'Get-GateBudgetVerdict' 'WarnMin', 'FailMin'
    $jobs = @(Select-GateJobs $Timing $ExcludeJob)
    [pscustomobject]@{
        Fail = @($jobs | Where-Object { $_.Sec / 60 -gt $FailMin } | Sort-Object Sec -Descending)
        Warn = @($jobs | Where-Object { $_.Sec / 60 -gt $WarnMin -and $_.Sec / 60 -le $FailMin } | Sort-Object Sec -Descending)
    }
}
function Select-GateJobs($Timing, [string[]]$ExcludeJob) {
    return @($Timing.Jobs | Where-Object { $n = $_.Name; -not @($ExcludeJob | Where-Object { $_ -and $n.StartsWith($_, [StringComparison]::Ordinal) }).Count })
}

# Wie Get-GateBudgetVerdict fuer die Setup-Zeit (Sekunden der Setup-Schritte je Job); zusaetzlich Jobs (alle) und Total (Summe s).
function Get-GateSetupVerdict {
    param([Parameter(Mandatory)]$Timing, [int]$WarnSec, [int]$FailSec, [string[]]$ExcludeJob = @())
    Assert-GateLimits $PSBoundParameters 'Get-GateSetupVerdict' 'WarnSec', 'FailSec'
    $jobs = @(Select-GateJobs $Timing $ExcludeJob)
    [pscustomobject]@{
        Jobs  = @($jobs | Sort-Object SetupSec -Descending)
        Total = [int](($jobs | Measure-Object SetupSec -Sum).Sum)
        Fail  = @($jobs | Where-Object { $_.SetupSec -gt $FailSec } | Sort-Object SetupSec -Descending)
        Warn  = @($jobs | Where-Object { $_.SetupSec -gt $WarnSec -and $_.SetupSec -le $FailSec } | Sort-Object SetupSec -Descending)
    }
}

# Get-GateTimingFindings -Timings <Get-GateRunTiming-Ergebnisse> -> Befunde fuer den juengsten Lauf je Workflow:
#   wall  = Wanduhr ueber -LimitMin;  limit = ein Job ueber -LimitMin (er allein bestimmt dann das Ende);
#   trend = ein Job ueber -Factor x Median desselben Job-Namens in den aelteren Laeufen (mindestens drei, sonst kein Urteil);
#   queue = Warten auf eine Maschine ueber -QueueLimitMin.
# Matrix-Jobs vergleicht der Name samt Klammer ("suite (a,b)"): ein neu geschnittenes Stueck hat keine Vorgeschichte und
# bekommt erst nach drei Laeufen ein Trend-Urteil.
function Get-GateTimingFindings {
    param([object[]]$Timings, [double]$LimitMin, [double]$Factor = 1.5, [double]$QueueLimitMin = 5, [int]$TrendMinSec = 120)
    Assert-GateLimits $PSBoundParameters 'Get-GateTimingFindings' 'LimitMin'
    $out = @()
    foreach ($g in ($Timings | Where-Object { $_ } | Group-Object Workflow)) {
        $runs = @($g.Group | Sort-Object Started -Descending)
        $cur = $runs[0]; $older = @($runs | Select-Object -Skip 1)
        $base = @{ Workflow = $cur.Workflow; RunId = $cur.RunId }
        if ($cur.WallSec / 60 -gt $LimitMin) { $out += [pscustomobject]($base + @{ Kind = 'wall'; Job = ''; Minutes = $cur.WallSec / 60; Median = $null }) }
        if ($cur.QueueSec / 60 -gt $QueueLimitMin) { $out += [pscustomobject]($base + @{ Kind = 'queue'; Job = ''; Minutes = $cur.QueueSec / 60; Median = $null }) }
        foreach ($j in $cur.Jobs) {
            $min = $j.Sec / 60
            if ($min -gt $LimitMin) { $out += [pscustomobject]($base + @{ Kind = 'limit'; Job = $j.Name; Minutes = $min; Median = $null }) }
            $hist = @($older | ForEach-Object { $_.Jobs } | Where-Object { $_.Name -ceq $j.Name } | ForEach-Object { [double]$_.Sec })
            # Kurze Jobs (Sammel-Jobs, job-budget) schwanken um Sekunden und waeren sonst ein Trend-Befund ohne Bedeutung.
            if ($hist.Count -ge 3 -and $j.Sec -ge $TrendMinSec) {
                $med = Get-GateMedian $hist
                if ($med -gt 0 -and $j.Sec -gt $Factor * $med) { $out += [pscustomobject]($base + @{ Kind = 'trend'; Job = $j.Name; Minutes = $min; Median = $med / 60 }) }
            }
        }
    }
    return $out
}
