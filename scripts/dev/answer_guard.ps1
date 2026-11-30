#Requires -Version 5.1
# answer_guard.ps1 -- Stop-Hook der Leit-Session (Owner-Charta 8): haelt eine Antwort an, die einen Owner-Befehl ohne eigenen
# einzeiligen ```powershell-Block nennt oder auf eine Vorschau verweist, die der Zug nicht geoeffnet hat (Regeln:
# scripts/lib/answer_guard.ps1). Liest das Protokoll aus transcript_path (Hook-Eingabe auf stdin). Nur in der Leit-Session
# (CLAUDE_CODE_HOST_SESSION_ID = Zeile 1 von .claude/lead_session.txt im Haupt-Checkout); still bei Fehlern. Haelt nur einmal je
# Zug an (stop_hook_active): Die Meldung sagt, was fehlt, die Korrektur folgt im selben Zug.
# Usage (Hook):  powershell -NoProfile -File scripts/dev/answer_guard.ps1   (JSON auf stdin)
#        (Test): -Transcript <datei> -Force   prueft ohne Leitungs-Abgleich
# Ausgabe beim Anhalten: {"decision":"block","reason":...}. Exit 0. Test: scripts/dev/answer_guard_test.ps1.
param([string]$Transcript, [switch]$Force)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')
. (Join-Path $PSScriptRoot '..\lib\owner_vermerk.ps1')

try {
    $path = $Transcript
    if (-not $Force) {
        $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
        if ($in.stop_hook_active -eq $true) { exit 0 }
        $path = [string]$in.transcript_path
        $main = Get-OwnerMainRoot (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        $leadFile = Join-Path $main '.claude\lead_session.txt'
        if (-not (Test-Path -LiteralPath $leadFile)) { exit 0 }
        $lead = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
        if (-not $lead -or $lead -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { exit 0 }
    $turn = Get-AnswerTurn ([System.IO.File]::ReadAllLines($path, [System.Text.UTF8Encoding]::new($false)))
    $bad = @(Test-AnswerRules $turn.Answer $turn.Tools)
    if ($bad.Count) {
        @{ decision = 'block'; reason = ('ANTWORT-SPERRE (Owner-Charta 8): ' + ($bad -join ' ')) } | ConvertTo-Json -Compress
    }
} catch { }
exit 0
