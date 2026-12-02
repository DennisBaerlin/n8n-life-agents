#Requires -Version 7.6
# lage.ps1 -- Lage beim Laden von /coordinate und /leitung, eingespielt per !`...` im Skill (laeuft vor dem Modell, ohne
# PreToolUse-Hooks, deshalb nur lesend). Ohne -Lead: Groesse der Stand-Datei (Warnung ueber -WarnKb) plus die Abschnitte
# `## Sperren` und `## Merge-Reihenfolge`. Mit -Lead dazu Lagebild der Unter-Sessions (session_watch), git status des
# Haupt-Checkouts, CI-Ampel (check_ci_status -Hook, still bei Gruen), offene Zeilen des Befund-Eingangs und freien
# Speicher (Warnung unter -MinFreeGb: dann kein neues lokales Substrat, keine weitere bauende Session, /leitung Abschnitt 2)
# und der letzte Lauf der geplanten Aufgabe prozess-check (Warnung ab 8 Tagen oder ohne Abschluss; scripts/lib/routine_run.ps1) und die Wach-Sperre\n# (Warnung, wenn ihre Fehlerdatei .local/wait_guard_errors.log in den letzten 24 Stunden beschrieben wurde: der Hook ist ausgefallen, sonst sieht es niemand).
# Vertrag: Exit-Code immer 0 -- ein Fehler-Exit bricht das Laden des ganzen Skills ab (Claude-Code-Doku "skills",
# Abschnitt "Inject dynamic context"); jeder Teil faengt seine Fehler selbst und meldet sie als Zeile.
#
# Usage:  .\scripts\dev\lage.ps1            Sperren + Merge-Reihenfolge (jede Session)
#         .\scripts\dev\lage.ps1 -Lead      volle Lage der Leitung
#         Quellen-Parameter (-StandFile, -BefundFile, -WatchScript, -CiScript, -GitRoot, -FreeGb, -AppRoot, -TaskDir, -WaitLog) nur fuer den Test: scripts/dev/lage_test.ps1.
param(
    [switch]$Lead,
    [string]$StandFile, [string]$BefundFile, [string]$WatchScript, [string]$CiScript, [string]$GitRoot, [string]$AppRoot, [string]$TaskDir, [string]$WaitLog,
    [int]$WarnKb = 15, [int]$MaxLines = 40, [double]$MinFreeGb = 2.5, [double]$FreeGb = -1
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
if (-not $GitRoot -and $main) { $GitRoot = $main }
if (-not $WaitLog -and $main) { $WaitLog = Join-Path $main '.local\wait_guard_errors.log' }
if (-not $WatchScript) { $WatchScript = Join-Path $PSScriptRoot 'session_watch.ps1' }
if (-not $CiScript) { $CiScript = Join-Path $PSScriptRoot '..\check_ci_status.ps1' }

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

Write-Output "## Lage ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))"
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
    Write-Output '### Freier Speicher'
    try {
        if ($FreeGb -lt 0) { $FreeGb = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB }
        $mem = '{0:N1} GB frei' -f $FreeGb
        if ($FreeGb -lt $MinFreeGb) { Write-Output "$mem -- WARNUNG: unter $MinFreeGb GB. Kein neues lokales Substrat, keine weitere bauende Session; Prueflaeufe auf GitHub." }
        else { Write-Output $mem }
    } catch { Write-Output "Speicher nicht lesbar: $($_.Exception.Message)" }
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
    Invoke-Part 'CI-Ampel (still = gruen)' $CiScript @('-Hook')
    Write-Output '### Befund-Eingang: offen'
    try {
        if ($BefundFile -and (Test-Path -LiteralPath $BefundFile -PathType Leaf)) {
            $rows = @([IO.File]::ReadAllText($BefundFile, $Utf8) -split "\r?\n" | Where-Object { $_ -match '\|\s*neu\b[^|]*\|\s*$' })
            if ($rows.Count) { $rows | ForEach-Object { Write-Output $_ } } else { Write-Output '(nichts neu)' }
        } else { Write-Output '(kein Befund-Eingang)' }
    } catch { Write-Output "Befund-Eingang nicht lesbar: $($_.Exception.Message)" }
}
exit 0
