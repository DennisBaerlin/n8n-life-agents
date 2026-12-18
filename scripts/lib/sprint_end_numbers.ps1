#Requires -Version 7.6
# sprint_end_numbers.ps1 -- die Sprint-Zahlen zu Tempo, Auslastung und Verbrauch: Median der Messpunkte dieses Sprints gegen den Median
# davor, dazu Zaehlungen gegen den vorigen Sprint, dazu der Verbrauch je Paket und der Stand zum Nachschau-Punkt je laufendem Paket
# (nur Anzeige, kein Urteil). Fund nur ueber der Schwelle
# aus der Ablauf-Datei und bei genug Punkten auf beiden Seiten;
# Owner-Zeiten haben keine Schwelle. Fehlendes heisst "nicht messbar" oder "unvollstaendig", nie 0.
# Dazu drei Zeilen zur Menge, nur Anzeige gegen den vorigen Sprint ("gewachsen um" / "gesunken um", nie ein Fund): Start-Menge, Menge je
# Paket (Prozess und Fach) und Notizen; Messweg beim Block Menge, Annahmen in der Ausgabezeile.
# Ergebnis: .local/sprint-archive/<sprint>/numbers.txt (nur Zahlen und Mediane, geht in die Uebergabe) und numbers.json (Vergleich
# des naechsten Sprints). Dot-sourcen; Einstieg scripts/dev/sprint_end_numbers.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_series.ps1')
. (Join-Path $PSScriptRoot 'sprint_end_measure.ps1')
. (Join-Path $PSScriptRoot 'sprint_end_data.ps1')   # Get-SprintEndSessions: Session-Kennung der App -> cliSessionId des Protokolls
. (Join-Path $PSScriptRoot 'glob.ps1')              # ConvertTo-CiGlobRegex: dieselbe Muster-Sprache wie paths: der Regeln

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
        # Die Feldwerte der Messreihe bleiben; small heisst: keine Art getroffen.
        $title = "Pakete ($(@{ small = 'ohne Art'; normal = 'mit Art'; risky = 'riskant' }[$way]))"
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

# Nachschau-Punkt (review_point, Weg Schritt 11): je Paket des Sprints mit laeuft_at eine Zeile, Arbeitszeit = (fertig_at, sonst jetzt)
# - laeuft_at - Warten auf das Ja des Owners zum Plan. Andere Fragen an den Owner sieht das Skript nicht; das Kontingent kennt nur die
# Leitung, darum keine Prozent-Zahl. Nur Ausgabe, nicht in numbers.txt.
function Get-SprintCloseReviewPointLines([string]$Main, $Def, [string]$Sprint, [datetime]$Now) {
    $rp = $Def.review_point
    if (-not $rp -or -not $rp.work_hours) { return }
    $limit = [double]$rp.work_hours * 3600
    foreach ($e in @((Read-SprintRegister $Main $Sprint).pakete | Where-Object { $_ -and $_.laeuft_at })) {
        # Ein kaputter Eintrag (Zeit, Plan, Freigabe) kostet nur seine Zeile, nicht die Zahlen der anderen.
        try {
            $end = if ($e.fertig_at) { ConvertTo-GateUtc $e.fertig_at } else { $Now.ToUniversalTime() }
            $pk = [pscustomobject]@{ Dir = (Get-SprintEvidenceDir $Main $Sprint "$($e.paket)"); PlanPath = (Get-SprintPlanPath $Main $Sprint "$($e.paket)") }
            $pending = ''
            $note = ''
            $plan = Get-SprintCurrentPlan $pk $Def
            if ($plan -and $plan.Filed) {
                # Ob die Fassung ein Ja braucht, entscheidet wie bei der Pruefung vor der Anfrage der Weg (hier aus dem Brief) und die Plan-Zeilen.
                $card = $plan.CardByLines
                $brief = if ($e.brief) { Join-Path $Main $e.brief }
                try {
                    if ($brief -and (Test-SprintBrief $brief)) {
                        $b = Read-SprintBrief $brief
                        if ($b.start) { $card = $card -or (Get-SprintWay $Def (Resolve-SprintBriefFiles $Main $b.start.commit @($b.files))).PlanCard }
                    }
                } catch { $note = ' (Weg aus dem Brief nicht lesbar)' }
                if ($card) { $pending = $plan.Sha }
            }
            $wait = Get-SprintCloseOwnerWait $pk.Dir -All -Pending $pending -Until $end
            $sec = [math]::Max(0, ($end - (ConvertTo-GateUtc $e.laeuft_at)).TotalSeconds - $wait)
            $state = if ($sec -ge 2 * $limit) { 'doppelter Wert erreicht' } elseif ($sec -ge $limit) { 'Nachschau-Punkt erreicht' } else { "Nachschau-Punkt bei $($rp.work_hours) h" }
            "Nachschau $Sprint-$($e.paket): $(Format-SprintCloseValue $sec 'time') Arbeitszeit ohne Warten auf das Ja zum Plan$note, $state; Kontingent: meldet die Leitung"
        } catch { "Nachschau $Sprint-$($e.paket): nicht messbar ($($_.Exception.Message))" }
    }
}

# --- Verbrauch je Paket (Protokolle von Claude Code) -----------------------------------------------------------------------
# Quelle: <Protokoll-Ordner>\<Projekt>\<cliSessionId>.jsonl und <cliSessionId>\subagents\*.jsonl. Dem Paket zugeordnet wird ueber die
# Session-Kennung im Register (App-Kennung -> cliSessionId in den App-Dateien); gitBranch dient nur der Gegenprobe. Nur Zahlen und Kennungen,
# nie ein Pfad in Ausgabe oder Fehlertext: Die Protokolle gehoeren dem Owner.

$SprintCloseUsageKinds = [ordered]@{ input_tokens = 'Eingabe'; output_tokens = 'Ausgabe'; cache_creation_input_tokens = 'Cache geschrieben'; cache_read_input_tokens = 'Cache gelesen' }
$SprintCloseUnassigned = 'nicht einem Paket zugeordnet'

# Ein Pflichtfeld einer Protokoll-Zeile; fehlt es oder hat es eine andere Art, scheitert der Lauf (ein geaendertes Format darf nie als 0 zaehlen).
function Get-SprintCloseUsageField($Element, [string]$Name, [string]$Kind, [string]$Display, [string]$Where) {
    $v = [System.Text.Json.JsonElement]::new()
    if ($Element.ValueKind -ne 'Object' -or -not $Element.TryGetProperty($Name, [ref]$v) -or $v.ValueKind -ne $Kind) {
        throw "Verbrauch: $Where, Feld $Display fehlt oder hat die falsche Art."
    }
    return $v
}

# Haengt die Antworten einer Protokoll-Datei an $Acc.Seen (Schluessel = Antwort-Kennung): eine Antwort steht in mehreren Zeilen und
# Dateien (je Inhaltsblock eine Zeile, Fortsetzungen kopieren den Verlauf); bei abweichenden Werten gilt je Art der groesste.
function Read-SprintCloseUsageFile($Acc, [string]$File, [string]$Cli, [string]$Label, [datetime]$Since) {
    # Die Meldung des Systems nennt den Pfad; sie darf nie in die Ausgabe.
    try { $fs = [System.IO.FileStream]::new($File, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)) }
    catch { throw "Verbrauch: Protokoll der Session $Cli nicht lesbar." }
    $n = 0
    try {
        $sr = [System.IO.StreamReader]::new($fs, $SprintCloseUtf8)
        while ($null -ne ($line = $sr.ReadLine())) {
            $n++
            # Nur der Vorfilter: Der Typ wird unten am geparsten Wert geprueft, ein Leerzeichen im JSON laesst keine Antwort still wegfallen.
            if ($line.IndexOf('"assistant"', [StringComparison]::Ordinal) -lt 0) { continue }
            $where = "Session $Cli, Zeile $n"
            $doc = $null
            try { $doc = [System.Text.Json.JsonDocument]::Parse($line) } catch {
                # Die laufende Session schreibt gerade: nur die letzte Zeile der Datei darf halb sein, jede davor ist ein Fehler.
                if ($sr.EndOfStream) { continue }
                throw "Verbrauch: $where ist kein JSON."
            }
            try {
                $root = $doc.RootElement
                if ($root.ValueKind -ne 'Object') { continue }
                $type = [System.Text.Json.JsonElement]::new()
                if (-not $root.TryGetProperty('type', [ref]$type) -or $type.ValueKind -ne 'String' -or $type.GetString() -cne 'assistant') { continue }
                $stamp = (Get-SprintCloseUsageField $root 'timestamp' 'String' 'timestamp' $where).GetString()
                $at = [System.DateTimeOffset]::MinValue
                if (-not [System.DateTimeOffset]::TryParse($stamp, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$at)) { throw "Verbrauch: $where, Feld timestamp ist keine Zeit." }
                if ($at.UtcDateTime -lt $Since) { continue }
                $version = (Get-SprintCloseUsageField $root 'version' 'String' 'version' $where).GetString()
                $msg = Get-SprintCloseUsageField $root 'message' 'Object' 'message' $where
                $id = (Get-SprintCloseUsageField $msg 'id' 'String' 'message.id' $where).GetString()
                $model = (Get-SprintCloseUsageField $msg 'model' 'String' 'message.model' $where).GetString()
                $usage = Get-SprintCloseUsageField $msg 'usage' 'Object' 'message.usage' $where
                $values = [long[]]::new($SprintCloseUsageKinds.Count)
                $i = 0
                foreach ($k in $SprintCloseUsageKinds.Keys) {
                    $f = Get-SprintCloseUsageField $usage $k 'Number' "message.usage.$k" $where
                    $x = 0L
                    if (-not $f.TryGetInt64([ref]$x)) { throw "Verbrauch: $where, Feld message.usage.$k ist keine ganze Zahl." }
                    $values[$i++] = $x
                }
                $branch = [System.Text.Json.JsonElement]::new()
                if ($root.TryGetProperty('gitBranch', [ref]$branch) -and $branch.ValueKind -eq 'String') {
                    if (-not $Acc.Branches.ContainsKey($Label)) { $Acc.Branches[$Label] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
                    $null = $Acc.Branches[$Label].Add($branch.GetString())
                }
                $null = $Acc.Versions.Add($version)
                $have = $Acc.Seen[$id]
                if ($have) {
                    for ($j = 0; $j -lt $values.Length; $j++) { if ($values[$j] -gt $have.Values[$j]) { $have.Values[$j] = $values[$j] } }
                } else {
                    $Acc.Seen[$id] = [pscustomobject]@{ Label = $Label; Model = $model; Values = $values }
                    if ($Label -ceq $SprintCloseUnassigned) { $null = $Acc.Loose.Add($Cli) }
                }
            } finally { if ($doc) { $doc.Dispose() } }
        }
    } finally { $fs.Dispose() }
}

# Sort-Object ordnet kulturabhaengig: Die Reihenfolge der Zeilen soll auf Windows und Linux gleich sein.
function Get-SprintCloseOrdinal([string[]]$Names) {
    $copy = [string[]]@($Names)
    [System.Array]::Sort($copy, [System.StringComparer]::Ordinal)
    return $copy
}

# Protokoll-Dateien einer Session in einem Projekt-Ordner: die eigene und die der Unteragenten.
function Get-SprintCloseUsageFiles([string]$Dir, [string]$Cli) {
    $own = Join-Path $Dir "$Cli.jsonl"
    if ([System.IO.File]::Exists($own)) { $own }
    $sub = Join-Path $Dir "$Cli\subagents"
    if ([System.IO.Directory]::Exists($sub)) { foreach ($f in (Get-SprintCloseOrdinal ([System.IO.Directory]::GetFiles($sub, '*.jsonl')))) { $f } }
}

# Eine Zeile je Paket und Modell (Arten getrennt, keine Summe ueber alles), dazu eine Kopfzeile. -> Lines (in numbers.txt), Notes (nur
# Ausgabe), Incomplete (Zahl). Ohne Protokoll-Ordner "nicht messbar"; ein Paket, dessen Protokoll fehlt, macht den Lauf nur unvollstaendig,
# solange es nicht fertig ist: Ein geloeschtes Protokoll eines fertigen Pakets liesse sonst keinen Lauf mehr durch.
function Get-SprintCloseUsage([string]$Main, [string]$Sprint, [datetime]$Since, [string]$LogRoot, [string]$AppRoot) {
    $out = [pscustomobject]@{ Lines = [System.Collections.Generic.List[string]]::new(); Notes = [System.Collections.Generic.List[string]]::new(); Incomplete = 0 }
    if (-not $LogRoot) { $LogRoot = Join-Path (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude') 'projects' }
    if (-not [System.IO.Directory]::Exists($LogRoot)) { $out.Lines.Add('Verbrauch: nicht messbar (kein Protokoll-Ordner von Claude Code gefunden)'); return $out }

    # Jeder Arbeitsordner hat einen eigenen Projekt-Ordner: <Haupt-Pfad>--<Name>. "--" haelt Nachbarn wie <Haupt-Pfad>-archiv draussen.
    $prefix = $Main -replace '[^A-Za-z0-9-]', '-'
    $all = @([System.IO.Directory]::GetDirectories($LogRoot))
    $mine = @($all | Where-Object { $n = [System.IO.Path]::GetFileName($_); $n.Equals($prefix, [StringComparison]::OrdinalIgnoreCase) -or $n.StartsWith("$prefix--", [StringComparison]::OrdinalIgnoreCase) })

    $entries = [System.Collections.Generic.List[object]]::new()
    $dir = Get-SprintDir $Main
    $registers = @(if ([System.IO.Directory]::Exists($dir)) { [System.IO.Directory]::GetFiles($dir, 's*.json') | Where-Object { [System.IO.Path]::GetFileName($_) -cmatch '^s[0-9]{1,3}\.json\z' } | Sort-Object { [int][System.IO.Path]::GetFileNameWithoutExtension($_).Substring(1) } })
    foreach ($file in $registers) {
        $regSprint = [System.IO.Path]::GetFileNameWithoutExtension($file)
        foreach ($pk in @((Read-SprintRegister $Main $regSprint).pakete | Where-Object { $_ -and $_.session })) {
            $entries.Add([pscustomobject]@{ Label = "$regSprint-$($pk.paket)"; Session = "$($pk.session)"; Branch = "$($pk.branch)"; Current = ($regSprint -ceq $Sprint)
                    Open = ($regSprint -ceq $Sprint -and [bool]$pk.laeuft_at -and "$($pk.state)" -cne 'fertig') })
        }
    }
    $cliOf = @{}
    if ($entries.Count) { foreach ($s in @(Get-SprintEndSessions $Main $AppRoot)) { if ($s.Cli) { $cliOf[$s.Id] = $s.Cli } } }

    $acc = [pscustomobject]@{ Seen = @{}; Versions = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        Branches = @{}; Loose = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
    $assigned = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($e in $entries) {
        $cli = $cliOf[$e.Session]
        $files = @(if ($cli) { foreach ($d in $all) { Get-SprintCloseUsageFiles $d $cli } })
        if (-not $files.Count) {
            # Pakete frueherer Sprints bleiben still: Ihre Sessions sind oft aufgeraeumt, und die Zeile ginge in jedem Lauf wieder auf.
            if ($e.Current) { $out.Notes.Add("Verbrauch $($e.Label): $(if ($cli) { 'Protokoll der Session nicht gefunden' } else { 'Session nicht in den App-Dateien gefunden' }), nicht gezählt.") }
            if ($e.Open) { $out.Incomplete++ }
            continue
        }
        $null = $assigned.Add($cli)
        foreach ($f in $files) { Read-SprintCloseUsageFile $acc $f $cli $e.Label $Since }
    }
    foreach ($d in $mine) {
        foreach ($f in [System.IO.Directory]::GetFiles($d, '*.jsonl')) {
            $cli = [System.IO.Path]::GetFileNameWithoutExtension($f)
            if ($assigned.Contains($cli) -or [System.IO.File]::GetLastWriteTimeUtc($f) -lt $Since) { continue }
            foreach ($g in @(Get-SprintCloseUsageFiles $d $cli)) { Read-SprintCloseUsageFile $acc $g $cli $SprintCloseUnassigned $Since }
        }
    }

    foreach ($e in $entries) {
        $seen = $acc.Branches[$e.Label]
        if ($e.Branch -and $seen -and -not $seen.Contains($e.Branch)) { $out.Notes.Add("Gegenprobe $($e.Label): Der Zweig im Protokoll weicht vom Register ab; Zuordnung prüfen.") }
    }
    if (-not $acc.Seen.Count) { $out.Lines.Add('Verbrauch: keine Antworten seit dem Sprint-Start in den Protokollen'); return $out }
    $labels = @(@($entries | ForEach-Object { $_.Label } | Select-Object -Unique) + $SprintCloseUnassigned)
    $rows = [System.Collections.Generic.List[string]]::new()
    foreach ($label in $labels) {
        $mineRecs = @($acc.Seen.Values | Where-Object { $_.Label -ceq $label })
        foreach ($model in (Get-SprintCloseOrdinal @($mineRecs | ForEach-Object { $_.Model } | Select-Object -Unique))) {
            $recs = @($mineRecs | Where-Object { $_.Model -ceq $model })
            $sum = [long[]]::new($SprintCloseUsageKinds.Count)
            foreach ($r in $recs) { for ($j = 0; $j -lt $sum.Length; $j++) { $sum[$j] += $r.Values[$j] } }
            $parts = @(for ($j = 0; $j -lt $sum.Length; $j++) { "$(@($SprintCloseUsageKinds.Values)[$j]) $($sum[$j].ToString([cultureinfo]::InvariantCulture))" })
            $rows.Add("Verbrauch $label, ${model}: $($parts -join ', ') ($($recs.Count) $(if ($recs.Count -eq 1) { 'Antwort' } else { 'Antworten' }))")
        }
    }
    $withAnswers = @($acc.Seen.Values | ForEach-Object { $_.Label } | Select-Object -Unique)
    $packages = @($withAnswers | Where-Object { $_ -cne $SprintCloseUnassigned }).Count
    $out.Lines.Add("Verbrauch (Protokolle von Claude Code $(@($acc.Versions) -join ', '), je Antwort einmal, ab Sprint-Start): $packages Pakete mit Antworten, $($acc.Loose.Count) Sessions $SprintCloseUnassigned")
    $out.Lines.AddRange($rows)
    return $out
}

# --- Menge: Start, je Paket, Notizen (nur Anzeige, nie ein Fund) -----------------------------------------------------------
# Messweg wie menge-urteil.md Abschnitt 2: Bytes in UTF-8 nach CRLF -> LF; gemessen wird der Arbeitsbaum des Haupt-Checkouts. Ein Teil, der
# fehlt, heisst "nicht vorhanden" oder "nicht messbar" und zaehlt nie als 0; ein Vorwert gilt nur, wenn derselbe Teil fehlte (start_missing).
# Ausgabe nennt nur Zahlen, nie Namen oder Inhalte aus .local und dem Gedaechtnis.

$SprintCloseAmountSkills = 'sprint-package', 'build-feature', 'review-plan', 'review-code'
# Beispiel-Pfade (echte Dateien, doc_lint haelt sie aktuell): je Weg die CLAUDE.md der Ordner und die Regeln, deren paths: passen. Fach = beide Pfade zusammen, jede Datei einmal.
$SprintCloseAmountLabels = @{ process = 'Prozess'; domain = 'Fach' }
$SprintCloseStartLabels = @{ main_claude_md = 'Haupt-CLAUDE.md'; skill_descriptions = 'Skill-Beschreibungen'; agents = 'Agenten'; rules_without_paths = 'Regeln ohne Pfad'; memory = 'Gedächtnis'; start_hook = 'Start-Hook' }
$SprintCloseAmountWays = [ordered]@{ process = @('scripts/dev/sprint_end_numbers.ps1'); domain = @('packages/finance/db/migrations/R__finance_views.sql', 'packages/finance/build/workflows/agent.finance.ps1') }

# Umweg: Die Pfade werden nur gemessen, nie geladen. Als Wert einer Variablen oder als Argument eines Aufrufs hielte Get-LoadedScripts (script_loads.ps1) sie fuer ein Laden;
# als Rueckgabe einer Funktion folgt es ihnen nicht. Faellt weg, sobald die Pruefung nur Ladezeilen liest (Backlog: Fehlalarm script_loads bei nur gemessenen Pfaden).
function Get-SprintCloseWayFiles([string]$Way) { return $SprintCloseAmountWays[$Way] }

# Gleicher Umweg wie bei Get-SprintCloseWayFiles: der Pfad wird nur gelesen.
function Get-SprintCloseHookText([string]$Main) { return Read-SprintCloseText (Join-Path $Main '.claude\hooks\session_coordination.ps1') }

function Format-SprintCloseBytes([long]$Value) { return $Value.ToString('#,0', [cultureinfo]::InvariantCulture).Replace(',', '.') }

function Get-SprintCloseLfBytes([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    return [long]$SprintCloseUtf8.GetByteCount(((Read-SprintCloseText $Path) -replace "`r", ''))
}

function Get-SprintCloseFrontmatter([string]$Text) {
    $m = [regex]::Match($Text, '(?s)^---\r?\n(.*?)\r?\n---')
    return $(if ($m.Success) { $m.Groups[1].Value } else { '' })
}

# Bytes der description im Kopf; $null ohne Datei oder ohne description. -SkipHidden: ein Skill mit disable-model-invocation steht nicht in der Liste.
function Get-SprintCloseDescriptionBytes([string]$File, [switch]$SkipHidden) {
    if (-not [System.IO.File]::Exists($File)) { return $null }
    $fm = Get-SprintCloseFrontmatter (Read-SprintCloseText $File)
    if ($SkipHidden -and $fm -match '(?m)^disable-model-invocation:\s*true') { return $null }
    $m = [regex]::Match($fm, '(?m)^description:[ \t]*(.*?)\r?$')
    return $(if ($m.Success) { [long]$SprintCloseUtf8.GetByteCount($m.Groups[1].Value) } else { $null })
}

function Get-SprintCloseFiles([string]$Dir, [string]$Filter = '*') {
    if (-not [System.IO.Directory]::Exists($Dir)) { return @() }
    return @(Get-SprintCloseOrdinal ([System.IO.Directory]::GetFiles($Dir, $Filter)))
}

# Regeln: Bytes und paths: (leer = lädt immer). Die Muster lesen wie bei GitHub (ConvertTo-CiGlobRegex aus glob.ps1).
function Get-SprintCloseRules([string]$Main) {
    foreach ($f in (Get-SprintCloseFiles (Join-Path $Main '.claude\rules'))) {
        $text = Read-SprintCloseText $f
        $paths = [System.Collections.Generic.List[string]]::new(); $in = $false
        foreach ($line in ((Get-SprintCloseFrontmatter $text) -split '\r?\n')) {
            if ($line -match '^paths:\s*\[(.*)\]\s*$') { foreach ($p in ($Matches[1] -split ',')) { if ($p.Trim()) { $paths.Add($p.Trim().Trim('"', "'")) } }; continue }
            if ($line -match '^paths:\s*$') { $in = $true; continue }
            if ($in -and $line -match '^\s+-\s+(.+?)\s*$') { $paths.Add($Matches[1].Trim('"', "'")); continue }
            $in = $false
        }
        [pscustomobject]@{ Name = [System.IO.Path]::GetFileName($f); Bytes = [long]$SprintCloseUtf8.GetByteCount(($text -replace "`r", '')); Paths = $paths.ToArray()
            Rx = @($paths | ForEach-Object { ConvertTo-CiGlobRegex $_ }) }
    }
}

# Start-Menge: was jede Session beim Start laedt. Teile mit Wert $null fehlen.
function Get-SprintCloseStartAmount([string]$Main, $Rules, [string]$MemoryDir) {
    $parts = [ordered]@{}
    $parts['main_claude_md'] = Get-SprintCloseLfBytes (Join-Path $Main 'CLAUDE.md')
    $skills = @(foreach ($d in (Get-SprintCloseOrdinal ([string[]]@(if ([System.IO.Directory]::Exists((Join-Path $Main '.claude\skills'))) { [System.IO.Directory]::GetDirectories((Join-Path $Main '.claude\skills')) })))) { Get-SprintCloseDescriptionBytes (Join-Path $d 'SKILL.md') -SkipHidden })
    $parts['skill_descriptions'] = $(if ([System.IO.Directory]::Exists((Join-Path $Main '.claude\skills'))) { [long]($skills | Measure-Object -Sum).Sum })
    $agents = @(foreach ($f in (Get-SprintCloseFiles (Join-Path $Main '.claude\agents') '*.md')) { Get-SprintCloseDescriptionBytes $f })
    $parts['agents'] = $(if ([System.IO.Directory]::Exists((Join-Path $Main '.claude\agents'))) { [long]($agents | Measure-Object -Sum).Sum })
    $parts['rules_without_paths'] = $(if ([System.IO.Directory]::Exists((Join-Path $Main '.claude\rules'))) { [long](@($Rules | Where-Object { -not $_.Paths.Count }) | Measure-Object -Property Bytes -Sum).Sum })
    $parts['memory'] = $(if ($MemoryDir) { Get-SprintCloseLfBytes (Join-Path $MemoryDir 'MEMORY.md') })
    # Der Text des Start-Hooks steht im Skript; ausgefuehrt wird er nicht.
    $hook = Get-SprintCloseHookText $Main
    $m = [regex]::Match($hook, '\$ctx\s*=\s*''((?:[^'']|'''')*)''')
    $parts['start_hook'] = $(if ($m.Success) { [long]$SprintCloseUtf8.GetByteCount($m.Groups[1].Value.Replace("''", "'")) })
    $missing = @($parts.Keys | Where-Object { $null -eq $parts[$_] })
    return [pscustomobject]@{ Parts = $parts; Missing = $missing; Total = [long](@($parts.Values | Where-Object { $null -ne $_ }) | Measure-Object -Sum).Sum }
}

# Bytes der CLAUDE.md-Ordner auf dem Weg zu den Beispiel-Pfaden und der Regeln mit passendem paths:, jede Datei einmal.
function Get-SprintCloseFolderBytes([string]$Main, $Rules, [string[]]$Examples) {
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal); $sum = 0L
    foreach ($ex in $Examples) {
        $acc = ''
        foreach ($d in @($ex -split '/' | Select-Object -SkipLast 1)) {
            $acc = if ($acc) { "$acc/$d" } else { $d }
            $b = Get-SprintCloseLfBytes (Join-Path $Main "$acc\CLAUDE.md")
            if ($null -ne $b -and $seen.Add("$acc/CLAUDE.md")) { $sum += $b }
        }
        foreach ($r in @($Rules | Where-Object { $_.Paths.Count })) {
            if (@($r.Rx | Where-Object { $ex -match $_ }).Count -and $seen.Add("rule:$($r.Name)")) { $sum += $r.Bytes }
        }
    }
    return $sum
}

function Get-SprintCloseTreeStats([string]$Dir) {
    if (-not [System.IO.Directory]::Exists($Dir)) { return $null }
    $n = 0; $bytes = 0L
    foreach ($f in [System.IO.DirectoryInfo]::new($Dir).EnumerateFiles('*', [System.IO.SearchOption]::AllDirectories)) { $n++; $bytes += $f.Length }
    return [ordered]@{ files = $n; bytes = $bytes }
}

function Get-SprintCloseNoteStats([string]$Main, [string]$MemoryDir) {
    $tracked = (Invoke-SprintCloseGit $Main @('ls-files'))
    $repo = $null
    if ($tracked.Code -eq 0) {
        $n = 0; $bytes = 0L
        foreach ($p in @($tracked.Out | Where-Object { $_ -cmatch '\.md\z' -and -not $_.StartsWith('.claude/plans/', [StringComparison]::Ordinal) })) {
            $f = Join-Path $Main $p
            if ([System.IO.File]::Exists($f)) { $n++; $bytes += ([System.IO.FileInfo]::new($f)).Length }
        }
        $repo = [ordered]@{ files = $n; bytes = $bytes }
    }
    $backlogFile = Join-Path $Main '.local\BACKLOG.md'
    $backlog = $null
    if ([System.IO.File]::Exists($backlogFile)) {
        $text = Read-BacklogText $backlogFile
        $backlog = [ordered]@{ lines = $(if ($text.Length -eq 0) { 0 } else { @($text -split '\r?\n').Count - $(if ($text -match '\n\z') { 1 } else { 0 }) }) }
    }
    return [ordered]@{ repo_md = $repo; plans = (Get-SprintCloseTreeStats (Join-Path $Main '.claude\plans')); archive = (Get-SprintCloseTreeStats (Join-Path $Main '.local\sprint-archive'))
        backlog = $backlog; memory = $(if ($MemoryDir) { Get-SprintCloseTreeStats $MemoryDir }) }
}

# "vorher X, gewachsen um D" / "vorher X, unveraendert" / "erster Wert"; ohne Urteil, ob das gut oder schlecht ist.
function Get-SprintCloseChangeText($Old, [long]$New, [string]$Unit = ' Byte') {
    if ($null -eq $Old) { return 'erster Wert' }
    $d = $New - [long]$Old
    if ($d -eq 0) { return "vorher $(Format-SprintCloseBytes $Old), unverändert" }
    return "vorher $(Format-SprintCloseBytes $Old), $(if ($d -gt 0) { 'gewachsen' } else { 'gesunken' }) um $(Format-SprintCloseBytes ([math]::Abs($d)))$Unit"
}

function Get-SprintCloseCountText([long]$N, [string]$One, [string]$Many) { return "$(Format-SprintCloseBytes $N) $(if ($N -eq 1) { $One } else { $Many })" }

# Eine Notiz-Kategorie: "Name 3 Dateien, 40 Byte (vorher ..., gewachsen um ...)"; Vorwert in $Old (files, bytes) oder $null.
function Get-SprintCloseNoteText([string]$Name, $Now, $Old) {
    if ($null -eq $Now) { return "$Name nicht vorhanden" }
    $text = "$Name $(Get-SprintCloseCountText $Now.files 'Datei' 'Dateien'), $(Format-SprintCloseBytes $Now.bytes) Byte"
    if ($null -eq $Old -or $null -eq $Old.files) { return "$text (erster Wert)" }
    $oldText = "$(Get-SprintCloseCountText $Old.files 'Datei' 'Dateien'), $(Format-SprintCloseBytes $Old.bytes) Byte"
    if ($Now.bytes -eq $Old.bytes -and $Now.files -eq $Old.files) { return "$text (vorher $oldText, unverändert)" }
    $d = if ($Now.bytes -ne $Old.bytes) { Get-SprintCloseChangeText $Old.bytes $Now.bytes } else { Get-SprintCloseChangeText $Old.files $Now.files ' Dateien' }
    return "$text (vorher $oldText, $($d -replace '^vorher [^,]+, ', ''))"
}

# -> Lines (fuer Ausgabe und numbers.txt), Json (Felder fuer numbers.json, Vergleich des naechsten Sprints).
function Get-SprintCloseAmounts([string]$Main, [string]$Sprint, $Previous, [string]$LogRoot) {
    $memory = Join-Path (Join-Path $LogRoot ($Main -replace '[^A-Za-z0-9-]', '-')) 'memory'
    if (-not [System.IO.Directory]::Exists($memory)) { $memory = $null }
    $lines = [System.Collections.Generic.List[string]]::new()
    $rules = @(Get-SprintCloseRules $Main)
    $start = Get-SprintCloseStartAmount $Main $rules $memory
    $missing = $start.Missing -join ', '
    $words = @{ memory = 'nicht vorhanden'; main_claude_md = 'nicht vorhanden' }
    $partText = @($start.Parts.Keys | ForEach-Object { "$($SprintCloseStartLabels[$_]) $(if ($null -eq $start.Parts[$_]) { $(if ($words[$_]) { $words[$_] } else { 'nicht messbar' }) } else { Format-SprintCloseBytes $start.Parts[$_] })" }) -join ', '
    $prevStart = if ($Previous) { $Previous.start_bytes }
    $comparable = $null -ne $prevStart -and "$($Previous.start_missing)" -ceq $missing
    $change = if ($null -eq $prevStart) { 'erster Wert' } elseif (-not $comparable) { 'Vorwert nicht vergleichbar (ein anderer Teil fehlte oder fehlt)' } else { Get-SprintCloseChangeText $prevStart $start.Total }
    $lines.Add("Start-Menge: $(Format-SprintCloseBytes $start.Total) Byte ($partText), $change")

    $briefs = @(Get-SprintCloseFiles (Join-Path $Main ".claude\plans\$Sprint") 'brief-*.md' | ForEach-Object { Get-SprintCloseLfBytes $_ })
    $json = [ordered]@{ start_bytes = $start.Total; start_missing = $missing; package_process_bytes = $null; package_domain_bytes = $null }
    $skillBytes = 0L; $lost = @()
    foreach ($s in $SprintCloseAmountSkills) { $b = Get-SprintCloseLfBytes (Join-Path $Main ".claude\skills\$s\SKILL.md"); if ($null -eq $b) { $lost += $s } else { $skillBytes += $b } }
    if (-not $briefs.Count) { $lines.Add('Menge je Paket: nicht messbar (kein Brief dieses Sprints)') }
    elseif ($lost.Count) { $lines.Add("Menge je Paket: nicht messbar (Skill nicht gefunden: $($lost -join ', '))") }
    else {
        $briefMean = [long][math]::Round(($briefs | Measure-Object -Average).Average)
        $texts = @()
        foreach ($way in 'process', 'domain') {
            $value = $start.Total + $briefMean + $skillBytes + (Get-SprintCloseFolderBytes $Main $rules (Get-SprintCloseWayFiles $way))
            $key = "package_${way}_bytes"
            $json[$key] = $value
            $old = if ($comparable) { $Previous.$key }
            $texts += "$($SprintCloseAmountLabels[$way]) $(Format-SprintCloseBytes $value) Byte ($(if (-not $comparable -and $null -ne $prevStart) { 'Vorwert nicht vergleichbar' } else { Get-SprintCloseChangeText $old $value }))"
        }
        $lines.Add("Menge je Paket: $($texts -join ', ')")
        $lines.Add("Annahmen Menge je Paket: Start-Menge + Mittel von $(Get-SprintCloseCountText $briefs.Count 'Brief' 'Briefen') des Sprints ($(Format-SprintCloseBytes $briefMean) Byte) + Skills $($SprintCloseAmountSkills -join ', ') + CLAUDE.md der Ordner und Regeln mit passendem paths:; Prozess = scripts/dev/*.ps1, Fach = packages/finance/db/*.sql und packages/finance/build/*.ps1 zusammen")
    }

    $notes = Get-SprintCloseNoteStats $Main $memory
    $old = if ($Previous) { $Previous.notes }
    $parts = @(
        Get-SprintCloseNoteText 'Repo-.md samt Regeltext' $notes.repo_md $old.repo_md
        Get-SprintCloseNoteText 'Pläne' $notes.plans $old.plans
        Get-SprintCloseNoteText 'Archiv' $notes.archive $old.archive
        $(if ($null -eq $notes.backlog) { 'Backlog nicht vorhanden' } else { "Backlog $(Get-SprintCloseCountText $notes.backlog.lines 'Zeile' 'Zeilen') ($(Get-SprintCloseChangeText $old.backlog.lines $notes.backlog.lines ''))" })
        Get-SprintCloseNoteText 'Gedächtnis' $notes.memory $old.memory)
    $lines.Add("Notizen (Unterschied der Summen gegen den vorigen Sprint): $($parts -join '; ')")
    $json['notes'] = $notes
    return [pscustomobject]@{ Lines = $lines.ToArray(); Json = $json }
}

# -> Code (0 ohne Fund, 1 Fund, 2 unvollstaendig), Lines, Findings (mit Werten), Records (fuers Backlog). Schreibt Messpunkte und numbers.json;
# numbers.txt (Teil der Uebergabe, scripts/lib/sprint_end_archive.ps1) nur mit -Archive: Der Lauf nach jedem Einspielen ist eine Probe
# und zaehlte sonst als Zahlen des Sprint-Endes.
function Invoke-SprintCloseNumbers {
    param([string]$MainRoot, [string]$ProcessFile, [string]$Slug, [scriptblock]$Rest, [datetime]$Now = [datetime]::UtcNow, [switch]$NoFetch, [switch]$Archive, [string]$LogRoot, [string]$AppRoot)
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
    if (-not $LogRoot) { $LogRoot = Join-Path (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude') 'projects' }
    $amount = Get-SprintCloseAmounts $main $info.Name $previous $LogRoot
    $state.Lines.AddRange([string[]]$amount.Lines)
    # Ein Fehler im Protokoll-Format bricht den Lauf laut ab, aber erst nach numbers.json: Der Vergleich des naechsten Sprints braucht es.
    $usageError = $null
    try {
        $usage = Get-SprintCloseUsage $main $info.Name $since $LogRoot $AppRoot
        $state.Lines.AddRange($usage.Lines)
        foreach ($n in $usage.Notes) { $notes.Add($n) }
        $incomplete += $usage.Incomplete
    } catch { $usageError = $_ }

    $archiveDir = Get-SprintCloseArchiveDir $main $info.Name
    [System.IO.Directory]::CreateDirectory($archiveDir) | Out-Null
    $summary = @($state.Lines) + @($state.Findings | ForEach-Object { "FUND: $_" })
    if ($incomplete) { $summary += 'Unvollständig gemessen.' }
    if ($Archive -and -not $usageError) { [System.IO.File]::WriteAllText((Join-Path $archiveDir 'numbers.txt'), (($summary -join "`n") + "`n"), $SprintCloseUtf8) }
    $numbers = [ordered]@{ v = 1; sprint = $info.Name; complete = (-not ($incomplete -or $usageError))
        idle_share_points = $idle; version_errors = $errors; correction_versions = $corrections; github_peak_jobs = $peak }
    foreach ($k in $amount.Json.Keys) { $numbers[$k] = $amount.Json[$k] }
    Write-SprintJson (Join-Path $archiveDir 'numbers.json') $numbers
    if ($usageError) { throw $usageError }

    $review = @(Get-SprintCloseReviewPointLines $main $def $info.Name $Now)
    $lines = @("Sprint-Zahlen $($info.Name): $added neue Messpunkte, $(@($points).Count) in der Reihe.") + @($notes) + $review + @($state.Lines) + @($state.Outliers)
    return [pscustomobject]@{ Code = (Get-SprintCloseExitCode $state.Findings.Count $incomplete); Lines = $lines; Findings = $state.Findings.ToArray(); Records = $state.Records.ToArray() }
}
