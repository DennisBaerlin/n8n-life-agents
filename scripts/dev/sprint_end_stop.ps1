#Requires -Version 7.6
# sprint_end_stop.ps1 -- Stop-Hook der Leit-Session, Auffangnetz zur Sperre .claude/hooks/sprint_end_guard.ps1: Aufhoeren, ein getipptes
# /clear oder eine neue Leitung loesen keine der gesperrten Handlungen aus. Steht ein Sprint-Ende an (neuer stabiler Tag, Zeile
# Sprint-Ende: oder frischer Stand mit Uebergabe:, solange sich die neue Leitung noch nicht angemeldet hat) und ist Schritt 6 (Archiv) oder 7 (Uebergabe-Memory) offen, haelt der Hook das
# Zug-Ende einmal je Zug an und nennt die offenen Schritte samt Pruefbefehl (Logik: scripts/lib/sprint_end.ps1, Get-SprintEndStopReason).
# Billige Pruefung (Stand, Tagebuch, Archiv-Dateien, Tags, Memory-Ordner; kein Docker, kein Netz). Nur in der Leit-Session
# (CLAUDE_CODE_HOST_SESSION_ID = Zeile 1 von .claude/lead_session.txt im Haupt-Checkout); still bei Fehlern.
# Usage (Hook):  pwsh -NoProfile -File scripts/dev/sprint_end_stop.ps1   (JSON auf stdin)
#        (Test): -Force -DataScript <datei> -CheckCommand <text>   ohne Leitungs-Abgleich und ohne stop_hook_active-Pruefung
# Ausgabe beim Anhalten: {"decision":"block","reason":...}. Exit 0. Test: scripts/dev/sprint_end_stop_test.ps1.
param([switch]$Force, [string]$DataScript, [string]$CheckCommand)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_data.ps1')

try {
    $main = Get-OwnerMainRoot $PSScriptRoot
    if (-not $Force) {
        $in = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() | ConvertFrom-Json
        if ($in.stop_hook_active -eq $true) { exit 0 }
        $leadFile = Join-Path $main '.claude\lead_session.txt'
        if (-not (Test-Path -LiteralPath $leadFile)) { exit 0 }
        $lead = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
        if (-not $lead -or $lead -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
    }
    if (-not $CheckCommand) { $CheckCommand = "& '" + (Join-Path $main 'scripts\dev\sprint_end_check.ps1') + "'" }
    $data = if ($DataScript) { & $DataScript } else { Get-SprintEndCheapData $main }
    $reason = Get-SprintEndStopReason (Invoke-SprintEndCheap $data) $CheckCommand
    if ($reason) { @{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress }
} catch { }
exit 0
