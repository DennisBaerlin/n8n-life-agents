#Requires -Version 7.6
# hitl_card_test.ps1 -- Bestaetigungs-Karten des Gates als Bild und ihr Schutz, gegen den Test-Verbund (Mock-Telegram, kein LLM, keine
# Kosten). Das Gate wird ueber den Test-Eingang gate-test gestartet, getippt wird wie ein Nutzer ueber den echten Eingang des
# Orchestrators (Invoke-HitlResume). Aeltere Gate-Faelle mit der Text-Fassung: hitl_gate_test.ps1.
# Die Faelle hk01 ff. tragen ihren Titel im Skript.
#
# Seiteneffekte: schaltet cards.confirm_picture fuer die Laufzeit ein und am Ende auf den vorigen Wert zurueck, paart Owner und Lena,
# haelt kurz den Bild-Maler an. Vorbedingung: enable_mock_telegram.ps1, .env mit TEST_HARNESS_SECRET.
# Usage:  .\scripts\dev\hitl_card_test.ps1 [-Timeout 30] [-Verbose] [-ForceAbortId <id>]
# Exit-Code = Anzahl Fehler.
param([int]$Timeout = 30, [string]$ForceAbortId, [switch]$Verbose)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
. "$PSScriptRoot\..\lib\dotenv.ps1"
Import-DotEnvVariables "$RepoRoot\.env"
. "$PSScriptRoot\test_n8n_state.ps1"
$conn = Get-TestN8nConnection; $N8nUrl = $conn.Url; $ApiKey = $conn.ApiKey; $Container = $conn.Container
if ([string]::IsNullOrWhiteSpace($TEST_HARNESS_SECRET)) { throw 'TEST_HARNESS_SECRET fehlt in .env.' }
$state = Get-TestN8nState
if (-not $state.mock_telegram) { throw 'Mock-Telegram nicht aktiv. Zuerst: .\scripts\dev\enable_mock_telegram.ps1' }
$mockPort = if ($state.mock_telegram.port) { $state.mock_telegram.port } else { 8089 }
$CardsContainer = "$((Get-TestN8nTarget -Container $Container).Project)-cards"
$gateWfId = ((Get-N8nWorkflows).data | Where-Object { $_.name -eq 'agent.tool_human_approval' } | Select-Object -First 1).id
$Owner = [string]$TestOwnerTelegramUid; $Member = '880055200'
$passed = 0; $failed = 0; $cases = @()

function Invoke-Sql([string]$Sql) {
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-q', '-c', $Sql)
    if ($r.Code -ne 0) { throw "SQL: $($r.Output -join ' ')" }
    ($r.Output -join "`n").Trim()
}
$seed = Invoke-TestN8nPsqlFile -Container $Container -HostFile "$RepoRoot\tests\fixtures\util_seed_test_fixtures.sql"
if ($seed.Code -ne 0) { throw "Fixture-Seed fehlgeschlagen: $($seed.Output -join "`n")" }
Invoke-Sql (Get-TestSenderPairingSql -ChatId ([long]$Member)) | Out-Null
Clear-HitlPending -Container $Container; Clear-ThinkingLease -Container $Container
$pictureBefore = Invoke-Sql "SELECT core.fn_config_require('core', 'cards', 'confirm_picture');"

function Set-Fail([string]$Query) { & docker exec $Container sh -c "curl -s 'http://127.0.0.1:$mockPort/__fail?$Query'" 2>$null | Out-Null }
function New-Summary([string]$Id, [string]$Kind = 'create', [string]$Note = '') {
    [ordered]@{ title = 'core.hitl.publish_plan'; card_kind = $Kind; repeat_key = "probe:$Id"; lines = @(
        [ordered]@{ label = 'core.label.name'; kind = 'text'; value = "Probe $Id $Note".Trim() }, [ordered]@{ label = 'core.label.note'; kind = 'text'; value = "marker $Id" }) }
}
function Start-Card([string]$Id, [string]$Chat = $Owner, [string]$Tier = '', $Summary = $null) {
    if ($null -eq $Summary) { $Summary = New-Summary $Id }
    Clear-MockTelegramRequests -Container $Container
    Clear-HitlPending -Container $Container -KeepPrompts   # wie eine neue Nachricht; die Karten davor bleiben (hk22, hk25-hk27)
    $script:base = Get-MaxExecId -WfId $gateWfId -BridgeUrl $N8nUrl -ApiKey $ApiKey
    Send-HarnessRequest -Uri "$N8nUrl/webhook/gate-test" -Headers @{ 'X-Test-Auth' = $TEST_HARNESS_SECRET } -Body @{ chat_id = $Chat; summary = $Summary; approval_tier = $Tier } -TimeoutSec 4
}
function Wait-Until([scriptblock]$Test, [int]$Sec = $Timeout) {
    $end = (Get-Date).AddSeconds($Sec)
    while ((Get-Date) -lt $end) { $x = & $Test; if ($x) { return $x }; Start-Sleep -Milliseconds 400 }
    $null
}
function Get-Sent([string]$Method) { @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq $Method }) }
# Karten mit Entscheidungs-Knoepfen (Foto oder Text), aelteste zuerst; -Nth ab 0.
function Wait-Card([int]$Nth = 0, [string]$Method = 'sendPhoto') {
    Wait-Until { $a = @(Get-Sent $Method | Where-Object { $_.body.reply_markup }); if ($a.Count -gt $Nth) { $a[$Nth] } }
}
function Get-Choices($Msg) { (@($Msg.body.reply_markup.inline_keyboard | ForEach-Object { (@($_ | ForEach-Object { ([string]$_.callback_data).Split(':')[2] }) -join '') }) -join '|') }
function Get-Token($Msg) { ([string]@($Msg.body.reply_markup.inline_keyboard | ForEach-Object { $_ })[0].callback_data).Split(':')[1] }
# Beliebige Wahl tippen; -From = wer tippt (Standard: der Empfaenger).
function Invoke-Tap($Msg, [string]$Choice, [string]$From = '') {
    $u = "$N8nUrl/hitl-tap?cb=$([uri]::EscapeDataString("hitl:$(Get-Token $Msg):$Choice"))&chat=$($Msg.body.chat_id)&msg=$($Msg.result_message_id)"
    if ($From) { Invoke-HitlResume -Url $u -FromId $From | Out-Null } else { Invoke-HitlResume -Url $u | Out-Null }
}
function Get-GateId { [string](Invoke-Sql "SELECT max(execution_id::bigint) FROM agent.hitl_cards WHERE execution_id ~ '^[0-9]+`$' AND execution_id::bigint > $($script:base);") }
function Wait-Gate([string]$Id, [string[]]$Status = @('success', 'error', 'crashed')) { Wait-Until { $d = $null; try { $d = Get-ExecDetail $Id } catch { }; if ($d -and $d.status -in $Status) { $d } } }
function Test-Waiting([string]$Id) {
    Start-Sleep -Seconds 3; $d = $null; try { $d = Get-ExecDetail $Id } catch { }
    if ($d -and $d.status -eq 'error') { Write-Host "    Gate $Id steht auf error$(Get-GateError $d)" -ForegroundColor Yellow }
    [bool]($d -and $d.status -eq 'waiting')
}
function Get-Return($Exec) {
    foreach ($n in $Exec.data.resultData.runData.PSObject.Properties.Name) { if ($n -like 'Return*') { return $Exec.data.resultData.runData.$n[0].data.main[0][0].json } }
    $null
}
# Wo und woran ein Gate-Lauf gescheitert ist (Knoten + Meldung, keine Werte aus der Karte): sonst steht im Job-Log nur "error".
function Get-GateError($Exec) {
    $r = $Exec.data.resultData
    if (-not $r) { return '' }
    $msg = [string]$r.error.message; if ($msg.Length -gt 160) { $msg = $msg.Substring(0, 160) }
    " [Knoten '$($r.lastNodeExecuted)', $msg]"
}
function Get-ReturnProblem([string]$Id, [string]$Want, [bool]$Approved) {
    $e = Wait-Gate $Id
    if (-not $e -or $e.status -ne 'success') { return "Gate $Id Status '$($e.status)'$(Get-GateError $e)" }
    $r = Get-Return $e
    if ($r.outcome -ne $Want -or $r.approved -ne $Approved) { return "Ergebnis approved=$($r.approved) outcome='$($r.outcome)', erwartet approved=$Approved outcome='$Want'" }
    $null
}
function Get-ToastProblem([string]$Key) {
    $want = Get-LocaleText 'core' 'de' $Key
    if (Wait-Until { @(Get-Sent 'answerCallbackQuery' | Where-Object { [string]$_.body.text -eq $want }).Count } 10) { return $null }
    "Hinweis '$want' fehlt"
}
# Weckt den Wait-Knoten direkt mit der echten, signierten Adresse aus der Datenbank (Zugriff wie ein Angreifer mit voller Einsicht).
function Invoke-RawWake([string]$Token, [string]$Suffix) {
    $url = Invoke-Sql "SELECT resume_url FROM agent.hitl_cards WHERE token = '$Token';"
    $x = [uri]$url
    $r = Invoke-WebRequest -Uri "$N8nUrl$($x.AbsolutePath)/$Suffix$($x.Query)" -Method Post -Body '{"choice":"a","approved":true}' -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 15
    [int]$r.StatusCode
}
# Karte-offen-Sperre (agent.hitl_pending) nach einem gescheiterten Gate: es gab eine Zeile, und keine sperrt mehr. Auch die Gnadenfrist nach
# dem Tipp endet dann sofort (core.sub_error_notify 'Clear card lock'), sonst wartete die Person umsonst.
function Get-LockProblem([string]$Id) {
    if ((Invoke-Sql "SELECT count(*) FROM agent.hitl_pending WHERE execution_id = '$Id';") -eq '0') { return 'keine Sperr-Zeile (Fall prueft nichts)' }
    if (-not (Wait-Until { (Invoke-Sql "SELECT count(*) FROM agent.hitl_pending WHERE execution_id = '$Id' AND expires_at > now();") -eq '0' } 20)) { 'Karte-offen-Sperre bleibt nach dem Fehler' }
}
function Clear-Open {
    try { (Invoke-N8nGet "executions?workflowId=$gateWfId&status=waiting&limit=20").data | ForEach-Object { Stop-Exec $_.id } } catch { }
    Clear-HitlPending -Container $Container
}
# Ein Fall: der Scriptblock liefert Probleme (leer = gruen); gezaehlt wird hier, nicht im Block.
$suite = [ordered]@{}

$suite['hk01'] = @('Bild: vier Knoepfe, geschuetzt, kein Text daneben; Anlegen -> approved, Ausgang an der Karte', {
    Start-Card 'hk01'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    if ((Get-Choices $m) -ne 'ae|dt') { "Knoepfe $(Get-Choices $m)" }
    if ([string]$m.body.protect_content -ne 'true') { 'Foto ungeschuetzt' }
    if (-not $m.body.doc_png) { 'kein PNG' }
    if (@(Get-Sent 'sendMessage' | Where-Object { ([string]$_.body.text).Contains('hk01') }).Count) { 'Text-Fassung neben dem Bild' }
    $id = Get-GateId; Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
    $done = Get-LocaleText 'core' 'de' 'core.hitl.btn_create_done'
    if (-not (Wait-Until { @(Get-Sent 'editMessageCaption' | Where-Object { ([string]$_.body.caption).Contains($done) }).Count } 12)) { "Ausgang '$done' fehlt am Bild" }
})
$suite['hk02'] = @('Anpassen -> outcome adjust, nichts bestaetigt, Ausgang der Art', {
    Start-Card 'hk02'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 'e'; Get-ReturnProblem $id 'adjust' $false
    $line = Get-LocaleText 'core' 'de' 'core.hitl.out_adjust_create'
    if (-not (Wait-Until { @(Get-Sent 'editMessageCaption' | Where-Object { ([string]$_.body.caption).Contains($line) }).Count } 12)) { "Ausgang '$line' fehlt" }
})
$suite['hk03'] = @('Loesch-Karte: kein Anpassen-Knopf, ein nachgebauter Anpassen-Tipp prallt ab, Behalten -> declined', {
    Start-Card 'hk03' -Summary (New-Summary 'hk03' 'delete'); $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    if ((Get-Choices $m) -ne 'ad|t') { "Knoepfe $(Get-Choices $m)" }
    $id = Get-GateId; Invoke-Tap $m 'e'
    if (-not (Test-Waiting $id)) { return 'Anpassen-Tipp hat die Loesch-Karte entschieden' }
    Invoke-Tap $m 'd'; Get-ReturnProblem $id 'declined' $false
})
$suite['hk04'] = @('Maler aus -> nur die Text-Fassung mit denselben Entscheidungs-Knoepfen', {
    & docker stop $CardsContainer 2>&1 | Out-Null
    try {
        Start-Card 'hk04'; $m = Wait-Card 0 'sendMessage'; if (-not $m) { return 'keine Text-Fassung' }
        if ((Get-Choices $m) -ne 'ae|d') { "Knoepfe $(Get-Choices $m)" }
        if (@(Get-Sent 'sendPhoto').Count) { 'Bild und Text zugleich' }
        $id = Get-GateId; Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
    } finally { & docker start $CardsContainer 2>&1 | Out-Null }
})
$suite['hk05'] = @('Foto sicher abgelehnt (4xx) -> Text-Fassung', {
    Set-Fail 'method=sendPhoto&code=400'
    try { Start-Card 'hk05'; $m = Wait-Card 0 'sendMessage' } finally { Set-Fail 'method=sendPhoto&off=1' }
    if (-not $m) { return 'keine Text-Fassung' }
    $id = Get-GateId; Invoke-Tap $m 'd'; Get-ReturnProblem $id 'declined' $false
})
# Telegram antwortet 502, das Relay meldet es als upstream_502: gilt als nicht gesendet.
$suite['hk06'] = @('Foto scheitert einmal (502) -> zweiter Versuch kommt an, keine Text-Fassung, Tipp gilt', {
    Set-Fail 'method=sendPhoto&code=502&times=1'
    try { Start-Card 'hk06'; $m = Wait-Card 1 } finally { Set-Fail 'method=sendPhoto&off=1' }
    if (-not $m) { return "kein zweiter Versuch ($(@(Get-Sent 'sendPhoto').Count) Foto-Aufruf(e))" }
    if (@(Get-Sent 'sendMessage' | Where-Object { $_.body.reply_markup }).Count) { 'Text-Fassung trotz angekommenem Foto' }
    $id = Get-GateId; Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
})
$suite['hk23'] = @('Foto scheitert zweimal (502) -> Text-Fassung mit Knoepfen, Tipp gilt', {
    Set-Fail 'method=sendPhoto&code=502'
    try { Start-Card 'hk23'; $m = Wait-Card 0 'sendMessage' } finally { Set-Fail 'method=sendPhoto&off=1' }
    if (-not $m) { return 'keine Text-Fassung (Karte still verloren)' }
    if (@(Get-Sent 'sendPhoto').Count -ne 2) { "$(@(Get-Sent 'sendPhoto').Count) Foto-Aufrufe statt 2" }
    if ((Get-Choices $m) -ne 'ae|d') { "Knoepfe $(Get-Choices $m)" }
    $id = Get-GateId; Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
})
$suite['hk24'] = @('Foto (502) und Text-Fassung scheitern -> Gate rot, Karte zu, nichts bestaetigt', {
    Set-Fail 'method=sendPhoto&code=502'; Set-Fail 'method=sendMessage&code=400'
    try { Start-Card 'hk24'; $id = Wait-Until { Get-GateId }; $e = Wait-Gate $id } finally { Set-Fail 'method=sendPhoto&off=1'; Set-Fail 'method=sendMessage&off=1' }
    if (-not $e -or $e.status -eq 'success') { "Gate Status '$($e.status)' trotz verlorener Karte" }
    if (-not (Wait-Until { (Invoke-Sql "SELECT count(*) FROM agent.hitl_cards WHERE execution_id = '$id' AND status IN ('open', 'decided');") -eq '0' } 20)) { 'Karte bleibt offen' }
    Get-LockProblem $id
})
$suite['hk07'] = @('Fremder Tipp: nichts entschieden, Hinweis; danach der Empfaenger', {
    Start-Card 'hk07'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 'a' $Member
    if (-not (Test-Waiting $id)) { return 'fremder Tipp hat entschieden' }
    if (Invoke-Sql "SELECT choice FROM agent.hitl_cards WHERE token = '$(Get-Token $m)';") { 'fremde Wahl vermerkt' }
    Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
})
$suite['hk08'] = @('Doppeltipp: der erste zaehlt, der zweite bekommt einen Hinweis', {
    Start-Card 'hk08'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 'd'; Invoke-Tap $m 'a'
    Get-ReturnProblem $id 'declined' $false; Get-ToastProblem 'core.hitl.tap_done'
})
$suite['hk09'] = @('Echte signierte Weck-Anfrage ohne vermerkte Wahl -> expired, kein approved; Tipp danach nur Hinweis', {
    Start-Card 'hk09'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; if (-not (Wait-Gate $id @('waiting'))) { return 'Gate wartet nicht' }
    $code = Invoke-RawWake (Get-Token $m) 'owner'
    if ($code -ne 200) { "Weck-Anfrage $code" }
    Get-ReturnProblem $id 'expired' $false
    Invoke-Tap $m 'a'; Get-ToastProblem 'core.hitl.tap_expired'
})
$suite['hk10'] = @('Tipp vor dem Wait: die vermerkte Wahl gilt, das Gate endet zuegig', {
    Start-Card 'hk10'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 'a'   # ohne auf status waiting zu warten
    $t0 = Get-Date; Get-ReturnProblem $id 'approved' $true
    if (((Get-Date) - $t0).TotalSeconds -gt 20) { 'Gate kam erst spaet zurueck (Weck-Anfrage verloren?)' }
})
$suite['hk11'] = @('Vier-Augen: Mitglied wiederholt seinen Tipp, verspaetete Weck-Anfrage Stufe 1 -> Owner-Stufe wartet weiter', {
    Start-Card 'hk11' $Member 'owner_approval'; $m1 = Wait-Card; if (-not $m1) { return 'keine Mitglieds-Karte' }
    if ([string]$m1.body.chat_id -ne $Member) { return "Stufe 1 ging an $($m1.body.chat_id)" }
    $id = Get-GateId; $wake = Invoke-Sql "SELECT resume_url FROM agent.hitl_cards WHERE token = '$(Get-Token $m1)';"
    Invoke-Tap $m1 'a' $Owner
    if (-not (Test-Waiting $id)) { return 'Owner-Tipp auf der Mitglieds-Karte hat entschieden' }
    Invoke-Tap $m1 'a'; $m2 = Wait-Card 1; if (-not $m2) { return 'keine Owner-Karte' }
    if ((Get-Choices $m2) -ne 'ad|t') { "Owner-Stufe Knoepfe $(Get-Choices $m2)" }
    if ((Get-Token $m1) -eq (Get-Token $m2)) { 'zwei Stufen, ein Token' }
    Invoke-Tap $m1 'a'; $x = [uri]$wake
    $r = Invoke-WebRequest -Uri "$N8nUrl$($x.AbsolutePath)/member$($x.Query)" -Method Post -Body '{}' -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 15
    if ([int]$r.StatusCode -eq 200) { 'Weck-Anfrage der Stufe 1 angenommen' }
    if (-not (Test-Waiting $id)) { return 'Owner-Stufe wartet nicht mehr' }
    Invoke-Tap $m2 'd'; Get-ReturnProblem $id 'owner_declined' $false
})
$suite['hk12'] = @('Als Text zeigen: alle Teile, Knoepfe am letzten, nichts entschieden; Tipp auf der Text-Fassung gilt, beide verlieren ihre Knoepfe', {
    Start-Card 'hk12'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 't'; $t = Wait-Card 0 'sendMessage'; if (-not $t) { return 'keine Text-Fassung' }
    if ((Get-Choices $t) -ne 'ae|d') { "Text-Knoepfe $(Get-Choices $t)" }
    if (-not (Test-Waiting $id)) { return 'Als Text zeigen hat entschieden' }
    if (@(Get-Sent 'editMessageCaption').Count) { 'Als Text zeigen hat das Bild schon entknoepft' }
    Invoke-Tap $t 'a'; Get-ReturnProblem $id 'approved' $true
    if (-not (Wait-Until { @(Get-Sent 'editMessageCaption').Count -and @(Get-Sent 'editMessageText').Count } 12)) { 'Bild oder Text-Fassung behaelt die Knoepfe' }
})
$suite['hk13'] = @('owner_info: Info an den Owner nur mit Als Text zeigen', {
    Start-Card 'hk13' $Member 'owner_info'; $m = Wait-Card; if (-not $m) { return 'keine Mitglieds-Karte' }
    $id = Get-GateId; Invoke-Tap $m 'a'; $i = Wait-Card 1; if (-not $i) { return 'keine Info an den Owner' }
    if ([string]$i.body.chat_id -ne $Owner) { "Info ging an $($i.body.chat_id)" }
    if ((Get-Choices $i) -ne 't') { "Info-Knoepfe $(Get-Choices $i)" }
    Get-ReturnProblem $id 'approved' $true
})
$suite['hk14'] = @('owner_info: Info nicht zustellbar -> kein approved, Gate rot, Karten zu', {
    Start-Card 'hk14' $Member 'owner_info'; $m = Wait-Card; if (-not $m) { return 'keine Mitglieds-Karte' }
    $id = Get-GateId; if (-not (Wait-Gate $id @('waiting'))) { return "Gate wartet vor dem Tipp nicht$(Get-GateError (Get-ExecDetail $id))" }
    Set-Fail 'method=sendPhoto&code=400'; Set-Fail 'method=sendMessage&code=400'
    try { Invoke-Tap $m 'a'; $e = Wait-Gate $id -Status @('success', 'error', 'crashed') } finally { Set-Fail 'method=sendPhoto&off=1'; Set-Fail 'method=sendMessage&off=1' }
    if (-not $e -or $e.status -eq 'success') { "Gate Status '$($e.status)' trotz fehlender Info" }
    elseif ([string]$e.data.resultData.lastNodeExecuted -notlike '*Owner info*') { "Gate scheiterte an der falschen Stelle$(Get-GateError $e)" }
    if (-not (Wait-Until { (Invoke-Sql "SELECT count(*) FROM agent.hitl_cards WHERE execution_id = '$id' AND status IN ('open', 'decided');") -eq '0' } 20)) { 'Karte bleibt offen' }
    Get-LockProblem $id
})
$suite['hk15'] = @('Sende-Workflow stuerzt ab -> Gate rot, nichts gesendet, Karte zu', {
    Invoke-Sql 'ALTER FUNCTION agent.fn_get_hitl_card_message(jsonb) RENAME TO fn_get_hitl_card_message_off;' | Out-Null
    try { Start-Card 'hk15'; $id = Wait-Until { Get-GateId }; $e = Wait-Gate $id } finally { Invoke-Sql 'ALTER FUNCTION agent.fn_get_hitl_card_message_off(jsonb) RENAME TO fn_get_hitl_card_message;' | Out-Null }
    if (-not $e -or $e.status -eq 'success') { "Gate Status '$($e.status)'" }
    elseif ([string]$e.data.resultData.lastNodeExecuted -notlike 'Send card*') { "Gate scheiterte an der falschen Stelle$(Get-GateError $e)" }
    if (@((Get-Sent 'sendPhoto') + (Get-Sent 'sendMessage') | Where-Object { $_.body.reply_markup -and ([string]$_.body.text + [string]$_.body.caption).Contains('hk15') }).Count) { 'Karte trotz Absturz gesendet' }
    if (-not (Wait-Until { (Invoke-Sql "SELECT count(*) FROM agent.hitl_cards WHERE execution_id = '$id' AND status IN ('open', 'decided');") -eq '0' } 20)) { 'Karte bleibt offen' }
    Get-LockProblem $id
})
$suite['hk16'] = @('Text-Fassung mit Markdown-Zeichen geht durch', {
    Start-Card 'hk16' -Summary (New-Summary 'hk16' 'change' 'giro_konto_alt *neu* [x]'); $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; Invoke-Tap $m 't'; $t = Wait-Card 0 'sendMessage'; if (-not $t) { return 'keine Text-Fassung' }
    if (-not (ConvertFrom-TgEscaped ([string]$t.body.text)).Contains('giro_konto_alt *neu* [x]')) { "Text verstuemmelt: $($t.body.text)" }
    Invoke-Tap $t 'd'; Get-ReturnProblem $id 'declined' $false
})
# 30 kurze Zeilen malt der Maler als 3 Bilder, 60 lange sind auch auf 4 Bildern zu hoch (mit dem echten Maler gemessen). markup=1: nur das
# Bild mit Knoepfen scheitert, also das letzte.
$suite['hk17'] = @('Mehrere Bilder, das letzte abgelehnt -> Text-Fassung mit Knoepfen darunter, ein Tipp gilt', {
    $sum = New-Summary 'hk17'; $sum.lines = @($sum.lines) + @(1..28 | ForEach-Object { [ordered]@{ label = 'core.label.note'; kind = 'text'; value = "Wert $_" } })
    Set-Fail 'method=sendPhoto&code=400&markup=1'
    try { Start-Card 'hk17' -Summary $sum; $m = Wait-Card 0 'sendMessage' } finally { Set-Fail 'method=sendPhoto&off=1' }
    if (-not $m) { return 'keine Text-Fassung' }
    # Jedes Bild vor dem letzten traegt die Zeile core.hitl.caption_part; sie stimmt auch, wenn statt des naechsten Bilds die Text-Fassung kommt.
    $before = @(Get-Sent 'sendPhoto' | Where-Object { -not $_.body.reply_markup })
    if ($before.Count -lt 1) { 'kein Bild vor dem abgelehnten (Fall prueft nichts)' }
    elseif (@($before | Where-Object { [string]$_.body.caption -ne 'Die Karte geht im nächsten Bild weiter.' }).Count) { "Zeile unter Bild 1..n-1: $(($before | ForEach-Object { [string]$_.body.caption }) -join ' | ')" }
    if ((Get-Choices $m) -ne 'ae|d') { "Knoepfe $(Get-Choices $m)" }
    if (-not ([string]$m.body.text).Contains('Wert 28')) { 'Text-Fassung unvollstaendig' }
    $id = Get-GateId; Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
})
$suite['hk18'] = @('Zu hoch fuer Bilder -> Text-Fassung in Teilen, alle Zeilen, Knoepfe nur am letzten Teil', {
    $sum = New-Summary 'hk18'; $sum.lines = @($sum.lines) + @(1..60 | ForEach-Object { [ordered]@{ label = 'core.label.note'; kind = 'text'; value = "Wert-$_- " + ('wort ' * 16).Trim() } })
    Start-Card 'hk18' -Summary $sum; $m = Wait-Card 0 'sendMessage'; if (-not $m) { return 'keine Text-Fassung' }
    if (@(Get-Sent 'sendPhoto').Count) { 'Bild trotz zu hoher Karte' }
    $parts = @(Get-Sent 'sendMessage' | Where-Object { ([string]$_.body.text).Contains('Wert-') })
    if ($parts.Count -lt 2) { "nur $($parts.Count) Teil(e)" }
    if (@($parts | Where-Object { $_.body.reply_markup }).Count -ne 1 -or -not $parts[-1].body.reply_markup) { 'Knoepfe nicht nur am letzten Teil' }
    $all = ($parts | ForEach-Object { [string]$_.body.text }) -join "`n"
    $missing = @(1..60 | Where-Object { -not $all.Contains("Wert-$_-") }); if ($missing.Count) { "Zeilen fehlen: $($missing -join ',')" }
    $id = Get-GateId; Invoke-Tap $m 'd'; Get-ReturnProblem $id 'declined' $false
})
$suite['hk19'] = @('Telegram lehnt die Quittung des Tipps ab -> das Gate wacht trotzdem auf', {
    Start-Card 'hk19'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; if (-not (Wait-Gate $id @('waiting'))) { return 'Gate wartet nicht' }
    Set-Fail 'method=answerCallbackQuery&code=400'
    try { Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true } finally { Set-Fail 'method=answerCallbackQuery&off=1' }
})
$suite['hk20'] = @('Mitglied vor der Owner-Freigabe: sein Ausgang sagt nur, dass gefragt wird', {
    Start-Card 'hk20' $Member 'owner_approval'; $m = Wait-Card; if (-not $m) { return 'keine Mitglieds-Karte' }
    $id = Get-GateId; Invoke-Tap $m 'a'; $m2 = Wait-Card 1; if (-not $m2) { return 'keine Owner-Karte' }
    $caps = @(Wait-Until { $x = @(Get-Sent 'editMessageCaption' | ForEach-Object { [string]$_.body.caption }); if ($x.Count) { $x } } 12)
    $done = @('de', 'en', 'ko') | ForEach-Object { Get-LocaleText 'core' $_ 'core.hitl.btn_create_done' }
    # die Karte traegt den Vornamen aus dem Test-Haushalt (Erika, Identitaets-Riegel in test_n8n_state.ps1)
    $sent = @('de', 'en', 'ko') | ForEach-Object { (Get-LocaleText 'core' $_ 'core.hitl.out_member_sent').Replace('{owner}', 'Erika') }
    if (-not ($caps | Where-Object { $c = $_; $sent | Where-Object { $c.Contains($_) } })) { "Ausgang 'wird gefragt' fehlt: $($caps -join ' | ')" }
    if ($caps | Where-Object { $c = $_; $done | Where-Object { $c.Contains($_) } }) { 'Ausgang behauptet, es sei gespeichert' }
    Invoke-Tap $m2 'd'; Get-ReturnProblem $id 'owner_declined' $false
})
$suite['hk21'] = @('Weck-Anfrage mit gefaelschter Signatur und ganz ohne -> abgewiesen, Gate wartet, danach gilt der Tipp', {
    Start-Card 'hk21'; $m = Wait-Card; if (-not $m) { return 'kein Foto' }
    $id = Get-GateId; if (-not (Wait-Gate $id @('waiting'))) { return 'Gate wartet nicht' }
    $x = [uri](Invoke-Sql "SELECT resume_url FROM agent.hitl_cards WHERE token = '$(Get-Token $m)';")
    if ($x.Query -notmatch '[?&]signature=.+[0-9a-f]$') { return "Weck-Adresse ohne Signatur am Ende: $($x.Query.Length) Zeichen" }
    $forged = $x.Query.Substring(0, $x.Query.Length - 1) + $(if ($x.Query[-1] -eq '0') { '1' } else { '0' })
    foreach ($w in @(@('gefaelscht', $forged), @('ohne', ''))) {
        $r = Invoke-WebRequest -Uri "$N8nUrl$($x.AbsolutePath)/owner$($w[1])" -Method Post -Body '{"choice":"a","approved":true}' -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 15
        if ([int]$r.StatusCode -lt 400) { "Signatur $($w[0]): angenommen ($([int]$r.StatusCode))" }
        if (-not (Test-Waiting $id)) { return "Signatur $($w[0]): Gate wartet nicht mehr" }
    }
    Invoke-Tap $m 'a'; Get-ReturnProblem $id 'approved' $true
})
$suite['hk22'] = @('Erfundenes, veraendertes und fremdes Token: ein Token entscheidet nur seine eigene Karte', {
    $tap = { param($Msg, $Token) $u = "$N8nUrl/hitl-tap?cb=$([uri]::EscapeDataString("hitl:$($Token):a"))&chat=$($Msg.body.chat_id)&msg=$($Msg.result_message_id)"; Invoke-HitlResume -Url $u | Out-Null }
    Start-Card 'hk22a'; $mA = Wait-Card; if (-not $mA) { return 'keine Karte A' }
    $idA = Get-GateId
    Start-Card 'hk22b'; $mB = Wait-Card; if (-not $mB) { return 'keine Karte B' }
    $idB = Get-GateId; $tB = Get-Token $mB; if ($idA -eq $idB) { return 'zwei Karten, ein Gate' }
    $open = { Invoke-Sql "SELECT string_agg(status || ':' || COALESCE(choice, '-'), ' ' ORDER BY execution_id::bigint) FROM agent.hitl_cards WHERE execution_id IN ('$idA', '$idB');" }
    & $tap $mB ('f' * 32); & $tap $mB ($tB.Substring(0, 31) + $(if ($tB[-1] -eq '0') { '1' } else { '0' }))
    if (-not (Test-Waiting $idA) -or -not (Test-Waiting $idB)) { return 'erfundenes oder veraendertes Token hat entschieden' }
    if ((& $open) -ne 'open:- open:-') { return "Karten nicht unberuehrt: $(& $open)" }
    & $tap $mB (Get-Token $mA); Get-ReturnProblem $idA 'approved' $true   # Tipp an Nachricht B mit Token A: nur A
    if (-not (Test-Waiting $idB)) { return 'Token der Karte A hat Karte B entschieden' }
    & $tap $mB (Get-Token $mA); Get-ToastProblem 'core.hitl.tap_done'
    if (-not (Test-Waiting $idB)) { return 'verbrauchtes Token der Karte A hat Karte B entschieden' }
    Invoke-Tap $mB 'd'; Get-ReturnProblem $idB 'declined' $false
})

# Gleiche Karte nach Anpassen, eine Nachricht spaeter (Start-Card leert die Wiederhol-Sperre): nie still.
$same = Get-LocaleText 'core' 'de' 'core.hitl.note_unchanged'
function Get-HintProblem([string]$Id, $Summary, [bool]$Hint, [string]$Choice = 'e') {
    Start-Card $Id -Summary $Summary; $m = Wait-Card; if (-not $m) { return "keine Karte ($Id)" }
    if (([string]$m.body.caption).Contains($same) -ne $Hint) { "Hinweis am Bild ${Id}: $(-not $Hint), erwartet $Hint" }
    $gate = Get-GateId; Invoke-Tap $m $Choice; Get-ReturnProblem $gate $(if ($Choice -eq 'e') { 'adjust' } else { 'approved' }) ($Choice -eq 'a')
}
$suite['hk25'] = @('Anpassen, gleiche Karte -> mit Hinweis; geaenderte Karte und Karte nach dem Bestaetigen -> ohne', {
    Get-HintProblem 'hk25' (New-Summary 'hk25') $false
    Get-HintProblem 'hk25' (New-Summary 'hk25') $true 'a'
    Get-HintProblem 'hk25' (New-Summary 'hk25') $false
    Get-HintProblem 'hk25' (New-Summary 'hk25' 'create' 'anders') $false 'a'
})
$suite['hk26'] = @('adjust_key: gleiche Lage geht einmal ohne Karte zurueck ans Modell, dann Karte mit Hinweis; andere Lage frei', {
    $keyed = { param($Note, $Key) $s = New-Summary 'hk26' 'book' $Note; $s['adjust_key'] = $Key; $s }
    Get-HintProblem 'hk26' (& $keyed 'eins' 'lage-1') $false
    Start-Card 'hk26' -Summary (& $keyed 'anders gelesen' 'lage-1')
    $e = Wait-Until { (Invoke-N8nGet "executions?workflowId=$gateWfId&limit=5").data | Where-Object { [long]$_.id -gt $script:base -and $_.status -in 'success', 'error', 'waiting' } | Select-Object -First 1 }
    $r = if ($e) { Get-Return (Get-ExecDetail $e.id) }
    if ($r.unchanged -ne $true -or $r.approved -ne $false) { "Rueckgabe unchanged='$($r.unchanged)' approved='$($r.approved)' (Status '$($e.status)')" }
    if (@(Get-Sent 'sendPhoto').Count + @(Get-Sent 'sendMessage').Count) { 'Karte trotz gleicher Lage' }
    Get-HintProblem 'hk26' (& $keyed 'eins' 'lage-1') $true
    Get-HintProblem 'hk26' (& $keyed 'zwei' 'lage-2') $false 'a'
})
$suite['hk27'] = @('Vergleich scheitert -> die Karte kommt wie immer, ohne Hinweis', {
    Get-HintProblem 'hk27' (New-Summary 'hk27') $false
    Invoke-Sql 'ALTER FUNCTION agent.fn_claim_hitl_unchanged(jsonb) RENAME TO fn_claim_hitl_unchanged_off;' | Out-Null
    try { Get-HintProblem 'hk27' (New-Summary 'hk27') $false 'a' } finally { Invoke-Sql 'ALTER FUNCTION agent.fn_claim_hitl_unchanged_off(jsonb) RENAME TO fn_claim_hitl_unchanged;' | Out-Null }
})

Write-Host ''
Write-Host "HITL-Karten als Bild (echter Tipp-Weg ueber den Orchestrator, Mock-Telegram) -- $($suite.Count) Faelle"
Write-Host ('-' * 64)
try {
    Set-TestCardPicture -Container $Container -Value true
    foreach ($id in $suite.Keys) {
        $cases += [pscustomobject]@{ id = $id }
        Write-Host "  [$id] $($suite[$id][0])"
        try {
            Test-ForceAbort $id $ForceAbortId
            $bad = @(& $suite[$id][1] | Where-Object { $_ })
            if ($bad.Count) { $failed++; Write-Host "    [FAIL] $($bad -join '; ')" -ForegroundColor Red } else { $passed++; Write-Host '    [PASS]' -ForegroundColor Green }
            Clear-Open
        } catch {
            $failed++
            Write-CaseAbort -ErrorRecord $_ -CaseId $id -NoIdParam -Cleanup { Clear-Open }
        }
    }
} finally {
    Set-TestCardPicture -Container $Container -Value $pictureBefore
}
$failed += Assert-ForceAbortFired $ForceAbortId
Write-Host ('-' * 64)
Write-AbortedCases
Write-Host "$passed/$($cases.Count) Faelle bestanden, $failed fehlgeschlagen." -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
exit $failed
