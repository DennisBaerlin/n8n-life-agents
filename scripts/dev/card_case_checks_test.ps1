#Requires -Version 7.6
# Test der Foto-Pruefung in scripts/dev/lib/card_case_checks.ps1 (Test-CasePhotos, Test-ButtonPrefixes) mit erfundenen
# Mock-Telegram-Requests, ohne Test-Verbund: Knopf-Anfaenge (data) fuer erst im Lauf vergebene Frage-Ids, die festen Formen
# button/buttons und dass ein Foto mit Knoepfen ohne Erwartung rot bleibt.
# Usage:  .\scripts\dev\card_case_checks_test.ps1 [-LibPath <andere Fassung der Datei>]   (-LibPath: Gegenlauf gegen einen alten Stand)
# Exit-Code = Anzahl Fehler.
param([string]$LibPath = (Join-Path $PSScriptRoot 'lib\card_case_checks.ps1'))
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. $LibPath
$failed = 0
$chat = '880055071'
function New-Photo([string[]]$Data) {
    $kb = if ($Data.Count) { @(, @($Data | ForEach-Object { [pscustomobject]@{ text = 'x'; callback_data = $_ } })) } else { $null }
    [pscustomobject]@{ method = 'sendPhoto'; body = [pscustomobject]@{ chat_id = $chat; protect_content = 'true'; doc_png = $true
                                                                       reply_markup = $(if ($kb) { [pscustomobject]@{ inline_keyboard = $kb } }) } }
}
function Test-Case([string]$Name, $Expect, $Reqs, [bool]$Want) {
    $tc = [pscustomobject]@{ chat_id = $chat; expect_photos = $Expect }
    $got = try { [bool](Test-CasePhotos $tc @($Reqs) 6>$null) } catch { $false }
    if ($got -eq $Want) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name (erwartet $Want, war $got)" -ForegroundColor Red; $script:failed++ }
}
$followUp = New-Photo @('q:990202:help', 'q:990202:text')
Test-Case 'Anfaenge passen (laufende Frage-Id)'   ([pscustomobject]@{ count = 1; texts = 0; data = @('q:', 'q:') }) @($followUp) $true
Test-Case 'Anfang falsch'                        ([pscustomobject]@{ count = 1; texts = 0; data = @('q:', 'list:') }) @($followUp) $false
Test-Case 'ein Knopf zu viel'                     ([pscustomobject]@{ count = 1; texts = 0; data = @('q:') }) @($followUp) $false
Test-Case 'Knoepfe erwartet, Foto ohne'           ([pscustomobject]@{ count = 1; texts = 0; data = @('q:', 'q:') }) @(New-Photo @()) $false
Test-Case 'ohne Erwartung: Knoepfe am Foto rot'   ([pscustomobject]@{ count = 1; texts = 0 }) @($followUp) $false
Test-Case 'button am letzten Foto (fest)'         ([pscustomobject]@{ count = 2; button = 'list:finance:accounts'; texts = 0 }) @((New-Photo @()), (New-Photo @('list:finance:accounts'))) $true
Test-Case 'buttons je Foto (fest)'                ([pscustomobject]@{ count = 2; buttons = @('list:finance:accounts', 'list:finance:accounts'); texts = 0 }) @((New-Photo @('list:finance:accounts')), (New-Photo @('list:finance:accounts'))) $true
Test-Case 'Foto ohne Knopf, keine Erwartung'      ([pscustomobject]@{ count = 1; texts = 0 }) @(New-Photo @()) $true
Write-Host "card_case_checks_test: $failed Fehler."
exit $failed
