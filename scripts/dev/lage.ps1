#Requires -Version 7.6
# lage.ps1 -- Lage beim Laden von /coordinate und /leitung, eingespielt per !`...` im Skill (laeuft vor dem Modell, ohne
# PreToolUse-Hooks, deshalb nur lesend). Ohne -Lead: Groesse der Stand-Datei (Warnung ueber -WarnKb) plus die Abschnitte
# `## Sperren` und `## Merge-Reihenfolge`. Mit -Lead dazu Lagebild der Unter-Sessions (session_watch), git status des
# Haupt-Checkouts samt roter Zeile bei fremdem core.worktree in der gemeinsamen .git/config (Get-SharedWorktreeConfig,
# scripts/lib/git_sandbox.ps1), rote Zeile je Sperr-Datei (Zone aus config/process.json von HEAD), die im Haupt-Checkout von HEAD
# abweicht (scripts/lib/process.ps1 Test-ProtectedPath) oder dort committet ist, aber nicht auf origin/main (origin/main...HEAD, ohne
# fetch), Warnzeile "vorspulen" im Kopf der Lage fuer Sperr-Dateien, die nur auf origin/main neu sind; ignorierte Dateien (etwa
# .claude/settings.local.json, die Haken ein- und ausschalten kann) sieht der Abschnitt nicht, "keine Sperr-Datei weicht ab"
# verspricht nichts ueber lokale Einstellungen; CI-Ampel (check_ci_status -Hook, still bei Gruen), offene Zeilen des Befund-Eingangs, offene Funde des
# Backlogs (Format scripts/lib/backlog.ps1; eilige alle, sonst die juengsten -MaxFunde; Routinen melden dorthin), die Auslastung
# (scripts/dev/auslastung.ps1: GitHub wartet/laeuft/Plaetze, lokal frei und Platz fuer Sessions; Warnung unter -MinFreeGb: dann
# kein neues lokales Substrat, keine weitere bauende Session, /leitung Abschnitt 2)
# und der letzte Lauf der geplanten Aufgabe prozess-check (Warnung ab 8 Tagen oder ohne Abschluss; scripts/lib/routine_run.ps1) und die Wach-Sperre
# (Warnung, wenn ihre Fehlerdatei .local/wait_guard_errors.log in den letzten 24 Stunden beschrieben wurde: der Hook ist ausgefallen, sonst sieht es niemand).
# Vertrag: Exit-Code immer 0 -- ein Fehler-Exit bricht das Laden des ganzen Skills ab (Claude-Code-Doku "skills",
# Abschnitt "Inject dynamic context"); jeder Teil faengt seine Fehler selbst und meldet sie als Zeile.
#
# Usage:  .\scripts\dev\lage.ps1            Sperren + Merge-Reihenfolge (jede Session)
#         .\scripts\dev\lage.ps1 -Lead      volle Lage der Leitung
#         Quellen-Parameter (-StandFile, -BefundFile, -BacklogFile, -WatchScript, -CiScript, -AuslastungScript, -GitRoot, -FreeGb, -AppRoot, -TaskDir, -WaitLog) nur fuer den Test: scripts/dev/lage_test.ps1.
param(
    [switch]$Lead,
    [string]$StandFile, [string]$BefundFile, [string]$BacklogFile, [string]$WatchScript, [string]$CiScript, [string]$GitRoot, [string]$AppRoot, [string]$TaskDir, [string]$WaitLog, [string]$AuslastungScript,
    [int]$WarnKb = 15, [int]$MaxLines = 40, [int]$MaxFunde = 15, [double]$MinFreeGb = 2.5, [double]$FreeGb = -1
)

$ErrorActionPreference = 'Stop'
trap { Write-Output "FEHLER im Lage-Skript: $($_.Exception.Message)"; exit 0 }
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)

$main = $null
if (-not ($StandFile -and $BefundFile -and $GitRoot)) {
    try { $main = Split-Path -Parent ((git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir).Trim()) } catch { $main = $null }
}
if (-not $StandFile -and $main) { $StandFile = Join-Path $main '.claude\plans\leitung-stand.md' }
if (-not $BefundFile -and $main) { $BefundFile = Join-Path $main '.local\befund-eingang.md' }
if (-not $BacklogFile -and $main) { $BacklogFile = Join-Path $main '.local\BACKLOG.md' }
if (-not $GitRoot -and $main) { $GitRoot = $main }
if (-not $WaitLog -and $main) { $WaitLog = Join-Path $main '.local\wait_guard_errors.log' }
if (-not $WatchScript) { $WatchScript = Join-Path $PSScriptRoot 'session_watch.ps1' }
if (-not $CiScript) { $CiScript = Join-Path $PSScriptRoot '..\check_ci_status.ps1' }
if (-not $AuslastungScript) { $AuslastungScript = Join-Path $PSScriptRoot 'auslastung.ps1' }

# Ueberschrift genau so oder mit Klammerzusatz (Vorlage /leitung Abschnitt 5); "## " in einem Code-Block ist keine Ueberschrift.
function Get-Section([string[]]$lines, [string]$head) {
    $out = @(); $in = $false; $fence = $false
    $re = '^## ' + [regex]::Escape($head) + '(\s+\(.*\))?\s*$'
    foreach ($l in $lines) {
        if ($l -match '^\s*```') { $fence = -not $fence }
        if (-not $fence -and $l -match '^## ') { $in = $l -match $re; continue }
        if ($in -and $l.Trim()) { $out += $l }
    }
    ,$out
}

function Write-Capped([string[]]$lines) {
    if (-not $lines.Count) { Write-Output '(leer)'; return }
    $lines | Select-Object -First $MaxLines | ForEach-Object { Write-Output $_ }
    if ($lines.Count -gt $MaxLines) { Write-Output "... ($($lines.Count - $MaxLines) weitere Zeilen in der Stand-Datei)" }
}

# Fremdes Skript in eigenem Prozess: Exit-Code und Throw bleiben dort; Ausgabe zaehlt, Exit-Code nicht.
function Invoke-Part([string]$label, [string]$path, [string[]]$extra) {
    Write-Output "### $label"
    try {
        $exe = (Get-Process -Id $PID).Path
        $o = & $exe -NoProfile -ExecutionPolicy Bypass -File $path @extra 2>&1 | Out-String
        if ($o.Trim()) { Write-Output $o.TrimEnd() } else { Write-Output '(keine Meldung)' }
    } catch { Write-Output "nicht lesbar: $($_.Exception.Message)" }
    $global:LASTEXITCODE = 0
}

# Die Haken laden Sperr-Dateien so, wie sie im Haupt-Ordner auf der Platte liegen: Eine Abweichung von HEAD gilt sofort fuer alle
# Sessions, ohne Commit, ratchet und Anfrage. Nur melden. Die Zone kommt aus config/process.json von HEAD, damit eine geaenderte oder
# geloeschte Ablauf-Datei auf der Platte die Meldung nicht abschaltet.
# Rueckgabe: Lines (Abschnitt, Rot zuerst) und Head (Zeile "vorspulen" fuer den Kopf der Lage: Bis dahin laden alle Sessions alte Sperren).
function Get-LockFileState {
    $out = [System.Collections.Generic.List[string]]::new(); $head = [System.Collections.Generic.List[string]]::new()
    try {
        . (Join-Path $PSScriptRoot '..\lib\process.ps1')
        $zoneText = (& git -C $GitRoot show 'HEAD:config/process.json' 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or -not $zoneText) { throw 'config/process.json in HEAD nicht lesbar' }
        $pdef = $zoneText | ConvertFrom-Json
        $raw = (& git -C $GitRoot status --porcelain=v1 -z --untracked-files=all 2>$null) -join ''
        if ($LASTEXITCODE -ne 0) { throw 'git status nicht lesbar' }
        $tok = @($raw -split "`0" | Where-Object { $_ })
        $paths = [System.Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $tok.Count; $i++) {
            $paths.Add($tok[$i].Substring(3))
            # Umbenannt oder kopiert: der alte Name folgt als eigener Eintrag.
            if ($tok[$i].Substring(0, 2) -match '[RC]' -and $i + 1 -lt $tok.Count) { $i++; $paths.Add($tok[$i]) }
        }
        # Ein Pfad, den Test-ProtectedPath nicht beurteilen kann, zaehlt als Sperr-Datei.
        $defs = @($pdef)
        $inZone = { param([string]$p) foreach ($d in $defs) { try { if (Test-ProtectedPath $p $d) { return $true } } catch { return $true } }; return $false }
        $list = { param($h) (($h | Select-Object -First 10) -join ', ') + $(if ($h.Count -gt 10) { ' ...' } else { '' }) }
        $red = [System.Collections.Generic.List[string]]::new(); $rest = [System.Collections.Generic.List[string]]::new()
        $hits = @($paths | Select-Object -Unique | Where-Object { & $inZone $_ })
        if ($hits.Count) {
            $red.Add(("ROT: {0} Sperr-Datei(en) weichen im Haupt-Ordner von HEAD ab und gelten so schon fuer alle Sessions: {1}. Ansehen: git -C <haupt-ordner> diff HEAD -- <datei>; eine gewollte Aenderung kommt ueber einen Zweig und main." -f $hits.Count, (& $list $hits)))
        } else { $rest.Add('(keine Sperr-Datei weicht von HEAD ab)') }
        # Abgleich mit origin/main ohne fetch: Ein lokaler Commit auf main oder ein anderer Zweig laedt fuer alle Sessions Sperren, die auf
        # origin/main nicht stehen, bei sauberer Platte. Drei Punkte trennen die Ursache: origin/main...HEAD sind nur die eigenen
        # Aenderungen seit dem gemeinsamen Stand (rot), HEAD...origin/main nur die neuen auf origin/main (vorspulen, nicht rot).
        try {
            $null = & git -C $GitRoot rev-parse --verify --quiet 'refs/remotes/origin/main^{commit}' 2>$null
            if ($LASTEXITCODE -ne 0) { throw 'origin/main fehlt' }
            # Was origin/main neu in die Zone nimmt, ist dort schon eine Sperre: die Zone von origin/main zaehlt mit.
            $oz = (& git -C $GitRoot show 'refs/remotes/origin/main:config/process.json' 2>$null) -join "`n"
            if ($LASTEXITCODE -eq 0 -and $oz) { try { $defs += ($oz | ConvertFrom-Json) } catch { } }
            $diffNames = {
                param([string]$range)
                $n = @(& git -C $GitRoot diff --name-only --no-renames -z $range 2>$null)
                if ($LASTEXITCODE -ne 0) { throw "git diff $range nicht lesbar" }
                return , @(($n -join '') -split "`0" | Where-Object { $_ } | Select-Object -Unique | Where-Object { & $inZone $_ })
            }
            $own = & $diffNames 'refs/remotes/origin/main...HEAD'
            $new = & $diffNames 'HEAD...refs/remotes/origin/main'
            if ($own.Count) {
                $br = "$(& git -C $GitRoot rev-parse --abbrev-ref HEAD 2>$null)".Trim()
                $red.Add(("ROT: {0} Sperr-Datei(en) sind im Haupt-Ordner (Zweig {1}) committet, aber nicht auf origin/main, und gelten so schon fuer alle Sessions: {2}. Ansehen: git -C <haupt-ordner> log origin/main..HEAD -- <datei>; eine gewollte Aenderung kommt ueber einen Zweig und main." -f $own.Count, $br, (& $list $own)))
            } else { $rest.Add('(keine eigene Sperr-Aenderung gegenueber origin/main)') }
            if ($new.Count) {
                $head.Add(("ACHTUNG: Hauptstand hat neue Sperren, im Haupt-Ordner noch nicht geladen: vorspulen. Bis dahin laden alle Sessions die alten Fassungen. Befehle: git -C <haupt-ordner> fetch origin main; git -C <haupt-ordner> merge --ff-only origin/main. {0} Datei(en): {1}" -f $new.Count, (& $list $new)))
            }
        } catch { $rest.Add("Abgleich mit origin/main nicht beurteilbar: $($_.Exception.Message)") }
        # Rot zuerst, damit die erste Zeile des Abschnitts nie "keine Abweichung" sagt, wenn eine besteht.
        foreach ($l in @($red) + @($rest)) { $out.Add($l) }
    } catch { $out.Add("Sperr-Dateien im Haupt-Ordner nicht beurteilbar: $($_.Exception.Message)") }
    $global:LASTEXITCODE = 0
    return [pscustomobject]@{ Lines = @($out); Head = @($head) }
}

$lockState = if ($Lead) { Get-LockFileState } else { [pscustomobject]@{ Lines = @(); Head = @() } }
Write-Output "## Lage ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))"
foreach ($l in $lockState.Head) { Write-Output $l }
try {
    if (-not $StandFile -or -not (Test-Path -LiteralPath $StandFile -PathType Leaf)) {
        Write-Output 'keine Stand-Datei: es gibt keine Leitung (/coordinate Abschnitt 2).'
    } else {
        $kb = (Get-Item -LiteralPath $StandFile).Length / 1KB
        $size = '{0:N1} KB' -f $kb
        if ($kb -gt $WarnKb) {
            Write-Output "Stand-Datei $size -- WARNUNG: ueber $WarnKb KB. Datiertes (Verlauf, erledigte Merges, Verbesserungen) gehoert ins Tagebuch .claude/plans/leitung-journal.md (/leitung Abschnitt 5)."
        } else { Write-Output "Stand-Datei $size" }
        $lines = [IO.File]::ReadAllText($StandFile, $Utf8) -split "\r?\n"
        Write-Output '### Sperren'
        Write-Capped (Get-Section $lines 'Sperren')
        Write-Output '### Merge-Reihenfolge'
        Write-Capped (Get-Section $lines 'Merge-Reihenfolge')
    }
} catch { Write-Output "Stand-Datei nicht lesbar: $($_.Exception.Message)" }

if ($Lead) {
    Write-Output '### Sprint-Ende'
    try {
        . (Join-Path $PSScriptRoot '..\lib\sprint_end_data.ps1')
        $root = if ($main) { $main } else { $GitRoot }
        $notice = Get-SprintEndNoticeLine $root $StandFile
        Write-Output $(if ($notice) { $notice } else { '(nicht fällig)' })
    } catch { Write-Output "Sprint-Ende nicht lesbar: $($_.Exception.Message)" }
    Write-Output '### Prozess-Check (wöchentliche Messung des Entwicklungstempos)'
    try {
        . (Join-Path $PSScriptRoot '..\lib\routine_run.ps1')
        Write-Output (Get-RoutineRunNotice 'prozess-check' 8 $AppRoot $TaskDir)
    } catch { Write-Output "Prozess-Check nicht lesbar: $($_.Exception.Message)" }
    # Wach-Sperre: still, solange die Fehlerdatei fehlt oder seit 24 Stunden nicht beschrieben wurde.
    try {
        if ($WaitLog -and (Test-Path -LiteralPath $WaitLog -PathType Leaf) -and ((Get-Date) - (Get-Item -LiteralPath $WaitLog).LastWriteTime).TotalHours -lt 24) {
            $wl = @(Get-Content -LiteralPath $WaitLog | Where-Object { $_.Trim() })
            Write-Output '### Wach-Sperre'
            Write-Output ("WARNUNG: die Wach-Sperre (.claude/hooks/enforce_wait_bound.ps1) ist in den letzten 24 Stunden ausgefallen ({0} Zeilen in .local/wait_guard_errors.log), zuletzt: {1}" -f $wl.Count, $(if ($wl.Count) { $wl[-1] } else { '(leer)' }))
        }
    } catch { Write-Output "Wach-Sperre: Fehlerdatei nicht lesbar: $($_.Exception.Message)" }
    $ausArgs = @('-ReserveGb', "$MinFreeGb"); if ($FreeGb -ge 0) { $ausArgs += @('-FreeGb', "$FreeGb") }
    Invoke-Part 'Auslastung' $AuslastungScript $ausArgs
    Invoke-Part 'Lagebild der Unter-Sessions' $WatchScript @('-Titles')
    Write-Output '### git status (Haupt-Checkout)'
    try {
        # Erst ganz lesen, dann kappen: Select-Object -First beendet git vorzeitig und verfaelscht den Exit-Code.
        $g = @(& git -C $GitRoot status -sb 2>&1)
        if ($LASTEXITCODE -ne 0) { Write-Output 'git status nicht lesbar' }
        else {
            $g | Select-Object -First 15 | ForEach-Object { Write-Output "$_" }
            if ($g.Count -gt 15) { Write-Output "... ($($g.Count - 15) weitere Zeilen)" }
        }
    } catch { Write-Output 'git status nicht lesbar' }
    $global:LASTEXITCODE = 0
    # Ein fremder core.worktree lenkt git in jedem Ordner ohne eigenen Eintrag auf diesen Ordner; nur melden, entfernen tut git_config_guard.
    Write-Output '### Gemeinsame git-Konfiguration'
    try {
        . (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
        $c = Get-SharedWorktreeConfig $GitRoot
        Write-Output $(if ($c.Value) { "ROT: core.worktree = $($c.Value) in $($c.ConfigPath); entfernen: .\scripts\git_config_guard.ps1" }
            elseif ($c.Skipped) { "(nicht beurteilt: $($c.Skipped))" } else { '(kein fremder core.worktree)' })
    } catch { Write-Output "Gemeinsame git-Konfiguration nicht lesbar: $($_.Exception.Message)" }
    $global:LASTEXITCODE = 0
    Write-Output '### Sperr-Dateien im Haupt-Ordner'
    foreach ($l in $lockState.Lines) { Write-Output $l }
    $global:LASTEXITCODE = 0
    Invoke-Part 'CI-Ampel (still = gruen)' $CiScript @('-Hook')
    Write-Output '### Befund-Eingang: offen'
    try {
        if ($BefundFile -and (Test-Path -LiteralPath $BefundFile -PathType Leaf)) {
            $rows = @([IO.File]::ReadAllText($BefundFile, $Utf8) -split "\r?\n" | Where-Object { $_ -match '\|\s*neu\b[^|]*\|\s*$' })
            if ($rows.Count) { $rows | ForEach-Object { Write-Output $_ } } else { Write-Output '(nichts neu)' }
        } else { Write-Output '(kein Befund-Eingang)' }
    } catch { Write-Output "Befund-Eingang nicht lesbar: $($_.Exception.Message)" }
    Write-Output '### Backlog: offene Funde'
    try {
        if ($BacklogFile -and (Test-Path -LiteralPath $BacklogFile -PathType Leaf)) {
            . (Join-Path $PSScriptRoot '..' 'lib' 'backlog.ps1')
            $funde = @(Read-BacklogEntries $BacklogFile | Where-Object Art -EQ 'Fund')
            $eil = @($funde | Where-Object Urgent)
            $rest = @($funde | Where-Object { -not $_.Urgent })
            # Angehaengt wird unten: die letzten Zeilen sind die juengsten.
            $eil | ForEach-Object { Write-Output $_.Line }
            $rest | Select-Object -Last $MaxFunde | ForEach-Object { Write-Output $_.Line }
            if ($rest.Count -gt $MaxFunde) { Write-Output "... dazu $($rest.Count - $MaxFunde) aeltere (scripts/dev/backlog_show.ps1)" }
            if (-not $funde.Count) { Write-Output '(keine offenen Funde)' }
        } else { Write-Output '(kein Backlog)' }
    } catch { Write-Output "Backlog nicht lesbar: $($_.Exception.Message)" }
}
exit 0
