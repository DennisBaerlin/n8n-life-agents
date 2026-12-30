#Requires -Version 7.6
# release_overview.ps1 -- Urteile des Jobs overview in .github/workflows/version.yml, getrennt von git und Netz, damit
# scripts/dev/release_overview_test.ps1 sie an erfundenen Laeufen prueft. Aufruf: scripts/release_overview.ps1. Dot-sourcen.
# Die Meldungen liest der Owner auf der Lauf-Seite: Deutsch mit Umlauten, die Zusammenfassung nimmt er per Text-Vorschau ab.
. (Join-Path $PSScriptRoot 'ci_wait.ps1')
. (Join-Path $PSScriptRoot 'release_tag.ps1')

# Get-VersionInputProblems <version> <prerelease 'true'|'false'> -> Liste (leer = Eingabe gilt). Format allein aus release_tag.ps1;
# die Eingabe "Vorab" muss zur Form der Marke passen, damit ein Versehen nicht als stabile Version erscheint (oder umgekehrt).
function Get-VersionInputProblems([string]$Version, [string]$Prerelease) {
    $p = @()
    try { $kind = Get-ReleaseTagKind $Version } catch { return @("Die Versionsnummer '$Version' hat nicht die Form vX.Y.Z oder vX.Y.Z-rc.N.") }
    if ($Prerelease -notin @('true', 'false')) { return @("Die Eingabe prerelease ist '$Prerelease', erlaubt sind nur true und false.") }
    if ($Prerelease -eq 'true' -and $kind -ne 'prerelease') { $p += "Vorab-Version verlangt, aber $Version hat keinen Suffix (z. B. $Version-rc.1)." }
    if ($Prerelease -eq 'false' -and $kind -ne 'stable') { $p += "Stabile Version verlangt, aber $Version hat einen Suffix (Vorab-Form)." }
    return $p
}

# Get-ReleaseStateProblems -> Liste (leer = Stand gilt): $Head ist der Kopf von main auf GitHub (leer = nicht lesbar), $TagExists die
# Marke gibt es schon, $NotesExist docs/releases/<version>.md liegt im Stand.
function Get-ReleaseStateProblems([string]$Version, [string]$Sha, [string]$Head, [bool]$TagExists, [bool]$NotesExist) {
    $p = @()
    if ($TagExists) { $p += "Die Version $Version gibt es schon. Eine Version wird nie überschrieben, sie braucht eine neue Nummer." }
    if (-not $Head) { $p += 'Der neueste Stand auf main war bei GitHub nicht abrufbar.' }
    elseif ($Head -ne $Sha) { $p += 'Inzwischen gibt es einen neueren Stand auf main; der Lauf muss dort neu starten.' }
    if (-not $NotesExist) { $p += "Der Beschreibungstext der Version fehlt noch; er muss zuerst in den Hauptstand (main) übernommen werden (Datei docs/releases/$Version.md)." }
    return $p
}

# Wort fuer ein Urteil aus Get-ReleaseVerdicts und Klartext-Name je Pruefung, so wie sie in Tabelle und Liste stehen.
function Get-ReleaseVerdictWord([string]$Verdict) {
    switch ($Verdict) {
        'green' { 'grün' } 'red' { 'rot' } 'pending' { 'läuft noch' }
        'skipped' { 'nur Teil-Lauf, zählt nicht' } default { 'noch nicht gestartet (startet Claude)' }
    }
}
$script:ReleaseCheckLabel = @{ 'ci' = 'Grundprüfungen'; 'free-gates' = 'Tests im Testsystem'; 'genericity' = 'Frische Installation' }

# Get-ReleaseRunRows -Runs -Sha -Tree -FetchJobs -> @{ Rows; Problems }. Je Workflow der festen Liste eine Zeile mit dem Urteil aus
# Get-ReleaseVerdicts (ci_wait.ps1, dieselbe Rechnung wie release_ready.ps1) und dem Lauf, der es traegt. Jedes Urteil ausser green ist
# ein Problem, auch ein fehlender voller Lauf (Claude startet ihn mit scripts/dev/workflow_run.ps1).
function Get-ReleaseRunRows([object[]]$Runs, [string]$Sha, [string]$Tree, [scriptblock]$FetchJobs) {
    $rows = @(); $problems = @()
    $verdicts = Get-ReleaseVerdicts $Runs $Sha $Tree $FetchJobs
    foreach ($wf in $verdicts.Keys) {
        $v = $verdicts[$wf]
        $word = Get-ReleaseVerdictWord "$($v.verdict)"
        $rows += [pscustomobject]@{ Workflow = $wf; Verdict = "$($v.verdict)"; Word = $word; Run = $v.run }
        if ("$($v.verdict)" -ne 'green') { $problems += "Prüfung ${wf}: $word" }
    }
    return [pscustomobject]@{ Rows = $rows; Problems = $problems }
}

# Bezahlte Suiten: dieselben Namen wie im Treffer von .claude/hooks/enforce_owner_window.ps1 (der Test gleicht beide ab).
$script:PaidSuites = [ordered]@{
    'n8n_test'          = 'Antworten je Fachgebiet'
    'orch_test'         = 'Weiterleiten ans richtige Fachgebiet'
    'e2e_test'          = 'Speichern von Anfang bis Ende'
    'judge_eval'        = 'KI-Bewertung der Antworten'
    'conversation_test' = 'Durchgespielte Gespräche'
    'multiturn_test'    = 'Rückfragen über mehrere Nachrichten'
    'llm_pause_probe'   = 'Probe der KI-Pause'
}
# Suiten ohne Skript. orch_test bleibt oben stehen, weil alte Listen und Belege ihre Läufe noch tragen; ihre Zeile erscheint nur mit
# Eintrag, sonst stünde dort für immer "nicht gelaufen".
$script:PaidSuitesRetired = @('orch_test', 'monitor_probe')
# Ein zu Ende gelaufener Lauf schreibt keine Zeile in die Kosten-Liste: "nicht gelaufen" waere eine Behauptung ohne Grundlage.
$script:PaidSuitesUnrecorded = @('llm_pause_probe')

# ConvertFrom-Json macht ISO-Zeiten zu DateTime, ein von Hand geschriebener Wert bleibt Text (.claude/rules/powershell.md).
function ConvertTo-PaidRunUtc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [DateTimeOffset]::Parse("$Value", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
}

# Nur der Tag, in der Zone des aufzeichnenden Rechners: Datei und Seite sind oeffentlich, eine Uhrzeit zeigte, wann am Rechner
# gearbeitet wird. Dieses Format laesst ConvertFrom-Json als Text stehen.
function Format-PaidRunDay([datetime]$Utc, [TimeZoneInfo]$Zone) {
    return [TimeZoneInfo]::ConvertTimeFromUtc($Utc, $Zone).ToString('dd.MM.yyyy', [cultureinfo]::InvariantCulture)
}

# New-PaidRunRecord <Zeilen aus .local/llm_cost_log.jsonl> <jetzt> [Zone] -> @{ recorded; runs: Suite -> @{ at; note; aborted } }, je
# Suite der juengste Eintrag. "t" ist Ende oder Abbruch eines Laufs, ein Lauf ohne KI-Anfrage schreibt keine Zeile. Nur Zeit, Name und
# Vermerk wandern in den Datensatz (er wird oeffentlich), keine Kosten.
function New-PaidRunRecord([string[]]$Lines, [datetime]$Now, [TimeZoneInfo]$Zone = [TimeZoneInfo]::Local) {
    $latest = @{}
    foreach ($line in $Lines) {
        try {
            $e = $line | ConvertFrom-Json
            $m = [regex]::Match("$($e.label)", '^(?<suite>[a-z0-9_]+)(?<mode>-real|-mock)?(?<rest>| .*)$')
            $suite = $m.Groups['suite'].Value
            if (-not $m.Success -or -not $script:PaidSuites.Contains($suite) -or $m.Groups['mode'].Value -eq '-mock') { continue }
            $at = ConvertTo-PaidRunUtc $e.t
        } catch { continue }
        if ($latest.ContainsKey($suite) -and $latest[$suite].At -ge $at) { continue }
        $rest = $m.Groups['rest'].Value
        $note = ($rest -replace '\(abgebrochen\)', '').Trim()
        if ($note -eq '-Calibrate') { $note = 'nur der Bewerter selbst geprüft' } elseif ($note -notmatch '^[\w ]{0,40}$') { $note = '' }
        $latest[$suite] = @{ At = $at; Note = $note; Aborted = $rest.Contains('(abgebrochen)') }
    }
    $runs = [ordered]@{}
    foreach ($s in $script:PaidSuites.Keys) {
        if ($latest.ContainsKey($s)) { $runs[$s] = [ordered]@{ at = (Format-PaidRunDay $latest[$s].At $Zone); note = $latest[$s].Note; aborted = $latest[$s].Aborted } }
    }
    return [ordered]@{ recorded = (Format-PaidRunDay $Now.ToUniversalTime() $Zone); runs = $runs }
}

# Merge-PaidRunRecord <neu> <vorhanden> -> neu, je Suite mit dem spaeteren Tag: Die Liste eines entfernten Arbeitsordners ist weg,
# ein erneutes Aufzeichnen darf seinen Lauf nicht aus der Datei streichen. Bei gleichem Tag kennt die Datei keine Reihenfolge,
# dann gilt der vollstaendigere Lauf.
function Merge-PaidRunRecord($New, $Old) {
    $day = { param($run) [datetime]::ParseExact($run.at, 'dd.MM.yyyy', [cultureinfo]::InvariantCulture) }
    $rank = { param($run) 2 * [int](-not $run.aborted) + [int](-not $run.note) }
    $runs = [ordered]@{}
    foreach ($s in $script:PaidSuites.Keys) {
        $n = $New.runs[$s]; $o = $Old.runs[$s]
        $keep = $o -and (-not $n -or (& $day $o) -gt (& $day $n) -or ((& $day $o) -eq (& $day $n) -and (& $rank $o) -gt (& $rank $n)))
        # Nur die drei bekannten Felder wandern weiter in die oeffentliche Datei.
        if ($keep) { $runs[$s] = [ordered]@{ at = $o.at; note = $o.note; aborted = $o.aborted } } elseif ($n) { $runs[$s] = $n }
    }
    return [ordered]@{ recorded = $New.recorded; runs = $runs }
}

# Read-PaidRunRecord <docs/releases/<version>.paid.json> -> @{ State = 'ok'|'missing'|'unreadable'; Record }.
function Read-PaidRunRecord([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ State = 'missing'; Record = $null } }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false))
        # Auch ein von Hand ergaenztes Feld bringt keine Uhrzeit auf die Seite.
        if ($raw -match '\d:\d\d') { throw 'Uhrzeit' }
        $r = $raw | ConvertFrom-Json -AsHashtable
        if ($r.runs -isnot [System.Collections.IDictionary]) { throw 'runs fehlt' }
        foreach ($day in @($r.recorded) + @($r.runs.Values | ForEach-Object { $_.at })) {
            $null = [datetime]::ParseExact("$day", 'dd.MM.yyyy', [cultureinfo]::InvariantCulture)
        }
    } catch { return @{ State = 'unreadable'; Record = $null } }
    return @{ State = 'ok'; Record = $r }
}

# Format-PaidRunSection -> Abschnitt der Zusammenfassung zu den bezahlten Tests. Er sperrt nichts: Die Angabe kommt vom
# Rechner, auf dem Claude arbeitet; bei Luecke entscheidet der Owner.
function Format-PaidRunSection($Read, [string]$Version) {
    if ($Read.State -ne 'ok') {
        $why = if ($Read.State -eq 'missing') { 'fehlt die Angabe' } else { 'ist die Angabe nicht lesbar' }
        return "**Bezahlte Tests:** Diesmal $why, wann die Tests mit echter KI zuletzt liefen. An der Freigabe ändert das nichts; " +
            'willst du die Angabe vorher sehen, bitte Claude, sie nachzutragen.'
    }
    $out = @('**Bezahlte Tests:** Die Tabelle zeigt, wann jeder Test mit echter KI zuletzt lief, nicht, ob er bestanden hat. Sie hält die Freigabe nicht auf.', '',
        "Das ist eine Angabe vom Rechner, kein Nachweis von GitHub: Die Tage hat der Rechner notiert, auf dem die Tests liefen (Stand dieser Liste: $($Read.Record.recorded)). " +
        'Jedes Datum nennt den Tag, an dem ein Lauf endete oder abbrach, auch wenn er nur einzelne Fälle umfasst hat. ' +
        'Auch ohne Aufzeichnung kann ein Test gelaufen sein: Manche abgebrochenen Läufe und Läufe aus gelöschten Arbeitsordnern fehlen.', '',
        '| Test | Letzter Lauf (Datum) |', '|---|---|')
    foreach ($s in $script:PaidSuites.Keys) {
        $run = $Read.Record.runs[$s]
        if (-not $run -and $s -in $script:PaidSuitesRetired) { continue }
        $cell = if ($s -in $script:PaidSuitesUnrecorded) { 'wird nicht aufgezeichnet' }
        elseif (-not $run) { 'nicht gelaufen (keine Aufzeichnung)' }
        else {
            # Eine Fall-Datei heisst, es lief nur dieser Teil der Suite.
            $note = "$($run.note)" -replace '[^\w ]', ''
            if ($note -match '^(?<area>\w+?)_cases(_(?<more>\w+))?$') { $note = "nur Teil: $($Matches.area) $($Matches.more)".TrimEnd() }
            @($run.at, $note, $(if ($run.aborted) { 'abgebrochen' }) | Where-Object { $_ }) -join ', '
        }
        $out += "| $($script:PaidSuites[$s]) ($s) | $cell |"
    }
    return ($out -join "`n")
}

# Format-ReleaseOverview -> Markdown fuer die Zusammenfassung der Lauf-Seite (das sieht der Owner vor "Approve and deploy"). Der erste
# Satz sagt, ob er freigeben kann und was der Klick ausloest; mit Problemen laeuft der Job freigabe nicht (needs), es gibt nichts zu
# klicken. Probleme der Pruef-Laeufe stehen nur in der Tabelle, die Liste nennt die uebrigen. $Paid: Abschnitt zu den bezahlten Tests.
function Format-ReleaseOverview([string]$Version, [string]$Sha, [object[]]$Rows, [string[]]$Problems, [string]$Paid) {
    $short = $Sha.Substring(0, [Math]::Min(12, $Sha.Length))
    $pre = try { (Get-ReleaseTagKind $Version) -eq 'prerelease' } catch { $false }
    $runProblems = @($Rows | Where-Object { $_.Verdict -ne 'green' } | ForEach-Object { "Prüfung $($_.Workflow): $($_.Word)" })
    $other = @($Problems | Where-Object { $_ -notin $runProblems })
    if ($Problems.Count) {
        $out = @("**Version $Version kann noch nicht freigegeben werden:** Es gibt diesmal nichts zu klicken, Claude meldet sich, sobald die Punkte unten erledigt sind, und startet den Lauf neu.",
            '', '**Was fehlt:**', '') + @($other | ForEach-Object { "- $_" })
        if ($runProblems.Count) {
            $byWord = @($Rows | Where-Object { $_.Verdict -ne 'green' } | Group-Object Word | ForEach-Object { "$($_.Count) $($_.Name)" })
            $out += "- Prüfungen: $($byWord -join ', '); Einzelheiten in der Tabelle unten."
        }
    } else {
        # Einfache Quotes: „ und “ beenden in PowerShell einen Text in doppelten Quotes (.claude/rules/powershell.md).
        $out = @("**Version $Version kann freigegeben werden:** " + 'Dein Klick oben auf „Review deployments“ und dann „Approve and deploy“ baut, unterschreibt und veröffentlicht die Version in einem Zug.')
        if ($pre) { $out += @('', 'Es ist eine Vorab-Version: Sie wird nicht als neueste Version angeboten, Installationen holen sie nicht von selbst.') }
    }
    $out += @('', "Die Tabelle zeigt, ob jede Prüfung für den Stand $short einmal ganz durchgelaufen ist.", '')
    if ($Rows.Count) {
        $out += @('| Prüfung | Ergebnis | Lauf | Zeit (UTC, Weltzeit) |', '|---|---|---|---|')
        foreach ($r in $Rows) {
            $run = if ($r.Run) { "[Lauf #$([long]$r.Run.run_number)]($($r.Run.html_url))" } else { 'noch keiner' }
            # Invoke-RestMethod macht ISO-Zeiten zu DateTime (.claude/rules/powershell.md), erfundene Laeufe im Test bringen Text.
            $u = if ($r.Run) { $r.Run.updated_at } else { $null }
            $at = if ($u -is [datetime]) { $u.ToUniversalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } elseif ($u) { "$u" } else { '-' }
            $label = if ($script:ReleaseCheckLabel.ContainsKey($r.Workflow)) { "$($script:ReleaseCheckLabel[$r.Workflow]) ($($r.Workflow))" } else { $r.Workflow }
            $out += "| $label | $($r.Word) | $run | $at |"
        }
    } else { $out += '(Die Läufe wurden nicht abgefragt, weil schon die Eingabe nicht passt.)' }
    $out += @('', $Paid)
    return ($out -join "`n")
}
