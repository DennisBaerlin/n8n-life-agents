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
# -Twin <Paket> [-Case cc06,ce01 | -Shard k/n] = statt der Faelle oben der Zwillings-Lauf (scripts/lib/twin_run.ps1): Jeder Fall aus
#   tests/agent/<Paket>/ laeuft vom selben Datenbestand aus unter n8n (a) und im Dienst kern (k), nur runtime.kern_packages ist anders.
#   provisioning/kern/test/twin_report.ts vergleicht beide; ein roter Vergleich haelt die uebrigen Faelle nicht auf. Ohne -Case alle Faelle ausser
#   skip, mit -Shard der k-te von n nach geschaetzter Dauer gleich langen Teilen.
#   Szenarien: Feld scenarios des Falls, sonst bei <Paket>_e2e_cases provisioning/kern/test/fixtures/cases/e2e_scenarios.json, sonst tests/mock_llm.
#   twin_cases.json, erstes Element ohne id: agents = { Fall-Datei ohne .json: Agent }, der erste gilt fuer twin_cases.json selbst; approve = true:
#   Karten der Dateien ohne Schreib-Probe bekommen Ja statt Nein, so vergleicht der Lauf auch das Speichern; calibrate = Faelle, die n8n ein
#   zweites Mal faehrt (b), a gegen b muss gleich sein; skip = { id: Grund }.
#   Felder ihrer Faelle: agent (sonst der erste), outcome = approved | declined | expired | null (keine Karte; fehlt = Schreib-Probe Ja, sonst Nein), adjust = erst Anpassen,
#   card_picture = Karte als Bild, onboarding, package_onboarding, requires (Attrappe). gate = der Auftrag endet vor dem Modell:
#   dispatcher = schon im Vermittler, agent = erst im Agenten.
#   red = id des Vorbilds: ein weiterer n8n-Durchgang mit eingebautem Fehler (scenarios oder extra_message), der Vergleich muss ihn an den
#   Orten expect_red finden. Er laeuft mit seinem Vorbild; -Case muss beide nennen.
#   Die Spuren twin_<Fall>_<Durchgang>.out liegen danach im Log-Ordner des Verbunds.
#   -RealLlm (bezahlt, nur bei offenem Owner-Fenster, Verbund mit bootstrap_test_stack.ps1 -Reset -RealLlm): dieselben Faelle auf beiden Seiten mit
#   dem echten Modell, ohne twin_cases.json und ohne Vergleich der Anfragen. Prueft Werkzeug, Angaben und Datenbank je Seite und schreibt die
#   Antworten als ein Buendel fuer judge_eval.ps1 (Kennung '<Fall> n8n' und '<Fall> kern'). -MaxCostUsd haelt vor dem naechsten Fall an.
#
# Usage:  .\scripts\infra_test.ps1 [-Id ic01] [-Timeout 30] [-Verbose]
#         .\scripts\infra_test.ps1 -Twin <Paket> [-Case cc06,ce01 | -Shard 1/6] [-RealLlm [-MaxCostUsd 5]]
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
    [string[]]$Case,
    [string]$Shard,
    [switch]$RealLlm,
    [double]$MaxCostUsd = 5.0   # nur mit -RealLlm (lib/paid_guard.ps1), 0 = aus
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
function Get-KernCaseValue([string]$Name) {
    if ($Twin) { return @(if ($Name -eq 'package') { $Twin } else { $twinAgents }) }
    @($allCases | Where-Object { $_.kern -and $_.kern.service -ne 'off' } | ForEach-Object { $_.body.$Name } | Sort-Object -Unique)
}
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
    if ($RealLlm) {
        # Der Schluessel geht ueber die Umgebung hinein, nie als Argument: Argumente stehen in der Prozessliste. Ersetzen, denn ein Lauf ohne
        # -RealLlm traegt den erfundenen ein.
        $env:ANTHROPIC_API_KEY = [string](Read-DotEnvValues (Join-Path $RepoRoot '.env'))['TEST_ANTHROPIC_API_KEY']
        try { Invoke-KernDocker 'ANTHROPIC_API_KEY in core.env' @('exec', '-e', 'ANTHROPIC_API_KEY', $conn.Container, 'sh', '-c', 'sed -i "/^ANTHROPIC_API_KEY=/d" /etc/lifeagents/core.env && printf "ANTHROPIC_API_KEY=%s\n" "$ANTHROPIC_API_KEY" >> /etc/lifeagents/core.env') | Out-Null }
        finally { Remove-Item Env:ANTHROPIC_API_KEY }
    }
    foreach ($k in 'TELEGRAM_BOT_TOKEN', 'ANTHROPIC_API_KEY') {
        Invoke-KernDocker "$k in core.env" @('exec', $conn.Container, 'sh', '-c', 'grep -q "^$1=." /etc/lifeagents/core.env || printf "%s=%s\n" "$1" "$2" >> /etc/lifeagents/core.env', 'sh', $k, $script:TestStackMockAnswers[$k]) | Out-Null
    }
    $said = foreach ($pkg in Get-KernCaseValue 'package') {
        Invoke-KernDocker "lifeagents package activate $pkg" @('exec', '-e', "LIFEAGENTS_TELEGRAM_API=$($mocks.LIFEAGENTS_TELEGRAM_API)", $conn.Container, 'lifeagents', 'package', 'activate', $pkg)
    }
    foreach ($w in @(@('KERN_MODEL_URL', $(if (-not $RealLlm) { $mocks.LIFEAGENTS_LLM_UPSTREAM })), @('TELEGRAM_API_URL', $mocks.LIFEAGENTS_TELEGRAM_API))) {
        $line = (Invoke-Native docker @('exec', $conn.Container, 'grep', "^$($w[0])=", '/kern/kern.env')).Output -join '|'
        # Ohne Ziel steht die Zeile nicht da, dann ruft der Dienst wie beim Nutzer api.anthropic.com.
        if ($line -cne $(if ($w[1]) { "$($w[0])=$($w[1])" } else { '' })) { throw "kern.env zeigt mit $($w[0]) nicht auf die Attrappe (erwartet $($w[1])) - der Dienst riefe die echte Adresse. Ausgabe des Abgleichs: $(@("$said" -split "`n" | Select-Object -Last 6) -join ' | ')" }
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
if (($Case -or $Shard -or $RealLlm) -and -not $Twin) { throw "-Case, -Shard und -RealLlm gelten nur mit -Twin (sonst -Id)." }
if ($Twin) {
    if ($Id) { throw "-Twin geht nicht zusammen mit -Id." }
    $routes = Get-TestRouteAgent
    . "$PSScriptRoot\lib\date_placeholder.ps1"
    . "$PSScriptRoot\lib\twin_run.ps1"
    $twinAgents = @((Get-TwinSettings $Twin).Agents.Values | Sort-Object -Unique)
    $twinAudience = @{}; foreach ($r in $routes) { $twinAudience[$r.Name] = $r.Audience }
    $odd = @($twinAgents | Where-Object { $_ -cnotin @($routes | Where-Object { $_.Package -eq $Twin }).Name })
    if ($odd.Count) { throw "-Twin ${Twin}: kein Agent dieses Pakets: $($odd -join ', ')" }
    $twinPlan = @(Get-TwinPlan $Twin @($Case | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) $Shard)
}
if ($ForceAbortId -and $ForceAbortId -notin @(if ($Twin) { $twinPlan.Test.Id } else { $cases.id })) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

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

if ($Twin -and $RealLlm) {
    . (Join-Path $RepoRoot '.claude/hooks/lib/grant_window.ps1')
    if (-not (Test-GrantWindow 'owner_grant.txt')) { throw '-RealLlm nur bei offenem Owner-Fenster (oeffnet nur der Owner im Terminal).' }
    . "$PSScriptRoot\lib\paid_guard.ps1"
    . "$PSScriptRoot\lib\next_step_marker.ps1"
    Assert-LlmGatewayUpstream -Container $conn.Container -Expect real
    $llmPrices = Get-LlmPriceTable -RepoRoot $RepoRoot
    $llmCursor = Get-LlmUsageCursor -Container $conn.Container
    $TwinRealSince = Invoke-TwinSql 'SELECT clock_timestamp();'; $TwinKernUsage = @(); $TwinJudge = @()
    # n8n zaehlt der Gateway, den Dienst seine eigene Mitschrift. Ohne Start-Marke gibt es keine Messung, dann laeuft hier nichts los.
    if (-not $llmCursor) { throw 'Keine Start-Marke im Log des LLM-Gateways: Kosten nicht messbar.' }
    function Test-TwinBudget {
        $cost = Get-UsageCostUsd -Usage (@(Get-LlmUsage -Container $conn.Container -AfterCursor $llmCursor) + @($script:TwinKernUsage)) -Prices $llmPrices
        if (-not (Test-CostLimitExceeded -CostUsd $cost -MaxCostUsd $MaxCostUsd)) { return $false }
        Write-Host "    [FAIL] Kostengrenze $MaxCostUsd USD ueberschritten ($([Math]::Round($cost, 3)) USD) - Lauf angehalten." -ForegroundColor Red
        return $true
    }
    Clear-JudgeBundle $RepoRoot
    $failed = 1
    try { $failed = [int]@(Invoke-TwinRun $twinPlan)[-1] }
    finally {
        Invoke-PaidRunCleanup -Container $conn.Container -WorkflowId @($wfMap['agent.sub_dispatch_agent']; $twinAgents | ForEach-Object { $wfMap["agent.$_"] })
        # Auch nach einem Abbruch: Was bezahlt ist, soll bewertbar bleiben.
        Write-JudgeBundle -Entries $TwinJudge -RepoRoot $RepoRoot -Suite "twin_real-$Twin"
        Write-LlmCostReport -Usage @(Get-LlmUsage -Container $conn.Container -AfterCursor $llmCursor) -Label "Zwilling $Twin, n8n" -RepoRoot $RepoRoot
        Write-LlmCostReport -Usage $TwinKernUsage -Label "Zwilling $Twin, Dienst kern" -RepoRoot $RepoRoot
    }
    exit ($failed + (Assert-ForceAbortFired $ForceAbortId))
}
if ($Twin) { exit ([int]@(Invoke-TwinRun $twinPlan)[-1] + (Assert-ForceAbortFired $ForceAbortId)) }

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
