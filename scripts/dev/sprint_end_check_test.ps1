#Requires -Version 7.6
# Test der Sprint-Ende-Pruefung (scripts/lib/sprint_end.ps1): Phase, Schritte 1 bis 8, Sperr-Urteil, Stop-Grund und Meldung mit erfundenen
# Daten; dazu die reinen Helfer der Quellen (scripts/lib/sprint_end_data.ps1). Kein Docker, kein Netz, keine echten Dateien.
# Usage: .\scripts\dev\sprint_end_check_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $repo 'scripts\lib\sprint_end_data.ps1')
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function T([string]$s) { [datetime]::ParseExact($s, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }
function S($id, $title, $spawned = 'local_lead', $arch = $true, $wt = '', $branch = '', $created = '2026-12-02 09:00') {
    [pscustomobject]@{ Id = $id; Title = $title; SpawnedFrom = $spawned; Archived = $arch; Worktree = $wt; Branch = $branch; Created = (T $created); Cli = '' }
}

$oldStand = "# Stand`nSprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`nVorgänger: .local/a.md, .local/a-journal.md`nNachschau fällig: 2026-12-05 12:00 (Release v0.53.0)`n"
$journal = "- 2026-12-05 12:30 Erledigt: Nachschau v0.53.0 (nur lesend)`n- 2026-12-05 10:05 Erledigt: Prozess-Session S7 local_c0de`n"
$proc = S 'local_c0de' 'Prozess-Session Sprint S7' 'local_lead' $true '' 'feat/proc' '2026-12-05 10:01'
$tag = [pscustomobject]@{ Name = 'v0.53.0'; Time = (T '2026-12-04 12:00') }
$emptyDocker = [pscustomobject]@{ Available = $true; StoppedOwn = @(); OrphanVolumes = 0; StaleImages = @(); WorktreeOrphans = @() }

# Grundzustand "laeuft": alles bis auf Schritt 7 und 8 in Ordnung.
function New-Run([hashtable]$Over = @{}) {
    $d = @{
        StandText = $oldStand; JournalText = $journal; ArchStandText = ''; ArchJournalText = ''; ArchiveTime = $null
        Tags = @($tag); Now = (T '2026-12-06 09:00'); LeadId = 'local_lead'; SelfId = 'local_lead'
        Sessions = @((S 'local_lead' 'Leitung' '' $false), $proc); Worktrees = @(); Local = @(); Remote = @()
        Docker = $emptyDocker; BefundErledigt = 0; MemoryFiles = @(); MemoryIndex = ''; FinishedIds = @(); ProcessUnmerged = $false; Excused = @()
        LiveVersion = 'v0.53.0'
    }
    foreach ($k in $Over.Keys) { $d[$k] = $Over[$k] }
    $d
}
function Mx([hashtable]$a, [hashtable]$b) { $h = $a.Clone(); foreach ($k in $b.Keys) { $h[$k] = $b[$k] }; $h }
function Get-Step($rep, [int]$n) { @($rep.Results | Where-Object { $_.Step -eq $n })[0] }
function Run([hashtable]$Over = @{}) { Invoke-SprintEnd (New-Run $Over) }

# Grundzustand "uebergabe": frischer Stand nach dem Archiv, Memory geschrieben.
$freshStand = "# Stand`nSprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: .local/a.md, .local/a-journal.md`nÜbergabe: 2026-12-05 11:05`n"
$post = @{
    StandText = $freshStand; JournalText = ''; ArchStandText = $oldStand; ArchJournalText = $journal; ArchiveTime = (T '2026-12-05 10:50')
    MemoryFiles = @([pscustomobject]@{ Name = 'sprint-s7-end-handover.md'; Time = (T '2026-12-05 11:10') }); MemoryIndex = '- [Ende](sprint-s7-end-handover.md)'
}

Write-Host 'Phase:'
$r = Run
Assert-That 'Zeile Sprint-Ende: laeuft' ($r.Phase.Phase -eq 'laeuft')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" }
Assert-That 'Tag neuer als Sprint-Start, keine Zeile Sprint-Ende: faellig' ($r.Phase.Phase -eq 'faellig' -and $r.Phase.Reason -like '*v0.53.0*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-05 11:00`n" }
Assert-That 'Tag aelter als Sprint-Start: kein Sprint-Ende' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*nicht erklärt*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint läuft weiter: v0.53.0 -- Owner: `"Hotfix, Sprint läuft`"`n" }
Assert-That 'Hotfix-Tag mit Owner-Wortlaut entschuldigt' ($r.Phase.Phase -eq 'kein')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint läuft weiter: v0.53.0`n" }
Assert-That 'Hotfix-Zeile ohne Owner-Wortlaut entschuldigt nicht' ($r.Phase.Phase -eq 'faellig')
$r = Run @{ StandText = "Sprint: S7`n" }
Assert-That 'Stand ohne Sprint-Start: unbekannt' ($r.Phase.Phase -eq 'unbekannt' -and $r.Phase.Reason -like '*Sprint-Start*')
$r = Run $post
Assert-That 'frischer Stand nach dem Archiv: uebergabe' ($r.Phase.Phase -eq 'uebergabe')
$r = Run (Mx $post @{ ArchiveTime = (T '2026-12-05 11:30') })
Assert-That 'Archiv juenger als der neue Sprint-Start: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*nicht älter*')
$r = Run (Mx $post @{ ArchStandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n"; Tags = @() })
Assert-That 'archivierter Stand ohne Sprint-Ende-Quelle: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*Sprint-Ende-Quelle*')
$r = Run (Mx $post @{ ArchStandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" })
Assert-That 'archivierter Stand ohne Zeile, aber mit Tag im Sprint: Uebergabe-Zustand' ($r.Phase.Phase -eq 'uebergabe')
$r = Run (Mx $post @{ ArchiveTime = $null })
Assert-That 'Vorgaenger-Dateien fehlen: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein')
$r = Run @{ StandText = "Sprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: a, b`n" }
Assert-That 'frischer Stand ohne Zeile Uebergabe: kein Sprint-Ende' ($r.Phase.Phase -eq 'kein')

Write-Host 'Schritt 1 Nachschau:'
$r = Run
Assert-That 'Erledigt-Zeile fuer die abgelaufene Nachschau: OK' ((Get-Step $r 1).Ok)
$r = Run @{ JournalText = $journal -replace 'Nachschau v0.53.0', 'etwas anderes' }
Assert-That 'abgelaufene Nachschau ohne Erledigt-Zeile: OFFEN' ((-not (Get-Step $r 1).Ok) -and (Get-Step $r 1).Open[0] -like '*Erledigt: Nachschau v0.53.0*')
$r = Run @{ Now = (T '2026-12-05 11:00'); JournalText = $journal -replace 'Nachschau v0.53.0', 'x' }
Assert-That 'noch nicht abgelaufene Nachschau mit Zeile im Stand: OK' ((Get-Step $r 1).Ok)
$r = Run @{ StandText = $oldStand -replace 'Nachschau fällig[^\n]*\n', '' ; JournalText = $journal -replace 'Nachschau v0.53.0', 'x' }
Assert-That 'Tag im Sprint ohne Nachschau-Zeile: OFFEN' (-not (Get-Step $r 1).Ok)

Write-Host 'Schritt 1 Live-Update (Live-Version = neuester stabiler Tag):'
$newer = [pscustomobject]@{ Name = 'v0.54.0'; Time = (T '2026-12-05 09:00') }
$rc = [pscustomobject]@{ Name = 'v0.55.0-rc.1'; Time = (T '2026-12-05 11:00') }
$r = Run
Assert-That 'Live = neuester Tag: OK' ((Get-Step $r 1).Ok)
$r = Run @{ Tags = @($tag, $newer); JournalText = $journal + "- 2026-12-06 08:00 Erledigt: Nachschau v0.54.0`n" }
$o = @((Get-Step $r 1).Open)
Assert-That 'Live aelter als der neueste Tag: OFFEN, nennt beide und den Befehl' ((-not (Get-Step $r 1).Ok) -and $o.Count -eq 1 -and $o[0] -like '*v0.53.0*v0.54.0*' -and $o[0] -like '*live_update.ps1 -Tag v0.54.0*') ($o -join ' | ')
$r = Run @{ Tags = @($newer, $tag); LiveVersion = 'v0.54.0'; JournalText = $journal + "- 2026-12-06 08:00 Erledigt: Nachschau v0.54.0`n" }
Assert-That 'neuester Tag nach Zeit, nicht nach Listen-Reihenfolge: OK' ((Get-Step $r 1).Ok)
$r = Run @{ Tags = @($tag, $rc) }
Assert-That 'Vorab-Tag zaehlt nicht als neuester Tag: kein Live-Befund' (@((Get-Step $r 1).Open | Where-Object { $_ -like 'Live*' }).Count -eq 0) ((Get-Step $r 1).Open -join ' | ')
$r = Run @{ LiveVersion = $null }
Assert-That 'Live nicht lesbar: OFFEN (nie still OK)' ((-not (Get-Step $r 1).Ok) -and (Get-Step $r 1).Open[0] -like '*nicht lesbar*')
$r = Run @{ LiveVersion = $null; Excused = @('live') }
Assert-That 'Live nicht lesbar, Owner-Vermerk live: durchgelassen' ((Get-Step $r 1).Ok)
$r = Run @{ LiveVersion = 'v0.52.0'; Excused = @('live') }
Assert-That 'Vermerk live entschuldigt nur Nicht-Lesbar, keine alte Version: OFFEN' (-not (Get-Step $r 1).Ok)
$r = Run @{ LiveVersion = 'keine installierte Release-Version (Entwicklungs-Stand oder deinstalliert)' }
$o = @((Get-Step $r 1).Open)
Assert-That 'Live ohne Release-Version: OFFEN, Ausgabe nicht wiedergegeben' ((-not (Get-Step $r 1).Ok) -and $o[0] -like '*keine Release-Version*' -and $o[0] -notlike '*Entwicklungs-Stand*') ($o -join ' | ')
$r = Run @{ Tags = @(); LiveVersion = $null }
Assert-That 'ohne Tag nichts zu pruefen: OK' ((Get-Step $r 1).Ok)
$r = Run @{ Tags = @($tag, $newer); JournalText = $journal + "- 2026-12-06 08:00 Erledigt: Nachschau v0.54.0`n" }
Assert-That 'Live alt sperrt das Archiv (Schritt 1 offen)' ((Get-SprintEndBlock $r 'archiv') -like 'Schritt 1 *live_update*')

Write-Host 'Schritt 2 Sessions:'
$open = S 'local_w1' 'W1' 'local_lead' $false
$r = Run @{ Sessions = @((S 'local_lead' 'Leitung' '' $false), $proc, $open) }
Assert-That 'unarchivierte Unter-Session: OFFEN mit Titel und ID' ((-not (Get-Step $r 2).Ok) -and (Get-Step $r 2).Open[0] -like "*W1*local_w1*")
$r = Run @{ Sessions = @((S 'local_lead' 'Leitung' '' $false), $proc, $open); StandText = $oldStand + "- W1 local_w1: bleibt: wartet auf Merge`n" }
Assert-That 'Zeile "bleibt:" mit ihrer ID: OK' ((Get-Step $r 2).Ok)
$r = Run @{ Sessions = @((S 'local_lead' 'Leitung' '' $false), $proc, (S 'local_r' ([char]::ConvertFromUtf32(0x1F514) + ' Wochenbericht') '' $false)) }
Assert-That 'Routine-Session (Glocke) unarchiviert: OFFEN' ((-not (Get-Step $r 2).Ok) -and (Get-Step $r 2).Open[0] -like 'Routine-Session*')
$r = Run @{ Sessions = @((S 'local_lead' 'Leitung' '' $false), $proc, (S 'local_o' 'Owner-Chat' '' $false)) }
Assert-That 'Session ohne Elternsession (vom Owner gestartet) zaehlt nicht' ((Get-Step $r 2).Ok)
$r = Run @{ Sessions = @((S 'local_lead' 'Leitung' '' $false), (S 'local_c0de' 'Prozess' 'local_lead' $false '' '' '2026-12-05 10:01')); FinishedIds = @('local_c0de') }
Assert-That 'Leitung selbst und Prozess-Session zaehlen nicht' ((Get-Step $r 2).Ok)
$r = Run @{ Sessions = $null }
Assert-That 'App-Dateien nicht lesbar: OFFEN (nie still OK)' ((-not (Get-Step $r 2).Ok) -and (-not (Get-Step $r 3).Ok))
$r = Run @{ Sessions = $null; Excused = @('app-dateien') }
Assert-That 'App-Dateien nicht lesbar, Owner-Vermerk: durchgelassen' ((Get-Step $r 2).Ok)

Write-Host 'Schritt 3 Worktrees:'
$wtA = [pscustomobject]@{ Path = 'C:/r/.claude/worktrees/w1-abc'; Branch = 'feat/w1' }
$sa = S 'local_w1' 'W1' 'local_lead' $true 'C:\r\.claude\worktrees\w1-abc' 'feat/w1'
$r = Run @{ Worktrees = @($wtA); Sessions = @((S 'local_lead' 'L' '' $false), $proc, $sa) }
Assert-That 'Worktree einer archivierten Session: OFFEN' ((-not (Get-Step $r 3).Ok) -and (Get-Step $r 3).Open[0] -like '*w1-abc (Session archiviert)*')
$r = Run @{ Worktrees = @($wtA) }
Assert-That 'Worktree ohne Session: OFFEN' ((Get-Step $r 3).Open[0] -like '*keine Session*')
$r = Run @{ Worktrees = @([pscustomobject]@{ Path = 'C:/r/.claude/worktrees/lead-push'; Branch = '' }) }
Assert-That 'lead-push bleibt immer stehen' ((Get-Step $r 3).Ok)
$sl = S 'local_w1' 'W1' 'local_lead' $false 'C:\r\.claude\worktrees\w1-abc' 'feat/w1'
$r = Run @{ Worktrees = @($wtA); Sessions = @((S 'local_lead' 'L' '' $false), $proc, $sl) }
Assert-That 'Worktree einer laufenden Session: kein Befund bei Schritt 3' ((Get-Step $r 3).Ok)
$wtP = [pscustomobject]@{ Path = 'C:/r/.claude/worktrees/proc-1'; Branch = 'feat/proc' }
$procWt = S 'local_c0de' 'Prozess' 'local_lead' $true 'C:\r\.claude\worktrees\proc-1' 'feat/proc' '2026-12-05 10:01'
$r = Run @{ Worktrees = @($wtP); Sessions = @((S 'local_lead' 'L' '' $false), $procWt); ProcessUnmerged = $true }
Assert-That 'Worktree der Prozess-Session bis zum Merge: frei' ((Get-Step $r 3).Ok)
$r = Run @{ Worktrees = @($wtP); Sessions = @((S 'local_lead' 'L' '' $false), $procWt); ProcessUnmerged = $false }
Assert-That 'Worktree der Prozess-Session nach dem Merge: OFFEN' (-not (Get-Step $r 3).Ok)
$r = Run @{ Worktrees = @($wtA); StandText = $oldStand + "w1-abc: bleibt: Probe`n" }
Assert-That 'Worktree mit "bleibt:" im Stand: OK' ((Get-Step $r 3).Ok)

Write-Host 'Schritt 4 Zweige:'
function B($n, $p) { [pscustomobject]@{ Name = $n; Plus = $p } }
$r = Run @{ Local = @((B 'feat/a' 0)) }
Assert-That 'lokaler Zweig ganz in main: OFFEN "löschen"' ((Get-Step $r 4).Open[0] -like '*lokal feat/a*löschen')
$r = Run @{ Local = @((B 'feat/a' 3)) }
Assert-That 'lokaler Zweig mit Commits ausserhalb von main: OFFEN' ((Get-Step $r 4).Open[0] -like '*3 Commit(s)*')
$r = Run @{ Local = @((B 'feat/a' 3)); StandText = $oldStand + "Owner klärt: feat/a`n" }
Assert-That 'mit "Owner klärt: <Zweig>": OK' ((Get-Step $r 4).Ok)
$r = Run @{ Local = @((B 'integ/s7' 4)) }
Assert-That 'integ/* mit eigenen Commits: frei' ((Get-Step $r 4).Ok)
$r = Run @{ Local = @((B 'integ/s6' 0)) }
Assert-That 'integ/* ganz in main: OFFEN "löschen"' (-not (Get-Step $r 4).Ok)
$r = Run @{ Local = @((B 'main' 0), (B 'HEAD' 0)) }
Assert-That 'main und HEAD sind nie ein Befund' ((Get-Step $r 4).Ok)
$r = Run @{ Local = @((B 'feat/proc' 2)); Sessions = @((S 'local_lead' 'L' '' $false), $procWt); ProcessUnmerged = $true }
Assert-That 'Zweig der Prozess-Session bis zum Merge: frei' ((Get-Step $r 4).Ok)
$r = Run @{ Remote = @((B 'feat/old' 0)) }
Assert-That 'Zweig auf GitHub ganz in main: OFFEN "löschen auf Owner-Wort"' ((Get-Step $r 4).Open[0] -like '*GitHub feat/old*auf Owner-Wort')
$r = Run @{ Remote = $null }
Assert-That 'GitHub nicht lesbar: OFFEN' ((Get-Step $r 4).Open[0] -like '*GitHub nicht lesbar*')
$r = Run @{ Remote = $null; Excused = @('github') }
Assert-That 'GitHub nicht lesbar, Owner-Vermerk: durchgelassen' ((Get-Step $r 4).Ok)

Write-Host 'Schritt 5 Docker und Befund-Eingang:'
$r = Run @{ Docker = [pscustomobject]@{ Available = $false } }
Assert-That 'Docker nicht erreichbar: OFFEN' ((Get-Step $r 5).Open[0] -like 'Docker nicht erreichbar*')
$r = Run @{ Docker = [pscustomobject]@{ Available = $false }; Excused = @('docker') }
Assert-That 'Docker nicht erreichbar, Owner-Vermerk: durchgelassen' ((Get-Step $r 5).Ok)
$r = Run @{ Docker = [pscustomobject]@{ Available = $true; StoppedOwn = @('n8ntest-x'); OrphanVolumes = 3; StaleImages = @('s4-master:wt'); WorktreeOrphans = @('w9-bridge') } }
$o = (Get-Step $r 5).Open -join '|'
Assert-That 'gestoppter Container, Volumes, altes Abbild, Container ohne Worktree: je ein Befund' ($o -like '*n8ntest-x*' -and $o -like '*3 verwaiste*' -and $o -like '*s4-master:wt*' -and $o -like '*w9-bridge*' -and $o -like '*docker_cleanup*')
$r = Run @{ BefundErledigt = 2 }
Assert-That 'erledigt-Zeilen im Befund-Eingang: OFFEN' ((Get-Step $r 5).Open[0] -like '*2 erledigt-Zeile*')

Write-Host 'Schritt 6 Prozess-Session:'
$r = Run
Assert-That 'Zeile da, von der Leitung gestartet, nach Sprint-Start, archiviert: OK' ((Get-Step $r 6).Ok)
$r = Run @{ JournalText = $journal -replace 'Prozess-Session S7 local_c0de', 'etwas' }
Assert-That 'Zeile fehlt: OFFEN' ((Get-Step $r 6).Open[0] -like "*Erledigt: Prozess-Session S7*")
$r = Run @{ JournalText = $journal -replace 'Prozess-Session S7', 'Prozess-Session S6' }
Assert-That 'Zeile fuer einen anderen Sprint zaehlt nicht' (-not (Get-Step $r 6).Ok)
$r = Run @{ SelfId = 'local_c0de' }
Assert-That 'die ID ist die eigene Session: OFFEN' ((Get-Step $r 6).Open[0] -like '*eigene Session*')
$r = Run @{ Sessions = @((S 'local_lead' 'L' '' $false), (S 'local_c0de' 'P' 'local_andere' $true '' '' '2026-12-05 10:01')) }
Assert-That 'nicht von der Leitung gestartet: OFFEN' ((Get-Step $r 6).Open[0] -like '*nicht von der Leitung*')
$r = Run @{ Sessions = @((S 'local_lead' 'L' '' $false), (S 'local_c0de' 'P' 'local_lead' $true '' '' '2026-12-01 10:00')) }
Assert-That 'vor dem Sprint-Start gestartet: OFFEN' ((Get-Step $r 6).Open[0] -like '*vor dem Sprint-Start*')
$r = Run @{ Sessions = @((S 'local_lead' 'L' '' $false), (S 'local_c0de' 'P' 'local_lead' $false '' '' '2026-12-05 10:01')) }
Assert-That 'Session laeuft noch: OFFEN' ((Get-Step $r 6).Open[0] -like '*läuft noch*')
$r = Run @{ Sessions = @((S 'local_lead' 'L' '' $false), (S 'local_c0de' 'P' 'local_lead' $false '' '' '2026-12-05 10:01')); FinishedIds = @('local_c0de') }
Assert-That 'beendet (Status-Zettel done/idle) statt archiviert: OK' ((Get-Step $r 6).Ok)
$r = Run @{ Sessions = @((S 'local_lead' 'L' '' $false)) }
Assert-That 'ID ohne Session: OFFEN' ((Get-Step $r 6).Open[0] -like '*keine bekannte Session*')
$r = Run @{ StandText = $oldStand + "Leitung S7: ``local_andere``, angepinnt`n" }
Assert-That 'im laufenden Sprint gilt die Leitungs-Datei, nicht die Zeile im Stand: OK' ((Get-Step $r 6).Ok) ((Get-Step $r 6).Open -join ' | ')

# Nach der Uebergabe steht in der Leitungs-Datei schon die neue Leitung; die Prozess-Session hat die abgebende gestartet.
$oldLed = $oldStand + "Leitung S7: ``local_lead`` (vom Owner ernannt). Vorgaengerin S6: ``local_ur``.`n"
$handed = Mx $post @{ ArchStandText = $oldLed; LeadId = 'local_neu'; SelfId = 'local_neu'; Sessions = @((S 'local_neu' 'Leitung neu' '' $false), (S 'local_lead' 'Leitung alt' '' $false), $proc) }
$r = Run $handed
Assert-That 'Uebergabe: Prozess-Session der abgebenden Leitung (Zeile im archivierten Stand) zaehlt' ((Get-Step $r 6).Ok) ((Get-Step $r 6).Open -join ' | ')
$r = Run (Mx $handed @{ ArchStandText = $oldStand + "Leitung: local_lead`n" })
Assert-That 'Uebergabe: Zeile "Leitung: local_..." ohne Sprint-Nummer und ohne Backticks zaehlt auch' ((Get-Step $r 6).Ok) ((Get-Step $r 6).Open -join ' | ')
$r = Run (Mx $handed @{ Sessions = @((S 'local_neu' 'Leitung neu' '' $false), (S 'local_c0de' 'P' 'local_neu' $true '' '' '2026-12-05 10:01')) })
Assert-That 'Uebergabe: von der neuen Leitung gestartet zaehlt nicht fuer den archivierten Sprint' ((-not (Get-Step $r 6).Ok) -and (Get-Step $r 6).Open[0] -like '*nicht von der Leitung*local_lead*') ((Get-Step $r 6).Open -join ' | ')
$r = Run (Mx $handed @{ Sessions = @((S 'local_neu' 'Leitung neu' '' $false), (S 'local_c0de' 'P' 'local_fremd' $true '' '' '2026-12-05 10:01')) })
Assert-That 'Uebergabe: von einer dritten Session gestartet: OFFEN' (-not (Get-Step $r 6).Ok)
$r = Run (Mx $handed @{ ArchStandText = $oldStand })
Assert-That 'Uebergabe ohne Zeile "Leitung:" im archivierten Stand: weiter streng gegen die Leitungs-Datei, Meldung nennt die Zeile' ((-not (Get-Step $r 6).Ok) -and (Get-Step $r 6).Open[0] -like '*nicht von der Leitung*Zeile*Leitung:*') ((Get-Step $r 6).Open -join ' | ')
$r = Run (Mx $handed @{ ArchStandText = $oldStand + "Text: Leitung: local_lead`n" })
Assert-That 'nur eine Zeile, die mit "Leitung" beginnt, benennt die Leitung' (-not (Get-Step $r 6).Ok)

Write-Host 'Schritt 7 und 8:'
$r = Run
Assert-That 'Phase laeuft: Schritt 7 OFFEN, 8 OFFEN' ((-not (Get-Step $r 7).Ok) -and (-not (Get-Step $r 8).Ok))
$r = Run $post
Assert-That 'Uebergabe-Zustand mit Memory: alles OK' (-not @($r.Results | Where-Object { -not $_.Ok }).Count) ((Format-SprintEndReport $r) -join ' / ')
$r = Run (Mx $post @{ MemoryFiles = @([pscustomobject]@{ Name = 'sprint-s7-end-handover.md'; Time = (T '2026-12-05 10:00') }) })
Assert-That 'Memory aelter als das Archiv: OFFEN' (-not (Get-Step $r 8).Ok)
$r = Run (Mx $post @{ MemoryIndex = '' })
Assert-That 'Memory nicht in MEMORY.md: OFFEN' ((Get-Step $r 8).Open[0] -like '*MEMORY.md*')
$r = Run (Mx $post @{ MemoryFiles = @() })
Assert-That 'kein Memory: OFFEN' (-not (Get-Step $r 8).Ok)

Write-Host 'Sperr-Urteil je Handlung:'
$r = Run
Assert-That 'archiv in laeuft, Schritte 1-6 OK: frei' ((Get-SprintEndBlock $r 'archiv') -eq '')
$r = Run @{ Worktrees = @($wtA) }
Assert-That 'archiv bei offenem Schritt 3: gesperrt, nennt Schritt und Fund' ((Get-SprintEndBlock $r 'archiv') -like 'Schritt 3 (Worktrees) offen:*w1-abc*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" }
Assert-That 'archiv in faellig (Sprint-Ende nicht begonnen): gesperrt' ((Get-SprintEndBlock $r 'archiv') -like 'Sprint-Ende nicht erklärt*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-05 11:00`n" }
Assert-That 'archiv ohne jede Sprint-Ende-Quelle: gesperrt' ((Get-SprintEndBlock $r 'archiv') -like 'Sprint-Ende nicht erklärt*')
$r = Run
Assert-That 'memory in laeuft: gesperrt (erst nach Schritt 7)' ((Get-SprintEndBlock $r 'memory') -like 'erst nach Schritt 7*')
Assert-That 'uebergabe in laeuft: gesperrt' ((Get-SprintEndBlock $r 'uebergabe') -like 'erst nach Schritt 7*')
$r = Run (Mx $post @{ MemoryFiles = @() })
Assert-That 'memory in uebergabe, Schritte 1-7 OK: frei' ((Get-SprintEndBlock $r 'memory') -eq '')
Assert-That 'uebergabe ohne Memory: gesperrt, nennt Schritt 8' ((Get-SprintEndBlock $r 'uebergabe') -like 'Schritt 8*')
$r = Run $post
Assert-That 'uebergabe mit allem OK: frei' ((Get-SprintEndBlock $r 'uebergabe') -eq '')
$r = Run (Mx $post @{ Worktrees = @($wtA) })
Assert-That 'uebergabe bei offenem Worktree: gesperrt (2-5 gelten auch nach dem Archiv)' ((Get-SprintEndBlock $r 'uebergabe') -like 'Schritt 3*')

Write-Host 'Stop-Grund und Meldung:'
$cmd = '& ''C:\x\sprint_end_check.ps1'''
$r = Run
$why = Get-SprintEndStopReason $r $cmd
Assert-That 'Phase laeuft, Schritt 7 offen: Zug-Ende angehalten, Liste und Befehl' ($why -like 'SPRINT-ENDE OFFEN*Schritt 7*sprint_end_check.ps1*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" }
Assert-That 'Phase faellig: Zug-Ende angehalten' ((Get-SprintEndStopReason $r $cmd) -like 'SPRINT-ENDE OFFEN (Phase faellig)*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-05 11:00`n" }
Assert-That 'Phase kein: kein Anhalten' ((Get-SprintEndStopReason $r $cmd) -eq '')
$r = Run $post
Assert-That 'Uebergabe fertig: kein Anhalten' ((Get-SprintEndStopReason $r $cmd) -eq '')
$r = Run (Mx $post @{ MemoryFiles = @() })
Assert-That 'Uebergabe ohne Memory: Zug-Ende angehalten (Schritt 8)' ((Get-SprintEndStopReason $r $cmd) -like '*Schritt 8*')
$stand = ConvertFrom-SprintEndStand "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n"
Assert-That 'Meldung "faellig" nennt Tag und Befehl' ((Get-SprintEndNotice $stand @($tag) $null $null $cmd) -like 'Sprint-Ende fällig*v0.53.0*sprint_end_check*')
Assert-That 'Meldung bei laufendem Sprint ohne Tag: leer' ((Get-SprintEndNotice $stand @() $null $null $cmd) -eq '')
$stand2 = ConvertFrom-SprintEndStand "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`n"
Assert-That 'Meldung "laeuft" bei Zeile Sprint-Ende' ((Get-SprintEndNotice $stand2 @() $null $null $cmd) -like 'Sprint-Ende läuft*')

# Die Zeile "Uebergabe:" bleibt den ganzen Sprint im Stand; die Uebergabe laeuft nur, bis sich die neue Leitung anmeldet
# (Schreibzeit der Leitungs-Datei, LeadSince).
Write-Host 'Uebergabe abgeschlossen (neue Leitung angemeldet):'
$fresh = ConvertFrom-SprintEndStand $freshStand
$arch = ConvertFrom-SprintEndStand $oldStand
$note = { param($since) Get-SprintEndNotice $fresh @($tag) $arch (T '2026-12-05 10:50') $cmd $since }
Assert-That 'alte Leitung eingetragen (vor Uebergabe:): Meldung "Uebergabe laeuft"' ((& $note (T '2026-12-02 08:00')) -like 'Übergabe läuft*')
Assert-That 'noch keine neue Leitung (keine Leitungs-Datei): Meldung bleibt' ((& $note $null) -like 'Übergabe läuft*')
Assert-That 'neue Leitung angemeldet (nach Uebergabe:): keine Meldung' ((& $note (T '2026-12-05 17:00')) -eq '') "($(& $note (T '2026-12-05 17:00')))"
Assert-That 'neue Leitung in derselben Minute wie Uebergabe: keine Meldung' ((& $note ((T '2026-12-05 11:05').AddSeconds(40))) -eq '')
$stop = { param($since, $over) $d = New-Run (Mx $post $over); $d.LeadSince = $since; Get-SprintEndStopReason (Invoke-SprintEndCheap $d) $cmd }
Assert-That 'alte Leitung ohne Memory: Zug-Ende weiter angehalten' ((& $stop (T '2026-12-02 08:00') @{ MemoryFiles = @() }) -like '*Schritt 8*')
Assert-That 'neue Leitung, Memory inzwischen aufgeraeumt: kein Anhalten' ((& $stop (T '2026-12-05 17:00') @{ MemoryFiles = @() }) -eq '')
Assert-That 'neue Leitung, naechstes Sprint-Ende faellig: wieder angehalten' ((& $stop (T '2026-12-05 17:00') @{ StandText = "Sprint: S8`nSprint-Start: 2026-12-01 22:21`nÜbergabe: 2026-12-01 22:21`n" }) -like 'SPRINT-ENDE OFFEN (Phase faellig)*')
$d = New-Run (Mx $post @{ MemoryFiles = @() }); $d.LeadSince = (T '2026-12-05 17:00')
Assert-That 'Sperre und Pruefung unveraendert: Uebergabe-Handlung ohne Memory bleibt gesperrt' ((Get-SprintEndBlock (Invoke-SprintEnd $d) 'uebergabe') -like 'Schritt 8*')

Write-Host 'Helfer der Quellen:'
Assert-That 'Memory-Ordner: Pfad des Haupt-Checkouts ohne Sonderzeichen' ((Split-Path (Get-SprintEndMemoryDir 'C:\_Repositories\n8n-life-agents') -Parent | Split-Path -Leaf) -eq 'C---Repositories-n8n-life-agents')
Assert-That 'Test-SprintEndUnder: gleiche und tiefere Pfade, nicht der Nachbar' ((Test-SprintEndUnder 'C:\r\a' 'C:/r') -and (Test-SprintEndUnder 'c:/R' 'C:\r') -and -not (Test-SprintEndUnder 'C:\rx' 'C:\r'))

Write-Host 'Quellen (Wegwerf-Repo):'
. (Join-Path $repo 'scripts\lib\git_sandbox.ps1')
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('sendsrc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'a.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $env:GIT_COMMITTER_DATE = '2026-12-04T12:00:00+01:00'
    Invoke-SandboxGit @('tag', '-a', 'v0.53.0', '-m', 'r'); Invoke-SandboxGit @('tag', '-a', 'v0.53.0-rc.1', '-m', 'rc'); Invoke-SandboxGit @('tag', 'v0.2.0')
    Remove-Item Env:GIT_COMMITTER_DATE
    $tags = @(Get-SprintEndStableTags $sandbox)
    Assert-That 'stabile Tags: nur vX.Y.Z, kein rc, mit Zeit' (($tags | ForEach-Object Name) -contains 'v0.53.0' -and -not ($tags | Where-Object { $_.Name -like '*rc*' }) -and ($tags | Where-Object Name -eq 'v0.53.0').Time.Year -eq 2026)
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ganz-in-main')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/eigene')
    Write-SandboxFile 'b.txt' "zwei`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'eigen')
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $br = @(Get-SprintEndBranches $sandbox $false)
    Assert-That 'lokale Zweige: Commits ausserhalb von main gezaehlt, ganz in main = 0, main fehlt' ((($br | Where-Object Name -eq 'feat/eigene').Plus -eq 1) -and (($br | Where-Object Name -eq 'feat/ganz-in-main').Plus -eq 0) -and -not ($br | Where-Object Name -eq 'main'))
    $bare = "$sandbox-origin.git"
    Invoke-SandboxGit @('init', '-q', '--bare', $bare); Invoke-SandboxGit @('remote', 'add', 'origin', $bare); Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    $rem = Get-SprintEndRemote $sandbox $true
    Assert-That 'GitHub nur mit main: leere Liste, nicht "nicht lesbar"' ($null -ne $rem -and @($rem).Count -eq 0)
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/eigene')
    $rem = Get-SprintEndRemote $sandbox $true
    Assert-That 'GitHub mit einem Zweig: eine Zeile mit eigenem Commit' (@($rem).Count -eq 1 -and @($rem)[0].Name -eq 'feat/eigene' -and @($rem)[0].Plus -eq 1)
    Invoke-SandboxGit @('remote', 'set-url', 'origin', "$bare-fehlt")
    Assert-That 'GitHub nicht erreichbar: $null' ($null -eq (Get-SprintEndRemote $sandbox $true))
    $wt = Join-Path $sandbox '.claude\worktrees\w1'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/wt', $wt, 'main')
    $all = @(Get-SprintEndAllWorktrees $sandbox)
    Assert-That 'Worktrees: Haupt-Checkout und Unter-Worktree, Pfade mit /' ($all.Count -eq 2 -and ($all | Where-Object { $_.Path -like '*/.claude/worktrees/w1' -and $_.Branch -eq 'feat/wt' }))
    $standFile = Join-Path $sandbox 'stand.md'
    [System.IO.File]::WriteAllText($standFile, "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n", [System.Text.UTF8Encoding]::new($false))
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Meldung: Tag neuer als Sprint-Start -> "Sprint-Ende fällig" mit Befehl' ($line -like 'Sprint-Ende fällig*v0.53.0*sprint_end_check.ps1*') "($line)"
    # Sprint-Start relativ zur Uhr: Der Sandbox-Tag entsteht jetzt, ein fester Termin wuerde mit der Zeit aelter als der Tag.
    $futureStart = (Get-Date).AddDays(1).ToString('yyyy-MM-dd HH:mm')
    [System.IO.File]::WriteAllText($standFile, "Sprint: S8`nSprint-Start: $futureStart`n", [System.Text.UTF8Encoding]::new($false))
    Assert-That 'Meldung: Stand neuer als der Tag -> leer' ((Get-SprintEndNoticeLine $sandbox $standFile) -eq '')
    $b = Get-SprintEndBase $sandbox $standFile $null
    Assert-That 'Basis ohne Vorgaenger-Zeile: kein Archiv, keine Archivzeit' (-not $b.ArchStandText -and -not $b.ArchiveTime)
    Write-SandboxFile 'arch.md' "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`n"
    Write-SandboxFile 'arch-journal.md' "-`n"
    [System.IO.File]::WriteAllText($standFile, "Sprint: S8`nSprint-Start: $futureStart`nVorgänger: arch.md, arch-journal.md`nÜbergabe: $futureStart`n", [System.Text.UTF8Encoding]::new($false))
    $leadFile = Join-Path $sandbox '.claude\lead_session.txt'
    [System.IO.File]::WriteAllText($leadFile, "local_1ead`n")
    $handover = [datetime]::ParseExact($futureStart, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
    (Get-Item $leadFile).LastWriteTime = $handover.AddHours(-1)
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Quelle Leitungs-Datei aelter als Uebergabe: "Uebergabe laeuft"' ($line -like 'Übergabe läuft*') "($line)"
    (Get-Item $leadFile).LastWriteTime = $handover.AddHours(1)
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Quelle Leitungs-Datei juenger als Uebergabe: keine Meldung' ($line -eq '') "($line)"
} finally {
    git -C $sandbox worktree prune 2>$null
    Remove-Item $sandbox, "$sandbox-origin.git" -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -eq 0) { Write-Host 'sprint_end_check_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "sprint_end_check_test: $failed Fehler" -ForegroundColor Red }
exit $failed
