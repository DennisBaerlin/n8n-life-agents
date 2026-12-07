#Requires -Version 7.6
# notify_command_guard.ps1 -- PreToolUse-Hook fuer AskUserQuestion und PushNotification (Owner-Charta 8): Karten und Handy-Nachrichten
# zeigen keinen Play-Knopf, ein Befehl darin waere nur Text zum Abtippen. Steht ein Owner-Befehl im Text (Regel und Muster:
# Test-NotifyText in scripts/lib/answer_guard.ps1), lehnt der Hook den Aufruf ab; der Befehl gehoert als einzeiliger ```powershell-
# Block mit vollem Pfad in die Antwort. Gilt fuer jede Session; still bei Fehlern.
# Usage (Hook):  pwsh -NoProfile -File scripts/dev/notify_command_guard.ps1   (JSON auf stdin)
#        (Test): -Json '<Hook-Eingabe>'
# Ausgabe beim Ablehnen: hookSpecificOutput mit permissionDecision deny. Exit 0. Test: scripts/dev/answer_guard_test.ps1.
param([string]$Json)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')

try {
    if (-not $Json) { $Json = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() }
    $in = $Json | ConvertFrom-Json
    $ti = $in.tool_input
    $texts = @()
    if ($ti.PSObject.Properties['message']) { $texts += [string]$ti.message }
    foreach ($q in @($ti.questions)) {
        if (-not $q) { continue }
        $texts += [string]$q.question
        foreach ($o in @($q.options)) { if ($o) { $texts += [string]$o.label; $texts += [string]$o.description } }
    }
    $bad = @(Test-NotifyText ($texts -join "`n"))
    if ($bad.Count) {
        @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = ('PLAY-KNOPF-SPERRE (Owner-Charta 8): ' + ($bad -join ' ')) } } | ConvertTo-Json -Compress -Depth 4
    }
} catch { }
exit 0
