#Requires -Version 7.6
# routine_run.ps1 -- liest aus den App-Session-Dateien, wann eine geplante Aufgabe zuletzt lief und ob der Lauf zu Ende kam.
# Nutzer: scripts/dev/lage.ps1 (Warnung fuer prozess-check). Nur lesend.
# Quelle: Jeder Lauf einer geplanten Aufgabe ist eine eigene Session; ihre Datei traegt "scheduledTaskId", "createdAt" und
# "completedTurns" (internes Format ohne Zusage). Ein Befund-Titel (🔔) steht nur bei Befund, die Session gibt es immer: darum
# zaehlt die Session, nicht der Titel. Fehlt die Quelle ganz (fremder Rechner, CI), sagt die Meldung das und urteilt nicht.
# Rueckgabe: Text (eine Zeile); beginnt bei Handlungsbedarf mit WARNUNG.

function Get-RoutineRunNotice([string]$TaskId, [int]$MaxAgeDays = 8, [string]$AppRoot, [string]$TaskDir) {
    if (-not $AppRoot) { $AppRoot = Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_*\claude-code-sessions' }
    if (-not $TaskDir) { $TaskDir = Join-Path $HOME ".claude\scheduled-tasks\$TaskId" }
    $files = @(Get-ChildItem -Path (Join-Path $AppRoot '*\*\local_*.json') -File -ErrorAction SilentlyContinue)
    if (-not $files.Count) {
        return "Quelle fehlt: keine App-Session-Dateien gefunden (anderer Rechner oder CI?). Ob $TaskId zuletzt lief, ist nicht pruefbar; Berichte pruefen: Artefakt-Liste (Titel 'Prozess-Check <Datum>')."
    }
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $runs = @()
    foreach ($f in $files) {
        try {
            # Erst als Text filtern: Die Dateien sind gross, geparst wird nur, was die Aufgaben-ID enthaelt.
            if (-not [System.IO.File]::ReadAllText($f.FullName, $utf8).Contains($TaskId, [StringComparison]::Ordinal)) { continue }
            $doc = [System.Text.Json.JsonDocument]::Parse([System.ReadOnlyMemory[byte]]::new([System.IO.File]::ReadAllBytes($f.FullName)), [System.Text.Json.JsonDocumentOptions]::new())
        } catch { continue }
        try {
            $r = $doc.RootElement
            $v = [System.Text.Json.JsonElement]::new()
            if (-not ($r.TryGetProperty('scheduledTaskId', [ref]$v) -and $v.ValueKind -eq 'String' -and $v.GetString() -ceq $TaskId)) { continue }
            $created = $null; $v = [System.Text.Json.JsonElement]::new()
            if ($r.TryGetProperty('createdAt', [ref]$v) -and $v.ValueKind -eq 'Number') { $created = [DateTimeOffset]::FromUnixTimeMilliseconds($v.GetInt64()).LocalDateTime }
            if (-not $created) { continue }
            $turns = 0; $v = [System.Text.Json.JsonElement]::new()
            if ($r.TryGetProperty('completedTurns', [ref]$v) -and $v.ValueKind -eq 'Number') { $turns = $v.GetInt32() }
            $runs += [pscustomobject]@{ Created = $created; Turns = $turns }
        } finally { $doc.Dispose() }
    }
    $now = Get-Date
    if (-not $runs.Count) {
        if (-not (Test-Path -LiteralPath $TaskDir -PathType Container)) { return "WARNUNG: die geplante Aufgabe $TaskId ist auf diesem Rechner nicht angelegt ($TaskDir fehlt)." }
        $since = (Get-Item -LiteralPath $TaskDir).CreationTime
        if (($now - $since).TotalDays -le $MaxAgeDays) { return "noch kein Lauf von $TaskId (Aufgabe seit $($since.ToString('dd.MM.')) angelegt, erster Lauf steht aus)" }
        return "WARNUNG: $TaskId ist seit $($since.ToString('dd.MM.')) angelegt und lief noch nie."
    }
    $last = $runs | Sort-Object Created -Descending | Select-Object -First 1
    $age = ($now - $last.Created).TotalDays
    $when = $last.Created.ToString('dd.MM. HH:mm')
    $problems = @()
    if ($age -gt $MaxAgeDays) { $problems += ('letzter Lauf {0} ist {1:N0} Tage her (Grenze {2})' -f $when, $age, $MaxAgeDays) }
    # Ein Lauf ohne abgeschlossenen Zug, der nicht mehr frisch ist, ist gescheitert oder abgebrochen.
    if ($last.Turns -lt 1 -and ($now - $last.Created).TotalHours -gt 3) { $problems += "der Lauf vom $when kam nie zu Ende (gescheitert oder abgebrochen)" }
    if ($problems.Count) { return "WARNUNG: $TaskId -- $($problems -join '; ')." }
    if ($last.Turns -lt 1) { return ('{0} laeuft gerade oder startete eben ({1})' -f $TaskId, $when) }
    return ('{0} lief zuletzt {1} (vor {2:N1} Tagen), Zug abgeschlossen' -f $TaskId, $when, $age)
}
