#Requires -Version 7.6
# tg_caption_probe.ps1 -- Einmal-Probe gegen den ECHTEN Test-Bot (gratis, Telegram): nimmt editMessageCaption ohne
# reply_markup die Knoepfe eines geschuetzten Fotos weg, und bleibt der Schutz (has_protected_content)? Telegram dokumentiert
# beides nicht ausdruecklich; das Gateway-Relay (provisioning/llm_gateway/server.js, editMessageCaption) und der Knopf-Ausgang
# fuer Fotos offener Fragen (core.sub_mark_tapped) verlassen sich darauf.
# Ablauf: sendPhoto (1x1-PNG, protect_content, ein Knopf) an TEST_TELEGRAM_CHAT_ID -> editMessageCaption ohne reply_markup ->
# Antwort pruefen (kein reply_markup, has_protected_content) -> zweiter gleicher Edit (Erwartung 'message is not modified') ->
# deleteMessage. Mit -WithEmptyKeyboard prueft es stattdessen reply_markup {inline_keyboard: []} (Ersatzweg laut Plan).
# Voraussetzung: .env im Haupt-Checkout mit TEST_TELEGRAM_BOT_TOKEN und TEST_TELEGRAM_CHAT_ID (Test-Bot, nie der Prod-Bot); der
# Test-Chat bekommt kurz ein Testbild, das das Skript wieder loescht. Token geht nur in die URL der HTTPS-Anfrage (nie argv, nie Log).
#   .\scripts\dev\tg_caption_probe.ps1 [-WithEmptyKeyboard]
# Exit 0 = Knoepfe weg und Schutz geblieben; 1 = Probe fehlgeschlagen (Grund in der Ausgabe); 2 = .env ohne Test-Bot.
param([switch]$WithEmptyKeyboard)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $PSScriptRoot '..\lib\owner_machine.ps1')
. (Join-Path $PSScriptRoot '..\lib\dotenv.ps1')
$envFile = Join-Path (Get-MainCheckoutRoot $RepoRoot) '.env'
$vals = if (Test-Path $envFile) { Read-DotEnvValues $envFile } else { @{} }
$token = [string]$vals['TEST_TELEGRAM_BOT_TOKEN']; $chat = [string]$vals['TEST_TELEGRAM_CHAT_ID']
if ($token -notmatch '^\d{5,15}:[A-Za-z0-9_-]{30,64}$' -or $chat -notmatch '^-?\d{1,20}$') { Write-Host '.env: TEST_TELEGRAM_BOT_TOKEN/TEST_TELEGRAM_CHAT_ID fehlen.' -ForegroundColor Yellow; exit 2 }

Add-Type -AssemblyName System.Net.Http
$http = New-Object System.Net.Http.HttpClient
$base = "https://api.telegram.org/bot$token/"
function Invoke-Tg([string]$Method, $Content) {
    $r = $http.PostAsync($base + $Method, $Content).GetAwaiter().GetResult()
    $txt = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    return ($txt | ConvertFrom-Json)
}
function New-JsonContent($obj) { New-Object System.Net.Http.StringContent(($obj | ConvertTo-Json -Depth 8 -Compress), [System.Text.Encoding]::UTF8, 'application/json') }

$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==')
$mp = New-Object System.Net.Http.MultipartFormDataContent
$mp.Add((New-Object System.Net.Http.StringContent($chat)), 'chat_id')
$mp.Add((New-Object System.Net.Http.StringContent('true')), 'protect_content')
$mp.Add((New-Object System.Net.Http.StringContent('Probe (wird gleich geloescht)')), 'caption')
$mp.Add((New-Object System.Net.Http.StringContent('{"inline_keyboard":[[{"text":"Probe","callback_data":"probe"}]]}')), 'reply_markup')
$file = New-Object System.Net.Http.ByteArrayContent(, $png); $file.Headers.ContentType = 'image/png'
$mp.Add($file, 'photo', 'probe.png')
$sent = Invoke-Tg 'sendPhoto' $mp
if (-not $sent.ok) { Write-Host "sendPhoto abgelehnt: $($sent.description)" -ForegroundColor Red; exit 1 }
$mid = $sent.result.message_id
$edit = [ordered]@{ chat_id = $chat; message_id = $mid; caption = "<b>Probe</b>`n`n✓ markiert"; parse_mode = 'HTML' }
if ($WithEmptyKeyboard) { $edit['reply_markup'] = @{ inline_keyboard = @() } }
$ed = Invoke-Tg 'editMessageCaption' (New-JsonContent $edit)
$ed2 = Invoke-Tg 'editMessageCaption' (New-JsonContent $edit)
$del = Invoke-Tg 'deleteMessage' (New-JsonContent ([ordered]@{ chat_id = $chat; message_id = $mid }))
$fail = @()
if (-not $ed.ok) { $fail += "editMessageCaption abgelehnt: $($ed.description)" }
else {
    if ($ed.result.PSObject.Properties.Name -contains 'reply_markup' -and @($ed.result.reply_markup.inline_keyboard).Count -gt 0) { $fail += 'Knoepfe nach dem Edit noch da' }
    if ($ed.result.has_protected_content -ne $true) { $fail += 'has_protected_content nach dem Edit nicht true' }
}
if ($ed2.ok -or "$($ed2.description)" -notmatch 'message is not modified') { $fail += "zweiter Edit: erwartet 'message is not modified', bekam ok=$($ed2.ok) $($ed2.description)" }
if (-not $del.ok) { Write-Host "Hinweis: Testbild nicht geloescht ($($del.description)), bitte im Test-Chat von Hand loeschen." -ForegroundColor Yellow }
$mode = if ($WithEmptyKeyboard) { 'reply_markup leer' } else { 'ohne reply_markup' }
if ($fail.Count) { $fail | ForEach-Object { Write-Host "FAIL ($mode): $_" -ForegroundColor Red }; exit 1 }
Write-Host "OK ($mode): Knoepfe weg, Schutz bleibt, zweiter gleicher Edit = 'message is not modified'." -ForegroundColor Green
exit 0
