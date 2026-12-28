#Requires -Version 7.6
# test_n8n_state.ps1 — gemeinsamer Verbindungs-Resolver fuer die n8n-Integrations-Tiers.
#
# Der ephemere Test-Verbund (scripts/dev/bootstrap_test_stack.ps1) schreibt seine Verbindungsdaten
# (URL der socat-Bruecke + frisch geminteter N8N_API_KEY) nach .local/n8ntest_state.<container>.json. Die Tier-
# Skripte (infra_test/n8n_test/orch_test/e2e_test/multiturn_test) lesen sie hierueber, statt die
# (abgeschaltete) Prod-Instanz aus .env zu nehmen — strukturell sauber raus aus Prod.
#
# Dot-sourcen + aufrufen:
#   . "$PSScriptRoot\dev\test_n8n_state.ps1"
#   $conn = Get-TestN8nConnection            # @{ Url; ApiKey; Container } oder Throw mit Hinweis
#
# Throw (kein Silent-Fallback): laeuft kein Test-Substrat, soll der Tier-Lauf mit klarer Anweisung
# abbrechen statt versehentlich gegen eine fremde Instanz zu feuern.
# Bibliothek, nur dot-sourcen. Funktionsgruppen: Verbindung und Ziel (Get-TestN8nConnection [-AllowMissing -> $null statt Throw],
#   Get-TestN8nState, Get-TestN8nTarget, Invoke-TestN8nPsql/-PsqlFile); Attrappen-Logs (Get-/Clear-MockTelegramRequests,
#   Get-/Clear-MockLlmRequests); HITL (Get-HitlResumeUrl, Invoke-HitlResume, Get-HitlTelegramSecret); LLM-Gateway und Kosten
#   (Assert-LlmGatewayUpstream, Get-LlmUsage, Write-LlmCostReport); Fall-Vorbereitung (Initialize-AgentTestState, Reset-TestCaseState,
#   Invoke-TestCaseSetup/-Teardown, Set-TestSenderPairing, Set-TestPackageOnboarding); Lauf (Send-TelegramIngress,
#   Wait-ExecResolvingGates, Start-TestCron, Write-CaseAbort); runData (Get-ToolCall, Get-CalledTool, Get-AgentOutput);
#   Textkatalog (Get-CatalogText, Test-TextHasKey).
# Get-TestN8nStateFile: Pfad der Zustandsdatei (Haupt-Checkout, je Container) -> scripts/lib/n8ntest_state_file.ps1.
. (Join-Path $PSScriptRoot '..\lib\n8ntest_state_file.ps1')
# Namen, Log-Ordner und Attrappen-Ziele des Verbunds (eine Adresse); bringt Invoke-Native (test_common.ps1) mit.
. (Join-Path $PSScriptRoot '..\lib\test_stack.ps1')
. (Join-Path $PSScriptRoot '..\lib\dotenv.ps1'); . (Join-Path $PSScriptRoot '..\lib\container_lock.ps1')
. (Join-Path $PSScriptRoot '..\lib\n8n_workflows.ps1')   # Get-N8nWorkflowList (alle Seiten)

# Read-TestN8nStateJson <pfad> -- die Zustandsdatei als Objekt, $null wenn sie fehlt; unlesbar = Abbruch mit Hinweis.
function Read-TestN8nStateJson([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ([System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json) }
    catch { throw "Test-Substrat-State unlesbar ($Path): $_. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
}

# Get-TestN8nState — der rohe Zustand (url, api_key, container, mock_*) des aktuellen Substrats; Throw mit Hinweis, wenn keins.
function Get-TestN8nState {
    $f = Get-TestN8nStateFile
    $s = Read-TestN8nStateJson $f
    if ($null -eq $s) {
        throw "Kein Test-Substrat fuer Container '$(if ($env:N8NTEST_CONTAINER) { $env:N8NTEST_CONTAINER } else { 'lifeagents-n8ntest' })' ($f fehlt). Zuerst hochfahren: .\scripts\dev\bootstrap_test_stack.ps1"
    }
    return $s
}

function Get-TestN8nConnection {
    param([switch]$AllowMissing)
    $stateFile = Get-TestN8nStateFile
    $s = Read-TestN8nStateJson $stateFile
    if ($null -eq $s) {
        if ($AllowMissing) { return $null }
        throw "Kein Test-Substrat gefunden ($stateFile fehlt). Zuerst hochfahren: .\scripts\dev\bootstrap_test_stack.ps1"
    }
    if ([string]::IsNullOrWhiteSpace($s.url)) {
        throw "Test-Substrat-State ohne 'url' ($stateFile). Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
    }
    if ([string]::IsNullOrWhiteSpace($s.container)) {
        # ohne Container-Name kann der DB-Zugriff (docker exec) nicht binden -> klar abbrechen statt
        # spaeter ein kryptisches `docker exec "" ...` zu werfen.
        throw "Test-Substrat-State ohne 'container' ($stateFile). Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
    }
    return [pscustomobject]@{
        Url       = $s.url.TrimEnd('/')
        ApiKey    = [string]$s.api_key
        Container = [string]$s.container
    }
}

# --- Ziel je Rolle (Zustandsdatei, scripts/lib/n8ntest_state_file.ps1) ---------------------------------------------------
# Alle Helfer nehmen -Container (= container der Zustandsdatei = <projekt>-master) und loesen daraus die Container des Verbunds auf
# (Namen aus Get-TestStackNames, Attrappen-Logs als Datei auf dem Rechner).
# Ziel: Runtime, Master (docker exec fuer curl/Dateien), Postgres, Gateway, Project, MockLogDir.
function ConvertTo-TestN8nTarget {
    param([Parameter(Mandatory)]$State)
    $rt = Get-TestN8nRuntime -State $State
    $c = [string]$State.container
    if (-not [string]$State.project) { throw "Zustandsdatei mit runtime=compose ohne 'project' - neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
    $n = Get-TestStackNames ([string]$State.project)
    return [pscustomobject]@{ Runtime = $rt; Container = $c; Master = $n.Master; Postgres = $n.Postgres; Gateway = "$($n.Project)-gateway"
        Project = $n.Project; MockLogDir = (Join-Path (Get-TestStackLogDir $n.Project) 'mocks') }
}
# Get-TestN8nTarget -Container <c> [-State <obj>] -- Ziel fuer genau diesen Container. Nur der master des Zustands ist ein gueltiges
# -Container; ein anderer Name oder eine fehlende Zustandsdatei bricht ab, statt docker exec in einen fremden Container zu schicken.
# Gelesen wird die Datei je Aufruf (enable_mock_* schreiben sie waehrend des Laufs); Helfer in Warteschleifen loesen das Ziel
# einmal vorab auf (-Target).
function Get-TestN8nTarget {
    param([Parameter(Mandatory)][string]$Container, $State)
    if ($null -eq $State) { $State = Read-TestN8nStateJson (Get-TestN8nStateFile) }
    if ($null -eq $State) { throw "Kein Test-Verbund fuer Container '$Container' (Zustandsdatei fehlt). Zuerst hochfahren: .\scripts\dev\bootstrap_test_stack.ps1" }
    if ([string]$State.container -eq $Container) { return ConvertTo-TestN8nTarget -State $State }
    throw "Container '$Container' ist nicht der master des Test-Verbunds '$($State.project)' ($($State.container)) - Get-TestN8nConnection liefert den richtigen."
}

# Set-TestN8nStateBlock -Name mock_<x> -Block <obj|$null> -- einen Block der Zustandsdatei setzen oder (mit $null) entfernen, die
# uebrigen Felder bleiben. Schreiber: enable_mock_*.ps1.
function Set-TestN8nStateBlock {
    param([Parameter(Mandatory)][string]$Name, $Block, [string]$StateFile = (Get-TestN8nStateFile))
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $state = [System.IO.File]::ReadAllText($StateFile, $utf8) | ConvertFrom-Json
    $ordered = [ordered]@{}
    foreach ($p in $state.PSObject.Properties) { if ($p.Name -ne $Name) { $ordered[$p.Name] = $p.Value } }
    if ($null -ne $Block) { $ordered[$Name] = $Block }
    [System.IO.File]::WriteAllText($StateFile, ([pscustomobject]$ordered | ConvertTo-Json -Depth 10), $utf8)
}

# Get-TestEnvValue <name> -- Wert aus der .env des Checkouts (letzte Zeile gewinnt, Anfuehrungszeichen ab), $null wenn Datei,
# Zeile oder Wert fehlt.
function Get-TestEnvValue([string]$Name) {
    $envFile = Join-Path ([string](git -C $PSScriptRoot rev-parse --show-toplevel)).Trim() '.env'
    if (-not (Test-Path $envFile)) { return $null }
    $v = (Read-DotEnvValues $envFile)[$Name]
    if ([string]::IsNullOrWhiteSpace($v)) { return $null }
    return $v
}

# Get-TestBotToken -- das Bot-Token, mit dem der Verbund installiert wurde: das erfundene Token der Installation
# (TestStackMockAnswers). Die HITL-Signatur haengt daran.
function Get-TestBotToken {
    return $script:TestStackMockAnswers.TELEGRAM_BOT_TOKEN
}

# --- n8n-REST-Zugang der Tests (eine Quelle fuer alle Treiber) ---------------------------------
# Einmal je Skriptlauf aus dem Substrat-State gelesen; die Treiber halten daneben eigene $N8N_URL/$Headers fuer ihre Webhook-Aufrufe.
function Get-N8nApi {
    if (-not $script:N8nApi) {
        $c = Get-TestN8nConnection
        $script:N8nApi = @{ Url = $c.Url; Headers = @{ 'X-N8N-API-KEY' = $c.ApiKey } }
    }
    return $script:N8nApi
}
function Invoke-N8nGet([string]$Path) {
    $api = Get-N8nApi
    Invoke-RestMethod -Uri "$($api.Url)/api/v1/$Path" -Headers $api.Headers -Method Get
}
# Alle Workflows des Substrats (alle Seiten; eine einzelne Seite schnitte ab).
function Get-N8nWorkflows { Get-N8nWorkflowList -Get { param($p) Invoke-N8nGet $p } }
function Get-ExecDetail([string]$ExecId) { Invoke-N8nGet "executions/$ExecId`?includeData=true" }
# Stoppen darf scheitern (Execution schon beendet): Aufraeumen, kein Testergebnis.
function Stop-Exec([string]$ExecId) {
    $api = Get-N8nApi
    try { Invoke-RestMethod -Uri "$($api.Url)/api/v1/executions/$ExecId/stop" -Headers $api.Headers -Method Post -ContentType 'application/json' -Body '{}' | Out-Null } catch { }
}

# --- Container-DB-Zugriff (Tier 2 Fixture-Seed/-Pre-Flight + Tier 5 verify/cleanup) ---------
# Postgres lauscht nur im Container bzw. Verbund (127.0.0.1:5432, DB 'n8n') — Docker-Port-Publishing erreicht den
# loopback-gebundenen Dienst nicht, und es gibt keinen TCP-Passwort-Pfad. Die DB-beruehrenden Tiers gehen darum denselben
# Superuser-Weg wie der Installer (Get-TestN8nPsqlDockerArgs), kein Passwort, kein zusaetzlicher Port. fn-Calls
# (fn_clear_e2e_data) laufen damit nicht ueber die Laufzeit-Schreibrolle, was fuer Cleanup/Verify unerheblich ist.
# Suchpfad der Rolle postgres = pg_catalog, agent, core: n8n-Tabellen (public) im SQL immer schema-qualifiziert.
$script:TestN8nDbName = 'n8n'

# Get-TestN8nPsqlDockerArgs -- die docker-Argumente fuer psql als Superuser wie der Kern (provisioning/lib/runtime.sh pg_su_exec)
# im Postgres-Container.
function Get-TestN8nPsqlDockerArgs {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Database, [string[]]$PsqlArgs = @())
    $psql = @('psql', '--no-psqlrc', '-X', '-v', 'ON_ERROR_STOP=1', '-d', $Database) + $PsqlArgs
    return @('exec', '-u', 'postgres', $Target.Postgres) + $psql
}

# Invoke-TestN8nPsql — psql gegen die n8n-DB des Substrats. $PsqlArgs sind die Argumente nach dem festen Praefix
# (z. B. @('-t','-A','-c',$sql)). Rueckgabe @{ Code; Output }; wirft nie wegen stderr.
function Invoke-TestN8nPsql {
    param(
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string[]]$PsqlArgs,
        [string]$Database = $script:TestN8nDbName
    )
    $dockerArgs = Get-TestN8nPsqlDockerArgs -Target (Get-TestN8nTarget -Container $Container) -Database $Database -PsqlArgs $PsqlArgs
    $out = & docker @dockerArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Output = @($out) }
}

# Set-TestCardPicture -Value false -- Bestaetigungs-Karten als Text-Fassung (cards.confirm_picture): die Suiten lesen den Kartentext aus dem
# Telegram-Protokoll. Bilder prueft hitl_card_test.ps1, sie schaltet den Wert fuer ihre Laufzeit ein.
function Set-TestCardPicture {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][ValidateSet('true', 'false')][string]$Value)
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAq', '-c', "UPDATE core.config SET value = '$Value' WHERE category = 'cards' AND key = 'confirm_picture' RETURNING value;")
    if ($r.Code -ne 0 -or ($r.Output -join '').Trim() -ne $Value) { throw "cards.confirm_picture = $Value nicht gesetzt: $($r.Output -join ' ')" }
}

# Clear-HitlPending — Karte-offen-Sperre (agent.hitl_pending) im Substrat leeren. Ein per Stop-Exec beendeter
# Gate-Lauf erreicht nie 'Close pending' -> seine Zeile sperrte den Owner-Chat bis zur TTL (16 Min) und jeder
# Folgefall liefe in 'Reply card open'. Aufrufer: Initialize-AgentTestState, hitl_gate_test, real_ingress_test;
# das SQL nutzt zusaetzlich Reset-TestCaseState (mock_route_test).
# Ebenso die offenen Fragen (agent.chat_prompts, fluechtig): alle Router-Faelle laufen im selben Owner-Chat, eine offene
# Frage eines Vorfalls setzte sonst open_prompt_agent (Router-Regel 2c) und lenkte den naechsten Fall zum Berater.
# Tabelle fehlt (altes Substrat) -> to_regclass-Guard, kein Fehler.
# Ebenso agent.hitl_cards (gleiche Karte nach Anpassen im Vorfall). -KeepPrompts: nur die Karten-Sperre, Fragen und Karten bleiben. Fuer Runden eines Falls, die aufeinander aufbauen
# (conversation_test): eine Frage aus dem setup_sql oder der Runde davor gehoert zum Zustand der naechsten Runde.
$script:ClearHitlOnlySql = "IF to_regclass('agent.hitl_pending') IS NOT NULL THEN DELETE FROM agent.hitl_pending; END IF;"
$script:ClearHitlPendingSql = "DO `$`$ BEGIN $script:ClearHitlOnlySql IF to_regclass('agent.chat_prompts') IS NOT NULL THEN DELETE FROM agent.chat_prompts; END IF; IF to_regclass('agent.hitl_cards') IS NOT NULL THEN DELETE FROM agent.hitl_cards; END IF; END `$`$;"
function Clear-HitlPending {
    param([Parameter(Mandatory)][string]$Container, [switch]$KeepPrompts)
    Enter-TestSubstrateLock
    $sql = if ($KeepPrompts) { "DO `$`$ BEGIN $script:ClearHitlOnlySql END `$`$;" } else { $script:ClearHitlPendingSql }
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', $sql)
    if ($res.Code -ne 0) { throw "Clear-HitlPending fehlgeschlagen: $($res.Output -join "`n")" }
}

# Clear-ThinkingLease — "Bot denkt nach"-Schalter (agent.thinking_lease) im Substrat leeren. Ein per Stop-Exec beendeter
# Orchestrator-Lauf loescht seinen Schalter nie -> seine Draft-Schleife (core.sub_show_thinking) schriebe bis zur TTL
# sendMessageDraft ins Telegram-Mock-Log und verschmutzte Folgefaelle. Ohne Schalter endet sie beim naechsten Claim.
# Aufrufer: neben jedem Clear-HitlPending. Tabelle fehlt (altes Substrat) -> to_regclass-Guard, kein Fehler.
function Clear-ThinkingLease {
    param([Parameter(Mandatory)][string]$Container)
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc',
        "DO `$`$ BEGIN IF to_regclass('agent.thinking_lease') IS NOT NULL THEN DELETE FROM agent.thinking_lease; END IF; END `$`$;")
    if ($res.Code -ne 0) { throw "Clear-ThinkingLease fehlgeschlagen: $($res.Output -join "`n")" }
}

# --- Test-Identitaets-Riegel ----------------------------------------------------------
# Die LLM-Schreib-Suiten (finance/advisor n8n_test + e2e) referenzieren den fiktiven Golden-Owner
# 'Erika' (nie echte PII). Der Substrat-Owner wird aber aus .env TEST_OWNER_* gebootstrappt -> traegt
# dort jemand einen anderen/echten Namen, driften Substrat-Haushalt und Goldens auseinander: der Agent
# verweigert dann jeden 'Erika'-Auftrag ('nicht im Haushalt') und eine ganze LLM-Suite verbrennt nur
# Klaerungs-Fehlschlaege.
# Dieser Riegel prueft vor dem ersten LLM-Call (1 gratis DB-Query) den Haushalts-Owner -> sonst harter
# Abbruch mit Fix-Hinweis (kein Credit-Spend). Faengt zugleich versehentliche Echtdaten-Lecks
# (keine reale PII in Test-Faellen). Aufrufer: n8n_test (finance/advisor) + e2e_test.
function Assert-GoldenHousehold {
    param([Parameter(Mandatory)][string]$Container)
    $sql = "SELECT count(*) FROM agent.core_contexts c, " +
           "jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) p " +
           "WHERE c.name='family' AND p->>'role'='owner' AND p->>'first_name'='Erika';"
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', $sql)
    $cnt = if ($res.Code -eq 0) { ($res.Output -join '').Trim() } else { 'DB-Fehler' }
    if ($cnt -ne '1') {
        throw ("Test-Identitaets-Riegel: der Substrat-Haushalt hat NICHT den fiktiven Golden-Owner 'Erika' " +
               "(gefunden: count=$cnt). Ursache i.d.R.: .env TEST_OWNER_FIRST_NAME/_LAST_NAME/_BIRTH_DATE traegt " +
               "einen anderen (evtl. ECHTEN) Namen -> der Bootstrap legt einen abweichenden Owner an, die Goldens " +
               "nutzen aber 'Erika Mustermann' -> jeder Account-Fall scheitert ('Erika nicht im Haushalt') und die " +
               "LLM-Suite verbrennt nur Klaerungs-Fehlschlaege. FIX: in .env TEST_OWNER_FIRST_NAME=Erika / " +
               "_LAST_NAME=Mustermann / _BIRTH_DATE=1980-05-20 setzen (KEINE echten Daten!), dann " +
               ".\scripts\dev\bootstrap_test_stack.ps1 -Reset. Abbruch VOR dem ersten LLM-Call (kein Credit-Spend).")
    }
    Write-Host "Test-Identitaets-Riegel: Haushalts-Owner = fiktive 'Erika' (kein PII-Leak, Goldens ausgerichtet)." -ForegroundColor DarkGreen
}

# --- Mock-Telegram-Server -------------------------------------------
# Der Mock (tests/mock_telegram/server.js) laeuft im Container und zeichnet jeden ausgehenden
# Bot-API-Call als JSON-Zeile in eine Logdatei. Diese Helfer lesen/leeren die Aufzeichnung ueber
# `docker exec` (analog Invoke-TestN8nPsql) und loesen das HITL-Gate ueber die abgefangene,
# signierte Resume-URL aus. Aktiviert wird der Mock mit scripts/dev/enable_mock_telegram.ps1.
$script:MockTelegramLog = '/tmp/mock_telegram.jsonl'

# Die Attrappen (tests/mock_pod/start_mocks.sh) schreiben in eingehaengte Dateien auf dem Rechner: gelesen und geleert
# wird dort, ohne docker exec. Der Log-Pfad der Helfer bleibt der Container-Pfad; Resolve-TestMockLogPath nimmt nur
# seinen Dateinamen.
function Resolve-TestMockLogPath {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$LogFile)
    return (Join-Path $Target.MockLogDir ([System.IO.Path]::GetFileName($LogFile)))
}
# Read-TestMockLogFile -- JSON-Zeilen einer Datei auf dem Rechner (fehlt = @()). FileShare.ReadWrite: die Attrappe haelt die
# Datei zum Anhaengen offen, ein Lesen mit File.ReadAllLines scheiterte dann unter Windows an der Sperre.
function Read-TestMockLogFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { $text = (New-Object System.IO.StreamReader($fs, (New-Object System.Text.UTF8Encoding($false)))).ReadToEnd() } finally { $fs.Dispose() }
    return (ConvertFrom-JsonLines ($text -split "`r?`n"))
}
# Clear-TestMockLogFile -- Datei auf 0 kuerzen (die Attrappe schreibt mit O_APPEND weiter ans neue Ende); fehlt = nichts tun.
function Clear-TestMockLogFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try { $fs.SetLength(0) } finally { $fs.Dispose() }
}
function ConvertFrom-JsonLines([object[]]$Lines) {
    $reqs = @()
    foreach ($line in @($Lines)) {
        $s = [string]$line
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        try { $reqs += ($s | ConvertFrom-Json) } catch { Write-Debug "keine JSON-Zeile: $s" }
    }
    return $reqs
}
# Get-MockLogEntries -- Aufzeichnung einer Attrappe als Objekte (aelteste zuerst). Leer = @().
function Get-MockLogEntries {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$LogFile)
    $target = Get-TestN8nTarget -Container $Container
    return (Read-TestMockLogFile -Path (Resolve-TestMockLogPath -Target $target -LogFile $LogFile))
}

# Get-MockTelegramRequests — alle aufgezeichneten Calls als Objekte (aelteste zuerst). Leer = @().
function Get-MockTelegramRequests {
    param(
        [Parameter(Mandatory)][string]$Container,
        [string]$LogFile = $script:MockTelegramLog
    )
    return (Get-MockLogEntries -Container $Container -LogFile $LogFile)
}

# Clear-ContainerLogFiles — Logdateien der Attrappen direkt auf dem Rechner leeren. Gemeinsamer Kern der Clear-Mock*-Helfer.
function Clear-ContainerLogFiles {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string[]]$Paths)
    Enter-TestSubstrateLock
    $target = Get-TestN8nTarget -Container $Container
    foreach ($p in $Paths) { Clear-TestMockLogFile -Path (Resolve-TestMockLogPath -Target $target -LogFile $p) }
}

# Clear-MockTelegramRequests — Logdatei truncaten (Test-Isolation vor dem naechsten Fall).
function Clear-MockTelegramRequests {
    param(
        [Parameter(Mandatory)][string]$Container,
        [string]$LogFile = $script:MockTelegramLog
    )
    Clear-ContainerLogFiles -Container $Container -Paths $LogFile
}

# Get-HitlResumeUrl — aus einer abgefangenen sendMessage-Aufzeichnung die signierte Resume-URL des
# gewuenschten Zweigs (Approve/Decline) ziehen und Schema+Host auf die erreichbare Bruecke umschreiben.
# Die Signatur deckt nur pathname+search (n8n prepareUrlForSigning) -> Host-Rewrite ist signatur-sicher.
# Identifikation ueber den `approved`-Query-Param der Button-URL (nicht ueber das Label).
function Get-HitlResumeUrl {
    param(
        [Parameter(Mandatory)][object]$Request,     # eine Aufzeichnung aus Get-MockTelegramRequests (method=sendMessage)
        [Parameter(Mandatory)][bool]$Approved,
        [Parameter(Mandatory)][string]$BridgeUrl,    # z. B. http://127.0.0.1:5680 (socat-Bruecke -> n8n)
        [string]$Choice = ''                         # Gate-Karte: diese Wahl statt a/d (e = Anpassen)
    )
    $want = if ($Approved) { 'true' } else { 'false' }
    $kb = $null
    try { $kb = $Request.body.reply_markup.inline_keyboard } catch { }
    if (-not $kb) { throw "Aufzeichnung hat kein reply_markup.inline_keyboard (kein HITL-Gate-Send?)." }
    $base = [uri]$BridgeUrl
    foreach ($row in $kb) {
        foreach ($btn in $row) {
            # Bestaetigen im Chat (chatApproval): callback_data 'nhitl1|<execId>|a|d|<hmac>' statt Link. Rueckgabe als
            # Pseudo-URL auf den n8n-Endpunkt /webhook-waiting-telegram; Invoke-HitlResume baut daraus das Telegram-
            # callback_query-Update (wie der Orchestrator-Trigger es weiterreicht).
            $cb = [string]$btn.callback_data
            # Karte des Gates: hitl:<token>:<wahl>. Pseudo-URL, Invoke-HitlResume tippt damit ueber den Orchestrator wie ein Nutzer.
            if ($cb -match '^hitl:[0-9a-f]{32}:([aed])$') {
                if (($Choice -and $Matches[1] -eq $Choice) -or (-not $Choice -and $Matches[1] -ne 'e' -and ($Matches[1] -eq 'a') -eq $Approved)) {
                    return ('{0}://{1}/hitl-tap?cb={2}&chat={3}&msg={4}' -f $base.Scheme, $base.Authority,
                        [uri]::EscapeDataString($cb), [uri]::EscapeDataString([string]$Request.body.chat_id), [string]$Request.result_message_id)
                }
                continue
            }
            if ($cb -match '^nhitl1\|[^|]+\|([ad])\|') {
                if (($Matches[1] -eq 'a') -eq $Approved) {
                    return ('{0}://{1}/webhook-waiting-telegram?cb={2}&chat={3}&msg={4}' -f $base.Scheme, $base.Authority,
                        [uri]::EscapeDataString($cb), [uri]::EscapeDataString([string]$Request.body.chat_id), [string]$Request.result_message_id)
                }
                continue
            }
            if (-not $btn.url) { continue }
            $u = [uri]$btn.url
            # `approved`-Query-Param von Hand parsen.
            $approvedVal = $null
            foreach ($pair in ($u.Query.TrimStart('?') -split '&')) {
                $kv = $pair -split '=', 2
                if ($kv[0] -eq 'approved') { $approvedVal = $kv[1] }
            }
            if ($approvedVal -eq $want) {
                # Schema+Host -> Bruecke; PathAndQuery (inkl. Signatur) unveraendert uebernehmen.
                return ('{0}://{1}{2}' -f $base.Scheme, $base.Authority, $u.PathAndQuery)
            }
        }
    }
    throw "Keine Button-URL mit approved=$want gefunden."
}

# Get-HitlExecId — Gate-Execution-id aus einer Get-HitlResumeUrl-Rueckgabe (Gate-Karte: agent.hitl_cards ueber das Token; Cron-Karten: Link
# /webhook-waiting/<id>/… oder callback_data nhitl1|<id>|…). 0 = nicht erkennbar.
function Get-HitlExecId {
    param([Parameter(Mandatory)][string]$Url, [switch]$Kern)   # -Kern: Karte des Dienstes kern liefert ihre Kennung kern-<lauf>-<schritt> als Text
    if ($Url -match '/webhook-waiting/([0-9]+)/') { return [int]$Matches[1] }
    if ($Url -match '[?&]cb=([^&]+)') { $cb = [uri]::UnescapeDataString($Matches[1]); if ($cb -match '^nhitl1\|([0-9]+)\|') { return [int]$Matches[1] }
        if ($cb -match '^hitl:([0-9a-f]{32}):') {
            $r = Invoke-TestN8nPsql -Container (Get-TestN8nConnection).Container -PsqlArgs @('-tAc', "SELECT execution_id FROM agent.hitl_cards WHERE token = '$($Matches[1])';")
            if ($r.Code -eq 0 -and (($r.Output -join '').Trim() -match $(if ($Kern) { '^([0-9]+|kern-[0-9a-f-]{36}-[0-9]+)$' } else { '^[0-9]+$' }))) { if ($Matches[0] -like 'kern-*') { return $Matches[0] }; return [int]$Matches[0] }
        } }
    return 0
}

# Get-HitlTelegramSecret — der Secret-Header, den der Orchestrator-Trigger beim Weiterreichen eines Tipps setzt
# (n8n Telegram hitl/tokens.js deriveHitlSecretToken; nur aus dem Bot-Token, weil Registrierung und Pruefung unter Engine v2
# in verschiedenen Prozessen laufen): HMAC-SHA256(Schluessel = Bot-Token, 'n8n-telegram-hitl-secret:<Bot-id>') als
# base64url, 43 Zeichen; Bot-id = Teil vor dem ersten ':'. Bot-Token = das Token der Verbund-Installation (Get-TestBotToken);
# ein abweichendes -BotToken ist ein Fehler.
# Resolve-TestHitlBotToken -BotToken -- das Token fuer die Signatur (Regeln oben); ohne Docker pruefbar.
function Resolve-TestHitlBotToken {
    param([string]$BotToken)
    $installed = Get-TestBotToken
    if ($BotToken -and $BotToken -ne $installed) { throw "Get-HitlTelegramSecret: -BotToken weicht vom Token der Verbund-Installation ab (erfundenes Token aus TestStackMockAnswers)." }
    return $installed
}
function ConvertTo-HitlTelegramSecret {
    param([Parameter(Mandatory)][string]$BotToken)
    $utf8 = [System.Text.Encoding]::UTF8
    $h = New-Object System.Security.Cryptography.HMACSHA256 (,$utf8.GetBytes($BotToken))
    $b64 = [Convert]::ToBase64String($h.ComputeHash($utf8.GetBytes("n8n-telegram-hitl-secret:$(($BotToken -split ':')[0])")))
    $tok = $b64.TrimEnd('=').Replace('+', '-').Replace('/', '_')
    if ($tok.Length -gt 43) { $tok = $tok.Substring(0, 43) }
    return $tok
}
function Get-HitlTelegramSecret {
    param([Parameter(Mandatory)][string]$Container, [string]$BotToken)
    [void](Get-TestN8nTarget -Container $Container)
    $BotToken = Resolve-TestHitlBotToken -BotToken $BotToken
    return (ConvertTo-HitlTelegramSecret -BotToken $BotToken)
}

# Invoke-HitlResume — Gate-Karte (Pseudo-URL /hitl-tap): der Tipp als callback_query an den echten Orchestrator-Eingang; die tippende Person
# muss gepaart sein, sonst verwirft ihn der Orchestrator. Cron-Karten (n8n sendAndWait): Link-Knopf: die (umgeschriebene) Resume-URL als GET feuern (= Browser-GET). Chat-Knopf
# (Pseudo-URL /webhook-waiting-telegram?cb=…): das callback_query-Update so POSTen, wie der Orchestrator-Trigger es
# weiterreicht (Secret-Header aus Get-HitlTelegramSecret). -FromId = wer tippt (Default: der Chat = privater Chat).
function Invoke-HitlResume {
    param([Parameter(Mandatory)][string]$Url, [string]$FromId, [string]$Container, [string]$BotToken, [string]$Secret)
    if ($Url -match '/hitl-tap\?') {
        $q = @{}; foreach ($pair in (([uri]$Url).Query.TrimStart('?') -split '&')) { $kv = $pair -split '=', 2; $q[$kv[0]] = [uri]::UnescapeDataString($kv[1]) }
        $api = Get-N8nApi; $in = Resolve-OrchestratorIngress -BridgeUrl $api.Url -ApiKey $api.Headers['X-N8N-API-KEY']
        return Send-TelegramCallbackIngress -IngressUrl $in.Url -Secret $in.Secret -ChatId ([long]$q['chat']) -FromUid ([long]$(if ($FromId) { $FromId } else { $q['chat'] })) -Data $q['cb'] -MessageId ([int]($q['msg'] -replace '^$', '0'))
    }
    if ($Url -notmatch '/webhook-waiting-telegram\?') {
        # 409 „is running already“: die Karte ist abgefangen, bevor n8n den Lauf in den Wartezustand gelegt hat (zweite Stufe
        # der Vier-Augen-Karte, CI-Läufer langsam) -> kurz erneut versuchen statt den Fall rot zu werten.
        $until = (Get-Date).AddSeconds(15)
        while ($true) {
            try { return Invoke-WebRequest -Uri $Url -Method Get -UseBasicParsing -TimeoutSec 20 }
            catch {
                $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
                if ($code -ne 409 -or (Get-Date) -gt $until) { throw }
                Start-Sleep -Milliseconds 500
            }
        }
    }
    $q = @{}
    foreach ($pair in (([uri]$Url).Query.TrimStart('?') -split '&')) { $kv = $pair -split '=', 2; $q[$kv[0]] = [uri]::UnescapeDataString($kv[1]) }
    if (-not $Secret) {
        if (-not $Container) { $Container = (Get-TestN8nConnection).Container }
        $Secret = Get-HitlTelegramSecret -Container $Container -BotToken $BotToken
    }
    if (-not $FromId) { $FromId = $q['chat'] }
    $msgId = 0; [void][int]::TryParse([string]$q['msg'], [ref]$msgId)
    $update = [ordered]@{
        update_id = Get-Random -Minimum 100000 -Maximum 999999999
        callback_query = [ordered]@{
            id   = [string](Get-Random -Minimum 100000 -Maximum 999999999)
            from = [ordered]@{ id = [long]$FromId; is_bot = $false; first_name = 'Test' }
            message = [ordered]@{ message_id = $msgId; chat = [ordered]@{ id = [long]$q['chat']; type = 'private' }; text = 'HITL probe' }
            chat_instance = '1'
            data = $q['cb']
        }
    }
    $body = [System.Text.Encoding]::UTF8.GetBytes(($update | ConvertTo-Json -Depth 6 -Compress))
    $target = ('{0}://{1}/webhook-waiting-telegram' -f ([uri]$Url).Scheme, ([uri]$Url).Authority)
    return Invoke-WebRequest -Uri $target -Method Post -UseBasicParsing -TimeoutSec 20 -Body $body `
        -ContentType 'application/json; charset=utf-8' -Headers @{ 'x-telegram-bot-api-secret-token' = $Secret }
}

# --- Mock-LLM-Server -----------------------------------------------
# Der Mock (tests/mock_llm/server.js) laeuft im Container und beantwortet Anthropic-/v1/messages-Calls
# gescriptet (tool_use/Text) -> deterministisches, gratis Routing/Tool-Path-Testen; jeder andere Pfad -> 404.
# Aktiviert mit scripts/dev/enable_mock_llm.ps1 (biegt den Upstream des LLM-Gateways — die Anthropic-Credential
# zeigt fest auf den Gateway — und optional den googlePalmApi-`host` der Transkription auf den Stub um). Jede
# Entscheidung wird als JSON-Zeile geloggt (offered/task/decision/markers) —
# das ist zugleich der Discovery-Kanal fuer die exakten (sanitisierten) Tool-Function-Namen.
$script:MockLlmLog = '/tmp/mock_llm.jsonl'

# Get-MockLlmRequests — alle aufgezeichneten Entscheidungen als Objekte (aelteste zuerst). Leer = @().
function Get-MockLlmRequests {
    param(
        [Parameter(Mandatory)][string]$Container,
        [string]$LogFile = $script:MockLlmLog
    )
    return (Get-MockLogEntries -Container $Container -LogFile $LogFile)
}

# Clear-MockLlmRequests — Logdatei truncaten (Test-Isolation vor dem naechsten Fall).
function Clear-MockLlmRequests {
    param(
        [Parameter(Mandatory)][string]$Container,
        [string]$LogFile = $script:MockLlmLog
    )
    Clear-ContainerLogFiles -Container $Container -Paths $LogFile
}

# Clear-MockRequestLogs — Telegram- und LLM-Mock-Log zusammen leeren (ein docker exec statt zwei).
function Clear-MockRequestLogs {
    param([Parameter(Mandatory)][string]$Container)
    Clear-ContainerLogFiles -Container $Container -Paths @($script:MockTelegramLog, $script:MockLlmLog)
}

# --- LLM-Gateway (provisioning/llm_gateway): Upstream-Waechter + Kosten-Report ---------------------
# Alle Claude-Aufrufe des Substrats laufen ueber den Gateway-Container (127.0.0.1:8090 im Netz-Namensraum des anchor). Er schreibt
# je Anfrage eine JSON-Zeile {"ev":"usage",...} (nur Token-Zahlen) in sein Container-Log. Die Suiten merken sich am Start einen
# Cursor (Docker-Zeitstempel der letzten Zeile, Get-LlmUsageCursorFromLogLines) und lesen am Ende nur die neueren Zeilen
# -> Kostenuebersicht je Lauf.
$script:LlmGatewayHealthUrl = 'http://127.0.0.1:8090/__health'
$script:LlmCostLog = '.local\llm_cost_log.jsonl'

# Get-LlmGatewayHealth — /__health des Gateways im Container ({ok, upstream, static_ttl}) oder $null.
function Get-LlmGatewayHealth {
    param([string]$Container, $Target)
    # Im Verbund teilen master und gateway den Netz-Namensraum des anchor: 127.0.0.1:8090 gilt dort wie im einen Container.
    $target = if ($Target) { $Target } else { Get-TestN8nTarget -Container $Container }
    $out = & docker exec $target.Master curl -fsS --max-time 3 $script:LlmGatewayHealthUrl 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    try { return (($out -join '') | ConvertFrom-Json) } catch { return $null }
}

# Get-TestLlmGatewayRestartArgs -Target <t> -- docker-Argumente fuer den Gateway-Neustart (docker restart des Gateway-Containers).
function Get-TestLlmGatewayRestartArgs {
    param([Parameter(Mandatory)]$Target)
    return @('restart', $Target.Gateway)
}
# Restart-TestLlmGateway -Container <c> -- Gateway neu starten (liest dabei seine Umgebung neu) und warten, bis /__health antwortet.
function Restart-TestLlmGateway {
    param([Parameter(Mandatory)][string]$Container, [int]$TimeoutSec = 30)
    Enter-TestSubstrateLock
    $target = Get-TestN8nTarget -Container $Container
    $r = Invoke-Native docker (Get-TestLlmGatewayRestartArgs -Target $target)
    if ($r.Code -ne 0) {
        $hint = 'Verbund neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset'
        throw "Neustart des LLM-Gateways fehlgeschlagen ($hint): $($r.Output -join "`n")"
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Get-LlmGatewayHealth -Target $target) { return }
        Start-Sleep -Milliseconds 300
    }
    throw "LLM-Gateway antwortet nach dem Neustart nicht ($TimeoutSec s, $script:LlmGatewayHealthUrl)."
}

# Im Verbund liegen die usage-Zeilen im Container-Log des Gateways (docker logs --timestamps). Cursor = groesster Zeitstempel der
# letzten Zeilen, nicht der der letzten Zeile: stdout und stderr kommen ueber 2>&1 nicht zeitlich geordnet an. Docker schreibt ihn
# mit fester Laenge (RFC 3339, 9 Nachkommastellen, UTC), darum genuegt der Textvergleich.
function Get-LlmUsageCursorFromLogLines([object[]]$Lines) {
    $max = $null
    foreach ($line in @($Lines)) {
        $s = [string]$line
        if ($s -notmatch '^\S+Z ') { continue }
        $stamp = ($s -split ' ', 2)[0]
        # Ordinal wie Select-LlmUsageFromLogLines; Sort-Object vergliche kulturabhaengig.
        if ($null -eq $max -or [string]::CompareOrdinal($stamp, $max) -gt 0) { $max = $stamp }
    }
    return $max
}
function Select-LlmUsageFromLogLines([object[]]$Lines, [string]$AfterCursor) {
    $rows = @()
    foreach ($line in @($Lines)) {
        $parts = ([string]$line) -split ' ', 2
        if ($parts.Count -lt 2 -or $parts[1] -notmatch '"ev":"usage"') { continue }
        if ($AfterCursor -and [string]::CompareOrdinal($parts[0], $AfterCursor) -le 0) { continue }
        try { $rows += ($parts[1] | ConvertFrom-Json) } catch { Write-Debug "usage-Zeile unlesbar: $line" }
    }
    return $rows
}
function Get-TestGatewayLogLines {
    param([Parameter(Mandatory)]$Target, [string]$Since, [int]$Tail = 0)
    $a = @('logs', '--timestamps')
    if ($Since) { $a += @('--since', $Since) }
    if ($Tail -gt 0) { $a += @('--tail', [string]$Tail) }
    $r = Invoke-Native docker ($a + $Target.Gateway)
    if ($r.Code -ne 0) { return @() }
    return $r.Output
}

# Assert-LlmGatewayUpstream — Schutz vor stillen Kosten bzw. Fake-Paessen: die kostenpflichtigen Suiten verlangen
# 'real' (sonst antworteten gescriptete Mocks), die Gratis-Tiers 'mock' (sonst kostete der Lauf echte Credits).
function Assert-LlmGatewayUpstream {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][ValidateSet('mock', 'real')][string]$Expect)
    $h = Get-LlmGatewayHealth -Container $Container
    if (-not $h) { throw "LLM-Gateway antwortet im Verbund nicht ($script:LlmGatewayHealthUrl) — Verbund neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
    $isMock = ([string]$h.upstream) -like 'http://127.0.0.1*'
    if ($Expect -eq 'real' -and $isMock) { throw "LLM-Gateway zeigt auf den Mock ($($h.upstream)) — die Suite bekaeme gescriptete Antworten statt echter. Erst (im Owner-Fenster): .\scripts\dev\bootstrap_test_stack.ps1 -RealLlm" }
    if ($Expect -eq 'mock' -and -not $isMock) { throw "LLM-Gateway zeigt auf die ECHTE API ($($h.upstream)) — der Gratis-Tier wuerde Credits kosten. Erst: .\scripts\dev\enable_mock_llm.ps1" }
}

# Get-LlmUsageCursor — aktueller Cursor im Log des Gateway-Containers (Start-Marke eines Laufs) oder $null.
function Get-LlmUsageCursor {
    param([Parameter(Mandatory)][string]$Container)
    $target = Get-TestN8nTarget -Container $Container
    return (Get-LlmUsageCursorFromLogLines -Lines (Get-TestGatewayLogLines -Target $target -Tail 50))
}

# Get-LlmUsage — die usage-Zeilen nach dem Cursor (ohne Cursor: alle) als Objekte, aelteste zuerst.
function Get-LlmUsage {
    param([Parameter(Mandatory)][string]$Container, [string]$AfterCursor)
    $target = Get-TestN8nTarget -Container $Container
    return (Select-LlmUsageFromLogLines -Lines (Get-TestGatewayLogLines -Target $target -Since $AfterCursor) -AfterCursor $AfterCursor)
}

# Get-LlmPriceTable — n8n_model_id -> pricing_usd_per_mtok aus dem Modell-Register (SSOT packages/core/seed/ai_models.json).
function Get-LlmPriceTable {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $reg = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\seed\ai_models.json'), $utf8) | ConvertFrom-Json
    $t = @{}
    foreach ($m in @($reg)) { if ($m.pricing_usd_per_mtok) { $t[[string]$m.n8n_model_id] = $m.pricing_usd_per_mtok } }
    return $t
}

# Get-LlmRequestCost — @{ Cost; NoCache } einer usage-Zeile in USD oder $null (Modell ohne Preis -> "nicht bepreist").
# input_tokens = ungecachter Rest (Anthropic-Semantik); Gesamt-Eingabe = input + cache_creation + cache_read.
# "Ohne Caching" = die ganze Eingabe zum Grundpreis. Langkontext-Stufe (Haiku > 100k) je Anfrage nach Gesamt-Eingabe.
function Get-LlmRequestCost {
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)][hashtable]$Prices)
    $p = $Prices[[string]$Row.model]
    if (-not $p) { return $null }
    $in = [double]$Row.input_tokens; $cw = [double]$Row.cache_creation_input_tokens; $cr = [double]$Row.cache_read_input_tokens
    $out = [double]$Row.output_tokens
    $w1h = [double]$Row.ephemeral_1h_input_tokens; $w5m = [Math]::Max(0, $cw - $w1h)   # fehlt die Aufteilung -> 5m-Preis
    # Websuche je Anfrage (web_search_usd_per_request im Modell-Register, gleiche Quelle wie core.fn_get_llm_cost_report).
    $web = [double]$Row.web_search_requests * [double]$p.web_search_usd_per_request
    if ($p.long_context -and ($in + $cw + $cr) -gt [double]$p.long_context.above_input_tokens) { $p = $p.long_context }
    $cost = ($in * $p.input + $w5m * $p.cache_write_5m + $w1h * $p.cache_write_1h + $cr * $p.cache_read + $out * $p.output) / 1e6 + $web
    $noCache = (($in + $cw + $cr) * $p.input + $out * $p.output) / 1e6 + $web
    return [pscustomobject]@{ Cost = $cost; NoCache = $noCache }
}

# Write-LlmCostReport — Kostenuebersicht eines Laufs (je Modell + Summe) + eine Verlaufszeile in .local/llm_cost_log.jsonl.
function Write-LlmCostReport {
    param([AllowEmptyCollection()][object[]]$Usage = @(), [Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$RepoRoot)
    $rows = @($Usage | Where-Object { $_ })
    Write-Host ''
    Write-Host "Kostenuebersicht ($Label) — Claude-Nutzung dieses Laufs" -ForegroundColor Cyan
    if ($rows.Count -eq 0) { Write-Host '  (keine Claude-Aufrufe aufgezeichnet)' -ForegroundColor DarkGray; return }
    $prices = Get-LlmPriceTable -RepoRoot $RepoRoot
    $tot = [ordered]@{ req = 0; cost = 0.0; nocache = 0.0; tin = 0.0; tread = 0.0; fallback = 0; unpriced = 0 }
    foreach ($g in ($rows | Group-Object { [string]$_.model })) {
        $a = [ordered]@{ req = 0; in = 0.0; cw = 0.0; cr = 0.0; out = 0.0; web = 0.0; cost = 0.0; nocache = 0.0; unpriced = 0 }
        foreach ($r in $g.Group) {
            $a.req++; $a.in += [double]$r.input_tokens; $a.cw += [double]$r.cache_creation_input_tokens
            $a.cr += [double]$r.cache_read_input_tokens; $a.out += [double]$r.output_tokens; $a.web += [double]$r.web_search_requests
            if ($r.fallback -eq $true) { $tot.fallback++ }
            $c = Get-LlmRequestCost -Row $r -Prices $prices
            if ($c) { $a.cost += $c.Cost; $a.nocache += $c.NoCache } else { $a.unpriced++ }
        }
        $name = if ($g.Name) { $g.Name } else { '(unbekannt)' }
        $priced = if ($a.unpriced -gt 0) { " — $($a.unpriced) nicht bepreist (Modell fehlt in ai_models.json)" } else { '' }
        Write-Host ("  {0,-20} {1,4} Anfr. | Eingabe {2,9:N0} | Cache schreiben {3,9:N0} | Cache lesen {4,9:N0} | Ausgabe {5,8:N0} | Websuchen {6,3} | {7,7:N3} $ (ohne Cache {8,7:N3} $){9}" -f `
            $name, $a.req, $a.in, $a.cw, $a.cr, $a.out, $a.web, $a.cost, $a.nocache, $priced)
        $tot.req += $a.req; $tot.cost += $a.cost; $tot.nocache += $a.nocache; $tot.unpriced += $a.unpriced
        $tot.tin += $a.in + $a.cw + $a.cr; $tot.tread += $a.cr
    }
    $save = if ($tot.nocache -gt 0) { 100 * (1 - $tot.cost / $tot.nocache) } else { 0 }
    $hit = if ($tot.tin -gt 0) { 100 * $tot.tread / $tot.tin } else { 0 }
    $first = $rows[0]
    Write-Host ("  SUMME {0} Anfragen: {1:N3} $ — ohne Caching {2:N3} $ -> Ersparnis {3:N1} % | Cache-Trefferquote (Eingabe) {4:N1} %" -f `
        $tot.req, $tot.cost, $tot.nocache, $save, $hit) -ForegroundColor Green
    Write-Host ("  Erste Anfrage des Laufs: Cache gelesen {0:N0} / geschrieben {1:N0} Token ({2})" -f `
        [double]$first.cache_read_input_tokens, [double]$first.cache_creation_input_tokens, $first.model) -ForegroundColor DarkGray
    if ($tot.fallback -gt 0) { Write-Host "  WARNUNG: $($tot.fallback) Anfrage(n) liefen ohne eine Ergaenzung des Gateways (Anthropic lehnte sie ab, Code upstream_400_*) — docker logs <projekt>-gateway" -ForegroundColor Yellow }
    if ($tot.unpriced -gt 0) { Write-Host "  HINWEIS: $($tot.unpriced) Anfrage(n) ohne Preis — Summe unvollstaendig." -ForegroundColor Yellow }
    $line = [ordered]@{ t = (Get-Date).ToUniversalTime().ToString('o'); label = $Label; requests = $tot.req
        cost_usd = [Math]::Round($tot.cost, 4); nocache_usd = [Math]::Round($tot.nocache, 4); savings_pct = [Math]::Round($save, 1)
        hit_pct = [Math]::Round($hit, 1); fallback = $tot.fallback; unpriced = $tot.unpriced }
    try {
        $logPath = Join-Path $RepoRoot $script:LlmCostLog
        [System.IO.Directory]::CreateDirectory((Split-Path $logPath)) | Out-Null
        [System.IO.File]::AppendAllText($logPath, (([pscustomobject]$line | ConvertTo-Json -Compress) + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Host "  (Verlaufszeile nicht geschrieben: $($_.Exception.Message))" -ForegroundColor DarkGray }
}

# Invoke-TestN8nPsqlFile — eine SQL-Datei vom Host (Quelle der Wahrheit) in der Container-DB ausfuehren:
# docker cp -> /tmp (0644, damit der postgres-User sie liest) -> psql -f -> aufraeumen.
function Invoke-TestN8nPsqlFile {
    param(
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$HostFile,
        [string]$Database = $script:TestN8nDbName,
        [string[]]$PsqlArgs = @()
    )
    if (-not (Test-Path $HostFile)) { throw "SQL-Datei nicht gefunden: $HostFile" }
    $HostFile = (Resolve-Path $HostFile).Path   # Aufrufer schreiben "$RepoRoot\..."; docker cp und GetFileName brauchen unter Linux echte Trenner
    $inC = "/tmp/n8ntest_$([System.IO.Path]::GetFileName($HostFile))"
    $target = Get-TestN8nTarget -Container $Container
    $pg = $target.Postgres   # die Datei muss dort liegen, wo psql laeuft
    $code = -1; $out = @()
    try {
        $cp = & docker cp $HostFile "${pg}:$inC" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "docker cp '$HostFile' fehlgeschlagen: $($cp -join ' ')" }
        & docker exec $pg chmod 0644 $inC 2>&1 | Out-Null
        $execArgs = Get-TestN8nPsqlDockerArgs -Target $target -Database $Database -PsqlArgs ($PsqlArgs + @('-f', $inC))
        $out  = & docker @execArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        # Temp immer raeumen (auch nach throw/Abbruch); rm -f = no-op, falls nie kopiert. EAP danach zurueck.
        & docker exec $pg rm -f $inC 2>&1 | Out-Null
    }
    return [pscustomobject]@{ Code = $code; Output = @($out) }
}

# --- Geteilte Real-Path-Test-Mechanik -----------------------
# Alle LLM-Tiers laufen ueber den Prod-Pfad (kein test_/test_e2e-Gate-Bypass, kein Orchestrator-
# "Test entry"): numerische chat_id + echtes Send-and-Wait-
# Gate, das ueber das abgefangene Mock-Telegram aufgeloest wird. Diese Helfer kapseln die gemeinsame
# Mechanik (Ingress aufloesen, Telegram-Update feuern, Owner pairen, Memory leeren, Execution zum
# Terminalstatus treiben + jedes Gate ueber die signierte Resume-URL aufloesen). Genutzt von
# real_ingress/orch_test/mock_route_test/n8n_test/e2e_test/multiturn_test — eine Quelle, kein Drift.

# Hoechste bestehende Execution-id eines Workflows (n8n vergibt global monotone Integer-ids). Vor dem
# Feuern aufnehmen -> die eigene Execution ist danach die einzige mit id > diesem Wert (race-frei, kein
# Zeitfenster). Auch der Gate-Floor: jede Gate-Execution dieses Laufs hat id > diesem Wert.
function Get-MaxExecId {
    param([Parameter(Mandatory)][string]$WfId, [string]$BridgeUrl, [string]$ApiKey)
    if (-not $BridgeUrl) { $BridgeUrl = (Get-N8nApi).Url }
    $headers = if ($ApiKey) { @{ 'X-N8N-API-KEY' = $ApiKey } } else { (Get-N8nApi).Headers }
    try {
        $d = (Invoke-RestMethod -Uri "$BridgeUrl/api/v1/executions?workflowId=$WfId&limit=1" -Headers $headers -Method Get).data
        if ($d -and @($d).Count -gt 0) { return [int]$d[0].id }
    } catch { }
    return 0
}

# Einen Cron sofort starten: core.cron_run.test_harness ruft den Workflow ueber seinen
# 'Test run'-Einstieg (Build-Workflow) auf, statt den Zeitplan auf jede Minute zu stellen. Der POST kehrt direkt nach dem
# Start zurueck (waitForSubWorkflow=false) -> der Aufrufer wartet selbst auf die neue Execution (Get-MaxExecId vorher).
# Ein Startfehler (kein Einstieg, unbekannte id) kommt als 'error' der Antwort und wirft hier, statt als stiller Timeout.
# Test-TestCronHarness: $true, wenn das Substrat den Eingang hat (aelteres Substrat -> Zeitplan-Weg des Aufrufers).
function Test-TestCronHarness {
    param([Parameter(Mandatory)][string]$BridgeUrl, [Parameter(Mandatory)][string]$ApiKey)
    $wf = (Get-N8nWorkflowList -Get { param($p) Invoke-RestMethod -Uri "$BridgeUrl/api/v1/$p" -Headers @{ 'X-N8N-API-KEY' = $ApiKey } -Method Get }).data
    return $null -ne ($wf | Where-Object { $_.name -eq 'core.cron_run.test_harness' -and $_.active })
}
function Start-TestCron {
    param([Parameter(Mandatory)][string]$BridgeUrl, [Parameter(Mandatory)][string]$Secret, [Parameter(Mandatory)][string]$WorkflowId,
          [int]$TimeoutSec = 60)
    Enter-TestSubstrateLock
    $r = Invoke-RestMethod -Uri "$BridgeUrl/webhook/cron-run-test" -Method Post -Headers @{ 'X-Test-Auth' = $Secret } `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec $TimeoutSec `
        -Body ([System.Text.Encoding]::UTF8.GetBytes((@{ workflow_id = $WorkflowId } | ConvertTo-Json)))
    if ($r.error) { throw "Cron $WorkflowId nicht gestartet: $(($r.error | ConvertTo-Json -Depth 4 -Compress))" }
    return $r
}

# Den echten Telegram-Trigger-Webhook des Orchestrators aufloesen (Produktiv-Eingang, kein Harness).
# Liefert @{ Url; Secret; OrchWfId }. n8n registriert die Produktiv-URL als {webhookId}/webhook; der
# Telegram-Trigger validiert Header X-Telegram-Bot-Api-Secret-Token == {workflowId}_{nodeId}
# (non-[A-Za-z0-9_-] gestrippt, GenericFunctions.getSecretToken) — ohne 403.
function Resolve-OrchestratorIngress {
    param([Parameter(Mandatory)][string]$BridgeUrl, [Parameter(Mandatory)][string]$ApiKey)
    $headers = @{ 'X-N8N-API-KEY' = $ApiKey }
    $wfList = Get-N8nWorkflowList -Get { param($p) Invoke-RestMethod -Uri "$BridgeUrl/api/v1/$p" -Headers $headers -Method Get }
    $orchWf = $wfList.data | Where-Object { $_.name -eq 'agent.orchestrator.main_route' } | Select-Object -First 1
    if (-not $orchWf) { throw "Workflow 'agent.orchestrator.main_route' nicht gefunden (Substrat deployt?)." }
    $orchDetail = Invoke-RestMethod -Uri "$BridgeUrl/api/v1/workflows/$($orchWf.id)" -Headers $headers -Method Get
    $tg = $orchDetail.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegramTrigger' } | Select-Object -First 1
    if (-not $tg -or -not $tg.webhookId) { throw "Telegram-Trigger-Node (mit webhookId) im Orchestrator nicht gefunden." }
    return [pscustomobject]@{
        Url      = "$BridgeUrl/webhook/$($tg.webhookId)/webhook"
        Secret   = (("{0}_{1}" -f $orchWf.id, $tg.id) -replace '[^a-zA-Z0-9_\-]+', '')
        OrchWfId = $orchWf.id
    }
}

# Eindeutige Test-update_id: update_id ist der Dedupe-Schluessel der Eingangs-Buendelung (agent.ingress_buffer, PK,
# 2 min) -> eine zufaellige Wiederholung liefe still als Duplikat (drop). Millisekunden-Zeit x 100 + Zufall
# kollidiert praktisch nie und bleibt unter 2^53 (JSON-/JS-sicher).
function New-TestUpdateId {
    return [long]([System.DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 100 + (Get-Random -Minimum 0 -Maximum 100))
}

# Ein Telegram-foermiges Update an den echten Webhook POSTen (numerische chat_id + from_uid). Client-
# Timeout ist kein Fehler (Execution laeuft serverseitig weiter). Liefert die Fire-Zeit (UTC).
function Send-TelegramIngress {
    param(
        [Parameter(Mandatory)][string]$IngressUrl, [Parameter(Mandatory)][string]$Secret,
        [Parameter(Mandatory)][long]$ChatId, [Parameter(Mandatory)][long]$FromUid, [Parameter(Mandatory)][string]$Text
    )
    Enter-TestSubstrateLock
    $update = @{
        update_id = New-TestUpdateId
        message   = @{
            message_id = [int](Get-Random -Minimum 1000 -Maximum 99999)
            date       = [long][System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            from       = @{ id = $FromUid; is_bot = $false; first_name = 'IngressTest' }
            chat       = @{ id = $ChatId; type = 'private' }
            text       = $Text
        }
    }
    $body = $update | ConvertTo-Json -Depth 6 -Compress
    $fire = (Get-Date).ToUniversalTime()
    try {
        Invoke-RestMethod -Uri $IngressUrl -Method Post -TimeoutSec 8 `
            -Headers @{ 'X-Telegram-Bot-Api-Secret-Token' = $Secret } `
            -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
    } catch {
        if (-not (Test-RestTimeout $_)) { throw }
    }
    return $fire
}

# Ein Knopf-Tipp (callback_query ohne top-level message) an den echten Webhook. FromUid = wer tippt (Owner oder gepairtes
# Mitglied; sonst verwirft der Callback-Handler den Tipp), ChatId = Chat der Nachricht mit dem Knopf.
function Send-TelegramCallbackIngress {
    param(
        [Parameter(Mandatory)][string]$IngressUrl, [Parameter(Mandatory)][string]$Secret,
        [Parameter(Mandatory)][long]$ChatId, [Parameter(Mandatory)][long]$FromUid, [Parameter(Mandatory)][string]$Data,
        [int]$MessageId = 0   # 0 = erfunden
    )
    $update = @{
        update_id      = New-TestUpdateId
        callback_query = @{
            id      = "$([int](Get-Random -Minimum 100000 -Maximum 999999))"
            from    = @{ id = $FromUid; is_bot = $false; first_name = 'IngressTest' }
            message = @{
                message_id = $(if ($MessageId) { $MessageId } else { [int](Get-Random -Minimum 1000 -Maximum 99999) })
                date       = [long][System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                chat       = @{ id = $ChatId; type = 'private' }
                text       = 'button message'
            }
            data    = $Data
        }
    }
    $body = $update | ConvertTo-Json -Depth 8 -Compress
    try {
        Invoke-RestMethod -Uri $IngressUrl -Method Post -TimeoutSec 8 `
            -Headers @{ 'X-Telegram-Bot-Api-Secret-Token' = $Secret } `
            -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
    } catch {
        if (-not (Test-RestTimeout $_)) { throw }
    }
}


# Owner deterministisch pairen: telegram_user_id = $Uid in die family-Facts. Ohne gepairten Sender
# laeuft der numerische Pfad in den Knock/Pairing-Zweig (fn_resolve_sender found=false). Idempotent.
function Set-OwnerTelegramPairing {
    param([Parameter(Mandatory)][string]$Container, [long]$Uid = $script:TestOwnerTelegramUid)
    $sql = @"
UPDATE agent.core_contexts
SET metadata = jsonb_set(metadata, '{facts,persons}',
  (SELECT jsonb_agg(CASE WHEN p->>'person_id' = 'owner'
     THEN p || jsonb_build_object('telegram_user_id', ${Uid}::bigint)
     ELSE p END)
   FROM jsonb_array_elements(metadata->'facts'->'persons') p))
WHERE name = 'family';
"@
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    if ($r.Code -ne 0) { throw "Owner-Pairing (Container-DB) fehlgeschlagen: $($r.Output -join "`n")" }
}

# Absender-Uids der Fixture-Personen fuer Faelle mit eigener numerischer chat_id (n8n_test). Nicht gelistete Uids erkennt
# fn_resolve_sender nicht (Knock-Zweig); mock_lint C6 haelt die Fall-Dateien auf diese Liste.
$script:TestSenderUids = @{ '880055200' = 'lena'; '880055201' = 'lisa' }

# chat_id eines Falls: eine numerische chat_id (String oder Zahl) gilt, jeder andere Wert (z. B. 'test_ac01') und ein fehlendes Feld
# bedeuten den gepairten Owner. Ohne diese Aufloesung lief jeder Fall still als Owner.
function Resolve-TestCaseChatId {
    param([Parameter(Mandatory)][object]$Case)
    $v = if ($Case.PSObject.Properties['chat_id']) { "$($Case.chat_id)" } else { '' }
    if ($v -match '^\d{1,18}$') { return [long]$v }
    return [long]$script:TestOwnerTelegramUid
}

# SQL, das den Owner paart und die Telegram-id genau der Person setzt, der $ChatId gehoert (lena/lisa laut TestSenderUids);
# die uebrigen Fixture-Personen verlieren ihre id, damit ein Fall nie die Pairing-Reste des vorigen sieht. Idempotent.
function Get-TestSenderPairingSql {
    param([Parameter(Mandatory)][long]$ChatId)
    $who = $script:TestSenderUids["$ChatId"]
    $ownerUid = [long]$script:TestOwnerTelegramUid
    $cases = @("WHEN p->>'person_id' = 'owner' THEN p || jsonb_build_object('telegram_user_id', ${ownerUid}::bigint)")
    foreach ($person in @($script:TestSenderUids.Values | Sort-Object)) {   # nicht $pid: automatische Variable
        if ($person -eq $who) { $cases += "WHEN p->>'person_id' = '$person' THEN p || jsonb_build_object('telegram_user_id', ${ChatId}::bigint)" }
        else { $cases += "WHEN p->>'person_id' = '$person' THEN p - 'telegram_user_id'" }
    }
    return @"
UPDATE agent.core_contexts
SET metadata = jsonb_set(metadata, '{facts,persons}',
  (SELECT jsonb_agg(CASE $($cases -join ' ') ELSE p END)
   FROM jsonb_array_elements(metadata->'facts'->'persons') p))
WHERE name = 'family';
"@
}

# Rolle der Fixture-Person, der $ChatId gehoert (laut TestSenderUids), aus den family-Facts der Container-DB; '' = keine Fixture-Person
# (Owner oder unbekannt). Dient dem Beleg, dass der Absender mit dieser Rolle im Agenten ankommt (mock_route_test).
function Get-TestSenderRole {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][long]$ChatId)
    $who = $script:TestSenderUids["$ChatId"]
    if (-not $who) { return '' }
    $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT p->>'role' FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p WHERE c.name = 'family' AND p->>'person_id' = '$who';")
    if ($q.Code -ne 0) { throw "Rolle der Fixture-Person $who nicht lesbar: $($q.Output -join ' ')" }
    return (@($q.Output | ForEach-Object { "$_".Trim() }) | Select-Object -First 1)
}

function Set-TestSenderPairing {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][long]$ChatId)
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', (Get-TestSenderPairingSql -ChatId $ChatId))
    if ($r.Code -ne 0) { throw "Absender-Pairing (Container-DB) fehlgeschlagen: $($r.Output -join "`n")" }
}

# Bot-Persona einer Person in den family-Facts setzen ('' oder 'neutral' = Key entfernen, wie fn_set_context_facts) bzw.
# zuruecklesen ('' = Key fehlt). Konsumenten: real_ingress_test (persona_person/-before/expect_persona) und orch_test
# (Case-Feld persona, Owner). Der Code wird nicht geprueft — der Validator der Container-DB lehnt Unbekanntes ab.
function Set-TestPersonaFact {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$PersonId, [string]$Code = '')
    if ("$PersonId$Code" -match "'") { throw "Set-TestPersonaFact: kein Hochkomma in PersonId/Code." }
    $val = if ($Code -and $Code -ne 'neutral') { "(p - 'persona') || jsonb_build_object('persona', '$Code')" } else { "p - 'persona'" }
    $sql = "UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (SELECT jsonb_agg(CASE WHEN p->>'person_id' = '$PersonId' THEN $val ELSE p END) FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family';"
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    return ($r.Code -eq 0)
}
function Get-TestPersonaFact {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$PersonId)
    if ($PersonId -match "'") { throw "Get-TestPersonaFact: kein Hochkomma in PersonId." }
    $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT COALESCE(p->>'persona', '') FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p WHERE c.name = 'family' AND p->>'person_id' = '$PersonId';")
    return (@($q.Output | ForEach-Object { "$_".Trim() }) | Select-Object -First 1)
}

# Judge-Bundle schreiben (tests/agent/judge_bundle.json, transient = der letzte Lauf; e2e_test leert es vorher mit Clear-JudgeBundle) —
# die eine Adresse fuer Pfad + Format, die judge_eval.ps1 liest.
# Ein Lauf = ein Buendel: sonst bewertet judge_eval nach einem Lauf ohne Rubrik-Faelle oder einem Abbruch den vorigen noch einmal. Ein
# bezahlter, noch nicht bewerteter Stand bleibt in .local liegen.
function Clear-JudgeBundle([string]$RepoRoot) {
    $path = Join-Path $RepoRoot 'tests\agent\judge_bundle.json'
    $old = if (Test-Path -LiteralPath $path) { @([System.IO.File]::ReadAllText($path) | ConvertFrom-Json) } else { @() }
    if ($old.Count -gt 0) {
        $keep = Join-Path $RepoRoot '.local/judge_bundle_vorher.json'
        [void](New-Item -ItemType Directory -Path (Split-Path $keep) -Force)
        Copy-Item -LiteralPath $path -Destination $keep -Force
        Write-Host "  Altes Judge-Buendel geleert: $($old.Count) Eintrag/Eintraege, gesichert in $keep" -ForegroundColor Yellow
    }
    Write-JudgeBundle -Entries @() -RepoRoot $RepoRoot
}
function Write-JudgeBundle {
    param([Parameter(Mandatory)][AllowEmptyCollection()][array]$Entries, [Parameter(Mandatory)][string]$RepoRoot, [string]$Suite)
    $bundlePath = Join-Path $RepoRoot 'tests\agent\judge_bundle.json'
    # Suite je Eintrag: judge_eval schreibt sie mit dem Urteil in .local/judge_runs (lib/judge_record.ps1), das Bundle selbst ist nach dem Lauf leer.
    if ($Suite) { foreach ($e in $Entries) { if ($e -is [System.Collections.IDictionary]) { if (-not $e.Contains('suite')) { $e['suite'] = $Suite } } elseif (-not $e.PSObject.Properties['suite']) { $e | Add-Member -NotePropertyName suite -NotePropertyValue $Suite } } }
    # Lauf ohne Rubric-Faelle: Bundle leeren, sonst bewertet judge_eval den vorigen Lauf, als gehoere er zu diesem.
    if ($Entries.Count -eq 0) { [System.IO.File]::WriteAllText($bundlePath, '[]', (New-Object System.Text.UTF8Encoding($false))); return }
    [System.IO.File]::WriteAllText($bundlePath, (ConvertTo-Json -InputObject @($Entries) -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "AI-Judge: $($Entries.Count) Case(s) mit Verhaltens-Rubric -> $bundlePath" -ForegroundColor Cyan
    Write-Host "  Auswerten: .\scripts\judge_eval.ps1  (Claude Haiku; kombinierter Verdikt det AND Rubric)" -ForegroundColor Cyan
}

# Chat-Memory einer Session in allen Agent-Gedaechtnissen leeren (sonst zaehlt der Mock Alt-Turns bzw.
# fasst ein LLM alte Antworten zusammen). Die <agent>_chat_memory-Tabellen legt der n8n-Memory-Node lazy
# beim ersten Agent-Turn an -> per pg_tables finden statt aufzaehlen: ein neuer Agent ist ohne Treiber-Edit
# dabei, und nur existierende Tabellen werden angefasst. SessionId = numerische chat_id oder test_e2e…-String.
function Get-ClearChatSessionMemorySql([string]$SessionId) {
    if ($SessionId -match "'") { throw "Clear-ChatSessionMemory: SessionId darf kein Hochkomma enthalten." }
    @"
DO `$clr`$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables
           WHERE schemaname = 'agent' AND tablename LIKE '%\_chat\_memory' ESCAPE '\'
  LOOP
    EXECUTE format('DELETE FROM agent.%I WHERE session_id = %L', t, '$SessionId');
  END LOOP;
END `$clr`$;
"@
}
function Clear-ChatSessionMemory {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$SessionId)
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', (Get-ClearChatSessionMemorySql $SessionId))
    if ($r.Code -ne 0) { throw "Session-Memory-Clear fehlgeschlagen: $($r.Output -join "`n")" }
}

# Vorschlags-Merker des naechsten Schritts leeren (core.fn_claim_next_step_offer: 1x je Tag, nach 3x Ruhe). Sonst verbrauchen
# fruehere Faelle oder Suiten den Tagesmerker, und ein Gruss-Fall zeigt nur die Beispielfrage ohne Knopf (Knopf unbewiesen).
function Clear-TestNextStepOffers {
    param([Parameter(Mandatory)][string]$Container)
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "DELETE FROM core.notification_state WHERE source IN ('next_step_day', 'next_step_offer');")
    if ($r.Code -ne 0) { throw "Vorschlags-Merker leeren fehlgeschlagen: $($r.Output -join "`n")" }
}

# Case-Feld "chat_history" {table, messages[]}: legt eine fruehere Unterhaltung ins Chat-Gedaechtnis, auch mit Tool-Runden, die
# ein Case sonst nicht herstellen kann. messages[] traegt nur type + content (ai darf content als Block-Array mit tool_use haben,
# tool zusaetzlich name + tool_call_id); die Pflichtfelder ergaenzt der Helfer, Form wie n8n sie selbst schreibt.
# Base64 statt SQL-Literal: Doppelte Anfuehrungszeichen und Nicht-ASCII ueberleben den Weg ueber docker exec sonst nicht.
function Set-TestChatHistory {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)]$ChatHistory)
    $table = [string]$ChatHistory.table
    if ($table -notmatch '^[a-z0-9_]+_chat_memory$') { throw "Set-TestChatHistory: ungueltige Tabelle '$table'." }
    if ($SessionId -match "'") { throw "Set-TestChatHistory: SessionId darf kein Hochkomma enthalten." }
    $rows = @(foreach ($m in @($ChatHistory.messages)) {
        $row = [ordered]@{ type = [string]$m.type; content = $m.content; additional_kwargs = @{}; response_metadata = @{} }
        if ($m.type -eq 'ai') { $row['tool_calls'] = @(); $row['invalid_tool_calls'] = @() }
        if ($m.type -eq 'tool') { $row['name'] = [string]$m.name; $row['tool_call_id'] = [string]$m.tool_call_id }
        $row
    })
    $json = ConvertTo-Json -InputObject $rows -Depth 12 -Compress
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
    # Tabelle wie der n8n-Memory-Node sie anlegt: auf einem frischen Substrat gibt es sie vor dem ersten Agent-Lauf noch nicht.
    $sql = "CREATE TABLE IF NOT EXISTS agent.$table (id SERIAL PRIMARY KEY, session_id VARCHAR(255) NOT NULL, message JSONB NOT NULL); GRANT ALL ON SEQUENCE agent.${table}_id_seq TO PUBLIC; INSERT INTO agent.$table (session_id, message) SELECT '$SessionId', e.m FROM jsonb_array_elements(convert_from(decode('$b64','base64'),'UTF8')::jsonb) WITH ORDINALITY AS e(m, ord) ORDER BY e.ord;"
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    if ($r.Code -ne 0) { throw "Set-TestChatHistory fehlgeschlagen: $($r.Output -join "`n")" }
}

# Optionaler Haushalts-Onboarding-Vorzustand eines Cases (Case-Feld "onboarding": completed|unknown|skipped).
# Self-contained je Case: der Fixture-Seed setzt alle Sektionen auf completed; Faelle, die einen neuen Nutzer
# brauchen (Guide: "wo fangen wir an", "Haushalt ueberspringen"), setzen unknown. Eine Stelle fuer real_ingress_test,
# n8n_test und mock_route_test. Ungueltiger Wert -> throw (der Treiber wertet den Case als FAIL).
function Get-HouseholdOnboardingSql([string]$Status) {
    if ($Status -notin @('completed', 'unknown', 'skipped')) { throw "Unbekannter onboarding-Wert '$Status' (erwartet completed|unknown|skipped)." }
    "UPDATE agent.guide_onboarding_state SET status = '$Status', status_changed_at = now();"
}
function Set-TestHouseholdOnboarding {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Status)
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', (Get-HouseholdOnboardingSql $Status))
    if ($r.Code -ne 0) { throw "Onboarding-Vorbereitung fehlgeschlagen: $($r.Output -join "`n")" }
}

# Reset-TestCaseState — Vorbereitung je Fall in einem psql-Aufruf statt drei: jedes docker exec kostet auf
# Docker Desktop (Windows) ~0,2 s Anlauf, bei ~250 Faellen je Komplettlauf Minuten. Inhalt = Clear-ChatSessionMemory
# (ohne -SessionId uebersprungen) + Clear-HitlPending + Set-TestHouseholdOnboarding; dieselben SQL-Bausteine.
function Reset-TestCaseState {
    param([Parameter(Mandatory)][string]$Container, [string]$SessionId, [Parameter(Mandatory)][string]$Onboarding)
    Enter-TestSubstrateLock
    $parts = @()
    if ($SessionId) { $parts += Get-ClearChatSessionMemorySql $SessionId }
    $parts += $script:ClearHitlPendingSql
    $parts += Get-HouseholdOnboardingSql $Onboarding
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', ($parts -join "`n"))
    if ($r.Code -ne 0) { throw "Fall-Vorbereitung fehlgeschlagen: $($r.Output -join "`n")" }
}

# Optionaler Paket-Onboarding-Vorzustand eines Cases (Case-Feld "package_onboarding": {"<pkg>.<section_key>":
# "unknown"|"skipped"|"completed"}), z. B. ein offener Finanz-Bereich fuer "Bereich Konten ist fertig".
# Paket-frei: setzt zuerst alle Sektionen jedes <pkg>.onboarding_state auf completed (Case-Isolation,
# der Fixture-Seed laeuft nur einmal je Lauf), dann die genannten. $Sections = $null -> nur der Reset; Treiber rufen
# ihn nur, wenn der Case das Feld traegt oder ein frueherer Case es trug (sonst kein Extra-psql je Case).
# Ungueltiger Key/Wert -> throw (der Treiber wertet den Case als FAIL).
function Set-TestPackageOnboarding {
    param([Parameter(Mandatory)][string]$Container, $Sections)
    $sql = @"
DO `$`$ DECLARE s text; BEGIN
  FOR s IN SELECT table_schema FROM information_schema.tables WHERE table_name = 'onboarding_state' AND table_schema <> 'agent' LOOP
    EXECUTE format('UPDATE %I.onboarding_state SET status = ''completed'' WHERE status <> ''completed''', s);
  END LOOP;
END `$`$;
"@
    if ($Sections) {
        foreach ($p in $Sections.PSObject.Properties) {
            if ($p.Name -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { throw "Unbekannter package_onboarding-Key '$($p.Name)' (erwartet <pkg>.<section_key>)." }
            $pkg = $Matches[1]; $sec = $Matches[2]; $st = [string]$p.Value
            if ($st -notin @('completed', 'unknown', 'skipped')) { throw "Unbekannter package_onboarding-Wert '$st' (erwartet completed|unknown|skipped)." }
            # Vertippter Bereich darf nicht still 0 Zeilen treffen (sonst prueft der Case einen nie hergestellten Zustand).
            $sql += "`nDO `$`$ DECLARE n int; BEGIN UPDATE $pkg.onboarding_state SET status = '$st', status_changed_at = now() WHERE section_key = '$sec'; GET DIAGNOSTICS n = ROW_COUNT; IF n = 0 THEN RAISE EXCEPTION 'package_onboarding: Bereich $pkg.$sec existiert nicht'; END IF; END `$`$;"
        }
    }
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    if ($r.Code -ne 0) { throw "Paket-Onboarding-Vorbereitung fehlgeschlagen: $($r.Output -join "`n")" }
}

# --- Paketfreie Treiber-Helfer: kein Test-Treiber nennt ein Paket -------------------------
# Route-Agenten = die provides.agents aller Manifeste (dieselbe Lese-+Pruefstelle wie build.ps1:
# scripts/build/lib/agent_routing.ps1, 'orchestrator' ausgeschlossen, nach order sortiert).
# Throw bei Vertrags-Verstoss (wie der Build) oder leerer Liste (eine leere Menge darf nie still "passen").
function Get-TestRouteAgent {
    . (Join-Path $PSScriptRoot '..\build\lib\agent_routing.ps1')   # in der fn: kein Scope-Leck fuer andere Konsumenten
    $repoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
    $routing = Get-AgentRouting (Get-PackageManifest $repoRoot)
    if ($routing.Errors.Count -gt 0) { throw ("provides.agents-Vertrag verletzt:`n  " + ($routing.Errors -join "`n  ")) }
    if (@($routing.List).Count -eq 0) { throw "Keine Route-Agenten in packages/*/manifest.json gefunden." }
    return ,@($routing.List)
}

# Setup (optional je Case, Feld setup_sql; e2e_test + n8n_test, eine Stelle): legt die Voraussetzungen direkt per <pkg>.fn_*
# an (gleiche Write-Pfade wie die Tools, DB-Gesetze greifen), damit der Agent nur den einen geprueften Schritt macht. Grund:
# 4-5 Writes in einer Nachricht sprengten die 8 Agent-Schritte, obwohl jeder Fall nur ein Werkzeug
# prueft. Helfer (session-lokal, pg_temp, paketneutral): ok(label, res) macht {ok:false} zum harten Fehler; ids per Subselect
# im Case. publish_plan(domain, plan_name, topics [{section_key, topic, content}]) veroeffentlicht einen Plan ueber die echten
# Schreibwege (agent.fn_advisor_save_section + agent.fn_advisor_publish_plan, als durchgesehen gestempelt) und liefert die plan_id:
# Plan-Zeile, Plan-Dokument und Plan-Kontext passen zusammen. Ein INSERT in agent.advisor_plans laesst den Plan-Kontext eines
# frueheren Plans stehen, das Modell liest dann einen anderen Plan als die Datenbank. restore_plan(domain, plan_name) ist der Gegenpart im
# teardown_sql: loescht die Plan-Zeilen des Falls und veroeffentlicht, wenn danach kein Plan aktiv ist, den juengsten verdraengten Plan
# (nicht __E2E__) ueber dieselben Schreibwege neu, damit Plan und Kontext eines Fixture-Plans zurueckkommen (Themen und Inhalt; Warum,
# offene Punkte und Plan-Zahlen nicht). park_plan(domain) legt Plan und Plan-Kontext unveraendert zur Seite (Fall spielt ein erstes Plan-Gespraech), unpark_plan(domain) im teardown_sql holt beide zurueck. Der Vorspann gilt fuer setup_sql und teardown_sql. Entitaeten tragen
# __E2E__ im Namen; aufgeraeumt wird nur ueber agent.fn_clear_e2e_data().
# Optional -Precondition (Case-Feld precondition_sql): ein boolescher SQL-Ausdruck, der nach dem setup_sql wahr sein muss. Er belegt
# den Zustand, den die Erwartung des Falls voraussetzt (z. B. das Konto, ohne das der Agent nachfragen muss); ist er falsch, ist der
# Fall rot, bevor ein bezahlter Aufruf losgeht (dann ist die Vorbereitung des Falls schuld, nicht der Agent).
$script:CaseSqlPrelude = @'
CREATE FUNCTION pg_temp.ok(p_label text, p_res jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$ BEGIN IF COALESCE((p_res->>'ok')::boolean, TRUE) = FALSE THEN RAISE EXCEPTION 'e2e setup: % fehlgeschlagen: %', p_label, COALESCE(p_res->>'reason', p_res::text); END IF; RETURN p_res; END $f$;
CREATE FUNCTION pg_temp.publish_plan(p_domain text, p_plan_name text, p_topics jsonb) RETURNS int LANGUAGE plpgsql AS $f$ DECLARE t jsonb; r jsonb; BEGIN FOR t IN SELECT e FROM jsonb_array_elements(p_topics) e LOOP PERFORM pg_temp.ok('Plan-Thema ' || (t->>'topic'), agent.fn_advisor_save_section(jsonb_build_object('domain', p_domain, 'chat_id', 'test_fixture', 'plan_name', p_plan_name, 'section_key', t->>'section_key', 'topic', t->>'topic', 'section_content', t->>'content'))); END LOOP; r := pg_temp.ok('Plan veroeffentlichen', agent.fn_advisor_publish_plan(jsonb_build_object('domain', p_domain, 'chat_id', 'test_fixture', 'reminders', '[]', 'check_findings', '[]', 'check_passes', 1))); UPDATE agent.advisor_plans SET synced_at = now() WHERE id = (r->>'plan_id')::int; RETURN (r->>'plan_id')::int; END $f$;
CREATE FUNCTION pg_temp.restore_plan(p_domain text, p_plan_name text) RETURNS int LANGUAGE plpgsql AS $f$ DECLARE v agent.advisor_plans%ROWTYPE; s record; t jsonb; r jsonb; BEGIN DELETE FROM agent.advisor_plans WHERE domain = p_domain AND plan_name = p_plan_name; IF EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = p_domain AND person_id IS NULL AND status IN ('active', 'draft')) THEN RETURN NULL; END IF; SELECT * INTO v FROM agent.advisor_plans WHERE domain = p_domain AND person_id IS NULL AND status = 'superseded' AND left(plan_name, 7) <> '__E2E__' ORDER BY version DESC LIMIT 1; IF NOT FOUND THEN RETURN NULL; END IF; FOR s IN SELECT key, value FROM jsonb_each(v.interview_state) WHERE jsonb_typeof(value->'topics') = 'array' LOOP FOR t IN SELECT e FROM jsonb_array_elements(s.value->'topics') e LOOP PERFORM pg_temp.ok('Plan-Thema ' || (t->>'topic'), agent.fn_advisor_save_section(jsonb_build_object('domain', p_domain, 'chat_id', 'test_fixture', 'plan_name', v.plan_name, 'section_key', s.key, 'topic', t->>'topic', 'section_content', t->>'content'))); END LOOP; END LOOP; r := pg_temp.ok('Plan wiederherstellen', agent.fn_advisor_publish_plan(jsonb_build_object('domain', p_domain, 'chat_id', 'test_fixture', 'reminders', '[]', 'check_findings', '[]', 'check_passes', 1))); UPDATE agent.advisor_plans SET synced_at = now() WHERE id = (r->>'plan_id')::int; RETURN (r->>'plan_id')::int; END $f$;
CREATE FUNCTION pg_temp.park_plan(p_domain text) RETURNS void LANGUAGE sql AS $f$ DELETE FROM agent.advisor_plans WHERE domain = 'parked_' || p_domain; DELETE FROM agent.core_contexts WHERE name = (SELECT 'parked_' || a.plan_context FROM core.advisors a WHERE a.domain = p_domain); UPDATE agent.advisor_plans SET domain = 'parked_' || domain WHERE domain = p_domain; UPDATE agent.core_contexts SET name = 'parked_' || name, agent_name = 'parked_' || COALESCE(agent_name, '') WHERE name = (SELECT a.plan_context FROM core.advisors a WHERE a.domain = p_domain); $f$; CREATE FUNCTION pg_temp.unpark_plan(p_domain text) RETURNS void LANGUAGE sql AS $f$ DELETE FROM agent.advisor_plans WHERE domain = p_domain AND EXISTS (SELECT 1 FROM agent.advisor_plans x WHERE x.domain = 'parked_' || p_domain); DELETE FROM agent.core_contexts WHERE name = (SELECT a.plan_context FROM core.advisors a WHERE a.domain = p_domain) AND EXISTS (SELECT 1 FROM agent.core_contexts x WHERE x.name = 'parked_' || agent.core_contexts.name); UPDATE agent.advisor_plans SET domain = p_domain WHERE domain = 'parked_' || p_domain; UPDATE agent.core_contexts SET name = substr(name, 8), agent_name = NULLIF(substr(agent_name, 8), '') WHERE name = (SELECT 'parked_' || a.plan_context FROM core.advisors a WHERE a.domain = p_domain); $f$;
'@
function Invoke-TestCaseSetup {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Sql, [string]$Precondition = '')
    Enter-TestSubstrateLock
    $prelude = $script:CaseSqlPrelude
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-t', '-A', '-c', ($prelude + $Sql))
    if ($res.Code -ne 0) { throw "setup_sql fehlgeschlagen: $(($res.Output | Where-Object { $_ }) -join ' ')" }
    if ($Precondition) {
        $chk = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-t', '-A', '-c', "SELECT COALESCE(($Precondition), false);")
        if ($chk.Code -ne 0) { throw "precondition_sql nicht auswertbar: $(($chk.Output | Where-Object { $_ }) -join ' ')" }
        if ((@($chk.Output | Where-Object { $_ }) -join '').Trim() -ne 't') { throw "precondition_sql nicht erfuellt (Vorbereitung des Falls unvollstaendig): $Precondition" }
    }
}

# Teardown (optional je Case, Feld teardown_sql): raeumt, was agent.fn_clear_e2e_data() nicht kennt (Zustand ohne __E2E__-Sentinel, den ein
# setup_sql setzt, z. B. Plan-Zahlen in core_contexts), damit er spaetere Faelle nicht erreicht. Gleiche Regeln wie setup_sql (einfache
# Hochkommas). Ablauf aller Treiber mit setup_sql (n8n_test, mock_route_test, e2e_test, multiturn_test): Register-TestCaseTeardown merkt
# das Feld vor dem setup_sql (es laeuft also auch, wenn das setup_sql mittendrin scheitert); Complete-TestCaseTeardown fuehrt es aus, und zwar
# nach dem fn_clear_e2e_data des Falls, vor dem naechsten Fall und im finally am Lauf-Ende (rot, abgebrochen, Vorbereitung gescheitert: egal).
# Complete wirft nie (laeuft im finally) und liefert die Fehlermeldung oder $null; der Treiber zaehlt sie als roten Fall.
$script:PendingTeardown = $null
function Invoke-TestCaseTeardown {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Sql)
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-t', '-A', '-c', ($script:CaseSqlPrelude + $Sql))
    if ($res.Code -ne 0) { throw "teardown_sql fehlgeschlagen: $(($res.Output | Where-Object { $_ }) -join ' ')" }
}
function Register-TestCaseTeardown {
    param([Parameter(Mandatory)][object]$Case)
    $sql = if ($Case.PSObject.Properties['teardown_sql'] -and $Case.teardown_sql) { [string]$Case.teardown_sql } else { '' }
    $script:PendingTeardown = if ($sql) { @{ id = "$($Case.id)"; sql = $sql } } else { $null }
}
function Complete-TestCaseTeardown {
    param([Parameter(Mandatory)][string]$Container)
    $p = $script:PendingTeardown
    if ($null -eq $p) { return $null }
    $script:PendingTeardown = $null
    try { Invoke-TestCaseTeardown -Container $Container -Sql $p.sql; return $null }
    catch { return "Aufraeumen nach [$($p.id)]: $($_.Exception.Message)" }
}

# Agent-Test-Vorbereitung (n8n_test + mock_route_test + e2e_test, eine Stelle): der Test-Absender ist immer der gepairte
# Fixture-Owner (wie produktiv: der Owner schreibt dem Bot). Eine Zufalls-chat_id gehoerte keiner Person — dann
# blieben per-Person-Gates zu, Haushalts-Schreibwege (adults_only, owner_only) lehnten ab und Agenten fragten
# "wer schreibt?" statt zu handeln (z. B. estate/guide-Goldens). Die Case-Isolation haelt das Leeren der
# Chat-Memory je Case. Dazu fuer jedes Ziel die Fixtures + abgeschlossenes Onboarding (idempotent; die Agenten-
# Eingangs-Gates leiten sonst auf /onboarding um, der Monitor braucht die FX-Kurse); ein Case kann den
# Haushalts-Onboarding-Zustand per "onboarding" ueberschreiben (Set-TestHouseholdOnboarding).
# Der Verbund traegt immer alle Pakete (Antwort-Datei --profile dev, bootstrap_test_stack.ps1) — der Seed setzt sie voraus.
function Initialize-AgentTestState {
    param([Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$RepoRoot)
    Clear-HitlPending -Container $Container
    Clear-ThinkingLease -Container $Container
    Set-TestCardPicture -Container $Container -Value false
    Set-OwnerTelegramPairing -Container $Container
    $seedRes = Invoke-TestN8nPsqlFile -Container $Container -HostFile (Join-Path $RepoRoot 'tests\fixtures\util_seed_test_fixtures.sql')
    if ($seedRes.Code -ne 0) { throw "Fixture-Seed fehlgeschlagen: $($seedRes.Output -join "`n")" }
}

# Ziel-Workflow eines Treibers gegen die Route-Agenten aufloesen: Route-Agent -> sein Eintrag; der Orchestrator
# -> $null (eigener Ingress-Pfad); alles andere -> Abbruch statt stiller Default.
function Resolve-TestTarget {
    param([Parameter(Mandatory)]$RouteAgents, [Parameter(Mandatory)][string]$TargetWorkflow)
    if ($TargetWorkflow -eq 'agent.orchestrator.main_route') { return $null }
    $hit = @($RouteAgents | Where-Object { "agent.$($_.Name)" -eq $TargetWorkflow })
    if ($hit.Count -ne 1) {
        throw "Ziel '$TargetWorkflow' ist weder der Orchestrator noch ein Route-Agent (provides.agents: $(@($RouteAgents | ForEach-Object { "agent.$($_.Name)" }) -join ', '))."
    }
    return $hit[0]
}

# Welche Route-Agenten hat der Orchestrator gerufen? $Tools = Node-Namen aus dem runData (Get-ToolCall),
# Ergebnis = Agent-Namen in Routing-Reihenfolge. Node-Name aus Get-AgentCallNodeName (dieselbe Funktion
# baut ihn im Orchestrator).
function Get-RoutedAgent {
    param([AllowEmptyCollection()][string[]]$Tools = @(), [Parameter(Mandatory)]$RouteAgents)
    . (Join-Path $PSScriptRoot '..\build\lib\agent_routing.ps1')
    return @($RouteAgents | Where-Object { $Tools -contains (Get-AgentCallNodeName $_.Name) } | ForEach-Object { [string]$_.Name })
}

# Route-Verdikt eines Cases: erwartet X <=> genau [X] geroutet; leer (auch JSON-null) <=> nichts geroutet.
# Ein Erwartungswert, der kein Route-Agent ist (Tippfehler), failt mit eigener Meldung.
function Test-ExpectedRoute {
    param([AllowEmptyCollection()][string[]]$Routed = @(), [string]$Expected, [Parameter(Mandatory)]$RouteAgents)
    if ($Expected -and -not (@($RouteAgents | ForEach-Object { [string]$_.Name }) -contains $Expected)) {
        Write-Host "    FEHLER: expected_route '$Expected' ist kein Route-Agent (provides.agents)." -ForegroundColor Red
        return $false
    }
    if ($Expected) { return ($Routed.Count -eq 1 -and $Routed[0] -eq $Expected) }
    return ($Routed.Count -eq 0)
}

# card_decision des letzten Wait-ExecResolvingGates: 'approved' nur, wenn darin mindestens eine Karte bestaetigt wurde.
$script:LastGateResult = @{ count = 0; approved = $false }
function Get-ResolvedCardDecision { if ($script:LastGateResult.approved -and $script:LastGateResult.count -gt 0) { 'approved' } else { 'declined' } }

# Die zentrale Real-Path-Mechanik: auf die neue Ziel-Execution (id > $AfterId) warten und sie zum
# Terminalstatus treiben, indem jedes auftauchende HITL-Gate (sendMessage mit inline_keyboard) ueber
# die abgefangene, signierte Resume-URL mit der gewuenschten Entscheidung aufgeloest wird:
#   $Approve=$false  -> decline (Routing-Tiers: Tool nimmt 'cancelled', kein Write)
#   $Approve=$true   -> approve (E2E-Tier: der Write laeuft echt durch; mehrere Gates pro Lauf moeglich)
# Korrelation race-frei: globale monotone Exec-id (Gate-id > $AfterId) + vor dem Feuern geleertes
# Mock-Log (Clear-MockTelegramRequests bzw. Clear-MockRequestLogs). Resolvte Gates werden getrackt (kein Doppel-Resume).
# Liefert das Terminal-Execution-Detail (mit .data) oder $null (Timeout ohne Execution).
# Test-HitlTapExecution -- der Lauf ist nur die Verarbeitung eines Karten-Tipps (Route hitl). Seit der Tipp ueber den Orchestrator-Eingang
# laeuft, liegt er zwischen den Laeufen des Falls; die Listen-API blendet den danach weiterlaufenden Hauptlauf aus.
function Test-HitlTapExecution($Exec) {
    if ($null -eq $Exec) { return $false }
    try { return [bool](@($Exec.data.resultData.runData.PSObject.Properties.Name) -contains 'Run hitl tap') } catch { return $false }
}

# Compare-AdjustedCard -- nach "Anpassen": '' wenn sich die Zeilen "• Feld: Wert" der zwei Karten nur und mindestens in $Changed unterscheiden.
function Compare-AdjustedCard([string]$First, [string]$Second, [string[]]$Changed) {
    if (-not $Second.Trim()) { return 'zweite Karte fehlt' }
    $rows = { param($t) $m = [ordered]@{}; foreach ($l in ($t -split "`n")) { if ($l -match '^\s*•\s*([^:]+):\s*(.*)$') { $m[$Matches[1].Trim()] = $Matches[2].Trim() } }; $m }
    $a = & $rows $First; $b = & $rows $Second
    $other = @(@($a.Keys) + @($b.Keys) | Sort-Object -Unique | Where-Object { $Changed -notcontains $_ -and $a[$_] -ne $b[$_] })
    if ($other.Count) { return "anders als verlangt: $($other -join ', ')" }; if (-not @($Changed | Where-Object { $a[$_] -ne $b[$_] }).Count) { return 'nichts geaendert' }; ''
}
function Wait-ExecResolvingGates {
    param(
        [Parameter(Mandatory)][string]$WfId,
        [Parameter(Mandatory)][int]$AfterId,
        [Parameter(Mandatory)][bool]$Approve,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$BridgeUrl,
        [Parameter(Mandatory)][string]$ApiKey,
        [int]$TimeoutSec = 90,
        [string]$Choice = ''   # Gate-Karten: diese Wahl (e = Anpassen) statt -Approve
    )
    $headers = @{ 'X-N8N-API-KEY' = $ApiKey }
    $resumed = @{}
    $gateIds = @{}
    $start = Get-Date
    $cand = $null
    $gateCheckedAt = [datetime]::MinValue
    $tapRuns = @{}
    while ($true) {
        try {
            $list = (Invoke-RestMethod -Uri "$BridgeUrl/api/v1/executions?workflowId=$WfId&limit=20" -Headers $headers -Method Get).data
            $cand = $list | Where-Object { [int]$_.id -gt $AfterId -and -not $tapRuns.ContainsKey([string]$_.id) } | Sort-Object { [int]$_.id } | Select-Object -First 1
        } catch { $cand = $null }

        # Jedes neu aufgetauchte Gate aufloesen (Schutz vor False-PASS: Gate-id muss > $AfterId sein,
        # sonst gehoert die Nachricht zu einem aelteren Lauf). Das Mock-Log kostet ein docker exec (~0,2 s) ->
        # hoechstens einmal je Sekunde; der Status-Abruf (HTTP, ms) laeuft im kurzen Takt unten.
        $gateDue = ((Get-Date) - $gateCheckedAt).TotalMilliseconds -ge 1000
        if ($gateDue) { $gateCheckedAt = Get-Date }
        foreach ($m in $(if ($gateDue) { Get-MockTelegramRequests -Container $Container } else { @() })) {
            if ($m.method -ne 'sendMessage' -or -not $m.body.reply_markup) { continue }
            $url = $null
            try { $url = Get-HitlResumeUrl -Request $m -Approved $Approve -BridgeUrl $BridgeUrl -Choice $Choice } catch { continue }
            # Eine Gate-Karte kostet je Nachschlag ein psql: die gefundene id je Karte merken (0 = noch nicht erkennbar, wird neu gefragt).
            $gid = $gateIds[$url]
            if (-not $gid) { $gid = Get-HitlExecId -Url $url -Kern; if ($gid) { $gateIds[$url] = $gid } }
            if (($gid -is [int] -and $gid -le $AfterId) -or $resumed.ContainsKey($gid)) { continue }   # Dienst kern: eigene Zaehlung, dort schuetzt nur das geleerte Mock-Log
            try { Invoke-HitlResume -Url $url | Out-Null; $resumed[$gid] = $true } catch { }
        }
        $script:LastGateResult = @{ count = $resumed.Count; approved = $Approve }

        if ($cand -and $cand.status -ne 'running' -and $cand.status -ne 'new' -and $cand.status -ne 'waiting') {
            $done = Invoke-RestMethod -Uri "$BridgeUrl/api/v1/executions/$($cand.id)?includeData=true" -Headers $headers -Method Get
            if (-not (Test-HitlTapExecution $done)) { return $done }
            $tapRuns[[string]$cand.id] = $true; continue
        }
        if (((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) {
            if ($cand) { return Invoke-RestMethod -Uri "$BridgeUrl/api/v1/executions/$($cand.id)?includeData=true" -Headers $headers -Method Get }
            return $null
        }
        Start-Sleep -Milliseconds 250
    }
}

# --- Textkatalog-Asserts: Telegram-Texte gegen den getrackten Katalog pruefen ---------------------------
# Tests vergleichen nie fest verdrahtete deutsche Teilstrings, sondern die festen Teilstuecke eines Katalog-Texts
# (Platzhalter {name} und Zeilenumbrueche trennen; Stuecke >= 2 Zeichen). So bleibt ein Test gruen, wenn jemand den
# koreanischen Wortlaut verbessert, und faellt, wenn eine Sprache falsch ankommt. Quelle: packages/<pkg>/locales/<lang>.json.
$script:CatalogCache = @{}
function Get-CatalogText {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Lang)
    $pkg = $Key.Split('.')[0]
    $ck = "$pkg|$Lang"
    if (-not $script:CatalogCache.ContainsKey($ck)) {
        $root = git -C $PSScriptRoot rev-parse --show-toplevel
        $p = Join-Path $root "packages\$pkg\locales\$Lang.json"
        $script:CatalogCache[$ck] = [System.IO.File]::ReadAllText($p, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
    }
    $v = $script:CatalogCache[$ck].$Key
    if ($null -eq $v) { throw "Get-CatalogText: Key '$Key' fehlt in packages/$pkg/locales/$Lang.json" }
    [string]$v
}
function Get-CatalogFragments {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Lang, [int]$MinLength = 2)
    @((Get-CatalogText $Key $Lang) -split '\{\w+\}|\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -ge $MinLength })
}
# Telegram escapt Legacy-Markdown (_ * ` [) mit Backslash -> fuer den Vergleich zuruecknehmen.
function ConvertFrom-TgEscaped([string]$Text) { [regex]::Replace([string]$Text, '\\([_*`\[])', '$1') }
# $true, wenn alle festen Stuecke des Keys (in $Lang, ohne -Lang in irgendeiner Katalogsprache) im Text stehen.
function Test-TextHasKey {
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Key, [string]$Lang)
    $plain = ConvertFrom-TgEscaped $Text
    $langs = if ($Lang) { @($Lang) } else { @('de', 'en', 'ko') }
    foreach ($l in $langs) {
        $frags = Get-CatalogFragments $Key $l
        if ($frags.Count -gt 0 -and @($frags | Where-Object { -not $plain.Contains($_) }).Count -eq 0) { return $true }
    }
    return $false
}

# ===== Fall-Abbruch: eine Ausnahme im Fall ist ein roter Fall, kein Ende des Laufs =====
# Gemeinsam fuer alle Treiber mit Fall-Liste (real_ingress, mock_route, infra, hitl_gate). Haeufigster Anlass: HTTP 500 vom
# Eingang unter Last ("Regular expression execution timed out", n8n-Zeitschutz). Einbau je Fall:
#   foreach ($tc in $cases) {
#       try { Test-ForceAbort $tc.id $ForceAbortId; ...Fall...; $failed++ bei rot... }
#       catch { $failed++; Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { ... } }
#   }
#   Write-AbortedCases; $failed += Assert-ForceAbortFired $ForceAbortId     (vor der Schlusszeile)
# Das try/catch steht im selben Bereich wie der Zaehler: ein Scriptblock-Laeufer wuerde ein $failed++ in einer Kopie verlieren
# (stiller Falsch-Gruen). Darum zaehlt der Aufrufer, die Helfer melden nur. Kein Retry: ein roter Fall wird einzeln wiederholt.
# Selbsttest: scripts/dev/case_abort_test.ps1.
$script:AbortedCases = @()
$script:ForceAbortReached = $false

# Grund aus ErrorDetails (JSON-"message", z. B. HTTP-Fehlerkoerper) sonst Exception.Message, auf 300 Zeichen gekuerzt.
function Get-CaseAbortReason($ErrorRecord) {
    $reason = "$($ErrorRecord.ErrorDetails.Message)"
    try { $m = ($reason | ConvertFrom-Json).message; if ($m) { $reason = "$m" } } catch { }
    if (-not $reason) { $reason = $ErrorRecord.Exception.Message }
    if ($reason.Length -gt 300) { $reason = $reason.Substring(0, 300) + ' ...' }
    return $reason
}

# Meldet den Abbruch (Grund, Skriptzeile, Hinweis beim Zeitschutz) und raeumt auf; das Aufraeumen darf nie den Lauf beenden.
# Zaehlt nicht selbst (siehe oben). -NoIdParam: Treiber ohne -Id (hitl_gate) -> Hinweis "Lauf wiederholen".
function Write-CaseAbort {
    param([Parameter(Mandatory)]$ErrorRecord, [Parameter(Mandatory)][string]$CaseId, [scriptblock]$Cleanup, [switch]$NoIdParam)
    $script:AbortedCases += $CaseId
    $reason = Get-CaseAbortReason $ErrorRecord
    Write-Host "    [FAIL] Abbruch: $reason (Skriptzeile $($ErrorRecord.InvocationInfo.ScriptLineNumber))" -ForegroundColor Red
    if ($reason -match 'Regular expression execution timed out') {
        $again = if ($NoIdParam) { 'Lauf wiederholen.' } else { "Einzeln wiederholen: -Id $CaseId" }
        Write-Host "    Hinweis: n8n-Zeitschutz, Rechner stand kurz still (kein Fremdtext im Spiel). $again" -ForegroundColor Yellow
    }
    if ($Cleanup) {
        try { & $Cleanup } catch { Write-Host "    Aufraeumen nach dem Abbruch unvollstaendig: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

# Vor der Schlusszeile: abgebrochene Faelle namentlich, damit "Ausnahme, wiederholen" nicht wie eine Regression aussieht.
function Write-AbortedCases {
    if (@($script:AbortedCases).Count -gt 0) {
        Write-Host "  Abgebrochen (Ausnahme statt Pruefung): $((@($script:AbortedCases) | Select-Object -Unique) -join ', ')" -ForegroundColor Yellow
    }
}

# Test-Schalter -ForceAbortId: wirft am Anfang genau dieses Falls, um den Abbruch-Pfad ohne echte Last zu zeigen.
function Test-ForceAbort([string]$CaseId, [string]$ForceAbortId) {
    if ($ForceAbortId -and $CaseId -eq $ForceAbortId) {
        $script:ForceAbortReached = $true
        throw "Erzwungener Abbruch (-ForceAbortId $ForceAbortId)"
    }
}

# Ende des Laufs: wurde die ID nie erreicht, ist das ein roter Fall (sonst bliebe ein Tippfehler still gruen). Liefert 0 oder 1.
function Assert-ForceAbortFired([string]$ForceAbortId) {
    if ($ForceAbortId -and -not $script:ForceAbortReached) {
        Write-Host "  [FAIL] -ForceAbortId $ForceAbortId wurde in diesem Lauf nie erreicht." -ForegroundColor Red
        return 1
    }
    return 0
}

# Sprache des Owners in der Familien-Context-Zeile setzen; leerer Code entfernt sie (Rueckfall auf den Standard).
function Set-OwnerLanguage {
    param([Parameter(Mandatory)][string]$Container, [string]$Code)
    $patch = if ($Code) { "p || jsonb_build_object('language', '$Code')" } else { "p - 'language'" }
    $sql = "UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (SELECT jsonb_agg(CASE WHEN p->>'person_id' = 'owner' THEN $patch ELSE p END) FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family';"
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    if ($r.Code -ne 0) { throw "Owner-Sprache setzen fehlgeschlagen: $($r.Output -join ' ')" }
}

# ===== Test-Eingaenge (Harness-Webhooks) =====
# Ein Client-Timeout ist hier der Normalfall: der Eingang antwortet erst, wenn das Gate nach dem Tipp auf die Karte endet
# (die Aufrufer warten selbst auf Karte bzw. Execution). Alles andere (HTTP-Fehler, Port zu, falsches Secret) ist ein Ausfall
# des Eingangs und wirft, sonst erscheint er als "Karte nicht abgefangen" statt mit seiner Ursache. Selbsttest: case_abort_test.ps1.
function Test-RestTimeout($ErrorRecord) {
    for ($e = $ErrorRecord.Exception; $e; $e = $e.InnerException) {
        if ($e -is [System.Net.WebException] -and $e.Status -eq [System.Net.WebExceptionStatus]::Timeout) { return $true }
        if ($e -is [System.TimeoutException] -or $e -is [System.Threading.Tasks.TaskCanceledException]) { return $true }
    }
    return $false
}
function Send-HarnessRequest {
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][hashtable]$Headers, [Parameter(Mandatory)][hashtable]$Body, [int]$TimeoutSec = 4)
    Enter-TestSubstrateLock
    $json = ($Body | ConvertTo-Json -Compress -Depth 10)
    try {
        Invoke-RestMethod -Uri $Uri -Method Post -Headers $Headers -TimeoutSec $TimeoutSec -ContentType 'application/json; charset=utf-8' `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($json)) | Out-Null
    } catch {
        if (Test-RestTimeout $_) { return }
        $reason = Get-CaseAbortReason $_
        throw (New-Object System.Exception ("Test-Eingang ${Uri}: $reason"), $_.Exception)
    }
}

# ===== Agent-runData lesen (n8n_test, multiturn_test, e2e_test, orch_test, mock_route_test) =====
# Alle Tool-Calls (Read + Write) eines Agent-Nodes als @{ tool; input; inputObj }.
# Quelle 1: die Werkzeug-Knoten im runData (Ein- oder Ausgang ai_tool, je Aufruf ein Lauf mit startTime), zeitlich sortiert.
# Der Aktions-Log des Agent-Knotens nennt bei mehreren Aufrufen nacheinander nur den letzten (Selbsttest tool_call_order_test.ps1)
# und bleibt Rueckfall fuer runData ohne Werkzeug-Laeufe. Ein Lauf, der auf eine HITL-Karte gewartet hat, traegt ein leeres
# inputOverride -> Eingabe dann aus dem Aktions-Log desselben Werkzeugs.
function Get-ToolCall([object]$RunData, [string]$AgentNodeName) {
    $out = @()
    if ($null -eq $AgentNodeName -or -not $RunData.PSObject.Properties.Name.Contains($AgentNodeName)) { return $out }
    $logged = @{}
    foreach ($run in $RunData.$AgentNodeName) {
        $actions = $null; try { $actions = $run.metadata.subNodeExecutionData.actions } catch { }
        foreach ($a in @($actions)) {
            $nn = $null; try { $nn = $a.action.nodeName } catch { }; if (-not $nn) { try { $nn = $a.nodeName } catch { } }
            if ($nn -and -not $logged.ContainsKey($nn)) { $logged[$nn] = $a.action.input }
        }
    }
    $runs = @()
    foreach ($p in $RunData.PSObject.Properties) {
        foreach ($r in @($p.Value)) {
            $in = $null; try { $in = $r.inputOverride.ai_tool[0][0].json } catch { }
            $isTool = $null -ne $in
            if (-not $isTool) { try { $isTool = $null -ne $r.data.ai_tool } catch { } }
            if (-not $isTool) { continue }
            if ($null -eq $in -and $logged.ContainsKey($p.Name)) { $in = $logged[$p.Name] }
            $runs += [pscustomobject]@{ start = [double]$r.startTime; tool = $p.Name; inputObj = $in }
        }
    }
    if ($runs.Count -gt 0) {
        foreach ($r in ($runs | Sort-Object start)) {
            $out += @{ tool = $r.tool; input = ($r.inputObj | ConvertTo-Json -Depth 4 -Compress); inputObj = $r.inputObj }
        }
        return $out
    }
    foreach ($run in $RunData.$AgentNodeName) {
        $actions = $null; try { $actions = $run.metadata.subNodeExecutionData.actions } catch { }
        if (-not $actions) { continue }
        foreach ($a in $actions) {
            $nn = $null; try { $nn = $a.action.nodeName } catch { }; if (-not $nn) { try { $nn = $a.nodeName } catch { } }
            $inp = ''; try { $inp = ($a.action.input | ConvertTo-Json -Depth 4 -Compress) } catch { }
            if ($nn) { $out += @{ tool = $nn; input = $inp; inputObj = $a.action.input } }
        }
    }
    return $out
}
# Write-Tools: $script:WriteTools des Treibers (Manifest), sonst die Namenskonvention tool_*.
function Test-IsWriteTool([string]$Name) {
    if ($script:WriteTools -and $script:WriteTools.Count -gt 0) { return ($script:WriteTools -contains $Name) }
    return ($Name -like 'tool_*')
}
# Rueckgaben der Lese-Aufrufe (Werkzeuge, die nicht Schreib-Werkzeug sind) aus dem runData des Agenten, aeltester zuerst, fuer den Bewerter:
# "<tool>: <Rueckgabe>" je Zeile. Je Aufruf auf $PerCall Zeichen gekuerzt, insgesamt auf $Total (Rest als "... (N weitere Aufrufe gekuerzt)"),
# damit das Bewerter-Buendel begrenzt bleibt. Die Grenzen fassen das ganze Berater-Gesamtbild (finance.fn_advisor_snapshot, mit den
# Routing-Fixtures rund 15 000 Zeichen): Was abgeschnitten ist, wertet der Bewerter als erfunden (Test judge_prompt_test.ps1).
# -Write: stattdessen die Schreib-Werkzeuge (e2e_test: nach einer zugestimmten Karte steht dort das Ergebnis des Writes, z. B. der
# Ausgang des Monats-Checks).
function Get-ReadToolOutput([object]$RunData, [int]$PerCall = 40000, [int]$Total = 60000, [switch]$Write) {
    $runs = @()
    foreach ($p in $RunData.PSObject.Properties) {
        if ((Test-IsWriteTool $p.Name) -ne [bool]$Write) { continue }
        foreach ($r in @($p.Value)) {
            # Ein Element je Ergebnis-Zeile (postgres_select): alle, sonst fehlt dem Bewerter die entscheidende.
            $j = @(); try { $j = @($r.data.ai_tool[0] | ForEach-Object { $_.json } | Where-Object { $null -ne $_ }) } catch { }
            if ($j.Count -eq 0) { continue }
            $txt = if ($j.Count -eq 1) { ConvertTo-Json -InputObject $j[0] -Depth 6 -Compress } else { ConvertTo-Json -InputObject $j -Depth 7 -Compress }
            if ($txt.Length -gt $PerCall) { $txt = $txt.Substring(0, $PerCall) + ' ...' }
            $runs += [pscustomobject]@{ start = [double]$r.startTime; line = "$($p.Name): $txt" }
        }
    }
    $lines = @(); $used = 0; $cut = 0
    foreach ($r in ($runs | Sort-Object start)) {
        if ($used + $r.line.Length -gt $Total -and $lines.Count -gt 0) { $cut++; continue }
        $lines += $r.line; $used += $r.line.Length
    }
    if ($cut -gt 0) { $lines += "... ($cut weitere Aufrufe gekuerzt)" }
    return ($lines -join "`n")
}
function Get-CalledTool([object]$RunData, [string]$AgentNodeName) {
    foreach ($c in (Get-ToolCall $RunData $AgentNodeName)) { if (Test-IsWriteTool $c.tool) { return $c.tool } }
    return $null
}
function Format-AgentRunData([object]$RunData, [string]$AgentNodeName) {
    if ($null -eq $AgentNodeName -or -not $RunData.PSObject.Properties.Name.Contains($AgentNodeName)) { return "(kein runData fuer Agent-Node '$AgentNodeName')" }
    $lines = @()
    foreach ($c in (Get-ToolCall $RunData $AgentNodeName)) { $lines += "tool-call: $($c.tool)  input=$($c.input)" }
    foreach ($run in $RunData.$AgentNodeName) { $txt = $null; try { $txt = $run.data.main[0][0].json.output } catch { }; if ($txt) { $lines += "output: $txt" } }
    if ($lines.Count -eq 0) { return '(keine Tool-Calls/Output im runData)' }
    return ($lines -join "`n             ")
}
# Ein Workflow kann mehrere AI-Agent-Knoten haben, von denen je Fall nur einer laeuft (Guide: 'Guide Agent' fuer Absender mit Haushalts-
# sicht, 'Guide Agent (personal)' fuer Kinder). Der Knoten, der lief, traegt Antwort und Werkzeug-Aufrufe; sonst der erste Kandidat.
function Resolve-AgentNodeName([object]$RunData, [string[]]$Candidates) {
    foreach ($c in @($Candidates)) { if ($RunData -and $RunData.PSObject.Properties.Name -contains $c) { return $c } }
    return @($Candidates)[0]
}
function Get-AgentOutput([object]$RunData, [string]$AgentNodeName) {   # zuerst die gesendete Fassung (agent_routing.ps1); leer gueltig: die Karte ist die Antwort
    if ($RunData.PSObject.Properties.Name -contains 'Agent reply') { return [string]$RunData.'Agent reply'[0].data.main[0][0].json.output }
    $txt = ''; if ($null -eq $AgentNodeName -or -not $RunData.PSObject.Properties.Name.Contains($AgentNodeName)) { return $txt }
    foreach ($run in $RunData.$AgentNodeName) { try { if ($run.data.main[0][0].json.output) { $txt = $run.data.main[0][0].json.output } } catch { } }
    return $txt
}
function Compare-ArgValue($Actual, $Expected) {
    if ($null -eq $Actual) { return $false }
    $aStr = ("$Actual").Trim(); $eStr = ("$Expected").Trim(); if ($aStr -eq '') { return $false }
    $aNum = 0.0; $eNum = 0.0; $inv = [Globalization.CultureInfo]::InvariantCulture; $any = [Globalization.NumberStyles]::Any
    $aIsNum = [double]::TryParse($aStr, $any, $inv, [ref]$aNum); $eIsNum = [double]::TryParse($eStr, $any, $inv, [ref]$eNum)
    if ($aIsNum -and $eIsNum) { return ([math]::Abs($aNum - $eNum) -lt 0.0001) }
    if ($aIsNum -ne $eIsNum)  { return $false }
    if ($aStr -ieq $eStr) { return $true }
    $al = $aStr.ToLowerInvariant(); $el = $eStr.ToLowerInvariant(); return ($al.Contains($el) -or $el.Contains($al))
}
function Test-ToolArg([object]$InputObj, [object]$Expected) {
    if ($null -eq $InputObj) { return @('kein Tool-Input im runData erfassbar') }
    if ($InputObj -is [string]) { try { $InputObj = $InputObj | ConvertFrom-Json } catch { return @("Tool-Input nicht parsebar: $InputObj") } }
    $errs = @()
    foreach ($p in $Expected.PSObject.Properties) {
        $act = $null; try { $act = $InputObj.$($p.Name) } catch { }
        if (-not (Compare-ArgValue $act $p.Value)) {
            $shown = if ($null -eq $act) { '(fehlt)' } else { "$act" }
            $errs += "$($p.Name): erwartet '$($p.Value)', erhalten '$shown'"
        }
    }
    return $errs
}

# Erwarteter fester Text aus dem Textkatalog (packages/<pkg>/locales/<lang>.json), damit ein Test nie eine Kopie des Wortlauts traegt.
function Get-LocaleText([string]$Pkg, [string]$Lang, [string]$Key) {
    $root = git -C $PSScriptRoot rev-parse --show-toplevel
    $f = Join-Path $root "packages\$Pkg\locales\$Lang.json"
    $v = ([System.IO.File]::ReadAllText($f, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json).$Key
    if (-not $v) { throw "Locale-Text fehlt: $Pkg/$Lang $Key" }
    [string]$v
}
