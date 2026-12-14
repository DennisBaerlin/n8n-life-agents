#Requires -Version 7.6
# sprint_end_numbers.ps1 -- die Sprint-Zahlen zu Tempo und Auslastung: Median der Messpunkte dieses Sprints gegen den Median davor,
# dazu Zaehlungen gegen den vorigen Sprint. Fund nur ueber der Schwelle aus der Ablauf-Datei und bei genug Punkten auf beiden Seiten;
# Owner-Zeiten haben keine Schwelle. Fehlendes heisst "nicht messbar" oder "unvollstaendig", nie 0.
# Ergebnis: .local/sprint-archive/<sprint>/numbers.txt (nur Zahlen und Mediane, geht in die Uebergabe) und numbers.json (Vergleich
# des naechsten Sprints). Dot-sourcen; Einstieg scripts/dev/sprint_end_numbers.ps1.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_series.ps1')
. (Join-Path $PSScriptRoot 'sprint_end_measure.ps1')

# Schlechter? Eine Zahl als Schwelle: Unterschied groesser. Sonst mehr als percent und mehr als min_seconds, oder (falls genannt)
# mehr als always_seconds.
function Test-SprintCloseWorse([double]$Before, [double]$Now, $Rule) {
    $diff = $Now - $Before
    if ($Rule -is [int] -or $Rule -is [long]) { return ($diff -gt $Rule) }
    if ($diff -gt $Before * $Rule.percent / 100 -and $diff -gt $Rule.min_seconds) { return $true }
    return [bool]($Rule.PSObject.Properties['always_seconds'] -and $diff -gt $Rule.always_seconds)
}

function Format-SprintCloseValue([double]$Value, [string]$Unit) {
    $inv = [cultureinfo]::InvariantCulture
    if ($Unit -eq 'percent') { return "$($Value.ToString('0.#', $inv)) %" }
    if ($Unit -ne 'time') { return $Value.ToString('0.#', $inv) }
    $s = [long][math]::Round($Value)
    if ($s -lt 60) { return "$s s" }
    if ($s -lt 3600) { return "$([math]::Floor($s / 60)) min $($s % 60) s" }
    return "$([math]::Floor($s / 3600)) h $([math]::Floor(($s % 3600) / 60)) min"
}

# Die Ausgabe nennt die Werte; die Backlog-Zeile bleibt ohne sie gleich, damit ein offener Fund nicht je Aufruf neu dazukommt.
function Add-SprintCloseFinding($State, [string]$Name, [string]$Values) {
    $State.Findings.Add("Tempo: $Name $Values")
    $State.Records.Add("Tempo: $Name schlechter als erlaubt (Werte in numbers.txt im Sprint-Archiv)")
}

# Eine Zahl vergleichen: Zeile nach $State.Lines, Fund nach $State.Findings. -Share: die Werte sind 0 oder 1, verglichen wird der Anteil.
function Add-SprintCloseRow($State, [string]$Name, [object[]]$Before, [object[]]$Current, $Rule, [string]$Unit, [switch]$Share, [string]$Why, [string]$What, [switch]$Always) {
    if (-not $Always -and -not $Current.Count -and -not $Before.Count) { return }
    $measure = { param($v) if (-not $v.Count) { return $null } if ($Share) { return 100 * ($v | Measure-Object -Sum).Sum / $v.Count } return (Get-GateMedian $v) }
    $old = & $measure $Before; $new = & $measure $Current
    $show = { param($v, $n) if ($null -eq $v) { return "- (0 Punkte)" } return "$(Format-SprintCloseValue $v $Unit) ($n $(if ($n -eq 1) { 'Punkt' } else { 'Punkte' }))" }
    $text = "${Name}: vorher $(& $show $old $Before.Count), jetzt $(& $show $new $Current.Count)"
    if ($Why) { $State.Lines.Add("$text - $Why, kein Urteil"); return }
    $short = @(
        if ($Before.Count -lt $State.Measure.min_points) { "vor dem Sprint weniger als $($State.Measure.min_points)" }
        if ($Current.Count -lt $State.Measure.min_points_current) { "in diesem Sprint weniger als $($State.Measure.min_points_current)" }
    )
    if ($short.Count) { $State.Lines.Add("$text - zu wenig Vergleich: $($short -join ' und ') $What; das ist kein `"alles gut`""); return }
    $diff = $new - $old
    $State.Lines.Add("$text, Unterschied $(if ($diff -lt 0) { '-' } else { '+' })$(Format-SprintCloseValue ([math]::Abs($diff)) $Unit)")
    if (Test-SprintCloseWorse $old $new $Rule) { Add-SprintCloseFinding $State $Name "$(Format-SprintCloseValue $new $Unit) statt $(Format-SprintCloseValue $old $Unit)" }
}

# Einzelne Punkte weit ueber dem Median davor: eine Zeile zum Nachsehen, nie ein Fund.
function Add-SprintCloseOutliers($State, [string]$Name, [object[]]$Before, [object[]]$Points, [string]$Field, $Rule) {
    if ($Before.Count -lt $State.Measure.min_points) { return }
    $median = Get-GateMedian @($Before | ForEach-Object { $_.$Field })
    $hits = @($Points | Where-Object { Test-SprintCloseWorse $median $_.$Field $Rule } | Sort-Object { $_.$Field } -Descending)
    foreach ($p in @($hits | Select-Object -First 5)) {
        $which = if ($p.kind -eq 'run') { "$($p.workflow) Lauf $("$($p.key)" -replace '\.1$', '')" } else { "Paket $($p.key)" }
        $job = if ($p.kind -eq 'run' -and $Field -eq 'wall_seconds') { ", längster Job $($p.longest_job) ($(Format-SprintCloseValue $p.longest_seconds 'time'))" } else { '' }
        $State.Outliers.Add("Ausreißer: $which, $Name $(Format-SprintCloseValue $p.$Field 'time') statt $(Format-SprintCloseValue $median 'time')$job")
    }
    if ($hits.Count -gt 5) { $State.Outliers.Add("Ausreißer: $Name, $($hits.Count - 5) weitere") }
}

# Punkte einer Gruppe in die des Sprints und die neuesten davor teilen.
function Split-SprintClosePoints([object[]]$Points, [datetime]$Since, [int]$Max) {
    $current = @($Points | Where-Object { (ConvertTo-GateUtc $_.at) -ge $Since })
    $before = @($Points | Where-Object { (ConvertTo-GateUtc $_.at) -lt $Since } | Sort-Object { ConvertTo-GateUtc $_.at } -Descending | Select-Object -First $Max)
    return [pscustomobject]@{ Current = $current; Before = $before }
}

function Add-SprintCloseRunRows($State, [object[]]$Points, [datetime]$Since, [string]$Why) {
    $worse = $State.Measure.worse
    foreach ($name in $SprintCloseWorkflows) {
        $all = @($Points | Where-Object { $_.kind -eq 'run' -and $_.workflow -ceq $name })
        $full = Split-SprintClosePoints @($all | Where-Object { $_.full }) $Since $State.Measure.compare_max
        foreach ($m in @(@('wall_seconds', 'Laufzeit', $worse.run_time), @('queue_seconds', 'Wartezeit auf eine Maschine', $worse.run_queue))) {
            $field = $m[0]
            Add-SprintCloseRow $State "$name $($m[1])" @($full.Before | ForEach-Object { $_.$field }) @($full.Current | ForEach-Object { $_.$field }) $m[2] 'time' -Why $Why -What 'volle Läufe' -Always
            if (-not $Why) { Add-SprintCloseOutliers $State $m[1] $full.Before $full.Current $field $m[2] }
        }
        # Rot zaehlt ueber alle Laeufe ausser Teil-Laeufen: Nach einem roten Job sind die Folge-Jobs uebersprungen.
        $any = Split-SprintClosePoints @($all | Where-Object { -not $_.partial }) $Since $State.Measure.compare_max
        Add-SprintCloseRow $State "$name rote Läufe" @($any.Before | ForEach-Object { [int]$_.red }) @($any.Current | ForEach-Object { [int]$_.red }) $worse.red_share_points 'percent' -Share -Why $Why -What 'Läufe' -Always
    }
}

function Add-SprintClosePackageRows($State, [object[]]$Points, [datetime]$Since) {
    $worse = $State.Measure.worse
    $all = @($Points | Where-Object { $_.kind -eq 'package' })
    if (-not $all.Count) { $State.Lines.Add('Pakete: nicht messbar (noch kein Messpunkt aus Register und Belegen)'); return }
    foreach ($way in 'small', 'normal', 'risky') {
        $split = Split-SprintClosePoints @($all | Where-Object { $_.way -ceq $way }) $Since $State.Measure.compare_max
        $title = "Pakete ($(@{ small = 'kleiner Weg'; normal = 'normaler Weg'; risky = 'riskant' }[$way]))"
        foreach ($m in @(@('package_seconds', 'Paket-Zeit', $worse.package_time, 'time'), @('slot_wait_seconds', 'Warten auf freien Platz', $worse.slot_wait, 'time'),
                @('check_rounds', 'Prüfrunden', $worse.check_rounds, 'count'), @('fix_commits', 'Korrektur-Commits', $worse.fix_commits, 'count'))) {
            $field = $m[0]
            Add-SprintCloseRow $State "$title $($m[1])" @($split.Before | ForEach-Object { $_.$field }) @($split.Current | ForEach-Object { $_.$field }) $m[2] $m[3] -What 'Pakete'
            if ($m[3] -eq 'time') { Add-SprintCloseOutliers $State $m[1] $split.Before $split.Current $field $m[2] }
        }
    }
}

# --- Zaehlungen je Sprint -------------------------------------------------------------------------------------------

# Anteil (Prozent) an Plaetzen mal Dauer, in dem ein Platz frei war, waehrend ein Paket wartete; $null ohne Register.
function Get-SprintCloseIdleShare([string]$Main, [string]$Sprint, [int]$Slots, [datetime]$Since, [datetime]$Now) {
    $dir = Get-SprintDir $Main
    $files = @(if ([System.IO.Directory]::Exists($dir)) { [System.IO.Directory]::GetFiles($dir, 's*.json') | Where-Object { [System.IO.Path]::GetFileName($_) -cmatch '^s[0-9]{1,3}\.json\z' } })
    if (-not $files.Count -or $Now -le $Since) { return $null }
    $events = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($From, $To, $Busy, $Waiting)
        $a = ConvertTo-GateUtc $From; $b = if ($To) { ConvertTo-GateUtc $To } else { $Now }
        if ($a -lt $Since) { $a = $Since }
        if ($b -gt $Now) { $b = $Now }
        if ($b -le $a) { return }
        $events.Add([pscustomobject]@{ At = $a; Busy = $Busy; Waiting = $Waiting })
        $events.Add([pscustomobject]@{ At = $b; Busy = -$Busy; Waiting = -$Waiting })
    }
    foreach ($f in $files) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($f)
        foreach ($pk in @((Read-SprintRegister $Main $name).pakete | Where-Object { $_ })) {
            # Ein liegengebliebener Brief eines frueheren Sprints zaehlte sonst fuer immer als wartend.
            if ($pk.bereit_at -and ($name -ceq $Sprint -or $pk.belegt_at -or $pk.fertig_at)) { & $add $pk.bereit_at $(if ($pk.belegt_at) { $pk.belegt_at } else { $pk.fertig_at }) 0 1 }
            if ($pk.belegt_at) { & $add $pk.belegt_at $pk.fertig_at 1 0 }
        }
    }
    $busy = 0; $waiting = 0; $idle = 0.0; $last = $Since
    foreach ($e in @($events | Sort-Object At)) {
        $idle += [math]::Min([math]::Max(0, $Slots - $busy), $waiting) * ($e.At - $last).TotalSeconds
        $busy += $e.Busy; $waiting += $e.Waiting; $last = $e.At
    }
    return [math]::Round(100 * $idle / ($Slots * ($Now - $Since).TotalSeconds), 1)
}

# Fehler nach einer Version: Tagebuch-Zeilen "Gehakt", deren Bezug genau vX.Y.Z ist. $null, solange die Leitung das nicht fuehrt.
function Get-SprintCloseVersionErrors([string]$Main, $Measure, [string]$Sprint, [datetime]$Since) {
    $from = $Measure.version_errors_from_sprint
    if ($null -eq $from -or [int]$Sprint.Substring(1) -lt $from -or -not [System.IO.File]::Exists((Get-JournalPath $Main))) { return $null }
    return @(Get-SprintCloseDiary $Main | Where-Object { $_.Art -ceq 'Gehakt' -and $_.At -ge $Since -and $_.Bezug -cmatch '^v[0-9]+\.[0-9]+\.[0-9]+\z' }).Count
}

# Stabile Versions-Tags mit dritter Stelle ueber 0, seit dem Sprint-Start angelegt. $null, wenn git nicht antwortet.
function Get-SprintCloseCorrections([string]$Main, [datetime]$Since) {
    $r = Invoke-SprintCloseGit $Main @('for-each-ref', '--format=%(refname:short) %(creatordate:iso-strict)', 'refs/tags')
    if ($r.Code -ne 0) { return $null }
    return @($r.Out | Where-Object { $_ -cmatch '^v[0-9]+\.[0-9]+\.[1-9][0-9]* (\S+)\z' -and (ConvertTo-GateUtc $Matches[1]) -ge $Since }).Count
}

# Hoechste Zahl gleichzeitig laufender Jobs der Sprint-Laeufe (reine Angabe).
function Get-SprintClosePeakJobs([object[]]$Points, [datetime]$Since) {
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($p in @($Points | Where-Object { $_.kind -eq 'run' -and (ConvertTo-GateUtc $_.at) -ge $Since })) {
        $start = ConvertTo-GateUtc $p.at
        foreach ($span in @($p.job_spans)) {
            $events.Add([pscustomobject]@{ At = $start.AddSeconds($span[0]); Step = 1 })
            $events.Add([pscustomobject]@{ At = $start.AddSeconds($span[0] + $span[1]); Step = -1 })
        }
    }
    $now = 0; $peak = 0
    foreach ($e in @($events | Sort-Object At, Step)) { $now += $e.Step; $peak = [math]::Max($peak, $now) }
    return $peak
}

# Zahlen des naechstkleineren Sprints, der welche abgelegt hat; $null = erste Messung.
function Get-SprintClosePrevious([string]$Main, [string]$Sprint) {
    for ($n = [int]$Sprint.Substring(1) - 1; $n -gt 0; $n--) {
        $file = Join-Path (Get-SprintCloseArchiveDir $Main "s$n") 'numbers.json'
        if ([System.IO.File]::Exists($file)) { return (Read-SprintJson $file) }
    }
    return $null
}

function Add-SprintCloseCount($State, [string]$Name, [string]$Field, $Value, $Previous, [string]$Unit, [string]$Missing) {
    if ($null -eq $Value) { $State.Lines.Add("${Name}: nicht messbar ($Missing)"); return }
    $old = if ($Previous) { $Previous.$Field } else { $null }
    if ($null -eq $old) { $State.Lines.Add("${Name}: $(Format-SprintCloseValue $Value $Unit) (erste Messung)"); return }
    $State.Lines.Add("${Name}: vorher $(Format-SprintCloseValue $old $Unit), jetzt $(Format-SprintCloseValue $Value $Unit)")
    if (Test-SprintCloseWorse $old $Value $State.Measure.worse.$Field) { Add-SprintCloseFinding $State $Name "$(Format-SprintCloseValue $Value $Unit) statt $(Format-SprintCloseValue $old $Unit) im vorigen Sprint" }
}

function Get-SprintCloseOwnerLines([object[]]$Points, [datetime]$Since) {
    # Die zweite Zeile steht getrennt: Zwischen Oeffnen und Merge laufen Prueflaeufe, das ist nicht die Zeit des Owners.
    foreach ($k in @(@('package', 'Owner-Zeit, Plan bis Ja'), @('request', 'Anfrage offen bis Merge, einschließlich Prüfläufe'))) {
        $values = @($Points | Where-Object { $_.kind -eq $k[0] -and $null -ne $_.owner_wait_seconds -and (ConvertTo-GateUtc $_.at) -ge $Since } | ForEach-Object { $_.owner_wait_seconds })
        "$($k[1]) (Median, ohne Schwelle): $(if ($values.Count) { "$(Format-SprintCloseValue (Get-GateMedian $values) 'time') ($($values.Count))" } else { 'nicht messbar' })"
    }
}

# -> Code (0 ohne Fund, 1 Fund, 2 unvollstaendig), Lines, Findings (mit Werten), Records (fuers Backlog). Schreibt Messpunkte und numbers.json;
# numbers.txt (Teil der Uebergabe, scripts/lib/sprint_end_archive.ps1) nur mit -Archive: Der Lauf nach jedem Einspielen ist eine Probe
# und zaehlte sonst als Zahlen des Sprint-Endes.
function Invoke-SprintCloseNumbers {
    param([string]$MainRoot, [string]$ProcessFile, [string]$Slug, [scriptblock]$Rest, [datetime]$Now = [datetime]::UtcNow, [switch]$NoFetch, [switch]$Archive)
    $main = Get-SprintMainRoot $MainRoot
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $measure = Get-SprintCloseMeasure $def
    $info = Get-SprintCloseInfo $main '' ''
    if (-not $info.Start) { throw "Sprint-Start fehlt: Zeile 'Sprint-Start: <yyyy-MM-dd HH:mm>' im Stand." }
    $since = $info.Start.ToUniversalTime()
    $state = [pscustomobject]@{ Measure = $measure; Lines = [System.Collections.Generic.List[string]]::new(); Findings = [System.Collections.Generic.List[string]]::new()
        Records = [System.Collections.Generic.List[string]]::new(); Outliers = [System.Collections.Generic.List[string]]::new() }
    $notes = [System.Collections.Generic.List[string]]::new()
    $incomplete = 0

    $file = Join-Path $main $measure.series_file
    $series = Read-SprintCloseSeries $file
    if ($series.Broken) {
        return [pscustomobject]@{ Code = 2; Findings = @(); Records = @(); Lines = @("Messreihe: Kette gebrochen ab Zeile $($series.Broken) ($file). Kein Urteil, nichts angehängt.") }
    }

    # Versions-Tags entstehen bei GitHub: ohne Abholen zaehlte der Stand der letzten Abfrage. Ohne origin gibt es nichts abzuholen.
    $tags = $true
    if ((Invoke-SprintCloseGit $main @('remote')).Out -ccontains 'origin') {
        if ($NoFetch) { $tags = $false }
        elseif ((Invoke-SprintCloseGit $main @('fetch', '--quiet', '--tags', 'origin')).Code -ne 0) { $tags = $false; $notes.Add('git fetch --tags fehlgeschlagen.'); $incomplete++ }
    }

    $why = ''
    $new = [System.Collections.Generic.List[object]]::new()
    if ($NoFetch) {
        $why = 'GitHub nicht nachgesehen'
        $notes.Add('GitHub: nicht nachgesehen (-NoFetch); zu Läufen kein Urteil.'); $incomplete++
    } else {
        $runs = Get-SprintCloseRunPoints $since $series.Points $measure $Slug $Rest
        foreach ($p in $runs.Points) { $new.Add($p) }
        foreach ($p in $runs.Problems) { $notes.Add($p); $incomplete++; $why = 'unvollständig' }
        if ($runs.Missing) {
            $have = @($series.Points | Where-Object { $_.kind -eq 'run' }).Count + $runs.Points.Count
            $notes.Add("GitHub: mindestens $have Läufe in der Reihe, $($runs.Missing) Läufe fehlen noch (Abruf-Grenze oder nicht lesbar). Der nächste Aufruf holt den Rest, frühestens in einer Stunde.")
            $incomplete++; $why = 'unvollständig'
        }
        if ($runs.Remaining -lt 0 -or $runs.Remaining -gt $SprintCloseReserve) {
            $requests = Get-SprintCloseRequestPoints $Slug $Rest
            if ($requests.Ok) { foreach ($p in $requests.Points) { $new.Add($p) } } else { $notes.Add("Anfragen auf main nicht lesbar: $($requests.Reason)"); $incomplete++ }
        } else { $notes.Add('Anfragen auf main nicht abgeholt (Abruf-Grenze).'); $incomplete++ }
    }
    $packages = Get-SprintClosePackagePoints $main $def $series.Points
    foreach ($p in $packages.Points) { $new.Add($p) }
    # Sie machen den Lauf nicht unvollstaendig: Ein Paket, dem fuer immer etwas fehlt, liesse sonst keinen Lauf mehr durch.
    foreach ($p in $packages.Incomplete) { $notes.Add("Ohne Messpunkt: $p") }
    $added = Add-SprintClosePoints $main $file $new.ToArray()
    $points = (Read-SprintCloseSeries $file).Points

    Add-SprintCloseRunRows $state $points $since $why
    Add-SprintClosePackageRows $state $points $since
    $previous = Get-SprintClosePrevious $main $info.Name
    $idle = Get-SprintCloseIdleShare $main $info.Name (Get-SprintMax $def) $since $Now
    $errors = Get-SprintCloseVersionErrors $main $measure $info.Name $since
    $corrections = if ($tags) { Get-SprintCloseCorrections $main $since }
    Add-SprintCloseCount $state 'Leerstand' 'idle_share_points' $idle $previous 'percent' 'kein Register'
    Add-SprintCloseCount $state 'Fehler nach einer Version' 'version_errors' $errors $previous 'count' 'gezählt erst ab dem Sprint in version_errors_from_sprint, oder das Tagebuch fehlt'
    Add-SprintCloseCount $state 'Korrektur-Versionen (Annahme: jeder Tag mit dritter Stelle über 0)' 'correction_versions' $corrections $previous 'count' 'Tags nicht abgeholt oder git nicht lesbar'
    $peak = Get-SprintClosePeakJobs $points $since
    $state.Lines.Add("Höchste gleichzeitige Jobs bei GitHub (Sprint-Läufe): $(if ($peak) { $peak } else { 'nicht messbar' })")
    $state.Lines.AddRange([string[]]@(Get-SprintCloseOwnerLines $points $since))

    $archiveDir = Get-SprintCloseArchiveDir $main $info.Name
    [System.IO.Directory]::CreateDirectory($archiveDir) | Out-Null
    $summary = @($state.Lines) + @($state.Findings | ForEach-Object { "FUND: $_" })
    if ($incomplete) { $summary += 'Unvollständig gemessen.' }
    if ($Archive) { [System.IO.File]::WriteAllText((Join-Path $archiveDir 'numbers.txt'), (($summary -join "`n") + "`n"), $SprintCloseUtf8) }
    Write-SprintJson (Join-Path $archiveDir 'numbers.json') ([ordered]@{ v = 1; sprint = $info.Name; complete = (-not $incomplete)
            idle_share_points = $idle; version_errors = $errors; correction_versions = $corrections; github_peak_jobs = $peak })

    $lines = @("Sprint-Zahlen $($info.Name): $added neue Messpunkte, $(@($points).Count) in der Reihe.") + @($notes) + @($state.Lines) + @($state.Outliers)
    return [pscustomobject]@{ Code = (Get-SprintCloseExitCode $state.Findings.Count $incomplete); Lines = $lines; Findings = $state.Findings.ToArray(); Records = $state.Records.ToArray() }
}
