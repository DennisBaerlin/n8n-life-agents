#Requires -Version 5.1
# answer_guard.ps1 -- Stop-Hook der Leit-Session (Owner-Charta 8): haelt eine Antwort an, die einen Owner-Befehl ohne eigenen
# einzeiligen ```powershell-Block nennt, auf eine Vorschau verweist, die der Zug nicht geoeffnet hat, oder Warten ankuendigt
# (bzw. ein GitHub-Lauf auf integ/*, main oder einem Tag laeuft), ohne dass eine Hintergrund-Aufgabe dieser Session lebt
# oder unter "Wartet auf dich" einen echten Punkt nennt, ohne im Zug eine Karte oder PushNotification zu schicken
# (Regeln 1 bis 4: scripts/lib/answer_guard.ps1). Liest das Protokoll aus transcript_path (Hook-Eingabe auf stdin). Nur in der Leit-Session
# (CLAUDE_CODE_HOST_SESSION_ID = Zeile 1 von .claude/lead_session.txt im Haupt-Checkout); still bei Fehlern. Haelt nur einmal je
# Zug an (stop_hook_active): Die Meldung sagt, was fehlt, die Korrektur folgt im selben Zug.
# Usage (Hook):  powershell -NoProfile -File scripts/dev/answer_guard.ps1   (JSON auf stdin)
#        (Test): -Transcript <datei> -Force   prueft ohne Leitungs-Abgleich und ohne GitHub-Abfrage;
#                -Ci yes|no setzt die GitHub-Abfrage fest (Regel 3 B), sonst fragt nur die Leitung GitHub (8 s Zeitgrenze)
# Ausgabe beim Anhalten: {"decision":"block","reason":...}. Exit 0. Test: scripts/dev/answer_guard_test.ps1.
param([string]$Transcript, [switch]$Force, [ValidateSet('', 'yes', 'no')][string]$Ci = '')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')

try {
    $path = $Transcript
    if (-not $Force) {
        $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
        if ($in.stop_hook_active -eq $true) { exit 0 }
        $path = [string]$in.transcript_path
        $gcd = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
        $leadFile = Join-Path (Split-Path -Parent ([string]$gcd).Trim()) '.claude\lead_session.txt'
        if (-not (Test-Path -LiteralPath $leadFile)) { exit 0 }
        $lead = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
        if (-not $lead -or $lead -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { exit 0 }
    $lines = [System.IO.File]::ReadAllLines($path, [System.Text.UTF8Encoding]::new($false))
    $turn = Get-AnswerTurn $lines
    $live = @(Get-LiveBackgroundTasks $lines)
    $ciBusy = if ($Ci -eq 'yes') { { $true } } elseif ($Ci -eq 'no' -or $Force) { { $false } } else { { Test-GitHubRunBusy } }
    $bad = @(Test-AnswerRules $turn.Answer $turn.Tools $live $ciBusy)
    if ($bad.Count) {
        @{ decision = 'block'; reason = ('ANTWORT-SPERRE (Owner-Charta 8): ' + ($bad -join ' ')) } | ConvertTo-Json -Compress
    }
} catch { }
exit 0
