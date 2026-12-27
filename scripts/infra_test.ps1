#Requires -Version 7.6
# Infra Sub-Workflow Tests (Tier 4).
# Prueft Sub-Workflows und Werkzeuge direkt und isoliert (Faelle und ihre Ziele: tests/agent/core/infra_cases.json, Feld target_name).
# Das HITL-Gate (agent.tool_human_approval) prueft diese Suite nicht: Approve/Decline deckt
# scripts\dev\hitl_gate_test.ps1 ab (echtes Send-and-Wait ueber Mock-Telegram). Depth-Gates (ic08/11/12) +
# web_search/expert_panel-Guards gehoeren hierher.
# Dazu der Fall Zeitgeber (nur im Voll-Lauf ohne -Id, nicht in infra_cases.json, ohne Harness): kein Cron des Verbunds feuert von
# selbst (DB-Abfrage + n8n-Liste).
#
# Jeder Test laeuft ueber einen dedizierten Harness-Webhook (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset).
# Das Skript pollt die Ziel-Execution (separater Datensatz, wie bei orch_test.ps1) und
# prueft den Ausgabewert eines bestimmten Nodes.
#
# Assertions je Case: must_be_nonempty / must_contain / must_not_contain / must_equal.
# Optional je Case: requires = Name eines State-Blocks (z. B. 'mock_paperless'; Punkt-Pfad 'mock_llm.cred_id' = Feld darin muss
#   gesetzt sein) oder eine Liste davon, ohne die der Case mit klarem
#   Hinweis fehlschlaegt (statt gegen eine fehlende Attrappe zu laufen); der Body-Platzhalter __OWNER_CHAT_ID__ pairt den
#   Substrat-Owner deterministisch (Set-OwnerTelegramPairing, uid $TestOwnerTelegramUid wie mock_route_test) und setzt die uid ein,
#   fuer Pfade, die einen aufgeloesten Haushalts-Absender brauchen (agent.sub_dispatch_tool: core.fn_resolve_service
#   ist fail-closed fuer unbekannte Absender). agent_state: true = der Fall prueft einen Knoten hinter den Agenten-Toren;
#   vorher Fixture-Seed, Owner-Pairing und abgeschlossenes Onboarding (Initialize-AgentTestState wie mock_route_test).
#   chat_history {table, messages[]} = Gedaechtnis der Session (body.chat_id) erst leeren, dann diese Unterhaltung hineinlegen
#   (Set-TestChatHistory wie n8n_test/mock_route_test); leeres messages[] = Fall ohne Vorgeschichte, unabhaengig von der Reihenfolge.
#   timeout_s = eigene Zeitgrenze statt -Timeout.
# kern {service, ...} = Faelle zum Weg in den Dienst provisioning/kern (Vermittler agent.sub_dispatch_agent, Zweig 'In kern?'):
#   service: off = kein Dienst; on = Test-Dienst; late = er startet erst nach dem Auftrag; wrong_secret = er kennt ein anderes Geheimnis als n8n.
#   packages = Einstellung runtime.kern_packages waehrend des Falls (fehlt = none). ran/not_ran = Knoten, die gelaufen bzw. nicht gelaufen
#   sein muessen. starts [min, max] = Laeufe von 'Start kern run'. returns = genau diese Felder in der Rueckgabe. text = Textkatalog-
#   Schluessel ihres output. runs = neue Zeilen in agent.runs. alarm = eine Meldung an den Owner, beim zweiten Durchgang keine weitere.
#   card: open | restart = Karte ueber den echten Telegram-Eingang (body.text), Ja getippt; restart startet den Dienst davor neu. calls =
#   Werkzeug-Aufrufe der KI-Attrappe, rows = Tabelle samt WHERE der geschriebenen Zeile (vorher und nachher geleert).
#   body.package und body.agent der Faelle mit laufendem Dienst sagen, welche Pakete und Agenten er kennt. Er ist ein eigener
#   Container mit dem Code des ausgelieferten; <projekt>-kern bleibt danach angehalten, weil llm_gateway_test und bot_menu_test dessen
#   Port selbst belegen.
#
# -Twin <Paket> [-Case cc06,ce01] = statt der Faelle oben der Zwillings-Lauf: Jeder Fall aus tests/agent/<Paket>/ laeuft vom selben Datenbestand aus
#   zweimal unter n8n (a, b) und einmal im Dienst kern (k), nur runtime.kern_packages ist anders. provisioning/kern/test/twin_report.ts
#   vergleicht a mit b (Eichung) und a mit k; ein roter Vergleich haelt die uebrigen Faelle nicht auf. Ohne -Case alle Faelle.
#   Szenarien: Feld scenarios des Falls, sonst bei <Paket>_e2e_cases provisioning/kern/test/fixtures/cases/e2e_scenarios.json, sonst tests/mock_llm.
#   twin_cases.json: outcome = approved | declined | expired | null (keine Karte; fehlt = Schreib-Probe Ja, sonst Nein), adjust = erst Anpassen.
#   red = id des Vorbilds: ein weiterer n8n-Durchgang mit eingebautem Fehler (scenarios oder extra_message), der Vergleich muss ihn an den
#   Orten expect_red finden. Er laeuft nur, wenn -Case ihn und sein Vorbild nennt.
#   Die Spuren twin_<Fall>_<Durchgang>.out liegen danach im Log-Ordner des Verbunds.
#
# Usage:  .\scripts\infra_test.ps1 [-Id ic01] [-Timeout 30] [-Verbose]
#         .\scripts\infra_test.ps1 -Twin <Paket> [-Case cc06,ce01]
# Exit-Code = Anzahl Fehler; 1 ohne Lauf, wenn ein Mock fehlt, den ein gewaehlter Fall verlangt (`requires`).
# Voraussetzungen: Harnesses aktiv (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset);
#   .env mit TEST_HARNESS_SECRET; die Mocks, die die gewaehlten Faelle verlangen (Feld requires; scripts\dev\enable_mock_*.ps1),
#   die Vorabpruefung nennt fehlende samt Befehl.
#         -Id ic01,ic02 = mehrere Faelle (unbekannte id = Abbruch vor dem Lauf).
#         -ForceAbortId ic01 = Testschalter: wirft am Anfang dieses Falls eine Ausnahme (zeigt den Abbruch-Pfad ohne echte Last).
# Eine Ausnahme im Fall (z. B. HTTP 500 vom Eingang unter Last) macht nur diesen Fall rot, der Lauf geht weiter.
param(
    [string[]]$Id,
    [string]$ForceAbortId,
    [int]$Timeout = 30,
    [switch]$Verbose,
    [string]$Twin,
    [string[]]$Case
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\lib\dotenv.ps1"
Import-DotEnvVariables "$RepoRoot\.env"
# N8N_URL/N8N_API_KEY kommen aus dem Docker-Test-Substrat, nicht aus .env.
. "$PSScriptRoot\dev\test_n8n_state.ps1"
. "$PSScriptRoot\lib\test_stack.ps1"   # Get-TestStackScheduleLeaks, Invoke-SqlViaTempFile (test_common.ps1)
$conn       = Get-TestN8nConnection
$N8N_URL     = $conn.Url
$N8N_API_KEY = $conn.ApiKey
if ([string]::IsNullOrEmpty($TEST_HARNESS_SECRET)) { throw "TEST_HARNESS_SECRET ist nicht gesetzt in .env" }
$Headers    = @{ 'X-N8N-API-KEY' = $N8N_API_KEY }
$AuthHeader = 'X-Test-Auth'

function Find-Exec([string]$WfId, [datetime]$Since) {
    $all = @()
    foreach ($st in @('', 'waiting', 'running')) {
        $url = "executions?workflowId=$WfId&limit=10"; if ($st) { $url += "&status=$st" }
        try { $all += (Invoke-N8nGet $url).data } catch { }
    }
    $all | Where-Object { try { ([datetime]$_.startedAt).ToUniversalTime() -ge $Since.AddSeconds(-10) } catch { $false } } |
        Sort-Object { ([datetime]$_.startedAt).ToUniversalTime() } -Descending | Select-Object -First 1
}

function Get-FieldValue([object]$RunData, [string]$NodeName, [string]$FieldPath) {
    try {
        if (-not $RunData.PSObject.Properties.Name.Contains($NodeName)) { return $null }
        $obj = $RunData.$NodeName[0].data.main[0][0].json
        foreach ($seg in $FieldPath -split '\.') {   # ein rein numerisches Segment indiziert ein Array (opinions.0.model)
            if ($null -eq $obj) { return $null }
            if ($seg -match '^\d+$' -and $obj -is [array]) { $obj = if ([int]$seg -lt $obj.Count) { $obj[[int]$seg] } else { $null } }
            else { $obj = $obj.$seg }
        }
        return $obj
    } catch { return $null }
}

function Send-InfraRequest([string]$Url, [string]$Json, [int]$TimeoutSec) {
    Invoke-RestMethod -Uri $Url -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } -TimeoutSec $TimeoutSec `
        -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($Json)) | Out-Null
}

# --- Faelle mit dem Dienst provisioning/kern (Feld kern) ---
$KernProject = (Get-TestN8nTarget -Container $conn.Container).Project
$KernName    = Get-TestStackUnitName -Project $KernProject -Unit 'n8ntest-gwt-kern'
$kernMode    = ''      # Zustand nach dem letzten Fall mit kern; leer = noch keiner
$kernShipped = $null   # docker inspect von <projekt>-kern: Abbild, Nutzer, Einstieg, Volume
function Wait-Until([int]$Sec, [scriptblock]$Probe) {
    $until = (Get-Date).AddSeconds($Sec)
    while ($true) {
        $hit = & $Probe
        if ($hit) { return $hit }
        if ((Get-Date) -ge $until) { return $null }
        Start-Sleep -Milliseconds 1000
    }
}
function Invoke-KernDocker([string]$What, [string[]]$DockerArgs) {
    $r = Invoke-Native docker $DockerArgs
    if ($r.Code -ne 0) { throw "$What fehlgeschlagen (Exit $($r.Code)): $(@($r.Output | Select-Object -Last 8) -join ' | ')" }
    return ($r.Output -join "`n").Trim()
}
function Get-KernCaseValue([string]$Name) { @($allCases | Where-Object { $_.kern -and $_.kern.service -ne 'off' } | ForEach-Object { $_.body.$Name } | Sort-Object -Unique) }
function Set-KernPackages([string]$Value) {
    $got = Invoke-SqlViaTempFile -Container $conn.Container -Sql "UPDATE core.config SET value = '$Value' WHERE category = 'runtime' AND key = 'kern_packages' RETURNING value;"
    if ($got -cne $Value) { throw "runtime.kern_packages = $Value nicht gesetzt: $got" }
}
# Vor dem ersten Abgleich mit gekoppeltem Owner gibt es den Container nicht, und docker stop scheiterte an ihm.
function Stop-ShippedKern {
    if (Invoke-KernDocker 'docker ps' @('ps', '-q', '--filter', "name=^$KernProject-kern$")) {
        Invoke-KernDocker 'Anhalten des ausgelieferten Dienstes kern' @('stop', '-t', '40', "$KernProject-kern") | Out-Null
    }
}
function Remove-KernService {
    Invoke-Native docker @('stop', '-t', '40', $KernName) | Out-Null
    Invoke-Native docker @('rm', '-fv', $KernName) | Out-Null
}
# Fuellt kern_code und kern.env auf dem Weg der Auslieferung, dann geht der ausgelieferte Dienst aus: Zwei zugleich laesst die Sperre in
# der Datenbank nicht zu. Der Owner muss vorher gekoppelt sein (agent_state), sonst schreibt die Installation nichts.
function Initialize-KernService {
    $mocks = $script:TestStackMockSwitches
    # hand-injected: Das Profil dev speichert diese zwei nie in core.env (collect_release_inputs), und ohne sie schreibt install_kern.sh
    # kern.env nicht. Den Weg mit gespeicherten Werten geht genericity.yml.
    foreach ($k in 'TELEGRAM_BOT_TOKEN', 'ANTHROPIC_API_KEY') {
        Invoke-KernDocker "$k in core.env" @('exec', $conn.Container, 'sh', '-c', 'grep -q "^$1=." /etc/lifeagents/core.env || printf "%s=%s\n" "$1" "$2" >> /etc/lifeagents/core.env', 'sh', $k, $script:TestStackMockAnswers[$k]) | Out-Null
    }
    $said = foreach ($pkg in Get-KernCaseValue 'package') {
        Invoke-KernDocker "lifeagents package activate $pkg" @('exec', '-e', "LIFEAGENTS_TELEGRAM_API=$($mocks.LIFEAGENTS_TELEGRAM_API)", $conn.Container, 'lifeagents', 'package', 'activate', $pkg)
    }
    foreach ($w in @(@('KERN_MODEL_URL', $mocks.LIFEAGENTS_LLM_UPSTREAM), @('TELEGRAM_API_URL', $mocks.LIFEAGENTS_TELEGRAM_API))) {
        $line = (Invoke-Native docker @('exec', $conn.Container, 'grep', "^$($w[0])=", '/kern/kern.env')).Output -join '|'
        if ($line -cne "$($w[0])=$($w[1])") { throw "kern.env zeigt mit $($w[0]) nicht auf die Attrappe (erwartet $($w[1])) - der Dienst riefe die echte Adresse. Ausgabe des Abgleichs: $(@("$said" -split "`n" | Select-Object -Last 6) -join ' | ')" }
    }
    Stop-ShippedKern
    $script:kernShipped = (Invoke-KernDocker 'docker inspect kern' @('inspect', "$KernProject-kern") | ConvertFrom-Json)[0]
}
function Wait-KernHealth {
    if (Wait-Until 60 { (Invoke-Native docker @('exec', $conn.Container, 'curl', '-fsS', '--max-time', '2', '-o', '/dev/null', 'http://127.0.0.1:8095/health')).Code -eq 0 }) { return }
    throw "Test-Dienst kern antwortet nicht: $((Invoke-Native docker @('logs', '--tail', '8', $KernName)).Output -join ' | ')"
}
function Start-KernService([switch]$WrongSecret) {
    $c = $kernShipped.Config
    $volume = [string]($kernShipped.Mounts | Where-Object { $_.Destination -eq '/kern' }).Name
    $entry = [string]$c.Entrypoint[-1]
    if ($WrongSecret) {
        # Erst nach dem Einlesen von kern.env: Die Datei ueberschreibt, was der Container mitbringt.
        $own = $entry.Replace('exec node ', "export KERN_SECRET=test-fake-kern-secret-not-known-to-n8n`nexec node ")
        if ($own -ceq $entry) { throw "Einstieg von $KernProject-kern ohne 'exec node' - Geheimnis nicht austauschbar." }
        $entry = $own
    }
    # docker-lokal: Abbild des ausgelieferten Dienstes, der Verbund hat es schon
    Invoke-KernDocker 'Start des Test-Dienstes kern' (@('run', '-d', '--pull', 'never') + (Get-TestStackUnitCommon $KernProject 'n8ntest-gwt-kern' $RepoRoot) + @(
        '--user', $c.User, '--init', '--read-only', '--tmpfs', '/tmp:size=16m', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true', '-v', "${volume}:/kern:ro",
        '-e', 'NODE_OPTIONS=--dns-result-order=ipv4first', '-e', "KERN_AGENTS=$((Get-KernCaseValue 'agent') -join ',')", '-e', 'KERN_CRONS=', '-e', 'KERN_INGRESS=off',
        '--entrypoint', 'sh', $c.Image, '-c', $entry)) | Out-Null
    Wait-KernHealth
}
function Set-KernService([string]$Mode) {
    if ($Mode -eq $kernMode -and $Mode -eq 'on') { return }
    $script:kernMode = 'changing'
    Remove-KernService
    if ($Mode -eq 'off') { Stop-ShippedKern }
    elseif (-not $kernShipped) { Initialize-KernService }
    if ($Mode -in @('on', 'wrong_secret')) { Start-KernService -WrongSecret:($Mode -eq 'wrong_secret') }
    $script:kernMode = $Mode
}
# Am Ende jedes Laufs: Bliebe der Schalter stehen, riefe jede spaetere Suite auf diesem Verbund einen Dienst, den es nicht mehr gibt.
function Stop-KernCases {
    if (-not $kernMode) { return }
    Remove-KernService
    Invoke-Native docker @('stop', '-t', '40', "$KernProject-kern") | Out-Null   # laeuft noch, wenn die Vorbereitung abbrach
    Set-KernPackages 'none'
}

# Test-KernRun: prueft Knoten, Rueckgabe und Lauf-Zeilen eines Vermittler-Laufs -> Fehlertexte, leer = in Ordnung.
function Test-KernRun($Kern, $Exec, [string[]]$RunIds) {
    $rd = $Exec.data.resultData.runData
    $times = { param([string]$Node) if ($rd.PSObject.Properties[$Node]) { @($rd.$Node).Count } else { 0 } }
    foreach ($n in $Kern.ran) { if (-not (& $times $n)) { "Knoten '$n' lief nicht" } }
    foreach ($n in $Kern.not_ran) { if (& $times $n) { "Knoten '$n' lief unerwartet" } }
    if ($Kern.starts) {
        $n = & $times 'Start kern run'
        if ($n -lt $Kern.starts[0] -or $n -gt $Kern.starts[1]) { "'Start kern run' lief $n Mal, erwartet $($Kern.starts -join ' bis ')" }
    }
    if ($Kern.returns) {
        # Die Rueckgabe eines Unter-Ablaufs ist die Ausgabe seines zuletzt gelaufenen Knotens.
        $last = [string]$Exec.data.resultData.lastNodeExecuted
        $items = @(if ($last) { @($rd.$last)[-1].data.main[0] })
        $fields = (@($items | ForEach-Object { $_.json.PSObject.Properties.Name }) | Sort-Object) -join ','
        if ($items.Count -ne 1 -or $fields -cne ((@($Kern.returns) | Sort-Object) -join ',')) { "Rueckgabe aus '$last': $($items.Count) Element(e) mit '$fields', erwartet eines mit '$($Kern.returns -join ',')'" }
        if ($Kern.text) {
            $want = Invoke-SqlViaTempFile -Container $conn.Container -Sql "SELECT core.fn_ui_text('$($Kern.text)', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang');"
            if (-not $items.Count -or [string]$items[0].json.output -cne $want) { "Rueckgabe-Text ist nicht $($Kern.text)" }
        }
    }
    if ($null -ne $Kern.runs) {
        if ($RunIds.Count -ne $Kern.runs) { "$($RunIds.Count) neue Zeile(n) in agent.runs, erwartet $($Kern.runs)" }
        elseif ($RunIds.Count -eq 1 -and $RunIds[0] -ne (Get-FieldValue $rd 'Runtime' 'run_id')) { 'Die Zeile in agent.runs traegt nicht die run_id des Vermittlers' }
    }
}
function Get-NewKernRuns([string]$Since) { @(Invoke-SqlViaTempFile -Container $conn.Container -Sql "SELECT run_id FROM agent.runs WHERE started_at >= '$Since';" -AsLines | Where-Object { $_ }) }

# Zaehlt nach dem ersten Durchgang die Meldungen, schickt denselben Auftrag noch einmal und zaehlt wieder.
function Test-KernAlarm([string]$WfId, [string]$Url, [string]$Json, [int]$Sec, [string]$FirstId, [datetime]$Since) {
    $alarms = { @(Get-MockTelegramRequests -Container $conn.Container | Where-Object {
        $_.method -eq 'sendMessage' -and [string]$_.body.chat_id -eq "$PairedOwnerUid" -and ([string]$_.body.text).Contains('kern_unreachable') }).Count }
    [void](Wait-Until 15 { (& $alarms) -gt 0 })
    $n = & $alarms
    if ($n -ne 1) { return "$n Meldung(en) an den Owner nach dem ersten Durchgang, erwartet 1" }
    Send-InfraRequest $Url $Json ($Sec + 10)
    $second = Wait-Until 10 { $e = Find-Exec $WfId $Since; if ($e -and $e.id -ne $FirstId -and $e.status -notin @('running', 'new')) { $e } }
    if (-not $second -or -not (Get-ExecDetail $second.id).data.resultData.runData.PSObject.Properties['Kern alarm']) { return "Zweiter Durchgang erreichte 'Kern alarm' nicht" }
    Start-Sleep -Seconds 3   # der Versand laeuft ohne Warten
    $n = & $alarms
    if ($n -ne 1) { "$n Meldungen an den Owner nach dem zweiten Durchgang, erwartet weiter 1" }
}

function Get-WaitingExecs([datetime]$Since) {
    @((Invoke-N8nGet 'executions?status=waiting&limit=100').data | Where-Object { $_ -and ([datetime]$_.startedAt).ToUniversalTime() -ge $Since })
}
# Karte des Dienstes ueber den echten Telegram-Eingang: Verteiler -> Vermittler -> Dienst -> Karte -> Tipp -> genau eine Zeile.
function Test-KernCard($Case) {
    $db = $conn.Container; $text = [string]$Case.body.text; $answer = "Erledigt $text"
    $drop = "DELETE FROM $($Case.kern.rows);"
    [void](Invoke-SqlViaTempFile -Container $db -Sql $drop)
    Clear-ChatSessionMemory -Container $db -SessionId "$PairedOwnerUid"
    Clear-MockTelegramRequests -Container $db
    try {
        # final gilt fuer den Dienst; der Verteiler antwortet nach dem Werkzeug nur mit seinem Signal (tests/mock_llm/server.js).
        Set-TestMockLlmScenarios -Container $db -Scenarios @([ordered]@{ match = $text; per_run = $true; final = $answer; calls = $Case.kern.calls })
        $in = Resolve-OrchestratorIngress -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY
        $before = Get-MaxExecId $in.OrchWfId
        $dbStart = Invoke-SqlViaTempFile -Container $db -Sql 'SELECT clock_timestamp();'
        $since = Send-TelegramIngress -IngressUrl $in.Url -Secret $in.Secret -ChatId $PairedOwnerUid -FromUid $PairedOwnerUid -Text $text
        $card = Wait-Until 60 { Get-MockTelegramRequests -Container $db | Where-Object { $_.method -eq 'sendMessage' -and ($_.body.reply_markup | ConvertTo-Json -Depth 8 -Compress) -match '"hitl:[0-9a-f]{32}:a"' } | Select-Object -First 1 }
        if (-not $card) { return 'Keine Karte im Telegram-Protokoll' }
        $runs = @(Get-NewKernRuns $dbStart)
        $parked = Invoke-SqlViaTempFile -Container $db -Sql "SELECT count(*) FROM agent.runs WHERE started_at >= '$dbStart' AND state = 'waiting';"
        if ($runs.Count -ne 1 -or $parked -ne '1') { "Bei offener Karte $($runs.Count) neue Zeile(n) in agent.runs, davon $parked wartend, erwartet je 1" }
        if (@(Get-WaitingExecs $since).Count) { 'Bei offener Karte wartet ein n8n-Lauf' }
        if ($Case.kern.card -eq 'restart') {
            Invoke-KernDocker 'Neustart des Test-Dienstes kern' @('restart', '-t', '40', $KernName) | Out-Null
            Wait-KernHealth
        }
        Invoke-HitlResume -Url (Get-HitlResumeUrl -Request $card -Approved $true -BridgeUrl $N8N_URL)
        # Uebergeht den Lauf des Tipps, der frueher endet. Selbst tippt er hier nicht: Die Karte des Dienstes traegt keine n8n-Lauf-Kennung.
        $orch = Wait-ExecResolvingGates -WfId $in.OrchWfId -AfterId $before -Approve $true -Container $db -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY
        if ($orch.status -ne 'success') { "Lauf des Verteilers: '$($orch.status)', erwartet success" }
        $sent = @(Get-MockTelegramRequests -Container $db)
        $answers = @($sent | Where-Object { $_.method -eq 'sendMessage' -and [string]$_.body.chat_id -eq "$PairedOwnerUid" -and ([string]$_.body.text).Contains($answer) }).Count
        if ($answers -ne 1) { "Antwort $answers Mal gesendet, erwartet 1" }
        if (-not @($sent | Where-Object { $_.method -eq 'editMessageText' -and [string]$_.body.message_id -eq [string]$card.result_message_id -and -not $_.body.reply_markup }).Count) { 'Knoepfe der Karte stehen noch' }
        $left = Invoke-SqlViaTempFile -Container $db -Sql @"
SELECT (SELECT count(*) FROM $($Case.kern.rows)) || ' ' || (SELECT count(*) FROM agent.hitl_pending) || ' ' ||
       (SELECT string_agg(state, ',') FROM agent.runs WHERE started_at >= '$dbStart');
"@
        if ($left -cne '1 0 done') { "Geschriebene Zeilen, Zeilen in agent.hitl_pending, Stand der Laeufe: '$left', erwartet '1 0 done'" }
        if (@(Get-WaitingExecs $since).Count) { 'Nach der Antwort wartet noch ein n8n-Lauf' }
    } finally {
        Set-TestMockLlmScenarios -Container $db
        [void](Invoke-SqlViaTempFile -Container $db -Sql $drop)
    }
}

# --- Zwillings-Lauf (-Twin): derselbe Auftrag unter n8n und im Dienst kern, vom selben Datenbestand aus ---
$TwinBase   = '/tmp/twin_base.sql'   # im Postgres-Container
$TwinFields = @('id', 'name', 'task', 'chat_id', 'chat_history', 'expect_handover', 'expect_handover_target', 'expected_behavior', 'expected_tool', 'expected_tool_args', 'notes',
    'precondition_sql', 'setup_sql', 'teardown_sql', 'timeout_s', 'verify_sql', 'expect', 'is_negative', 'adjust', 'outcome', 'scenarios', 'red', 'expect_red', 'extra_message')
# n8n haelt seine Tabellen in public; alles andere gehoert dem Bot.
$TwinTables = "FROM pg_tables WHERE schemaname NOT IN ('public', 'information_schema') AND schemaname !~ '^pg_'"

function Get-TwinCases([string]$Package) {
    $e2eScenarios = @([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/kern/test/fixtures/cases/e2e_scenarios.json'), $Utf8NoBom) | ConvertFrom-Json)
    $seen = @{}
    foreach ($suite in "${Package}_cases", "${Package}_e2e_cases", 'twin_cases') {
        foreach ($raw in Get-SuiteCases (Join-Path $RepoRoot 'tests/agent' $Package "$suite.json")) {
            $c = Resolve-DatePlaceholderDeep -Obj $raw
            $odd = @($c.PSObject.Properties.Name | Where-Object { $_ -cnotin $TwinFields -and $_ -notlike '_*' })
            if ($odd.Count) { throw "$suite $($c.id): unbekannte Angabe $($odd -join ', ')" }
            if ($seen[$c.id]) { throw "Fall-id '$($c.id)' doppelt: $($seen[$c.id]) und $suite" }
            $seen[$c.id] = $suite
            if ($c.outcome -and $c.outcome -cnotin @('approved', 'declined', 'expired')) { throw "$suite $($c.id): outcome '$($c.outcome)' unbekannt" }
            if ($c.adjust -and -not $c.adjust.text) { throw "$suite $($c.id): adjust ohne text" }
            if ($c.red -and -not ($c.expect_red -and ($c.scenarios -or $c.extra_message))) { throw "$suite $($c.id): red braucht expect_red und scenarios oder extra_message" }
            if (-not $c.red -and -not $c.task) { throw "$suite $($c.id): ohne task" }
            $e2e = $suite -like '*_e2e_cases'
            [pscustomobject]@{ Id = [string]$c.id; Case = $c; Sender = (Resolve-TestCaseChatId $c)
                # Ohne outcome wie die Treiber der zwei Fall-Arten: Schreib-Probe Ja, sonst Nein. e2e behaelt auch seine test_-Kennung.
                Outcome = $(if ($c.outcome) { [string]$c.outcome } elseif ($e2e) { 'approved' } else { 'declined' })
                Chat = $(if ($e2e) { [string]$c.chat_id } else { [string](Resolve-TestCaseChatId $c) })
                Scenarios = @(if ($c.scenarios) { $c.scenarios } elseif ($e2e) { $e2eScenarios }) }
        }
    }
}
# Die genannten Faelle; ein Fall mit eingebautem Fehler (red = id seines Vorbilds) braucht den Durchgang a des Vorbilds.
function Select-TwinCases([object[]]$All, [string[]]$Want) {
    $missing = @($Want | Where-Object { $_ -notin @($All.Id) })
    if ($missing.Count) { throw "Testfall nicht gefunden: $($missing -join ', ')." }
    $picked = @($All | Where-Object { $_.Id -in $Want })
    foreach ($r in $picked | Where-Object { $_.Case.red }) { if ($r.Case.red -notin $Want) { throw "$($r.Id) braucht den Fall $($r.Case.red) im selben Lauf." } }
    return $picked
}
function Invoke-TwinSql([string]$Sql) { Invoke-SqlViaTempFile -Container $conn.Container -Sql $Sql }

# -a ohne public: nur Daten, samt Staenden der Zaehler. Zurueck geht es in einer Transaktion wie bei der Ruecksicherung (backup_cli.sh);
# n8n und der Dienst bleiben verbunden, haelt einer eine Sperre, scheitert der Fall statt zu haengen. Kein CASCADE: Hinge je eine
# Tabelle von n8n an einer unseren, bricht es ab. Der Abzug setzt lock_timeout am Anfang auf 0, da sind alle Sperren schon genommen.
# replica: Der Schutz vor dem Leeren von agent.core_contexts gilt sonst auch hier; die Zeilen kommen in derselben Transaktion zurueck.
function Save-TwinBase {
    $pg = (Get-TestN8nTarget -Container $conn.Container).Postgres
    Invoke-KernDocker 'Abzug des Datenbestands' @('exec', '-u', 'postgres', $pg, 'pg_dump', '-a', '--disable-triggers', '-N', 'public', '-f', $TwinBase, $script:TestN8nDbName) | Out-Null
}
function Reset-TwinBase {
    $empty = "DO `$`$ BEGIN EXECUTE (SELECT 'TRUNCATE ' || string_agg(format('%I.%I', schemaname, tablename), ', ') $TwinTables); END `$`$;"
    $r = Invoke-TestN8nPsql -Container $conn.Container -PsqlArgs @('-q', '-o', '/dev/null', '-c', 'BEGIN', '-c', "SET LOCAL lock_timeout = '20s'; SET LOCAL session_replication_role = replica", '-c', $empty, '-f', $TwinBase, '-c', 'COMMIT')
    if ($r.Code -ne 0) { throw "Datenbestand nicht zurueckgesetzt: $(@($r.Output | Select-Object -Last 4) -join ' | ')" }
}

# Offene Laeufe seit $Before (n8n) bzw. $Since (Dienst). Einen Lauf ohne gespeicherte Daten loescht n8n nur weich und laesst ihn auf running.
function Get-TwinOpen([long]$Before, [string]$Since) {
    Invoke-TwinSql @"
SELECT (SELECT count(*) FROM public.execution_entity WHERE id > $Before AND status IN ('new', 'running', 'waiting') AND "deletedAt" IS NULL) || ' ' ||
       (SELECT count(*) FROM agent.runs WHERE started_at >= '$Since' AND state IN ('running', 'waiting'));
"@
}
# Karte aus dem Protokoll: ready, sobald ihr Lauf wirklich wartet; leer = noch nicht.
function Get-TwinCardState([string]$Token) {
    Invoke-TwinSql @"
SELECT CASE WHEN c.stage = 'info' OR c.status <> 'open' THEN 'closed'
            WHEN c.execution_id LIKE 'kern-%' THEN (SELECT 'ready' FROM agent.runs r WHERE r.card_token = c.token AND r.state = 'waiting')
            ELSE (SELECT 'ready' FROM public.execution_entity e WHERE e.id = c.execution_id::bigint AND e.status = 'waiting' AND e."waitTill" IS NOT NULL) END
FROM agent.hitl_cards c WHERE c.token = '$Token';
"@
}
# Beide Seiten sehen von selbst nach: der Dienst alle 15 s nach expires_at, n8n etwa jede Minute nach waitTill (wie hitl_gate_test.ps1).
function Set-TwinCardExpired([string]$Token) {
    [void](Invoke-TwinSql @"
UPDATE agent.hitl_cards SET expires_at = created_at + interval '1 millisecond' WHERE token = '$Token';
UPDATE public.execution_entity SET "waitTill" = now() WHERE id = (SELECT execution_id::bigint FROM agent.hitl_cards WHERE token = '$Token' AND execution_id ~ '^[0-9]+$');
"@)
}

# Ein Auftrag an den Vermittler, bis nichts mehr offen ist. $Answer: a, d, e = Knopf der Karte, x = ablaufen lassen.
function Invoke-TwinOrder([string]$Task, [string]$Chat, [string]$Answer, [string]$Since, [hashtable]$Seen) {
    $res = [pscustomobject]@{ Errors = @(); Returned = @(); Cards = 0 }
    $before = [long](Invoke-TwinSql 'SELECT COALESCE(max(id), 0) FROM public.execution_entity;')
    $json = [ordered]@{ workflow_id = $wfMap["agent.$TwinAgent"]; package = $Twin; agent = $TwinAgent; task = $Task; chat_id = $Chat; call_depth = 1 } | ConvertTo-Json -Compress
    # Mit einer Karte antwortet der Harness erst nach dem Tipp, den setzt die Schleife unten.
    try { Send-InfraRequest "$N8N_URL/webhook/dispatch-test" $json 4 } catch { if (-not (Test-RestTimeout $_)) { throw } }
    $limit = if ($Answer -eq 'x') { 180 } else { 90 }
    $until = (Get-Date).AddSeconds($limit); $quiet = 0
    # Zweimal nacheinander leer: Zwischen zwei Laeufen einer Kette ist kurz keiner offen.
    while ($quiet -lt 2) {
        foreach ($m in Get-MockTelegramRequests -Container $conn.Container) {
            if (-not (($m.body.reply_markup | ConvertTo-Json -Depth 8 -Compress) -match '"hitl:([0-9a-f]{32}):')) { continue }
            $token = $Matches[1]
            $state = if ($Seen[$token]) { '' } else { Get-TwinCardState $token }
            if (-not $state) { continue }
            $Seen[$token] = $true
            if ($state -ne 'ready') { continue }
            $res.Cards++
            if ($Answer -eq 'x') { Set-TwinCardExpired $token }
            else { Invoke-HitlResume -Url (Get-HitlResumeUrl -Request $m -Approved ($Answer -ne 'd') -Choice $Answer -BridgeUrl $N8N_URL) | Out-Null }
        }
        $open = Get-TwinOpen $before $Since
        if ($open -eq '0 0') { $quiet++ } else { $quiet = 0 }
        if ($quiet -lt 2 -and (Get-Date) -ge $until) {
            $res.Errors += "Nach $limit s noch offen (Laeufe in n8n, im Dienst): $open"
            # Sonst schriebe ein haengender Lauf in den naechsten Durchgang.
            Invoke-SqlViaTempFile -Container $conn.Container -AsLines -Sql "SELECT id FROM public.execution_entity WHERE id > $before AND status IN ('new', 'running', 'waiting');" | Where-Object { $_ } | ForEach-Object { Stop-Exec $_ }
            break
        }
        Start-Sleep -Seconds 1
    }
    $found = Invoke-TwinSql "SELECT id || ' ' || status FROM public.execution_entity WHERE id > $before AND ""workflowId"" = '$($wfMap['agent.sub_dispatch_agent'])' ORDER BY id LIMIT 1;"
    if (-not $found) { $res.Errors += 'Kein Lauf des Vermittlers'; return $res }
    $id, $status = $found -split ' '
    if ($status -ne 'success') { $res.Errors += "Lauf $id des Vermittlers: $status, erwartet success"; return $res }
    $res.Returned = @(Get-TwinReturned (Invoke-WebRequest -Uri "$N8N_URL/api/v1/executions/$id`?includeData=true" -Headers $Headers -TimeoutSec 30).Content)
    return $res
}
# Rueckgabe = Ausgabe des zuletzt gelaufenen Knotens. Als roher Text: ConvertFrom-Json aenderte Zeitpunkte und Listen mit einem Eintrag.
function Get-TwinReturned([string]$Raw) {
    $result = [System.Text.Json.JsonDocument]::Parse($Raw).RootElement.GetProperty('data').GetProperty('resultData')
    $run = @($result.GetProperty('runData').GetProperty($result.GetProperty('lastNodeExecuted').GetString()).EnumerateArray())[-1]
    foreach ($item in @($run.GetProperty('data').GetProperty('main').EnumerateArray())[0].EnumerateArray()) { $item.GetProperty('json').GetRawText() }
}

# Rohe Zeilen eines Attrappen-Protokolls; bei der KI-Attrappe die Bodies ihrer Zeilen __request (MOCK_LLM_FULL_LOG).
function Read-TwinLog([string]$Name) {
    $fs = [System.IO.File]::Open((Resolve-TestMockLogPath -Target (Get-TestN8nTarget -Container $conn.Container) -LogFile $Name), 'Open', 'Read', 'ReadWrite')
    try { $text = [System.IO.StreamReader]::new($fs, $Utf8NoBom).ReadToEnd() } finally { $fs.Dispose() }
    foreach ($line in $text.Split("`n", [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $root = [System.Text.Json.JsonDocument]::Parse($line).RootElement; $method = [System.Text.Json.JsonElement]::new()
        $kind = if ($root.TryGetProperty('method', [ref]$method)) { $method.GetString() } else { '' }
        if ($Name -like '*mock_llm*') { if ($kind -eq '__request') { $root.GetProperty('body').GetRawText() } }
        elseif (-not $kind.StartsWith('__')) { $line }
    }
}
function Get-TwinTables {
    # jsonb_agg statt json_agg: ohne Zeilenumbruch zwischen den Zeilen, also genau eine Ausgabe-Zeile je Tabelle.
    $sql = "SELECT format('SELECT %L || COALESCE(jsonb_agg(to_jsonb(t))::text, ''[]'') FROM %I.%I t', to_json(schemaname || '.' || tablename)::text || ':', schemaname, tablename) $TwinTables ORDER BY schemaname, tablename \gexec"
    Invoke-SqlViaTempFile -Container $conn.Container -Sql $sql -AsLines | Where-Object { $_ }
}
function Test-TwinToolCall([string[]]$Model, [string]$Tool) {
    foreach ($body in $Model) {
        foreach ($m in ($body | ConvertFrom-Json).messages) { if (@($m.content | Where-Object { $_.type -eq 'tool_use' -and $_.name -eq $Tool }).Count) { return $true } }
    }
    return $false
}

# Ein Durchgang: a, b = n8n, k = Dienst kern, r1 bis r3 = n8n mit eingebautem Fehler ($Red). Schreibt twin_<Fall>_<Durchgang>.out in den
# Log-Ordner des Verbunds (GitHub hebt *.out bei Rot auf) und gibt die Fehlertexte zurueck, leer = Durchgang brauchbar.
function Invoke-TwinPass($Item, [string]$Pass, $Red) {
    $db = $conn.Container; $spec = $Item.Case; $t0 = Get-Date
    Reset-TwinBase
    if ($Pass -eq 'k') { Set-KernPackages $Twin }
    $since = Invoke-TwinSql 'SELECT clock_timestamp();'
    Set-TestSenderPairing -Container $db -ChatId $Item.Sender
    if ($spec.setup_sql) { Invoke-TestCaseSetup -Container $db -Sql $spec.setup_sql -Precondition ([string]$spec.precondition_sql) }
    if ($spec.chat_history) { Set-TestChatHistory -Container $db -SessionId $Item.Chat -ChatHistory $spec.chat_history }
    Set-TestMockLlmScenarios -Container $db -Scenarios $(if ($Red.Scenarios) { $Red.Scenarios } else { $Item.Scenarios })
    $logs = @((Get-ChildItem -Path (Join-Path (Get-TestN8nTarget -Container $db).MockLogDir 'mock_*.jsonl')).Name)
    Clear-ContainerLogFiles -Container $db -Paths $logs

    $errors = @(); $returned = @(); $cards = 0; $seen = @{}
    $answer = @{ approved = 'a'; declined = 'd'; expired = 'x' }[$Item.Outcome]
    $orders = @(@{ Task = $spec.task; Answer = $(if ($spec.adjust) { 'e' } else { $answer }) }) + @(if ($spec.adjust) { @{ Task = $spec.adjust.text; Answer = $answer } })
    foreach ($order in $orders) {
        $o = Invoke-TwinOrder $order.Task $Item.Chat $order.Answer $since $seen
        $errors += $o.Errors; $returned += $o.Returned; $cards += $o.Cards
        if ($o.Errors.Count) { break }
    }
    if ($Red.Case.extra_message) {
        $body = @{ chat_id = $PairedOwnerUid; text = [string]$Red.Case.extra_message } | ConvertTo-Json -Compress
        Invoke-KernDocker 'Zusaetzliche Nachricht' @('exec', $db, 'curl', '-fsS', '-H', 'content-type: application/json', '-d', $body, "$($script:TestStackMockSwitches.LIFEAGENTS_TELEGRAM_API)/bottest-fake/sendMessage") | Out-Null
    }
    # Vor dem Abzug und auf beiden Seiten, sonst unterschiede sich der Schalter selbst.
    Set-KernPackages 'none'

    $ran = Invoke-TwinSql "SELECT COALESCE(string_agg(name, ',' ORDER BY started_at), '') FROM agent.runs WHERE started_at >= '$since';"
    $want = if ($Pass -eq 'k') { @($TwinAgent) * $orders.Count -join ',' } else { '' }
    if ($ran -cne $want) { $errors += "Neue Laeufe in agent.runs: '$ran', erwartet '$want'" }
    $model = @(Read-TwinLog 'mock_llm.jsonl')
    if (-not $Red) {
        # Ein ausdruecklicher Ausgang verlangt eine Karte, outcome null keine; ohne die Angabe sagt es nur der Vergleich.
        if ($spec.PSObject.Properties['outcome'] -and [bool]$spec.outcome -ne [bool]$cards) { $errors += "$cards Karte(n) bei outcome '$($spec.outcome)'" }
        if ($spec.expected_tool -and -not (Test-TwinToolCall $model $spec.expected_tool)) { $errors += "Kein Aufruf von $($spec.expected_tool)" }
        if ($spec.verify_sql) {
            $got = Invoke-TwinSql $spec.verify_sql
            if ($got -cne [string]$spec.expect) { $errors += "verify_sql: erwartet $($spec.expect), gefunden $got" }
        }
    }
    $trace = '{"startedAt":' + (ConvertTo-Json $since) + ',"side":"' + $(if ($Pass -eq 'k') { 'kern' } else { 'n8n' }) + '","model":[' + ($model -join ',') +
        '],"telegram":[' + (@(Read-TwinLog 'mock_telegram.jsonl') -join ',') + '],"calls":[' + (@($logs | Where-Object { $_ -notin 'mock_telegram.jsonl', 'mock_llm.jsonl' } | ForEach-Object { Read-TwinLog $_ }) -join ',') +
        '],"tables":{' + (@(Get-TwinTables) -join ',') + '},"returned":[' + ($returned -join ',') + ']}'
    [System.IO.File]::WriteAllText((Join-Path $TwinDir "twin_$($Item.Id)_$Pass.out"), $trace, $Utf8NoBom)
    Write-Host "    Durchgang ${Pass}: $([int]((Get-Date) - $t0).TotalSeconds) s, $($model.Count) Anfrage(n) ans Modell, $cards Karte(n), $([int]($trace.Length / 1KB)) KB"
    foreach ($e in $errors) { "Durchgang ${Pass}: $e" }
}
# Vergleich mit Durchgang a im Abbild des Dienstes; das Skript laeuft dort ohne installierte Module. Exit 0 = wie erwartet.
function Test-TwinReport([string]$CaseId, [string]$Right, [string[]]$Flags) {
    # docker-lokal: Abbild des ausgelieferten Dienstes, der Verbund hat es schon
    $r = Invoke-Native docker (@('run', '--rm', '--init', '--pull', 'never', '--network', 'none', '-v', "$(Join-Path $RepoRoot 'provisioning/kern'):/k:ro", '-v', "${TwinDir}:/t:ro",
        '--entrypoint', 'node', $kernShipped.Config.Image, '/k/test/twin_report.ts', '/t', $CaseId, 'a', $Right, '--needs-model') + $Flags)
    foreach ($line in $r.Output) { Write-Host "    $line" }
    if ($r.Code -ne 0) { "Vergleich a gegen ${Right}: Exit $($r.Code)" }
}

Write-Host "Suche Workflows ..."
$wfList = Get-N8nWorkflows
$wfMap  = @{}
foreach ($wf in $wfList.data) { $wfMap[$wf.name] = $wf.id }

$PairedOwnerUid = $TestOwnerTelegramUid   # gepairter Fixture-Owner-Sender (scripts/dev/test_n8n_state.ps1)
$stateFile = Get-TestN8nStateFile
$substrateState = if (Test-Path $stateFile) { [System.IO.File]::ReadAllText($stateFile, $Utf8NoBom) | ConvertFrom-Json } else { $null }

$tcFile   = Join-Path $RepoRoot 'tests\agent\core\infra_cases.json'
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $tcFile)   # samt Teil-Dateien <name>_<teil>.json, doppelte id wirft
$Id       = @($Id | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })   # ebenso -Id "a,b"
$cases    = @(if ($Id) { $allCases | Where-Object { $_.id -in $Id } } else { $allCases })
# Jede genannte id muss es geben: sonst liefe ein Tippfehler still als kleinerer, gruener Lauf.
$missing  = @(foreach ($one in $Id) { if ($one -notin @($allCases.id)) { $one } })
if ($missing.Count) { throw "Testfall nicht gefunden in infra_cases.json: $($missing -join ', ')." }
if (-not $cases) { throw "Keine Testfaelle in infra_cases.json." }
# Ein Tippfehler im Feld kern liesse eine Pruefung still aus.
foreach ($tc in @($allCases | Where-Object { $_.PSObject.Properties['kern'] })) {
    $odd = @($tc.kern.PSObject.Properties.Name | Where-Object { $_ -cnotin @('service', 'packages', 'ran', 'not_ran', 'starts', 'returns', 'text', 'runs', 'alarm', 'card', 'calls', 'rows') })
    if ($odd.Count) { throw "$($tc.id): unbekannte Angabe in kern: $($odd -join ', ')" }
    if ($tc.kern.service -cnotin @('off', 'on', 'late', 'wrong_secret')) { throw "$($tc.id): kern.service '$($tc.kern.service)' unbekannt" }
    if ($tc.kern.card -and $tc.kern.card -cnotin @('open', 'restart')) { throw "$($tc.id): kern.card '$($tc.kern.card)' unbekannt" }
    if ($tc.kern.card -and $tc.kern.rows -notmatch ' WHERE .') { throw "$($tc.id): kern.rows ohne WHERE - der Fall leerte die ganze Tabelle" }
}
if ($Case -and -not $Twin) { throw "-Case gilt nur mit -Twin (sonst -Id)." }
if ($Twin) {
    if ($Id -or $ForceAbortId) { throw "-Twin geht nicht zusammen mit -Id oder -ForceAbortId." }
    $routes = Get-TestRouteAgent
    $TwinAgent = [string](@($routes | Where-Object { $_.Package -eq $Twin -and $_.Name -in (Get-KernCaseValue 'agent') })[0]).Name
    if (-not $TwinAgent) { throw "-Twin ${Twin}: kein Agent dieses Pakets, den der Test-Dienst kern kennt." }
    . "$PSScriptRoot\lib\date_placeholder.ps1"
    $want = @($Case | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $twinAll = @(Get-TwinCases $Twin)
    $twinItems = @(Select-TwinCases $twinAll $(if ($want) { $want } else { @($twinAll | Where-Object { -not $_.Case.red }).Id }))
}
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

# Haengende Harness-Executions (Gate wartet) stoppen, nach dem Lauf und nach einem abgebrochenen Fall.
$infraHarnesses = @('agent.tool_load_context.test_harness','core.sub_load_config.test_harness','agent.tool_human_approval.test_harness')
function Clear-InfraHarnessLeftovers {
    foreach ($hName in $infraHarnesses) {
        $hId = $wfMap[$hName]
        if ($hId) {
            try { (Invoke-N8nGet "executions?workflowId=$hId&status=waiting&limit=20").data | ForEach-Object { Stop-Exec $_.id } } catch { }
        }
    }
}

# requires: ein Name oder eine Liste (z. B. ["mock_telegram","mock_llm"]); Punkt-Pfad = Feld im Block, nicht leer.
function Get-MissingRequirements($Case) {
    if (-not ($Case.PSObject.Properties['requires'] -and $Case.requires)) { return @() }
    foreach ($rq in @($Case.requires)) {
        $node = $substrateState
        foreach ($seg in ($rq -split '\.')) { $node = if ($node -and $node.PSObject.Properties[$seg]) { $node.$seg } else { $null } }
        if ([string]::IsNullOrEmpty([string]$node)) { $rq }
    }
}
function Format-RequirementHint([string[]]$Missing) {
    ($Missing | ForEach-Object {
        $blk = ($_ -split '\.')[0]
        ".\scripts\dev\enable_$blk.ps1" + $(if ($_ -ne $blk) { " (Feld '$_' leer - fuer mock_llm.cred_id: TEST_GOOGLE_API_KEY in .env)" } else { '' })
    }) -join ' + '
}

if ($Twin) {
    $missing = @(Get-MissingRequirements ([pscustomobject]@{ requires = @('mock_llm', 'mock_telegram') }))
    if ($missing.Count) { throw "Attrappen fehlen im Substrat-State -- zuerst: $(Format-RequirementHint $missing)" }
    Assert-LlmGatewayUpstream -Container $conn.Container -Expect mock
    $items = @($twinItems | Where-Object { -not $_.Case.red })
    Write-Host "`nZwillings-Lauf $Twin -- $($items.Count) Testfall(e), je n8n zweimal und der Dienst kern"
    $db = $conn.Container; $passed = 0; $failed = 0; $TwinDir = Get-TestStackLogDir $KernProject
    $names = Get-TestStackNames $KernProject; $today = [string]$substrateState.mock_llm.today
    Get-ChildItem -Path (Join-Path $TwinDir 'twin_*.out') | Remove-Item
    try {
        Start-TestStackMocks -Names $names -RepoRoot $RepoRoot -LogDir $TwinDir -Which llm -Env @{ MOCK_LLM_TODAY = $today; MOCK_LLM_FULL_LOG = '1' }
        Initialize-AgentTestState -Container $db -RepoRoot $RepoRoot
        Set-TestHouseholdOnboarding -Container $db -Status 'completed'
        Set-TestPackageOnboarding -Container $db -Sections $null
        Set-KernService 'on'
        Suspend-TestTimers -Container $db
        # Einmal je Seite vorweg: n8n legt die Tabelle des Gedaechtnisses erst beim ersten Lauf an, sie fehlte sonst nur im ersten Durchgang.
        foreach ($value in 'none', $Twin) {
            Set-KernPackages $value
            $o = Invoke-TwinOrder 'Zwilling: nur Aufwaermen.' "$PairedOwnerUid" 'd' (Invoke-TwinSql 'SELECT clock_timestamp();') @{}
            if ($o.Errors.Count) { throw "Aufwaermen mit kern_packages = ${value}: $($o.Errors -join '; ')" }
        }
        Set-KernPackages 'none'
        Clear-ChatSessionMemory -Container $db -SessionId "$PairedOwnerUid"
        Save-TwinBase
        foreach ($item in $items) {
            try {
                Write-Host "`n  [$($item.Id)] $($item.Case.name)"
                $errors = @(Invoke-TwinPass $item 'a') + @(Invoke-TwinPass $item 'b') + @(Test-TwinReport $item.Id 'b' @('--calibration'))
                $errors += @(Invoke-TwinPass $item 'k') + @(Test-TwinReport $item.Id 'k')
                foreach ($red in $twinItems | Where-Object { $_.Case.red -eq $item.Id }) {
                    $errors += @(Invoke-TwinPass $item $red.Id $red) + @(Test-TwinReport $item.Id $red.Id @('--calibration', '--expect-red', $red.Case.expect_red))
                }
                if ($errors.Count) { $failed++; foreach ($e in $errors) { Write-Host "    [FAIL] $e" -ForegroundColor Red } }
                else { $passed++; Write-Host '    [PASS]' -ForegroundColor Green }
            } catch { $failed++; Write-CaseAbort -ErrorRecord $_ -CaseId $item.Id -NoIdParam }
        }
    } finally {
        Resume-TestTimers -Container $db
        Stop-KernCases
        Invoke-Native docker @('exec', '-u', 'postgres', $names.Postgres, 'rm', '-f', $TwinBase) | Out-Null
        Start-TestStackMocks -Names $names -RepoRoot $RepoRoot -LogDir $TwinDir -Which llm -Env @{ MOCK_LLM_TODAY = $today }
    }
    Write-Host ("`n" + '-' * 64)
    Write-AbortedCases
    Write-Host "$passed/$($items.Count) Tests bestanden, $failed fehlgeschlagen. Spuren: $(Join-Path $TwinDir 'twin_*.out')" -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
    exit $failed
}

# Vorabpruefung ueber alle gewaehlten Faelle: fehlt ein Mock, nennt eine Meldung alle fehlenden auf einmal und der Lauf endet
# vor dem ersten Fall. Ohne sie scheiterte jeder betroffene Fall einzeln, und die Hinweise verteilten sich ueber die Ausgabe.
$missingAll = @($cases | ForEach-Object { Get-MissingRequirements $_ } | Sort-Object -Unique)
if ($missingAll.Count) {
    Write-Host "[FAIL] Vorbedingung '$($missingAll -join "', '")' fehlt im Substrat-State -- zuerst: $(Format-RequirementHint $missingAll)" -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "Infra Sub-Workflow Tests -- $($cases.Count) Testfall(e)"
Write-Host ("-" * 64)
$passed = 0; $failed = 0
$extraCases = 0

# Zeitgeber (nur im Voll-Lauf): kein Cron des Verbunds feuert von selbst, ausser eine Suite hat seinen Zeitplan per
# `config set` geaendert (Schalter SCHEDULE_QUIET_DEFAULTS, scripts/lib/test_install_env.ps1). Echter Weg: DB-Liste + n8n.
if (-not $Id) {
    $extraCases = 1
    Write-Host ""
    Write-Host "  [Zeitgeber] kein Zeitplan mit Standardwert feuert von selbst"
    try {
        $armed = @(Invoke-SqlViaTempFile -Container $conn.Container -Sql "SELECT value FROM core.config WHERE category = 'schedule' AND value IS DISTINCT FROM default_value;" -AsLines | Where-Object { $_ })
        $timers = @($wfList.data | Where-Object { $_.active } | ForEach-Object { $_.nodes } | Where-Object { $_.type -eq 'n8n-nodes-base.scheduleTrigger' })
        $leaks = @(Get-TestStackScheduleLeaks -Workflows $wfList.data -Armed $armed)
        if (-not $timers.Count) { $failed++; Write-Host "    [FAIL] kein Zeitgeber in den aktiven Workflows gefunden - der Fall pruefte nichts" -ForegroundColor Red }
        elseif ($leaks.Count) { $failed++; Write-Host "    [FAIL] feuert von selbst:`n      $($leaks -join "`n      ")" -ForegroundColor Red }
        else { $passed++; Write-Host "    [PASS] ($($timers.Count) Zeitgeber abgeschaltet oder gezielt scharf)" -ForegroundColor Green }
    } catch { $failed++; Write-CaseAbort -ErrorRecord $_ -CaseId 'Zeitgeber' -NoIdParam }
}

try {
foreach ($tc in $cases) {
    try {
        Write-Host ""
        Write-Host "  [$($tc.id)] $($tc.name)"
        Write-Host "    Harness: $N8N_URL/webhook/$($tc.harness_path)  ->  $($tc.target_name)"
        Test-ForceAbort $tc.id $ForceAbortId

        $targetWfId = $wfMap[$tc.target_name]
        if (-not $targetWfId) {
            Write-Host "    [FAIL] Workflow '$($tc.target_name)' nicht gefunden (aktiv? build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset laufen lassen)." -ForegroundColor Red
            $failed++; continue
        }

        $missingReq = @(Get-MissingRequirements $tc)
        if ($missingReq.Count) {
            Write-Host "    [FAIL] Vorbedingung '$($missingReq -join "', '")' fehlt im Substrat-State -- zuerst: $(Format-RequirementHint $missingReq)" -ForegroundColor Red
            $failed++; continue
        }
        # mock_llm: der State-Block allein beweist nichts (das Laufzeit-Drop-in ueberlebt keinen Container-Neustart) ->
        # den tatsaechlichen Gateway-Upstream pruefen, sonst kostete dieser Gratis-Case echte Credits.
        if (@($tc.requires) -contains 'mock_llm') {
            try { Assert-LlmGatewayUpstream -Container $conn.Container -Expect mock }
            catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
        }

        # agent_state: der Fall prueft einen Knoten hinter den Agenten-Toren (Core-first, Paket-Onboarding) -> Fixtures,
        # Pairing und abgeschlossenes Onboarding wie mock_route_test; sonst endet der Lauf am Core-first-Tor des frischen Substrats.
        if ($tc.PSObject.Properties['agent_state'] -and $tc.agent_state) {
            Initialize-AgentTestState -Container $conn.Container -RepoRoot $RepoRoot
            Set-TestHouseholdOnboarding -Container $conn.Container -Status 'completed'
            Set-TestPackageOnboarding -Container $conn.Container -Sections $null
        }

        $limit = if ($tc.timeout_s) { [int]$tc.timeout_s } else { $Timeout }
        $kern = $tc.kern
        if ($kern) {
            Set-KernService $kern.service
            Set-KernPackages $(if ($kern.packages) { $kern.packages } else { 'none' })
            if ($kern.alarm) {
                [void](Invoke-SqlViaTempFile -Container $conn.Container -Sql "DELETE FROM core.notification_state WHERE source = 'kern';")
                Clear-MockTelegramRequests -Container $conn.Container
            }
            if ($kern.card) {
                $errors = @(Test-KernCard $tc)
                if ($errors.Count) { $failed++; foreach ($e in $errors) { Write-Host "    [FAIL] $e" -ForegroundColor Red } }
                else { $passed++; Write-Host "    [PASS]" -ForegroundColor Green }
                continue
            }
            $dbStart = Invoke-SqlViaTempFile -Container $conn.Container -Sql 'SELECT clock_timestamp();'
        }

        $webhookUrl = "$N8N_URL/webhook/$($tc.harness_path)"
        $tStart     = (Get-Date).ToUniversalTime()
        $payload    = ($tc.body | ConvertTo-Json -Compress)
        if ($payload.Contains('__OWNER_CHAT_ID__')) {
            # Gepairter Owner-Sender wie mock_route_test/real_ingress_test (der frisch gebootstrappte Owner hat noch keine
            # telegram_user_id -> fn_resolve_sender found=false). Idempotent, daher je Case billig.
            Set-OwnerTelegramPairing -Container $conn.Container -Uid $PairedOwnerUid
            $payload = $payload.Replace('__OWNER_CHAT_ID__', "$PairedOwnerUid")
        }
        if ($tc.PSObject.Properties['chat_history'] -and $null -ne $tc.chat_history) {
            $sid = [string](($payload | ConvertFrom-Json).chat_id)
            Clear-ChatSessionMemory -Container $conn.Container -SessionId $sid
            Set-TestChatHistory -Container $conn.Container -SessionId $sid -ChatHistory $tc.chat_history
        }
        try {
            # Harness antwortet (responseMode=lastNode) erst nach Lauf-Ende -> POST blockiert;
            # Timeout ist kein Fehler (Polling unten uebernimmt).
            Send-InfraRequest $webhookUrl $payload $(if ($kern.service -eq 'late') { 4 } else { $limit + 10 })
        } catch {
            if (-not (Test-RestTimeout $_)) {
                Write-Host "    [FAIL] Webhook-POST fehlgeschlagen: $_" -ForegroundColor Red
                Write-Host "    DIAGNOSE: Harness aktiv? Secret korrekt? URL: $webhookUrl" -ForegroundColor Yellow
                $failed++; continue
            }
        }
        if ($kern.service -eq 'late') { Start-KernService; $kernMode = 'on' }

        $ex = $null; $start = Get-Date
        while ($true) {
            $cand = Find-Exec $targetWfId $tStart
            if ($cand -and $cand.status -ne 'running' -and $cand.status -ne 'new') { $ex = Get-ExecDetail $cand.id; break }
            if (((Get-Date) - $start).TotalSeconds -ge $limit) {
                if ($cand) { Stop-Exec $cand.id; $ex = Get-ExecDetail $cand.id }
                break
            }
            Start-Sleep -Milliseconds 1000
        }
        if (-not $ex) {
            Write-Host "    [FAIL] Keine Execution gefunden fuer '$($tc.target_name)' (Timeout $limit s)." -ForegroundColor Red
            $failed++; continue
        }
        Write-Host "    Execution: id=$($ex.id)  status=$($ex.status)"

        $runData = $ex.data.resultData.runData
        $val     = Get-FieldValue $runData $tc.check_node $tc.check_field
        $valStr  = if ($null -eq $val) { '(null)' } else { [string]$val }
        if ($Verbose) {
            $preview = if ($valStr.Length -gt 150) { $valStr.Substring(0, 150) + '...' } else { $valStr }
            Write-Host "    $($tc.check_node).$($tc.check_field) = $preview" -ForegroundColor DarkGray
        }

        $errors = @()
        if ($tc.must_be_nonempty -eq $true) {
            if ($valStr -eq '(null)' -or [string]::IsNullOrWhiteSpace($valStr)) { $errors += 'Feld ist leer / null' }
        }
        if ($null -ne $tc.must_contain) {
            if ($valStr.IndexOf($tc.must_contain, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $errors += "Enthaelt nicht: '$($tc.must_contain)'"
            }
        }
        if ($null -ne $tc.must_not_contain) {
            if ($valStr.IndexOf($tc.must_not_contain, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $errors += "Enthaelt unerwartet: '$($tc.must_not_contain)'"
            }
        }
        if ($null -ne $tc.must_equal) {
            if ($val -ne $tc.must_equal) { $errors += "Erwartet $($tc.must_equal), erhalten: $val" }
        }

        # Mehrfach-Leser: N verschiedene Dateien stehen im Vision-Request (Mock-LLM protokolliert Art + Hash je Datei-Block).
        if ($tc.PSObject.Properties['expect_llm_file_blocks']) {
            $withFiles = @(Get-MockLlmRequests -Container $conn.Container | Where-Object { @($_.file_blocks).Count -gt 0 })
            $distinct = if ($withFiles.Count) { @(@($withFiles[-1].file_blocks) | ForEach-Object { $_.sha } | Sort-Object -Unique).Count } else { 0 }
            if ($distinct -ne [int]$tc.expect_llm_file_blocks) { $errors += "Erwartet $($tc.expect_llm_file_blocks) verschiedene Dateien im Vision-Request, gefunden: $distinct" }
        }

        if ($kern) { $errors += @(Test-KernRun $kern $ex @(Get-NewKernRuns $dbStart)) }
        if ($kern.alarm -and -not $errors.Count) { $errors += @(Test-KernAlarm $targetWfId $webhookUrl $payload $limit $ex.id $tStart) }

        if ($errors.Count -eq 0) {
            $passed++
            Write-Host "    [PASS]" -ForegroundColor Green
        } else {
            $failed++
            foreach ($e in $errors) { Write-Host "    FEHLER: $e" -ForegroundColor Red }
            Write-Host "    [FAIL] $($tc.name)" -ForegroundColor Red
        }
        if ($ex.status -eq 'waiting') { Stop-Exec $ex.id }
    } catch {
        # Ausnahme im Fall = roter Fall, der Lauf geht weiter (Helfer in dev\test_n8n_state.ps1, Abschnitt Fall-Abbruch).
        $failed++
        Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { Clear-InfraHarnessLeftovers }
    }
}
} finally {
    Stop-KernCases
}

Clear-InfraHarnessLeftovers
$failed += Assert-ForceAbortFired $ForceAbortId

Write-Host ""
Write-Host ("-" * 64)
Write-AbortedCases
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed/$($cases.Count + $extraCases) Tests bestanden, $failed fehlgeschlagen." -ForegroundColor $color
Write-Host "Tipp: build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset ausfuehren falls Harnesses fehlen."
Write-Host ""
exit $failed
