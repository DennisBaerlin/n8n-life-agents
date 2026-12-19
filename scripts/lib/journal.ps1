#Requires -Version 7.6
# journal.ps1 -- das Tagebuch des Sprints: eine Zeile je Ereignis, nur angehaengt. Hier steht die Form; dazu Ort, Anhaengen,
# Pruefung und die Zeile zu einem Beleg. Dot-sourcen (bringt scripts/lib/sprint_evidence.ps1 mit). Bedienung:
# scripts/dev/journal_add.ps1, journal_check.ps1; Belege und Freigaben tragen scripts/dev/sprint_evidence.ps1 und
# sprint_approval.ps1 ein. Test: scripts/dev/journal_test.ps1, scripts/dev/sprint_evidence_test.ps1.
#
# Ort: <Haupt-Checkout>\.claude\sprint\tagebuch.md (gitignored ueber .claude/*). Es beginnt je Sprint neu: Das Sprint-Ende verschiebt es
# nach .local/sprint-archive/<sprint>/tagebuch.md (scripts/lib/sprint_end_archive.ps1); Leser, die ueber die Grenze brauchen, was dort steht
# (Zeilen der Belege, Einspielen), lesen die archivierten Dateien mit (Get-JournalArchived).
# Zeile:
#   - <yyyy-MM-dd HH:mm:sszzz> | <Art> | <Bezug> | <Text> | <Kette>
#   Zeit   Get-Date, Ortszeit mit Abstand zur Weltzeit (eindeutig auch bei der Zeitumstellung).
#   Art    Einspielen, Hochladen, Beleg, Freigabe, Extension (nur fuer die Technik); Gehakt, Owner-Wort (Hand). Eine
#          Owner-Wort-Zeile ist keine Freigabe. Red und Green schreibt nichts mehr; alte Zeilen dieser Arten bleiben lesbar.
#          Einspielen schreibt scripts/dev/sprint_merge.ps1: Bezug s<n>-<paket> <kopf12> = Anfrage nach main vorbereitet oder (ab
#          collect.from_sprint) in den Sammel-Zweig eingespielt; Bezug <sammel-zweig> <kopf12> = Sammel-Zweig neu aufgebaut oder
#          seine Anfrage nach main vorbereitet (scripts/lib/sprint_collect.ps1); Bezug main <kopf12> schreibt scripts/dev/pr_merge.ps1
#          (Anfrage nach main eingespielt). Extension scripts/dev/sprint_brief.ps1
#          -Extend (Bezug s<n>-<paket>, Text: Kennung der Leitung und die neuen Dateien). Deferred schreibt
#          scripts/dev/sprint_evidence.ps1 -Defer (Bezug s<n>-<paket> <stand12> finding=<nr> beleg=<sha12 der deferred-Datei>, Text:
#          Orte und Grund); journal_check und -Nachtragen behandeln die deferred-Dateien wie Belege.
#   Bezug  ohne |, "-" ohne Bezug. Beleg und Freigabe: s<n>-<paket> <Stand, 12 Zeichen> beleg=<sha256 der Beleg-Datei, 12>.
#   Text   eine Zeile, | erlaubt.
#   Kette  sha256 ueber "rohe Zeile davor" + LF + "eigene Zeile ohne Kette", 12 Zeichen. Eine geaenderte, geloeschte oder
#          eingeschobene Zeile bricht sie an ihrer Stelle. Grenze: am Ende abgeschnittene Zeilen sieht die Kette nicht (bei Belegen
#          und Freigaben faengt es der Abgleich mit den Dateien). Schutz vor Vergessen, nicht vor Absicht.

. (Join-Path $PSScriptRoot 'sprint_evidence.ps1')
. (Join-Path $PSScriptRoot 'backlog.ps1')

$JournalTechArts = 'Einspielen', 'Hochladen', 'Beleg', 'Freigabe', 'Extension', 'Red', 'Green', 'Deferred'
$JournalHandArts = 'Gehakt', 'Owner-Wort'
$JournalLineRx = '^(?<body>- \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2} \| (?<art>' + (@($JournalTechArts + $JournalHandArts) -join '|') +
    ') \| (?<bezug>[^|]+) \| .+) \| (?<kette>[0-9a-f]{12})\z'
# Dieselbe Form mit beliebiger Art: Get-SprintCloseDiary zeigt eine unbekannte Art an, statt die Zeile zu verschlucken.
$JournalAnyArtRx = $JournalLineRx -replace '\(\?<art>[^)]*\)', '(?<art>[^|]+?)'
# Steuerzeichen und Unicode-Trenner machten aus einer Zeile zwei; der Tab trennt keine und bleibt im Wortlaut.
$JournalControlRx = '[\p{Cc}\p{Zl}\p{Zp}-[\t]]'
# Namen, die die Schreiber der Belege vergeben; eine Kopie oder Notiz daneben ist kein Beleg.
$JournalEvidenceRx = '^([a-z0-9_-]+-[0-9a-f]{40}|plan-[0-9a-f]{12}-[0-9]+|freigabe-[0-9a-f]{12})\.json\z'
$JournalLockWaitMs = 30000

function Get-JournalPath([string]$Main) { return (Join-Path $Main '.claude\sprint\tagebuch.md') }

function Get-JournalChain([string]$Prev, [string]$Body) { return (Get-SprintSha256Text "$Prev`n$Body").Substring(0, 12) }

# Rohe Zeilen ohne Zeilenende (LF oder CRLF); das Ende der letzten Zeile oeffnet keine leere.
function Split-JournalText([string]$Text) {
    if (-not $Text) { return , @() }
    $parts = $Text.Split([char]10)
    $n = $parts.Count
    if ($Text.EndsWith("`n", [System.StringComparison]::Ordinal)) { $n-- }
    return , @(for ($i = 0; $i -lt $n; $i++) { $parts[$i].TrimEnd("`r") })
}

# Zeilen des Tagebuchs als Objekte (At in UTC), in Datei-Reihenfolge. Die Kette prueft scripts/dev/journal_check.ps1, hier wird nur
# gelesen. Eine Zeile in Tagebuch-Form mit unbekannter Art kommt mit Known = $false und einer Warnung (Zeilennummer und Art), damit
# eine neue Art nicht still verloren geht; Leser, die nach Art filtern, sehen sie nicht als bekannte Art.
function Get-SprintCloseDiary([string]$Main, [string]$File) {
    $file = if ($File) { $File } else { Get-JournalPath $Main }
    $n = 0
    foreach ($line in (Split-JournalText $(if ([System.IO.File]::Exists($file)) { Read-SprintText $file }))) {
        $n++
        $m = [regex]::Match($line, $JournalLineRx)
        $known = $m.Success
        if (-not $known) { $m = [regex]::Match($line, $JournalAnyArtRx) }
        if (-not $m.Success) { continue }
        $at = [System.DateTimeOffset]::MinValue
        if (-not [System.DateTimeOffset]::TryParseExact($m.Groups['body'].Value.Substring(2, 25), 'yyyy-MM-dd HH:mm:sszzz', [cultureinfo]::InvariantCulture, 'None', [ref]$at)) { continue }
        if (-not $known) { Write-Warning "Tagebuch ${file}:${n}: unbekannte Art '$($m.Groups['art'].Value)'" }
        [pscustomobject]@{ At = $at.UtcDateTime; Art = $m.Groups['art'].Value; Bezug = $m.Groups['bezug'].Value.Trim(); Known = $known }
    }
}

# Das Tagebuch beginnt je Sprint neu (scripts/lib/sprint_end_archive.ps1): die bisherigen liegen im Archiv des Sprints als
# tagebuch.md, tagebuch~2.md, ... Ohne $Sprint die aller Sprints. Nur Dateien dieser Namen, nur eine Ebene tief.
function Get-JournalArchived([string]$Main, [string]$Sprint) {
    $root = Join-Path $Main '.local\sprint-archive'
    if (-not [System.IO.Directory]::Exists($root)) { return @() }
    $dirs = if ($Sprint) { @(Join-Path $root $Sprint) } else { @([System.IO.Directory]::GetDirectories($root)) }
    $found = foreach ($d in $dirs) {
        if (-not [System.IO.Directory]::Exists($d)) { continue }
        foreach ($f in [System.IO.Directory]::GetFiles($d, 'tagebuch*.md')) { if ([System.IO.Path]::GetFileName($f) -cmatch '^tagebuch(~[0-9]+)?\.md\z') { $f } }
    }
    $list = [string[]]@($found)
    [System.Array]::Sort($list, [System.StringComparer]::Ordinal)
    return $list
}

# Haengt genau eine Zeile an und schreibt nie den Bestand neu. Vorzeile lesen und anhaengen geschehen unter derselben Sperre,
# daran haengt die Kette. Ein kaputter Bestand haelt das Schreiben nicht auf: Die Zeile knuepft an die rohe letzte Zeile an.
# -NurEinmal schreibt nichts, wenn Art und Bezug schon stehen, auch im archivierten Tagebuch: Nachtragen neben einem laufenden Beleg
# verdoppelte sonst.
function Add-JournalLine([string]$Main, [string]$Art, [string]$Bezug, [string]$Text, [switch]$NurEinmal) {
    if ($Art -cnotin @($JournalTechArts + $JournalHandArts)) { throw "Art '$Art' unbekannt; erlaubt: $(@($JournalTechArts + $JournalHandArts) -join ', ')." }
    if (-not "$Bezug".Trim() -or $Bezug.Contains('|') -or $Bezug -match $JournalControlRx) { throw 'Bezug ungültig: eine Zeile ohne |, ohne Bezug "-".' }
    if (-not "$Text".Trim() -or $Text -match $JournalControlRx) { throw 'Text leer oder mit Zeilenumbruch oder Steuerzeichen.' }
    $file = Get-JournalPath $Main
    $dir = Split-Path $file -Parent
    if (-not [System.IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $mutex = [System.Threading.Mutex]::new($false, (Get-SprintLockName $file))
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne($JournalLockWaitMs) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "Tagebuch seit $($JournalLockWaitMs / 1000) s von einer anderen Session belegt." }
        $old = if ([System.IO.File]::Exists($file)) { Read-BacklogText $file } else { '' }
        $lines = Split-JournalText $old
        # Felder vergleichen: Ein Hand-Eintrag darf eine Beleg-Zeile im Text zitieren.
        if ($NurEinmal) {
            $same = { param($rows) @($rows | Where-Object { $_ -cmatch $JournalLineRx -and $Matches.art -ceq $Art -and $Matches.bezug -ceq $Bezug }).Count }
            if (& $same $lines) { return }
            # Nach dem Neubeginn je Sprint steht die Zeile im archivierten Tagebuch des Sprints, den der Bezug nennt (ohne Sprint: aller).
            $sprint = if ($Bezug -cmatch '^(?<s>s[0-9]{1,3})-') { $Matches.s }
            foreach ($f in @(Get-JournalArchived $Main $sprint)) { if (& $same (Split-JournalText (Read-SprintText $f))) { return } }
        }
        $prev = if ($lines.Count) { $lines[-1] } else { '' }
        $when = (Get-Date).ToString('yyyy-MM-dd HH:mm:sszzz', [System.Globalization.CultureInfo]::InvariantCulture)
        $body = "- $when | $Art | $Bezug | $Text"
        $line = "$body | $(Get-JournalChain $prev $body)"
        if ($line -cnotmatch $JournalLineRx) { throw 'Zeile hätte nicht die Form des Tagebuchs; nichts geschrieben.' }
        $lead = if ($old -and -not $old.EndsWith("`n", [System.StringComparison]::Ordinal)) { "`n" } else { '' }
        Add-BacklogBytes $file $SprintUtf8.GetBytes("$lead$line`n")
        return $line
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# Art, Bezug und Text zu einem Beleg oder einer Freigabe, ohne zu schreiben. $Obj = Inhalt der Datei, $Sha = Fingerabdruck ihrer
# Bytes; ohne $Sha der Text, den Write-SprintJson aus dem Objekt schreibt. Eine Freigabe hat kein Feld check.
function Get-JournalEntry {
    param($Obj, [string]$Sprint, [string]$Paket, [string]$Sha, [string]$Vorsatz)
    if (-not $Sprint) { $Sprint = $Obj.sprint; $Paket = $Obj.paket }
    if (-not $Sha) { $Sha = Get-SprintSha256Text ((ConvertTo-SprintJsonText $Obj) + "`n") }
    if ($Obj.PSObject.Properties['finding']) {
        $art = 'Deferred'
        $stand = "$($Obj.stand)"
        $text = "$(@($Obj.places) -join ', '): $($Obj.reason)"
        if ($stand.Length -lt 12) { throw "Eintrag auf der Liste ohne Stand ($Sprint-$Paket)." }
        $text = ($Vorsatz + $text) -replace $JournalControlRx, ' '
        if ($text.Length -gt 500) { $text = $text.Substring(0, 500) + ' …' }
        return [pscustomobject]@{ Art = $art; Bezug = "$Sprint-$Paket $($stand.Substring(0, 12)) finding=$($Obj.finding) beleg=$($Sha.Substring(0, 12))"; Text = $text }
    }
    if (-not $Obj.check) {
        $art = 'Freigabe'
        $stand = "$($Obj.plan_sha256)"
        $text = 'Ja des Owners zum Plan festgehalten'
        if (@($Obj.gruende).Count) { $text += " ($(@($Obj.gruende) -join '; '))" }
    } elseif ($Obj.check -ceq $SprintPlanCheck) {
        $art = 'Beleg'
        $stand = "$($Obj.plan_sha256)"
        $text = "plan Runde $($Obj.runde): Funde $($Obj.funde), abgelehnt $($Obj.abgelehnt), offen $($Obj.offen)"
    } else {
        $art = 'Beleg'
        $stand = "$($Obj.bis)"
        $text = "$($Obj.check): Funde $($Obj.funde), abgelehnt $($Obj.abgelehnt), offen $($Obj.offen)"
    }
    if ($stand.Length -lt 12) { throw "Beleg ohne Stand ($Sprint-$Paket)." }
    # Die Gruende kommen aus dem Plan: Ein Steuerzeichen darf die Zeile nicht verhindern, ein langer Satz sie nicht aufblaehen.
    $text = ($Vorsatz + $text) -replace $JournalControlRx, ' '
    if ($text.Length -gt 500) { $text = $text.Substring(0, 500) + ' …' }
    return [pscustomobject]@{ Art = $art; Bezug = "$Sprint-$Paket $($stand.Substring(0, 12)) beleg=$($Sha.Substring(0, 12))"; Text = $text }
}

function Add-JournalEvidence {
    param([string]$Main, $Obj, [string]$Sprint, [string]$Paket, [string]$Sha, [string]$Vorsatz)
    $e = Get-JournalEntry $Obj $Sprint $Paket $Sha $Vorsatz
    return (Add-JournalLine $Main $e.Art $e.Bezug $e.Text -NurEinmal)
}

# Beleg- und Freigabe-Dateien ohne Zeile, je Paket des Registers. Sprints: die der Beleg- und Freigabe-Zeilen und der angemeldeten
# Leitung, dazu jedes Register ab dem kleinsten davon; ohne beides nur das juengste. Aeltere als das Tagebuch bleiben draussen.
function Get-JournalMissing([string]$Main, [string[]]$Lines) {
    $known = [System.Collections.Generic.HashSet[string]]::new()
    $sprints = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($l in $Lines) {
        if ($l -cnotmatch $JournalLineRx -or $Matches.art -cnotin 'Beleg', 'Freigabe', 'Deferred') { continue }
        if ($Matches.bezug -cmatch '^(?<sprint>s[0-9]{1,3})-\S+ \S+(?: finding=[0-9]+)? beleg=(?<id>[0-9a-f]{12})\z') { $null = $sprints.Add($Matches.sprint); $null = $known.Add($Matches.id) }
    }
    # Belege eines frueheren Sprints haben ihre Zeile im archivierten Tagebuch; nur die Kennungen zaehlen, die Sprints bestimmen allein die Zeilen des laufenden.
    foreach ($f in @(Get-JournalArchived $Main)) {
        foreach ($l in (Split-JournalText (Read-SprintText $f))) {
            if ($l -cnotmatch $JournalLineRx -or $Matches.art -cnotin 'Beleg', 'Freigabe', 'Deferred') { continue }
            if ($Matches.bezug -cmatch '^s[0-9]{1,3}-\S+ \S+(?: finding=[0-9]+)? beleg=(?<id>[0-9a-f]{12})\z') { $null = $known.Add($Matches.id) }
        }
    }
    $lead = Get-SprintLead $Main
    if ($lead) { $null = $sprints.Add($lead.sprint) }
    $dir = Get-SprintDir $Main
    $registers = @(if ([System.IO.Directory]::Exists($dir)) {
            foreach ($f in [System.IO.Directory]::GetFiles($dir, 's*.json')) {
                if ([System.IO.Path]::GetFileName($f) -cmatch '^(?<sprint>s[0-9]{1,3})\.json\z') { $Matches.sprint }
            }
        })
    $numbers = @($(if ($sprints.Count) { $sprints } else { $registers }) | ForEach-Object { [int]$_.Substring(1) } | Sort-Object)
    if ($numbers.Count) {
        $floor = if ($sprints.Count) { $numbers[0] } else { $numbers[-1] }
        foreach ($r in $registers) { if ([int]$r.Substring(1) -ge $floor) { $null = $sprints.Add($r) } }
    }
    foreach ($s in $sprints) {
        foreach ($p in (Read-SprintRegister $Main $s).pakete) {
            $dir = Get-SprintEvidenceDir $Main $s $p.paket
            if (-not [System.IO.Directory]::Exists($dir)) { continue }
            foreach ($f in [System.IO.Directory]::GetFiles($dir, '*.json')) {
                $n = [System.IO.Path]::GetFileName($f)
                if ($n -cnotmatch $JournalEvidenceRx -and $n -cnotmatch $SprintDeferRx) { continue }
                $sha = Get-SprintFileSha256 $f
                if ($known.Contains($sha.Substring(0, 12))) { continue }
                [pscustomobject]@{ Sprint = $s; Paket = $p.paket; Path = $f; Sha = $sha; Name = ".claude/sprint/belege/$s/$($p.paket)/$([System.IO.Path]::GetFileName($f))" }
            }
        }
    }
}

# Nur lesend. Findings: je Fund Line (0 = keine Zeile), Kind (form, kette, beleg-ohne-zeile) und Name, nie der Inhalt.
# Nach einem Bruch passt auch die Folgezeile nicht zur Kette: gemeldet wird nur die erste Stelle.
function Test-Journal([string]$Main) {
    $file = Get-JournalPath $Main
    $exists = [System.IO.File]::Exists($file)
    $lines = if ($exists) { Split-JournalText (Read-BacklogText $file) } else { @() }
    $out = [System.Collections.Generic.List[object]]::new()
    $prev = ''; $broken = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $kind = $null
        if ($lines[$i] -cnotmatch $JournalLineRx) { $kind = 'form' }
        elseif ($Matches.kette -cne (Get-JournalChain $prev $Matches.body)) { $kind = 'kette' }
        if ($kind -eq 'form' -or ($kind -and -not $broken)) { $out.Add([pscustomobject]@{ Line = $i + 1; Kind = $kind; Name = 'tagebuch.md' }) }
        $broken = [bool]$kind
        $prev = $lines[$i]
    }
    foreach ($m in @(Get-JournalMissing $Main $lines)) { $out.Add([pscustomobject]@{ Line = 0; Kind = 'beleg-ohne-zeile'; Name = $m.Name }) }
    return [pscustomobject]@{ File = $file; Exists = $exists; Findings = $out.ToArray() }
}

# Schreibt fuer jede Beleg- oder Freigabe-Datei ohne Zeile die Zeile aus ihrem Inhalt. Rueckgabe: geschriebene Zeilen. Eine
# Datei mit unbrauchbarem Inhalt haelt die uebrigen nicht auf, am Ende wirft die Funktion und nennt sie. Ein Schreibfehler
# trifft jede Datei und bricht sofort ab.
function Add-JournalMissing([string]$Main) {
    $file = Get-JournalPath $Main
    $lines = if ([System.IO.File]::Exists($file)) { Split-JournalText (Read-BacklogText $file) } else { @() }
    $written = [System.Collections.Generic.List[string]]::new()
    $bad = [System.Collections.Generic.List[string]]::new()
    foreach ($m in @(Get-JournalMissing $Main $lines)) {
        try {
            $obj = Read-SprintJson $m.Path
            $when = if ($obj.geschrieben) { ", geschrieben $($obj.geschrieben)" }
            $e = Get-JournalEntry $obj $m.Sprint $m.Paket $m.Sha "nachgetragen$when -- "
        } catch { $bad.Add("$($m.Name): $($_.Exception.Message)"); continue }
        $line = Add-JournalLine $Main $e.Art $e.Bezug $e.Text -NurEinmal
        if ($line) { $written.Add($line) }
    }
    if ($bad.Count) { throw "Nachgetragen: $($written.Count) Zeilen; nicht nachgetragen: $($bad -join ' / ')" }
    return $written.ToArray()
}
