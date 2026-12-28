#Requires -Version 7.6
# cron_text_test.ps1 — deterministischer, kostenloser Test der Cron-Sends (docs/package-contract.md §3.11).
# Jede Erinnerung/jeder Bericht, den der Bot von sich aus schickt, kommt in der Sprache des Empfaengers. Dieser Treiber
# loest jeden Cron im Substrat echt aus und prueft das abgefangene Telegram (Mock) gegen den getrackten Katalog:
#   * expect_keys    — die festen Teilstuecke des Katalog-Texts in der Empfaenger-Sprache stehen im Send, die deutschen
#                      (>= 4 Zeichen) nicht (Owner ko); Kontrollfall owner_lang de prueft die Gegenrichtung.
#   * expect_buttons — ein Knopf traegt genau den Katalog-Text.
#   * expect_silent  — der Send traegt disable_notification (true) bzw. nicht (false); 'quiet_hours' = genau ausserhalb von
#                      reminders_from/_until (Klasse standard klingelt nur dazwischen), sonst haengt der Fall an der Uhrzeit des Laufs.
#   * llm_expect     — Crons mit Umformulier-/Extraktions-Modell: der Mock-LLM-Request enthaelt die festen Stuecke der
#                      Keys (Grundtext in Empfaenger-Sprache) und die Sprachangabe '<code> (' (Mock antwortet 'done').
#   * taps           — Bestaetigungs-Fragen: Tipp simulieren (Invoke-HitlResume), Folge-Frage/Ergebnis-Zeile pruefen.
#   * expect_sql     — nach dem Lauf: [{sql, expect}], die erste Ergebniszeile muss genau expect sein (z. B. was gemerkt wurde).
#   * tg_fail        — Bot-API-Methode, die waehrend des Falls scheitert (Mock-Schalter /__fail); der Versuch steht trotzdem im Log.
#   * expect_no_send — true: der Lauf schickt dem Empfaenger nichts (er legt nur etwas fuer die Morgen-Nachricht an).
#   * expect_error   — true: die Execution des Crons muss als Fehler enden (Owner-Alarm); ohne den Schalter ist ein Fehler rot.
#   * tg_fail_code   — HTTP-Status dieses Scheiterns (Standard 400 = sicher abgelehnt, kein zweiter Versuch; 5xx/504 = zweiter Versuch, dann Ersatz).
#   * pause_timers   — true: waehrend des Falls ruhen die Zeitgeber (Verbund: die Tick-Schleife), die sonst seed_sql ueberschreiben.
#   * harness / harness_body / harness_actor — statt des Crons einen Test-Eingang (Webhook) ausloesen; actor = wer den Schritt ausloest.
#   * mock_llm_scenario — Mock-LLM-Szenario nur fuer diesen Fall.
#   * card_renderer  — 'on'/'off': Bild-Maler fuer diesen Fall an bzw. aus (Set-TestCardRenderer), danach wieder an
#                      (Normalzustand des Verbunds). Ohne Angabe bleibt er, wie er ist.
#   * expect_photos  — {count, texts, data?}: so viele geschuetzte PNG-Fotos (protect_content) und so viele Text-Sends; data = die
#                      Knopf-Daten jedes Fotos der Reihe nach als Anfang (z. B. 'loan:text:'); photo_data statt data = je Foto
#                      eine eigene Liste ([] = Foto ohne Knopf, bei Folgen mit Knoepfen nur am letzten). Unterschrift und Knopf-Texte
#                      pruefen expect_keys/expect_buttons wie bei Text.
# Paket-neutral: Faelle aus tests/agent/<pkg>/cron_text_cases.json (kind cron_text). Je Fall nacheinander: reset_sql ->
# seed_sql -> ggf. cron_enable an -> Cron sofort starten (Start-TestCron: Test-Eingang core.cron_run.test_harness ->
# 'Test run'-Einstieg) -> auf die neue Execution warten -> pruefen -> finally: wartende Executions stoppen, cron_enable zurueck, reset_sql.
# So laufen nie zwei Crons gleichzeitig (die Berater-Crons teilen Latches) und kein Netz-Cron wird angefasst.
# Zusaetzlich (einmal, nur ohne -Id): Datums-Paritaet core.fn_fmt_date (SQL-Dokumente) == Intl (Workflows) je Katalogsprache.
#
# Voraussetzung: Verbund (bootstrap_test_stack.ps1 -Reset -HitlChatApproval) + enable_mock_llm.ps1
# + enable_mock_telegram.ps1.
# Dazu .env mit TEST_HARNESS_SECRET. Aendert im Substrat: Fixtures und Pairing von Owner und Lena (bleiben), leert je Fall
# core.proactive_budget/proactive_deferred; die Owner-Sprache stellt es am Ende zurueck.
# Dauer ~3 Min gesamt (je Fall Sekunden; vorab einmal Pairing + Redeploy je Paket). Rueckfall auf einem Substrat ohne den
# Test-Eingang: Zeitplan '* * * * *' (CLI-Redeploy) + Warten auf die Minute (~2 Min je Fall). Gezielt, nicht im Pre-Push.
# Usage:  .\scripts\dev\cron_text_test.ps1 [-Id ctf01] [-Shard 2/2] [-Timeout 150] [-Verbose]
#   -Shard k/n: Block k von n der Faelle (Select-TestShard, scripts/lib/test_common.ps1); die Datums-Paritaet ctd00 laeuft nur ohne -Id
#   und nur ohne Teil oder im Teil 1.
# Exit-Code = Anzahl Fehler.
param(
    [string]$Id,
    [string]$Shard,
    [int]$Timeout = 150,
    [switch]$Verbose
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
. "$PSScriptRoot\..\lib\dotenv.ps1"
Import-DotEnvVariables "$RepoRoot\.env"
. "$PSScriptRoot\test_n8n_state.ps1"
$conn      = Get-TestN8nConnection
$N8nUrl    = $conn.Url
$ApiKey    = $conn.ApiKey
$Container = $conn.Container
$Headers   = @{ 'X-N8N-API-KEY' = $ApiKey }

$state = Get-TestN8nState
if (-not $state.mock_llm)      { throw "Mock-LLM nicht aktiv. Zuerst: .\scripts\dev\enable_mock_llm.ps1" }
if (-not $state.mock_telegram) { throw "Mock-Telegram nicht aktiv. Zuerst: .\scripts\dev\enable_mock_telegram.ps1" }
Assert-LlmGatewayUpstream -Container $Container -Expect mock
if ([string]::IsNullOrWhiteSpace($TEST_HARNESS_SECRET)) { throw "TEST_HARNESS_SECRET fehlt in .env." }

$OwnerUid  = [string]$script:TestOwnerTelegramUid
$LenaUid   = '880055200'
$Recipient = @{ 'owner' = $OwnerUid; 'person:lena' = $LenaUid }

# SQL ueber eine Datei, nicht per -c (Grund: Invoke-SqlViaTempFile in test_common.ps1). Leere Fall-Felder (kein reset_sql) sind ein No-op.
. "$PSScriptRoot\..\lib\test_common.ps1"
. "$PSScriptRoot\lib\card_case_checks.ps1"   # Set-TestCardRenderer
function Invoke-Sql([string]$Sql) { Invoke-SqlViaTempFile -Container $Container -Sql $Sql -AsLines }
# Ruhezeit jetzt? Stunde aus der Datenbank: ihre Zeitzone und die von n8n setzt provision.sh aus demselben TIMEZONE.
function Test-QuietHour {
    $r = "$(Invoke-Sql "SELECT extract(hour FROM now())::int NOT BETWEEN max(value::int) FILTER (WHERE key = 'reminders_from') AND max(value::int) FILTER (WHERE key = 'reminders_until') - 1 FROM core.config WHERE category = 'general';")".Trim()
    if ($r -notin @('t', 'f')) { throw "Ruhezeit nicht lesbar: '$r'" }
    $r -eq 't'
}
function Invoke-LifeagentsConfig([string[]]$CmdArgs) {
    $a = @('exec', '-e', 'LIFEAGENTS_HITL_CHAT_APPROVAL=true', $Container, 'lifeagents', 'config') + $CmdArgs
    $out = & docker @a 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "lifeagents config $($CmdArgs -join ' ') fehlgeschlagen: $($out -join "`n")" }
}
# Text eines Mock-Telegram-Requests (Text/Caption + alle Knopf-Texte), Legacy-Markdown-Escape zurueckgenommen.
function Get-RequestText($Req) {
    $parts = @([string]$Req.body.text, [string]$Req.body.caption)
    foreach ($row in @($Req.body.reply_markup.inline_keyboard)) { foreach ($b in @($row)) { if ($b) { $parts += [string]$b.text } } }
    ConvertFrom-TgEscaped ($parts -join "`n")
}
function Get-Buttons($Reqs) { @($Reqs | ForEach-Object { foreach ($row in @($_.body.reply_markup.inline_keyboard)) { foreach ($b in @($row)) { if ($b) { [string]$b.text } } } }) }
function Get-Sends([string]$ChatId) {
    @(Get-MockTelegramRequests -Container $Container | Where-Object {
        $_.method -in @('sendMessage', 'sendDocument', 'sendPhoto') -and [string]$_.body.chat_id -eq $ChatId })
}
# Statt fester Pause: warten, bis mindestens $Min Sends (ab Index $Skip) da sind und 3 s lang keiner dazukommt.
# Die Ruhezeit faengt Nachzuegler ab (Sub-Workflows laufen ohne Warten weiter, ein doppelter Send soll auffallen;
# kuerzer als 3 s liesse einen spaeten Doppel-Send durchrutschen);
# nach $TimeoutSec ohne Ruhe kommt der letzte Stand zurueck, die Asserts melden dann den Fehler.
function Wait-Sends([string]$ChatId, [int]$Skip = 0, [int]$Min = 1, [int]$TimeoutSec = 30) {
    $start = Get-Date; $last = -1; $stableSince = Get-Date
    while ($true) {
        $all = @(Get-Sends $ChatId)
        $n = $all.Count - $Skip
        if ($n -ne $last) { $last = $n; $stableSince = Get-Date }
        $quietMs = ((Get-Date) - $stableSince).TotalMilliseconds
        if (($n -ge $Min -and $quietMs -ge 3000) -or ((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) { return $all }
        Start-Sleep -Milliseconds 250
    }
}
# Prueft Keys/Knoepfe in einer Menge Requests; liefert Fehlertexte.
function Test-Sends($Reqs, [string[]]$Keys, [string[]]$Buttons, [string]$Lang) {
    $errs = @()
    $text = ($Reqs | ForEach-Object { Get-RequestText $_ }) -join "`n"
    foreach ($k in @($Keys | Where-Object { $_ })) {
        $missing = @(Get-CatalogFragments $k $Lang | Where-Object { -not $text.Contains($_) })
        if ($missing.Count) { $errs += "Key $k ($Lang): fehlt '$($missing -join "' | '")'" }
        if ($Lang -ne 'de') {
            $own = @(Get-CatalogFragments $k $Lang)
            $de = @(Get-CatalogFragments $k 'de' -MinLength 4 | Where-Object { $own -notcontains $_ -and $text.Contains($_) })
            if ($de.Count) { $errs += "Key ${k}: deutscher Text im $Lang-Send: '$($de -join "' | '")'" }
        }
    }
    $btns = Get-Buttons $Reqs
    foreach ($k in @($Buttons | Where-Object { $_ })) {
        $want = Get-CatalogText $k $Lang
        if ($btns -notcontains $want) { $errs += "Knopf $k ($Lang) '$want' fehlt (Knoepfe: $($btns -join ' | '))" }
    }
    return $errs
}
# Kommando im Substrat, Ausgabe und Fehler verworfen (Mock-Schalter).
function Invoke-ContainerQuiet([string]$Cmd) {
    & docker exec $Container sh -c $Cmd 2>$null | Out-Null
}
function Resolve-Sql([object[]]$Lines) { @($Lines | ForEach-Object { ([string]$_).Replace('__OWNER_UID__', $OwnerUid) }) }

# --- Fixtures + Pairing (Muster hitl_gate_test/real_ingress_test) ----------------------------------------------------
$seed = Invoke-TestN8nPsqlFile -Container $Container -HostFile "$RepoRoot\tests\fixtures\util_seed_test_fixtures.sql"
if ($seed.Code -ne 0) { throw "Fixture-Seed fehlgeschlagen: $($seed.Output -join "`n")" }
Invoke-Sql @"
UPDATE agent.core_contexts
SET metadata = jsonb_set(metadata, '{facts,persons}',
  (SELECT jsonb_agg(
     CASE WHEN p->>'person_id' = 'owner' THEN p || jsonb_build_object('telegram_user_id', ${OwnerUid}::bigint)
          WHEN p->>'person_id' = 'lena'  THEN p || jsonb_build_object('telegram_user_id', ${LenaUid}::bigint, 'language', 'en')
          ELSE p END)
   FROM jsonb_array_elements(metadata->'facts'->'persons') p))
WHERE name = 'family';
"@ | Out-Null
$ownerLangBefore = (Invoke-Sql "SELECT COALESCE((SELECT pp->>'language' FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') pp WHERE c.name = 'family' AND pp->>'role' = 'owner' LIMIT 1), 'de');" | Select-Object -First 1)

$cases = @()
. "$PSScriptRoot\..\build\lib\agent_cases.ps1"
foreach ($f in (Get-ChildItem (Join-Path $RepoRoot 'tests\agent\*\cron_text_cases.json') | Sort-Object FullName)) {
    $cases += @(Get-SuiteCases $f.FullName | Where-Object { $_.kind -eq 'cron_text' })   # samt Teil-Dateien, doppelte id wirft
}
if ($Id) { $cases = @($cases | Where-Object { $_.id -eq $Id }) }
$cases = @(Select-TestShard -Items $cases -Shard $Shard)
if ($cases.Count -eq 0) { throw "Keine cron_text-Faelle gefunden (Filter '$Id')." }
$wfList = Get-N8nWorkflows
$subSendId = ($wfList.data | Where-Object { $_.name -eq 'core.sub_send_chat_prompt' } | Select-Object -First 1).id
$subSendNodes = @('Read prompt', 'Buttons', 'Send card 1', 'Send card 2', 'Send card 3', 'Send card 1+1', 'Send card 1+1+1', 'Send card plain')
# Diagnose bei zu vielen Text-Sends: je Knoten "Name Laeufe x/Items" (Items ueber alle Ausgaenge), damit das CI-Protokoll zeigt,
# an welchem Knoten sich ein Send verdoppelt; das CI-Artefakt enthaelt keine Execution-Daten.
function Get-ExecNodeCounts([string]$ExecId, [string[]]$Nodes) {
    try { $rd = (Get-ExecDetail $ExecId).data.resultData.runData } catch { return "nicht lesbar ($($_.Exception.Message))" }
    @($Nodes | ForEach-Object {
        if ($null -eq $rd.$_) { "$_ -" } else {
            $runs = @($rd.$_); $items = 0
            foreach ($r in $runs) { foreach ($o in @($r.data.main)) { $items += @($o | Where-Object { $null -ne $_ }).Count } }
            "$_ $($runs.Count)x/$items"
        }
    }) -join ', '
}

# Schnellweg-Vorbereitung: Crons senden an die Owner-chat_id, die der Deploy beim Einspielen einsetzt
# (__OWNER_CHAT_ID__ -> DB-Owner nach dem Pairing, sonst die .env). Der Schnellweg spielt je Fall nichts ein
# -> einmal vorab: Test-Owner pairen + je betroffenem Paket ein Redeploy (config reset schedule <ein Key des Pakets>).
$viaHarnessAll = Test-TestCronHarness -BridgeUrl $N8nUrl -ApiKey $ApiKey
if ($viaHarnessAll) {
    Set-OwnerTelegramPairing -Container $Container
    $keyPkg = @{}
    foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
        $m = [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom) | ConvertFrom-Json
        if ($m.config -and $m.config.schedule) {
            foreach ($k in $m.config.schedule.PSObject.Properties.Name) { if ($k -notlike '_*') { $keyPkg[$k] = $mf.Directory.Name } }
        }
    }
    $redeployKeys = @{}
    foreach ($c in $cases) {
        $k = [string]$c.schedule_key
        if ($k -and $keyPkg.ContainsKey($k) -and -not $redeployKeys.ContainsKey($keyPkg[$k])) { $redeployKeys[$keyPkg[$k]] = $k }
    }
    foreach ($pkg in $redeployKeys.Keys) { Invoke-LifeagentsConfig @('reset', 'schedule', $redeployKeys[$pkg]) }
}

$passed = 0; $failed = 0
Write-Host ''
Write-Host "cron_text_test — $($cases.Count) Fall/Faelle gegen $N8nUrl"
Write-Host ('-' * 64)

# --- Datums-Paritaet: core.fn_fmt_date (SQL-Dokumente) == Fmt-DateJs-Intl (Workflows) je Katalogsprache --------------
if (-not $Id -and (-not $Shard -or $Shard -like '1/*')) {
    $errs = @()
    foreach ($row in (Invoke-Sql "SELECT code || '|' || locale || '|' || core.fn_fmt_date(DATE '2026-03-05', code) FROM core.ui_languages ORDER BY ord;")) {
        $p = $row.Split('|'); if ($p.Count -lt 3) { continue }
        $js = "console.log(new Date(Date.UTC(2026,2,5)).toLocaleDateString('$($p[1])',{timeZone:'UTC',year:'numeric',month:'2-digit',day:'2-digit'}))"
        $intl = ((& docker exec $Container node -e $js) -join '').Trim()
        if ($intl -ne $p[2]) { $errs += "$($p[0]): SQL '$($p[2])' != Intl '$intl'" }
    }
    Write-Host "  [ctd00] Datums-Paritaet core.fn_fmt_date == Intl"
    if ($errs.Count -eq 0) { $passed++; Write-Host '    [PASS]' -ForegroundColor Green }
    else { $failed++; Write-Host "    [FAIL] $($errs -join '; ')" -ForegroundColor Red }
}

try {
    foreach ($c in $cases) {
        Write-Host ''
        Write-Host "  [$($c.id)] $($c.name)"
        $lang = if ($c.owner_lang) { [string]$c.owner_lang } else { 'ko' }
        $chat = $Recipient[[string]$c.recipient]
        $recLang = if ([string]$c.recipient -eq 'owner') { $lang } else { 'en' }
        $errs = @(); $wfId = $null; $scnSet = $false
        $mockPort = if ($state.mock_telegram.port) { $state.mock_telegram.port } else { 8089 }
        $llmPort = if ($state.mock_llm.port) { $state.mock_llm.port } else { 8088 }
        try {
            # im Fall-Schutz: ein Fall ohne gueltigen Empfaenger wird als dieser Fall rot, statt die Suite still abzubrechen
            if (-not $chat) { throw "$($c.id): unbekannter recipient '$($c.recipient)'" }
            if ($c.pause_timers) { Suspend-TestTimers -Container $Container }
            if ($c.tg_fail) { Invoke-ContainerQuiet "curl -s 'http://127.0.0.1:$mockPort/__fail?method=$($c.tg_fail)$(if ($c.tg_fail_code) { "&code=$([int]$c.tg_fail_code)" })'" }
            Set-OwnerLanguage -Container $Container -Code $lang
            Invoke-Sql 'DELETE FROM core.proactive_budget; DELETE FROM core.proactive_deferred;' | Out-Null   # jeder Fall mit freiem Tagesbudget
            foreach ($s in (Resolve-Sql $c.reset_sql)) { Invoke-Sql $s | Out-Null }
            foreach ($s in (Resolve-Sql $c.seed_sql))  { Invoke-Sql $s | Out-Null }
            if ($c.mock_llm_scenario) { $scnSet = $true; Set-TestMockLlmScenarios -Container $Container -Port $llmPort -Scenarios $c.mock_llm_scenario }
            if ($c.cron_enable) { Invoke-LifeagentsConfig @('set', 'cron_enable', [string]$c.cron_enable, 'true') }
            if ($c.card_renderer -and -not (Set-TestCardRenderer -Container $Container -On:($c.card_renderer -eq 'on') -Off:($c.card_renderer -ne 'on'))) {
                throw "Bild-Maler laesst sich nicht auf '$($c.card_renderer)' stellen"
            }
            Clear-MockRequestLogs -Container $Container
            $quietAt = @(if ('quiet_hours' -eq $c.expect_silent) { Test-QuietHour })
            $ex = $null; $subMax = if ($subSendId) { Get-MaxExecId -WfId $subSendId -BridgeUrl $N8nUrl -ApiKey $ApiKey } else { 0 }

            if ($c.harness) {
                $body = @{}; foreach ($p in $c.harness_body.PSObject.Properties) { $body[$p.Name] = $p.Value }
                # harness_actor: wer den Schritt ausloest, wenn das nicht der Empfaenger ist (z. B. der Owner schliesst den
                # Haushalt, das Mitglied bekommt "Es kann losgehen"); Default = der Empfaenger selbst.
                $body['chat_id'] = if ($c.harness_actor) { $Recipient[[string]$c.harness_actor] } else { $chat }
                Invoke-RestMethod -Uri "$N8nUrl/webhook/$($c.harness)" -Method Post -Headers @{ 'X-Test-Auth' = $TEST_HARNESS_SECRET } `
                    -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 5))) | Out-Null
            } else {
                $wfId = ($wfList.data | Where-Object { $_.name -eq $c.workflow } | Select-Object -First 1).id
                if (-not $wfId) { throw "Workflow '$($c.workflow)' nicht gefunden." }
                $maxId = Get-MaxExecId -WfId $wfId -BridgeUrl $N8nUrl -ApiKey $ApiKey
                # Schnellweg: der Test-Eingang core.cron_run.test_harness startet den Cron sofort ueber
                # seinen 'Test run'-Einstieg (Build-Workflow). Rueckfall (Zeitplan auf jede Minute,
                # 2 Redeploys + Warten) nur auf einem Substrat ohne diesen Eingang.
                $viaHarness = $viaHarnessAll
                if ($viaHarness) {
                    # Der POST kehrt direkt nach dem Start zurueck (waitForSubWorkflow=false); das Warten auf die Execution
                    # unten ist der Sync-Punkt. Ein Startfehler wirft in Start-TestCron.
                    Start-TestCron -BridgeUrl $N8nUrl -Secret $TEST_HARNESS_SECRET -WorkflowId $wfId -TimeoutSec $Timeout | Out-Null
                } else {
                    Invoke-LifeagentsConfig @('set', 'schedule', [string]$c.schedule_key, '* * * * *')
                }
                $ex = $null; $start = Get-Date
                try {
                    while (((Get-Date) - $start).TotalSeconds -lt $Timeout) {
                        try { $ex = @((Invoke-N8nGet "executions?workflowId=$wfId&limit=10").data | Where-Object { [int]$_.id -gt $maxId -and $_.status -in @('success', 'waiting', 'error', 'crashed') } | Sort-Object { [int]$_.id } | Select-Object -First 1) } catch { $ex = @() }
                        if ($ex.Count) { break }
                        Start-Sleep -Seconds $(if ($viaHarness) { 1 } else { 3 })
                    }
                } finally { if (-not $viaHarness) { Invoke-LifeagentsConfig @('reset', 'schedule', [string]$c.schedule_key) } }
                if (-not $ex -or $ex.Count -eq 0) { throw "keine neue Execution von $($c.workflow) binnen $Timeout s" }
                if ($c.expect_error) { if ($ex[0].status -ne 'error') { $errs += "Execution $($ex[0].id) endete mit $($ex[0].status), erwartet error" } }
                elseif ($ex[0].status -in @('error', 'crashed')) { $errs += "Execution $($ex[0].id) endete mit $($ex[0].status)" }
            }

            $sends = @(Wait-Sends $chat -TimeoutSec $(if ($c.expect_no_send) { 4 } else { 30 }))
            if ($c.expect_no_send) { if ($sends.Count) { $errs += "unerwarteter Send an $($c.recipient): $(Get-RequestText $sends[0])" } }
            elseif ($sends.Count -eq 0) { $errs += "kein Send an $($c.recipient) ($chat)" }
            $errs += @(Test-Sends $sends @($c.expect_keys) @($c.expect_buttons) $recLang)
            if ($null -ne $c.expect_photos) {
                $ph = @($sends | Where-Object { $_.method -eq 'sendPhoto' })
                $tx = @($sends | Where-Object { $_.method -ne 'sendPhoto' })
                if ($ph.Count -ne [int]$c.expect_photos.count) { $errs += "Fotos: $($ph.Count), erwartet $($c.expect_photos.count)" }
                if ($tx.Count -ne [int]$c.expect_photos.texts) {
                    # die Sends selbst nennen: die Zahl allein laesst im CI-Protokoll offen, welcher Text zu viel kam (Testdaten sind erfunden)
                    $seen = @($tx | ForEach-Object { $t = (Get-RequestText $_) -replace '\s+', ' '; "$($_.method): $($t.Substring(0, [math]::Min(160, $t.Length)))" })
                    $errs += "Text-Sends: $($tx.Count), erwartet $($c.expect_photos.texts) [$($seen -join ' | ')]"
                    if ($ex) { $errs += "  Cron-Execution $($ex[0].id): $(Get-ExecNodeCounts $ex[0].id @('Find due', 'Split chats', 'Send prompt'))" }
                    if ($subSendId) {
                        $subs = @()
                        try { $subs = @((Invoke-N8nGet "executions?workflowId=$subSendId&limit=20").data | Where-Object { [int]$_.id -gt $subMax } | Sort-Object { [int]$_.id }) } catch { $errs += "  core.sub_send_chat_prompt: Liste nicht lesbar ($($_.Exception.Message))" }
                        if ($subs.Count -eq 0) { $errs += '  core.sub_send_chat_prompt: keine gespeicherte Execution seit Fallbeginn' }
                        foreach ($s in $subs) { $errs += "  core.sub_send_chat_prompt $($s.id) ($($s.status)): $(Get-ExecNodeCounts $s.id $subSendNodes)" }
                    }
                }
                for ($pi = 0; $pi -lt $ph.Count; $pi++) {
                    $x = $ph[$pi]
                    if ("$($x.body.protect_content)" -ne 'true' -or $x.body.doc_png -ne $true) { $errs += "Foto ungeschuetzt oder kein PNG (protect_content=$($x.body.protect_content))" }
                    $per = $null -ne $c.expect_photos.photo_data
                    if ($per -or $null -ne $c.expect_photos.data) {
                        # Foto ohne Knoepfe: inline_keyboard ist $null, und die Pipe liefe einmal mit $null (ein leerer Knopf)
                        $got = @(@($x.body.reply_markup.inline_keyboard) | Where-Object { $null -ne $_ } | ForEach-Object { @($_) } | ForEach-Object { "$($_.callback_data)" })
                        $want = if ($per) { @($c.expect_photos.photo_data[$pi] | Where-Object { $null -ne $_ }) } else { @($c.expect_photos.data) }
                        $bad = ($got.Count -ne $want.Count) -or (@(0..([math]::Max(0, $want.Count - 1)) | Where-Object { $want.Count -and -not $got[$_].StartsWith([string]$want[$_]) }).Count -gt 0)
                        if ($bad) { $errs += "Foto $($pi + 1): Knopfdaten '$($got -join ',')' (erwartet Anfaenge '$($want -join ',')')" }
                    }
                }
            }
            if ($null -ne $c.expect_silent) {
                $silent = @($sends | Where-Object { [string]$_.body.disable_notification -ieq 'true' }).Count -gt 0
                # quiet_hours: vor dem Start und jetzt gelesen, damit ein Stundenwechsel dazwischen nicht rot macht
                $okSilent = if ('quiet_hours' -eq $c.expect_silent) { @($quietAt) + (Test-QuietHour) } else { [bool]$c.expect_silent }
                if ($silent -notin @($okSilent)) { $errs += "disable_notification: erwartet $($okSilent -join '/') ($($c.expect_silent)), gesendet $silent" }
            }
            if ($c.llm_expect) {
                $tasks = (@(Get-MockLlmRequests -Container $Container) | ForEach-Object { [string]$_.task }) -join "`n"
                foreach ($k in @($c.llm_expect.keys | Where-Object { $_ })) {
                    $missing = @(Get-CatalogFragments $k $recLang | Where-Object { -not $tasks.Contains($_) })
                    if ($missing.Count) { $errs += "LLM-Request: Grundtext $k ($recLang) fehlt '$($missing -join "' | '")'" }
                }
                if ($c.llm_expect.language -and -not $tasks.Contains("$recLang (")) { $errs += "LLM-Request ohne Sprachangabe '$recLang ('" }
            }
            foreach ($x in @($c.expect_sql | Where-Object { $_ })) {
                $q = @(Resolve-Sql @($x.sql))[0]
                $got = [string](@(Invoke-Sql $q) | Select-Object -First 1)
                if ($got.Trim() -ne [string]$x.expect) { $errs += "SQL '$($x.sql)': erwartet '$($x.expect)', ist '$($got.Trim())'" }
            }

            # Tipps nacheinander: jeweils die zuletzt gesendete Bestaetigungs-Frage beantworten, danach die neuen Sends pruefen.
            foreach ($tap in @($c.taps | Where-Object { $_ })) {
                $ask = @($sends | Where-Object { $_.body.reply_markup -and (@($_.body.reply_markup.inline_keyboard | ForEach-Object { $_ } | Where-Object { [string]$_.callback_data -like 'nhitl1|*' -or [string]$_.url })).Count -gt 0 }) | Select-Object -Last 1
                if (-not $ask) { $errs += 'Tipp: keine Bestaetigungs-Frage zum Antippen'; break }
                $before = $sends.Count
                Invoke-HitlResume -Url (Get-HitlResumeUrl -Request $ask -Approved ([bool]$tap.approved) -BridgeUrl $N8nUrl) | Out-Null
                $all = @(Wait-Sends $chat -Skip $before -Min ([math]::Max(1, @($tap.expect_keys | Where-Object { $_ }).Count)))
                $new = @($all | Select-Object -Skip $before)
                if ($new.Count -eq 0) { $errs += "Tipp (approved=$($tap.approved)): keine Folge-Nachricht"; break }
                $errs += @(Test-Sends $new @($tap.expect_keys) @($tap.expect_buttons) $recLang | ForEach-Object { "Tipp: $_" })
                $sends = $all
            }
        } catch {
            $errs += "Abbruch: $($_.Exception.Message)"
        } finally {
            if ($wfId) { try { (Invoke-N8nGet "executions?workflowId=$wfId&status=waiting&limit=20").data | ForEach-Object { Stop-Exec $_.id } } catch { } }
            if ($c.cron_enable) { try { Invoke-LifeagentsConfig @('reset', 'cron_enable', [string]$c.cron_enable) } catch { } }
            if ($scnSet) { try { Set-TestMockLlmScenarios -Container $Container -Port $llmPort } catch { Write-Host "    [WARN] Zusatz-Szenario nicht geloescht: $($_.Exception.Message)" -ForegroundColor Yellow } }
            foreach ($s in (Resolve-Sql $c.reset_sql)) { try { Invoke-Sql $s | Out-Null } catch { } }
            if ($c.tg_fail) { Invoke-ContainerQuiet "curl -s 'http://127.0.0.1:$mockPort/__fail?method=$($c.tg_fail)&off=1'" }
            if ($c.pause_timers) { Resume-TestTimers -Container $Container }
            if ($c.card_renderer) { try { Set-TestCardRenderer -Container $Container -On | Out-Null } catch { } }
        }
        if ($Verbose) { Get-Sends $chat | ForEach-Object { Write-Host "    > $((Get-RequestText $_) -replace "`n", ' / ')" -ForegroundColor DarkGray } }
        if ($errs.Count -eq 0) { $passed++; Write-Host '    [PASS]' -ForegroundColor Green }
        else { $failed++; Write-Host '    [FAIL]' -ForegroundColor Red; $errs | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow } }
    }
} finally {
    try { Set-OwnerLanguage -Container $Container -Code $ownerLangBefore } catch { }
}

Write-Host ''
Write-Host ('-' * 64)
Write-Host "cron_text_test: $passed bestanden, $failed fehlgeschlagen."
exit $failed
