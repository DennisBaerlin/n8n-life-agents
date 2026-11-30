#Requires -Version 5.1
# answer_guard_test.ps1 -- Antwort-Regeln der Leit-Session (scripts/lib/answer_guard.ps1, Hook scripts/dev/answer_guard.ps1):
# Owner-Befehl ohne eigenen einzeiligen powershell-Block und Vorschau ohne Oeffnen im selben Zug halten an; mit Block bzw.
# Artifact/SendUserFile, ohne Befehl und mit Oeffnen in einem frueheren Zug (Gegenprobe) nicht. Erfundene Protokolle, kein Netz.
# Usage: .\scripts\dev\answer_guard_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')
$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}
function Bad([string]$Text, [object[]]$Tools = @()) { return @(Test-AnswerRules $Text $Tools) }
$f = '```'

Write-Host '(1) Owner-Befehl'
$cmd = '.\scripts\grant_owner_window.ps1'
Assert 'Befehl nur im Text: angehalten' ((Bad "Bitte oeffne das Fenster mit $cmd im Terminal.").Count -eq 1)
Assert 'Befehl nur inline: angehalten' ((Bad "Bitte ``$cmd`` ausfuehren.").Count -ge 1)
Assert 'Befehl im eigenen powershell-Block: frei' ((Bad "Bitte oeffne das Fenster:`n`n${f}powershell`n$cmd`n$f").Count -eq 0)
Assert 'Block mit zwei Befehlen zaehlt nicht' ((Bad "Bitte:`n`n${f}powershell`n$cmd`n.\scripts\set_no_push.ps1 -Off`n$f").Count -ge 1)
Assert 'Block in anderer Sprache zaehlt nicht' ((Bad "Bitte:`n`n${f}bash`n$cmd`n$f").Count -ge 1)
Assert 'Push-Sperre aufheben ohne Block: angehalten' ((Bad 'Dann set_no_push -Off im Terminal.').Count -eq 1)
Assert 'lifeagents-Befehl ohne Block: angehalten' ((Bad 'Auf dem Server lifeagents update starten.').Count -eq 1)
Assert 'zwei Befehle, einer ohne Block: einer gemeldet' ((Bad "Erst:`n`n${f}powershell`n$cmd`n$f`n`nDann lifeagents update.").Count -eq 1)
Assert 'ohne Befehl: frei' ((Bad 'Alles erledigt, die Tests sind gruen.').Count -eq 0)

Write-Host '(2) Vorschau'
$link = 'Vorschau: https://claude.ai/code/artifact/abc'
Assert 'Link ohne Oeffnen: angehalten' ((Bad $link).Count -eq 1)
Assert 'mit Artifact open: frei' ((Bad $link @(@{ Name = 'Artifact'; Action = 'open' })).Count -eq 0)
Assert 'mit Artifact publish: frei' ((Bad $link @(@{ Name = 'Artifact'; Action = '' })).Count -eq 0)
Assert 'mit SendUserFile: frei' ((Bad 'Datei vorher_nachher.png anbei' @(@{ Name = 'SendUserFile'; Action = '' })).Count -eq 0)
Assert 'Artifact list zaehlt nicht' ((Bad $link @(@{ Name = 'Artifact'; Action = 'list' })).Count -eq 1)
Assert 'vorschau.html ohne Oeffnen: angehalten' ((Bad 'Siehe vorschau.html im Ordner.').Count -eq 1)

Write-Host '(3) Zug aus dem Protokoll'
function J($o) { return ($o | ConvertTo-Json -Depth 8 -Compress) }
$userText = J @{ type = 'user'; message = @{ role = 'user'; content = 'mach die Vorschau' } }
$open = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'tool_use'; name = 'Artifact'; input = @{ action = 'open' } }) } }
$result = J @{ type = 'user'; message = @{ content = @(@{ type = 'tool_result'; content = 'ok' }) } }
$answer = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = $link }) } }
$side = J @{ type = 'assistant'; isSidechain = $true; message = @{ content = @(@{ type = 'tool_use'; name = 'SendUserFile'; input = @{} }) } }
$t = Get-AnswerTurn @($userText, $open, $result, $answer)
Assert 'Oeffnen im selben Zug erkannt' ($t.Answer -eq $link -and @($t.Tools).Count -eq 1 -and $t.Tools[0].Name -eq 'Artifact' -and $t.Tools[0].Action -eq 'open')
Assert 'Antwort = Text nach dem letzten Tool-Aufruf' ((Get-AnswerTurn @($userText, $answer, $open, $result)).Answer -eq '')
$t = Get-AnswerTurn @($open, $result, $userText, $answer)
Assert 'Oeffnen nur im frueheren Zug: angehalten (Gegenprobe)' (@($t.Tools).Count -eq 0 -and (Bad $t.Answer $t.Tools).Count -eq 1)
$t = Get-AnswerTurn @($userText, $side, $answer)
Assert 'Unter-Agent zaehlt nicht als Oeffnen' (@($t.Tools).Count -eq 0)

Write-Host '(4) Hook-Ausgabe'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ag_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.jsonl')
try {
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($userText, $answer), [System.Text.UTF8Encoding]::new($false))
    $o = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'answer_guard.ps1') -Transcript $tmp -Force | Out-String
    $j = $null; try { $j = $o | ConvertFrom-Json } catch { }
    Assert 'Hook haelt an: decision block mit Grund' ($j -and $j.decision -eq 'block' -and $j.reason -match 'ANTWORT-SPERRE')
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($userText, $open, $result, $answer), [System.Text.UTF8Encoding]::new($false))
    $o = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'answer_guard.ps1') -Transcript $tmp -Force | Out-String
    Assert 'Hook still bei richtiger Antwort' (-not $o.Trim())
} finally { Remove-Item $tmp -ErrorAction SilentlyContinue }

Write-Host "answer_guard_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
