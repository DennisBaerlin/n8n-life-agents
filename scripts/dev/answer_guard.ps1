#Requires -Version 7.6
# answer_guard.ps1 -- Stop-Hook der Leit-Session (Owner-Charta 8): haelt eine Antwort an, die einen Owner-Befehl ohne eigenen
# einzeiligen ```powershell-Block nennt, auf eine Vorschau verweist, die der Zug nicht geoeffnet hat, oder Warten ankuendigt
# (bzw. ein GitHub-Lauf auf main, einem Tag oder an einer Anfrage nach main laeuft), ohne dass eine Hintergrund-Aufgabe dieser Session lebt
# oder unter "Wartet auf dich" einen echten Punkt nennt, ohne im Zug eine Karte oder PushNotification zu schicken
# oder den Play-Knopf nicht im Schlusstext hat (Regeln 1 bis 6: scripts/lib/answer_guard.ps1). Liest das Protokoll aus transcript_path (Hook-Eingabe auf stdin). Nur in der Leit-Session
# (CLAUDE_CODE_HOST_SESSION_ID = angemeldete Leitung im Haupt-Checkout, scripts/lib/session_role.ps1); still bei Fehlern. Haelt nur einmal je
# Zug an (stop_hook_active): Die Meldung sagt, was fehlt, die Korrektur folgt im selben Zug; in dieser Korrekturrunde haelt er nur
# noch fuer den Play-Knopf an (Regel 6, hoechstens zweimal), merkt sich aber eine geschickte Karte/Push fuer den Owner-Punkt (Merker .local/answer_guard_merker_<session>.json, Regel 4).
# Usage (Hook):  pwsh -NoProfile -File scripts/dev/answer_guard.ps1   (JSON auf stdin)
#        (Test): -Transcript <datei> -Force   prueft ohne Leitungs-Abgleich und ohne GitHub-Abfrage;
#                -Ci yes|no setzt die GitHub-Abfrage fest (Regel 3 B), sonst fragt nur die Leitung GitHub (8 s Zeitgrenze);
#                -Memo <datei> setzt den Merker (ohne ihn gilt Regel 4 streng), -Active spielt die Korrekturrunde (stop_hook_active)
# Ausgabe beim Anhalten: {"decision":"block","reason":...}. Exit 0. Test: scripts/dev/answer_guard_test.ps1.
param([string]$Transcript, [switch]$Force, [ValidateSet('', 'yes', 'no')][string]$Ci = '', [string]$Memo, [switch]$Active)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')

try {
    $path = $Transcript
    $active = [bool]$Active
    $memoFile = $Memo
    if (-not $Force) {
        $in = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() | ConvertFrom-Json
        $active = ($in.stop_hook_active -eq $true)
        $path = [string]$in.transcript_path
        $gcd = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
        $mainRoot = Split-Path -Parent ([string]$gcd).Trim()
        . (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
        # LeadClaim: Die Regeln binden die Leitung zusaetzlich, sie gelten fuer jede Kennung, die eine Quelle als Leitung nennt.
        if (-not (Get-SessionRole -MainRoot $mainRoot -SessionId $env:CLAUDE_CODE_HOST_SESSION_ID).LeadClaim) { exit 0 }
        $lead = $env:CLAUDE_CODE_HOST_SESSION_ID
        # Merker je Session; die Kennung steht hier schon in einer Leitungs-Quelle (local_...), nie ein Pfadteil.
        if ($lead -match '^local_[0-9a-f-]+$') { $memoFile = Join-Path $mainRoot ".local\answer_guard_merker_$lead.json" }
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { exit 0 }
    $lines = [System.IO.File]::ReadAllLines($path, [System.Text.UTF8Encoding]::new($false))
    $turn = Get-AnswerTurn $lines
    if ($active) {
        # Korrekturrunde: nie anhalten, aber eine jetzt geschickte Karte/Push fuer den Owner-Punkt merken (sonst wuerde der
        # Folgezug dieselbe Meldung wieder verlangen, denn der erste Halt ist der einzige).
        $items = [regex]::Matches([string]$turn.AllText, $script:AnswerOwnerItemRx)
        if ($items.Count) {
            $last = $items[$items.Count - 1]
            $sent = @($turn.Tools | Where-Object { $script:AnswerNotifyTools -contains $_.Name }).Count -gt 0
            Update-OwnerItemMemo ($last.Groups[1].Value + $last.Groups[2].Value).Trim() $sent $memoFile (Get-Date)
        }
        # Der Play-Knopf (Regel 6) gilt auch in der Korrekturrunde; hoechstens zwei weitere Halte je Zug, damit sie nicht kreist.
        $halts = Get-GuardHaltCount $lines
        $again = @(Test-PlayButtonRule $turn.Answer $turn.AllText)
        if ($again.Count -and $halts -lt 3) { @{ decision = 'block'; reason = ('ANTWORT-SPERRE (Owner-Charta 8): ' + $again[0]) } | ConvertTo-Json -Compress }
        exit 0
    }
    $live = @(Get-LiveBackgroundTasks $lines)
    $ciBusy = if ($Ci -eq 'yes') { { $true } } elseif ($Ci -eq 'no' -or $Force) { { $false } } else { { Test-GitHubRunBusy } }
    $bad = @(Test-AnswerRules $turn.Answer $turn.Tools $live $ciBusy $memoFile (Get-Date) $turn.AllText)
    if ($bad.Count) {
        @{ decision = 'block'; reason = ('ANTWORT-SPERRE (Owner-Charta 8): ' + ($bad -join ' ')) } | ConvertTo-Json -Compress
    }
} catch { }
exit 0
