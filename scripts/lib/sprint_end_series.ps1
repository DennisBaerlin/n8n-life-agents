#Requires -Version 7.6
# sprint_end_series.ps1 -- Messreihe zum Tempo (.local/tempo/series.jsonl): je eingespieltem Arbeitspaket, je fertigem GitHub-Lauf
# und je gemergter Anfrage auf main eine JSON-Zeile. Nur angehaengt, mit Pruefkette wie im Tagebuch; jeder Aufruf rechnet nach, was
# fehlt. Ein Punkt entsteht erst, wenn er vollstaendig ist: eine angehaengte Luecke bliebe fuer immer.
# Die Reihe enthaelt Zeitpunkte, zu denen der Owner etwas getan hat: Sie bleibt in .local, kommt nie ins Repo, in keine Anfrage und
# in kein CI-Log. GitHub wird nur ohne Anmeldung gelesen.
# Feldnamen lassen sich nicht mehr aendern, sobald Zeilen stehen. Dot-sourcen; Einstieg scripts/dev/sprint_end_numbers.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_common.ps1')
. (Join-Path $PSScriptRoot 'sprint_evidence.ps1')   # Belege, Register, Get-SprintWay
. (Join-Path $PSScriptRoot 'journal.ps1')          # Get-JournalChain, Zeilen "Einspielen" und "Gehakt"
. (Join-Path $PSScriptRoot 'gate_timing.ps1')       # Get-GateRunTiming, Get-GateMedian
. (Join-Path $PSScriptRoot 'ci_wait.ps1')           # Test-CiPartialRun
. (Join-Path $PSScriptRoot 'github_public.ps1')

$SprintCloseWorkflows = 'ci', 'free-gates', 'genericity'
# So viele der 60 Abrufe je Stunde bleiben fuer andere Sessions frei.
$SprintCloseReserve = 10
$SprintCloseChainRx = '^(?<head>\{.*),"chain":"(?<chain>[0-9a-f]{12})"\}\z'

function ConvertTo-SprintCloseStamp([datetime]$Utc) { return $Utc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) }

# -> Broken (erste Zeile, an der die Kette reisst, sonst 0), Points, Last (letzte rohe Zeile).
function Read-SprintCloseSeries([string]$File) {
    $lines = Split-JournalText (Read-SprintCloseText $File)
    $points = [System.Collections.Generic.List[object]]::new()
    $prev = ''
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $m = [regex]::Match($lines[$i], $SprintCloseChainRx)
        if (-not $m.Success -or $m.Groups['chain'].Value -cne (Get-JournalChain $prev ($m.Groups['head'].Value + '}'))) {
            return [pscustomobject]@{ Broken = $i + 1; Points = @(); Last = '' }
        }
        $points.Add(($lines[$i] | ConvertFrom-Json -DateKind String))
        $prev = $lines[$i]
    }
    return [pscustomobject]@{ Broken = 0; Points = $points.ToArray(); Last = $prev }
}

# Haengt die Punkte an, deren Schluessel noch nicht steht; unter der Register-Sperre, damit zwei Aufrufe nichts doppeln.
function Add-SprintClosePoints([string]$Main, [string]$File, [object[]]$Points) {
    if (-not $Points.Count) { return 0 }
    [System.IO.Directory]::CreateDirectory((Split-Path $File -Parent)) | Out-Null
    return (Use-SprintLock $Main {
            $series = Read-SprintCloseSeries $File
            if ($series.Broken) { throw "Messreihe: Kette gebrochen ab Zeile $($series.Broken); nichts angehängt." }
            $have = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($p in $series.Points) { $null = $have.Add("$($p.key)") }
            $prev = $series.Last
            $text = [System.Text.StringBuilder]::new()
            $count = 0
            foreach ($p in $Points) {
                if (-not $have.Add("$($p.key)")) { continue }
                $body = ConvertTo-Json -InputObject $p -Compress -Depth 5
                $line = $body.Substring(0, $body.Length - 1) + ',"chain":"' + (Get-JournalChain $prev $body) + '"}'
                $null = $text.Append($line).Append("`n")
                $prev = $line; $count++
            }
            if ($count) { Add-BacklogBytes $File $SprintCloseUtf8.GetBytes($text.ToString()) }
            return $count
        })
}

# --- GitHub-Laeufe -------------------------------------------------------------------------------------------------

function ConvertTo-SprintCloseRunPoint($Run, [object[]]$Jobs) {
    $done = @($Jobs | Where-Object { "$($_.conclusion)" -ne 'skipped' })
    $t = Get-GateRunTiming -Run $Run -Jobs $done
    $partial = [bool](Test-CiPartialRun $Run)
    $attempt = [int]$Run.run_attempt
    $spans = @(foreach ($j in $done) {
            if ($j.started_at -and $j.completed_at) { , @((Get-GateSeconds $t.Started $j.started_at), (Get-GateSeconds $j.started_at $j.completed_at)) }
        })
    return [ordered]@{
        v = 1; kind = 'run'; key = "$($Run.id).$attempt"; at = (ConvertTo-SprintCloseStamp $t.Started); workflow = $t.Workflow; branch = $t.Branch; attempt = $attempt
        # Voll = vergleichbar: erster Versuch, kein Teil-Lauf, kein uebersprungener Job.
        full = [bool]($attempt -eq 1 -and -not $partial -and $Jobs.Count -and $done.Count -eq $Jobs.Count)
        partial = $partial; red = ("$($Run.conclusion)" -in 'failure', 'timed_out', 'startup_failure')
        wall_seconds = $t.WallSec; queue_seconds = [int]$t.QueueSec; longest_job = $t.LongestJob; longest_seconds = $t.LongestSec; job_spans = $spans
    }
}

# Abgeschlossene Laeufe der drei Ablaeufe mit Ergebnis; abgebrochene und uebersprungene haben keine Dauer, die etwas sagt.
function Select-SprintCloseRuns([object[]]$Runs) {
    return @($Runs | Where-Object {
            $_ -and "$($_.status)" -eq 'completed' -and "$($_.conclusion)" -in 'success', 'failure', 'timed_out', 'startup_failure' -and
            [System.IO.Path]::GetFileNameWithoutExtension("$($_.path)") -cin $SprintCloseWorkflows
        })
}

# Holt die Jobs der Laeufe, die noch keinen Punkt haben: zuerst die des Sprints, dann je Ablauf die neuesten davor. -> Points,
# Missing (Laeufe, die noch fehlen), Problems (nicht lesbar), Remaining (Abrufe in dieser Stunde, -1 = unbekannt).
function Get-SprintCloseRunPoints([datetime]$Since, [object[]]$Have, $Measure, [string]$Slug, [scriptblock]$Rest) {
    $out = [pscustomobject]@{ Points = [System.Collections.Generic.List[object]]::new(); Missing = 0; Problems = [System.Collections.Generic.List[string]]::new(); Remaining = -1 }
    $known = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($p in $Have) { $null = $known.Add("$($p.key)") }
    $stamp = [uri]::EscapeDataString((ConvertTo-SprintCloseStamp $Since))

    $current = Invoke-GitHubPublicAll "actions/runs?created=%3E%3D$stamp" -Slug $Slug -Rest $Rest
    $out.Remaining = $current.Remaining
    if (-not $current.Ok) { $out.Problems.Add("Läufe des Sprints nicht lesbar: $($current.Reason)"); return $out }
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($r in (Select-SprintCloseRuns @($current.Data))) { $candidates.Add($r) }

    $short = @($SprintCloseWorkflows | Where-Object {
            $name = $_
            @($Have | Where-Object { $_.kind -eq 'run' -and $_.workflow -ceq $name -and (ConvertTo-GateUtc $_.at) -lt $Since }).Count -lt $Measure.compare_max
        })
    if ($short.Count) {
        $old = Invoke-GitHubPublic "actions/runs?created=%3C$stamp&per_page=100" -Slug $Slug -Rest $Rest
        $out.Remaining = $old.Remaining
        if (-not $old.Ok) { $out.Problems.Add("Läufe vor dem Sprint nicht lesbar: $($old.Reason)") }
        else {
            $runs = Select-SprintCloseRuns (Get-GitHubPublicItems $old.Data)
            foreach ($name in $short) {
                $mine = @($runs | Where-Object { [System.IO.Path]::GetFileNameWithoutExtension("$($_.path)") -ceq $name -and -not (Test-CiPartialRun $_) })
                foreach ($r in @($mine | Select-Object -First $Measure.compare_max)) { $candidates.Add($r) }
            }
        }
    }

    # Die Liste nennt nur den letzten Versuch: Fruehere (meist der rote, den jemand neu gestartet hat) kommen einzeln dazu.
    $todo = @(foreach ($r in $candidates) {
            for ($n = 1; $n -le [int]$r.run_attempt; $n++) {
                if (-not $known.Contains("$($r.id).$n")) { [pscustomobject]@{ Id = $r.id; Attempt = $n; Run = $(if ($n -eq [int]$r.run_attempt) { $r }) } }
            }
        })
    for ($i = 0; $i -lt $todo.Count; $i++) {
        if ($out.Remaining -ge 0 -and $out.Remaining -le $SprintCloseReserve) { $out.Missing += $todo.Count - $i; break }
        $run = $todo[$i].Run
        $path = "actions/runs/$($todo[$i].Id)"
        if (-not $run) {
            $path = "$path/attempts/$($todo[$i].Attempt)"
            $earlier = Invoke-GitHubPublic $path -Slug $Slug -Rest $Rest
            $out.Remaining = $earlier.Remaining
            if (-not $earlier.Ok) { $out.Missing++; continue }
            # Abgebrochene Versuche haben keine Dauer, die etwas sagt.
            $run = @(Select-SprintCloseRuns @($earlier.Data))[0]
            if (-not $run) { continue }
        }
        $jobs = Invoke-GitHubPublic "$path/jobs?per_page=100" -Slug $Slug -Rest $Rest
        $out.Remaining = $jobs.Remaining
        $list = if ($jobs.Ok) { Get-GitHubPublicItems $jobs.Data } else { $null }
        # Eine halbe Job-Liste ergaebe falsche Zeiten: der Lauf bleibt offen.
        if ($null -eq $list -or [int]$jobs.Data.total_count -gt @($list).Count) { $out.Missing++; continue }
        $out.Points.Add((ConvertTo-SprintCloseRunPoint $run @($list)))
    }
    return $out
}

# Gemergte Anfragen auf main: geoeffnet bis gemergt ist Owner-Zeit ohne Schwelle. Ein Abruf.
function Get-SprintCloseRequestPoints([string]$Slug, [scriptblock]$Rest) {
    $r = Invoke-GitHubPublic 'pulls?state=closed&base=main&sort=updated&direction=desc&per_page=50' -Slug $Slug -Rest $Rest
    if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; Reason = $r.Reason; Points = @() } }
    $points = @(foreach ($pr in @($r.Data)) {
            if ($pr.merged_at) {
                [ordered]@{ v = 1; kind = 'request'; key = "pr-$($pr.number)"; at = (ConvertTo-SprintCloseStamp (ConvertTo-GateUtc $pr.merged_at))
                    owner_wait_seconds = (Get-GateSeconds $pr.created_at $pr.merged_at) }
            }
        })
    return [pscustomobject]@{ Ok = $true; Reason = ''; Points = $points }
}

# --- Arbeitspakete -------------------------------------------------------------------------------------------------


# Wann $Commit in $Ref ankam: der aelteste Commit der ersten Eltern-Linie, der ihn enthaelt (bei einem Merge der Einspiel-Commit).
function Get-SprintCloseMergeTime([string]$Main, [string]$Commit, [string]$Ref) {
    $inside = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($c in (Invoke-SprintGit $Main @('rev-list', '--ancestry-path', "$Commit..$Ref"))) { $null = $inside.Add("$c") }
    $null = $inside.Add($Commit)
    $hit = ''
    foreach ($c in (Invoke-SprintGit $Main @('rev-list', '--first-parent', $Ref))) { if ($inside.Contains("$c")) { $hit = "$c" } }
    if (-not $hit) { return $null }
    return (ConvertTo-GateUtc "$(Invoke-SprintGit $Main @('show', '-s', '--format=%cI', $hit))".Trim())
}

# Eingespielt heisst: der Stand des letzten Code-Belegs steckt in main (zuerst wie zuletzt geholt, dann lokal).
function Get-SprintCloseMergedRef([string]$Main, [string]$Commit) {
    foreach ($ref in 'refs/remotes/origin/main', 'refs/heads/main') {
        if ((Test-SprintCommit $Main $ref) -and (Test-SprintAncestor $Main $Commit $ref)) { return $ref }
    }
    return ''
}

# Dateien der eigenen Commits eines Pakets. Was die Session aus main hereingemergt hat, liegt nicht auf der ersten
# Eltern-Linie und zaehlt nicht. -> Objekte mit Path und Status wie Get-SprintChanged.
function Get-SprintCloseOwnFiles([string]$Main, [string]$Start, [string]$Head) {
    $seen = [ordered]@{}
    foreach ($line in (Invoke-SprintGit $Main @('log', '--first-parent', '--no-merges', '--no-renames', '--format=', '--name-status', "$Start..$Head"))) {
        if ("$line" -cnotmatch "^([A-Z])`t(.+)$") { continue }
        if ($Matches[1] -ceq 'A' -or -not $seen.Contains($Matches[2])) { $seen[$Matches[2]] = $Matches[1] }
    }
    foreach ($path in $seen.Keys) { [pscustomobject]@{ Path = $path; Status = $seen[$path] } }
}

# Zeit zwischen abgelegtem Plan und dem Ja des Owners zur letzten freigegebenen Fassung; $null ohne beides. Der Punkt der Messreihe
# nutzt diese Form. -All: Summe ueber alle Freigaben (0 ohne). -Pending <Fingerabdruck> -Until <Zeit>: dazu die Zeit von der Ablage
# dieser Fassung bis -Until, solange ihr Ja fehlt (der Aufrufer entscheidet, ob sie eines braucht).
function Get-SprintCloseOwnerWait([string]$Dir, [switch]$All, [string]$Pending, $Until) {
    $approvals = @(if ([System.IO.Directory]::Exists($Dir)) { foreach ($f in [System.IO.Directory]::GetFiles($Dir, 'freigabe-*.json')) { Read-SprintJson $f } })
    $span = {
        param($Sha, $To)
        $plan = Join-Path $Dir "plan-fassung-$("$Sha".Substring(0, [math]::Min(12, "$Sha".Length))).md"
        if ("$Sha".Length -lt 12 -or -not [System.IO.File]::Exists($plan)) { return $null }
        $sec = [int]((ConvertTo-GateUtc $To) - [System.IO.File]::GetLastWriteTimeUtc($plan)).TotalSeconds
        if ($sec -ge 0) { return $sec }
        return $null
    }
    if (-not $All) {
        foreach ($a in @($approvals | Sort-Object { "$($_.geschrieben)" } -Descending)) {
            $sec = & $span $a.plan_sha256 $a.geschrieben
            if ($null -ne $sec) { return $sec }
        }
        return $null
    }
    $sum = 0
    foreach ($a in $approvals) { $sec = & $span $a.plan_sha256 $a.geschrieben; if ($null -ne $sec) { $sum += $sec } }
    $p12 = if ("$Pending".Length -ge 12) { "$Pending".Substring(0, 12) } else { '' }
    if ($p12 -and $null -ne $Until -and -not @($approvals | Where-Object { "$($_.plan_sha256)".StartsWith($p12, [StringComparison]::Ordinal) }).Count) {
        $sec = & $span $Pending $Until
        if ($null -ne $sec) { $sum += $sec }
    }
    return $sum
}

# Ein Punkt je eingespieltem Paket aller Register, das noch keinen hat. -> Points, Incomplete (was fehlt, als Text).
function Get-SprintClosePackagePoints([string]$Main, $Def, [object[]]$Have) {
    $out = [pscustomobject]@{ Points = [System.Collections.Generic.List[object]]::new(); Incomplete = [System.Collections.Generic.List[string]]::new() }
    $dir = Get-SprintDir $Main
    if (-not [System.IO.Directory]::Exists($dir)) { return $out }
    $known = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($p in $Have) { $null = $known.Add("$($p.key)") }
    $diary = @(Get-SprintCloseDiary $Main | Where-Object { $_.Art -ceq 'Einspielen' })
    foreach ($file in @([System.IO.Directory]::GetFiles($dir, 's*.json') | Where-Object { [System.IO.Path]::GetFileName($_) -cmatch '^s[0-9]{1,3}\.json\z' } | Sort-Object)) {
        $sprint = [System.IO.Path]::GetFileNameWithoutExtension($file)
        foreach ($pk in @((Read-SprintRegister $Main $sprint).pakete | Where-Object { $_ })) {
            $label = "$sprint-$($pk.paket)"
            if ($known.Contains($label) -or -not $pk.start.commit) { continue }
            $evidence = Join-Path $dir "belege\$sprint\$($pk.paket)"
            $names = @(if ([System.IO.Directory]::Exists($evidence)) { [System.IO.Directory]::GetFiles($evidence, '*.json') | ForEach-Object { [System.IO.Path]::GetFileName($_) } })
            $names = @($names | Where-Object { $_ -cmatch $JournalEvidenceRx -and -not $_.StartsWith('freigabe-', [StringComparison]::Ordinal) })
            $code = @($names | Where-Object { $_ -cmatch '^code-[0-9a-f]{40}\.json\z' } | ForEach-Object { Read-SprintJson (Join-Path $evidence $_) } | Sort-Object { "$($_.geschrieben)" })
            if (-not $code.Count) { if ($pk.state -eq 'fertig') { $out.Incomplete.Add("$label`: ohne Code-Beleg") }; continue }
            $first = "$($code[0].bis)"; $last = "$($code[-1].bis)"; $start = "$($pk.start.commit)"
            if (@($start, $first, $last | Where-Object { -not (Test-SprintCommit $Main $_) }).Count) { $out.Incomplete.Add("$label`: Start oder Stand eines Belegs ist nicht mehr da"); continue }
            $ref = Get-SprintCloseMergedRef $Main $last
            if (-not $ref) { continue }
            if ($last -ceq $start) { $out.Incomplete.Add("$label`: ohne eigene Commits"); continue }
            # Vor "fertig" kann die Session weiterarbeiten: Ein angehaengter Punkt fror dann halbe Zahlen ein.
            if ($pk.state -ne 'fertig') { $out.Incomplete.Add("$label`: eingespielt, aber nicht fertig gemeldet"); continue }
            $missing = @('bereit_at', 'belegt_at', 'laeuft_at' | Where-Object { -not $pk.$_ })
            if ($missing.Count) { $out.Incomplete.Add("$label`: ohne $($missing -join ', ')"); continue }

            $line = @($diary | Where-Object { $_.Bezug -ceq $label -or $_.Bezug.StartsWith("$label ", [StringComparison]::Ordinal) })[0]
            $merged = if ($line) { $line.At } else { Get-SprintCloseMergeTime $Main $last $ref }
            $running = ConvertTo-GateUtc $pk.laeuft_at
            $wait = Get-GateSeconds $pk.bereit_at $pk.belegt_at
            if (-not $merged -or $merged -lt $running -or $wait -lt 0) { $out.Incomplete.Add("$label`: Zeiten widersprechen sich"); continue }
            $way = Get-SprintWay $Def (Get-SprintCloseOwnFiles $Main $start $last)
            $out.Points.Add([ordered]@{
                    v = 1; kind = 'package'; key = $label; at = (ConvertTo-SprintCloseStamp $merged); sprint = $sprint; package = "$($pk.paket)"; role = "$($pk.role)"; model = "$($pk.model)"
                    way = $(if ($way.Risky) { 'risky' } elseif ($way.Normal) { 'normal' } else { 'small' })
                    areas = @($way.Kinds | ForEach-Object { $_.Name })
                    package_seconds = [int]($merged - $running).TotalSeconds; slot_wait_seconds = $wait; check_rounds = $names.Count
                    fix_commits = [int]"$(Invoke-SprintGit $Main @('rev-list', '--count', '--no-merges', '--first-parent', "$first..$last"))".Trim()
                    owner_wait_seconds = (Get-SprintCloseOwnerWait $evidence)
                    merged_at_source = $(if ($line) { 'diary' } else { 'commit' })
                })
        }
    }
    return $out
}
