# gate_timing.ps1 -- Dauer-Urteile ueber GitHub-Laeufe, getrennt vom Netz-Abruf (Test: scripts/dev/gate_timing_test.ps1,
# Nutzer: scripts/dev/gate_timing_report.ps1). Dot-sourcen.

# Zeitpunkt -> UTC. pwsh 7 liefert die Zeiten der GitHub-API schon als DateTime (Invoke-RestMethod), 5.1 als ISO-Text; ein
# DateTime als Text waere kulturabhaengig ("11/29/2026 ...") und liesse sich unter deutscher Einstellung nicht zurueckparsen.
function ConvertTo-GateUtc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [datetime]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}
function Get-GateSeconds($From, $To) { [int]((ConvertTo-GateUtc $To) - (ConvertTo-GateUtc $From)).TotalSeconds }

function Get-GateMedian([double[]]$Values) {
    $v = @($Values | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [math]::Floor($v.Count / 2)
    if ($v.Count % 2) { return $v[$m] }
    return ($v[$m - 1] + $v[$m]) / 2
}

# Get-GateRunTiming -Run <Lauf aus actions/runs> -Jobs <jobs des Laufs> -> Wanduhr, laengster Job, Wartezeit.
# Workflow aus path: mit run-name traegt name den Titel des Laufs. Wartezeit = laengstes Warten eines Jobs zwischen Anlage und
# Start; bei vollem Kontingent (20 Jobs gleichzeitig) waechst sie, auch wenn kein Job selbst langsamer wird.
function Get-GateRunTiming {
    param([Parameter(Mandatory)]$Run, [object[]]$Jobs)
    $done = @($Jobs | Where-Object { $_ -and "$($_.status)" -eq 'completed' -and $_.started_at -and $_.completed_at } | ForEach-Object {
            [pscustomobject]@{ Name = "$($_.name)"; Sec = (Get-GateSeconds $_.started_at $_.completed_at); QueueSec = (Get-GateSeconds $_.created_at $_.started_at) }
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

# Get-GateBudgetVerdict -Timing <ein Lauf> -> @{ Warn; Fail }: Jobs ueber -WarnMin bzw. -FailMin (ein Job steht nur in einer Liste).
# Urteil des Schluss-Jobs je Workflow (scripts/ci_job_budget.ps1); -ExcludeJob nimmt Jobs per Namensanfang aus (der Schluss-Job selbst).
function Get-GateBudgetVerdict {
    param([Parameter(Mandatory)]$Timing, [double]$WarnMin = 5, [double]$FailMin = 15, [string[]]$ExcludeJob = @())
    $jobs = @($Timing.Jobs | Where-Object { $n = $_.Name; -not @($ExcludeJob | Where-Object { $_ -and $n.StartsWith($_, [StringComparison]::Ordinal) }).Count })
    [pscustomobject]@{
        Fail = @($jobs | Where-Object { $_.Sec / 60 -gt $FailMin } | Sort-Object Sec -Descending)
        Warn = @($jobs | Where-Object { $_.Sec / 60 -gt $WarnMin -and $_.Sec / 60 -le $FailMin } | Sort-Object Sec -Descending)
    }
}

# Get-GateTimingFindings -Timings <Get-GateRunTiming-Ergebnisse> -> Befunde fuer den juengsten Lauf je Workflow:
#   wall  = Wanduhr ueber -LimitMin;  limit = ein Job ueber -LimitMin (er allein bestimmt dann das Ende);
#   trend = ein Job ueber -Factor x Median desselben Job-Namens in den aelteren Laeufen (mindestens drei, sonst kein Urteil);
#   queue = Warten auf eine Maschine ueber -QueueLimitMin.
# Matrix-Jobs vergleicht der Name samt Klammer ("suite (a,b)"): ein neu geschnittenes Stueck hat keine Vorgeschichte und
# bekommt erst nach drei Laeufen ein Trend-Urteil.
function Get-GateTimingFindings {
    param([object[]]$Timings, [double]$LimitMin = 10, [double]$Factor = 1.5, [double]$QueueLimitMin = 5, [int]$TrendMinSec = 120)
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
