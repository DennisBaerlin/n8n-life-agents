#Requires -Version 5.1
# enable_mock_telegram.ps1 — die Telegram-Attrappe im laufenden Test-Verbund scharf schalten
# (Aufruf: .\scripts\dev\enable_mock_telegram.ps1 [-Down]). Operiert auf einem bereits hochgefahrenen
# Verbund (scripts/dev/bootstrap_test_stack.ps1) — bewusst getrennt, damit Install-Pfad und Bootstrap-Treiber unberuehrt bleiben.
#
# Die Installation setzt Bot-Token (erfunden) und Ziel fuer n8n und Gateway fest auf die Attrappe (Test-Weiche
# LIFEAGENTS_TELEGRAM_API, scripts/lib/test_stack.ps1); hier wird nichts umgebogen. Was es tut (idempotent):
#   1) Die Test-Dokumente (tests/mock_telegram/docs; CSV-Dateien mit {{date:..}} aufgeloest, Bezugstag core.fn_today()) in einen
#      Ordner im Log-Ordner des Verbunds legen und die Attrappe <p>-tgmock damit neu starten (tests/mock_pod/start_mocks.sh tg,
#      MOCK_TG_DOCS).
#   2) Das Ziel des Telegram-Relays im LLM-Gateway pruefen (/__health.telegram.upstream).
#   3) Jeden Workflow mit telegramTrigger, dessen Webhook-Route 404 liefert (setWebhook scheiterte beim Deploy), per API
#      unpublish/publish gegen die Attrappe neu anmelden; Bot-Name per core.fn_set_bot_username('mock_test_bot') setzen.
#   4) Einen `mock_telegram`-Block ins State-File schreiben (Port/URL/Log-Pfad auf dem Rechner/Container) fuer die Tier-Skripte.
#
# -Down: Attrappe und State-Block entfernen; die Ziele bleiben (Aufrufe scheitern dann).
#
# Vorbedingung: laufender Verbund (.local/n8ntest_state.<container>.json) mit der Credential 'Telegram account'
# (der Telegram-Node braucht eine gebundene Credential, die Attrappe selbst ignoriert das Token).
# Exit-Code: 0 = ok; jeder Fehler wirft ($ErrorActionPreference = 'Stop') und bricht das Skript ab (Exit ungleich 0).
param(
    [switch]$Down
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\test_n8n_state.ps1"
Enter-TestSubstrateLock   # kein zweiter Lauf auf diesem Substrat (scripts/lib/container_lock.ps1)
$conn = Get-TestN8nConnection
$Container = $conn.Container
$N8nUrl    = $conn.Url
$ApiKey    = $conn.ApiKey
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    throw "Kein N8N_API_KEY im State — die Credential-Umbiegung braucht die REST-API. Verbund neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
}

$MockLog    = '/tmp/mock_telegram.jsonl'
$StateFile  = Get-TestN8nStateFile
$Headers    = @{ 'X-N8N-API-KEY' = $ApiKey }
$Target     = Get-TestN8nTarget -Container $Container

# --- Telegram-Credential-ID (Laufzeit-id; inject_credentials remappt die getrackte id) finden -------
function Get-TelegramCredId {
    $resp = Invoke-RestMethod -Uri "$N8nUrl/api/v1/credentials?limit=250" -Headers $Headers -Method Get
    $c = $resp.data | Where-Object { $_.type -eq 'telegramApi' -and $_.name -eq 'Telegram account' } | Select-Object -First 1
    if (-not $c) { $c = $resp.data | Where-Object { $_.type -eq 'telegramApi' } | Select-Object -First 1 }
    return $c.id
}

$credId = Get-TelegramCredId
if (-not $credId) { throw "Keine telegramApi-Credential gefunden — Verbund neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }

# --- Teardown ---------------------------------------------------------------------------------------
if ($Down) {
    [void](Invoke-Native docker @('rm', '-fv', "$($Target.Project)-tgmock"))
    Set-TestN8nStateBlock -Name 'mock_telegram' -Block $null
    Write-Host "Mock-Telegram-Attrappe $($Target.Project)-tgmock entfernt; die Ziele bleiben laut Installation auf der Attrappe (Aufrufe scheitern jetzt)."
    return
}

# Echte Test-Dokumente (tests/mock_telegram/docs, make_doc_fixtures.ps1): der Mock liefert sie fuer die passenden file_ids aus
# (Echt-LLM-Tier liest so ein lesbares Dokument statt des 1x1-PNG). CSV-Test-Dateien mit Datums-Platzhaltern {{date:...}}
# (Zeilen relativ zu heute, z. B. eine Zahlung vom Importtag) loest Write-ResolvedDocs auf (scripts/lib/date_placeholder.ps1),
# Bezugstag = Kalendertag der Datenbank (core.fn_today), mit dem Prepare, setup_sql und verify_sql rechnen (der UTC-Tag wiche
# nachts ab). Der Mock selbst bleibt ohne Abhaengigkeit (jede Kopie von server.js laeuft allein; Waechter: date_placeholder_test).
$DocsHost = Join-Path $RepoRoot 'tests\mock_telegram\docs'
# Write-ResolvedDocs <ordner> -- die Platzhalter-CSVs aufgeloest nach <ordner> schreiben; Rueckgabe = ihre Dateinamen.
function Write-ResolvedDocs([string]$OutDir) {
    . (Join-Path $RepoRoot 'scripts\lib\date_placeholder.ps1')
    $phDocs = @(Get-ChildItem -LiteralPath $DocsHost -Filter '*.csv' | Where-Object {
        [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom).Contains('{{date:') })
    if (-not $phDocs.Count) { return @() }
    $dbToday = ((Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', 'SELECT core.fn_today();')).Output -join '').Trim()
    if ($dbToday -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "core.fn_today() im Substrat nicht lesbar: '$dbToday'" }
    $day = [datetime]::ParseExact($dbToday, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    foreach ($doc in $phDocs) {
        $txt = Resolve-DatePlaceholder -Text ([System.IO.File]::ReadAllText($doc.FullName, $Utf8NoBom)) -Today $day
        [System.IO.File]::WriteAllText((Join-Path $OutDir $doc.Name), $txt, $Utf8NoBom)
    }
    Write-Host "Test-Dateien mit Datums-Platzhaltern aufgeloest (Bezugstag $dbToday): $(@($phDocs.Name) -join ', ')"
    return @($phDocs.Name)
}

# --- 1) + 2) Dokumente-Ordner bauen, Attrappe damit neu starten, Ziel pruefen (gesetzt hat es die Installation) ----------
$MockUrl = $script:TestStackMockSwitches.LIFEAGENTS_TELEGRAM_API
$MockPort = ([uri]$MockUrl).Port
$mockC = "$($Target.Project)-tgmock"
$stackLogDir = Get-TestStackLogDir $Target.Project
$docsDir = Join-Path $stackLogDir 'tgdocs'
Remove-Item -LiteralPath $docsDir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $docsDir | Out-Null
if (Test-Path $DocsHost) {
    Copy-Item -Path (Join-Path $DocsHost '*') -Destination $docsDir -Recurse -Force
    [void](Write-ResolvedDocs $docsDir)
}
Write-Host "Starte Mock-Telegram-Attrappe $mockC (Dokumente aus $docsDir) ..."
Start-TestStackMocks -Names (Get-TestStackNames $Target.Project) -RepoRoot $RepoRoot -LogDir $stackLogDir -Which tg -Env @{ MOCK_TG_DOCS = ($docsDir -replace '\\', '/') }
$h = Get-LlmGatewayHealth -Container $Container
if (-not $h -or -not $h.telegram -or [string]$h.telegram.upstream -ne $MockUrl) {
    throw "Gateway-Telegram-Relay im Verbund zeigt nicht auf $MockUrl - die Installation hat die Test-Weiche nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
}
$MockLog = Resolve-TestMockLogPath -Target $Target -LogFile $MockLog

# Ohne echten Bot (CI free-gates.yml, erfundener Token) lehnt Telegram beim Deploy setWebhook ab: n8n meldet den Workflow
# trotzdem aktiv ("partially published"), seine Route fehlt aber. Darum zaehlt die Route, nicht das Feld active: ohne Secret
# antwortet sie 403, nicht angemeldet 404. Jetzt geht setWebhook an die Attrappe -> ab- und anmelden.
function Get-TelegramRouteStatus([string]$WebhookId) {
    try { return [int](Invoke-WebRequest -Uri "$N8nUrl/webhook/$WebhookId/webhook" -Method Post -UseBasicParsing -ContentType 'application/json' -Body '{}' -TimeoutSec 15).StatusCode }
    catch { if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }; return -1 }
}
$allWf = (Get-N8nWorkflowList -Get { param($p) Invoke-RestMethod -Uri "$N8nUrl/api/v1/$p" -Headers $Headers -Method Get }).data
foreach ($wf in @($allWf | Where-Object { $_.nodes.type -contains 'n8n-nodes-base.telegramTrigger' })) {
    $hookId = ($wf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegramTrigger' } | Select-Object -First 1).webhookId
    if ((Get-TelegramRouteStatus $hookId) -ne 404) { continue }
    $api = "$N8nUrl/api/v1/workflows/$($wf.id)"
    try { Invoke-RestMethod -Uri "$api/unpublish" -Headers $Headers -Method Post -ContentType 'application/json' -Body '{}' | Out-Null } catch { Write-Host "  unpublish $($wf.name): $($_.Exception.Message)" }
    # unpublish antwortet, bevor die Abmeldung fertig ist (provisioning/lib/common.sh n8n_delete_workflow) -> kurz wiederholen.
    $st = 404
    for ($i = 0; $i -lt 15 -and $st -eq 404; $i++) {
        try { Invoke-RestMethod -Uri "$api/publish" -Headers $Headers -Method Post -ContentType 'application/json' -Body '{}' | Out-Null } catch { Write-Host "  publish $($wf.name): $($_.Exception.Message)" }
        Start-Sleep -Seconds 2
        $st = Get-TelegramRouteStatus $hookId
    }
    if ($st -eq 404) { throw "Telegram-Route von $($wf.name) blieb nach dem Neu-Anmelden gegen den Mock 404." }
    Write-Host "Telegram-Trigger von $($wf.name) gegen den Mock angemeldet (Route $st)."
}

# --- 4) State-Block schreiben -----------------------------------------------------------------------
$mockBlock = [ordered]@{ port = [int]$MockPort; url = $MockUrl; log = $MockLog; container = $mockC; cred_id = $credId }
Set-TestN8nStateBlock -Name 'mock_telegram' -Block $mockBlock

Write-Host ""
# Der Mock antwortet auf getMe mit diesem Namen; ohne echten Test-Bot bliebe sonst der Platzhalter und Einladungen scheiterten.
[void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT core.fn_set_bot_username('mock_test_bot');"))

Write-Host "============================================================"
Write-Host "  Mock-Telegram aktiv"
Write-Host "  Attrappe:  $mockC  (127.0.0.1:$MockPort im Verbund)"
Write-Host "  Log:       $MockLog  (lesen: Get-MockTelegramRequests)"
Write-Host "  Ziel:      n8n und Gateway-Relay -> $MockUrl (Test-Weiche der Installation)"
Write-Host ""
Write-Host "  HITL-Gate deterministisch pruefen:  .\scripts\dev\hitl_gate_test.ps1"
Write-Host "  deaktivieren:                       .\scripts\dev\enable_mock_telegram.ps1 -Down"
Write-Host "============================================================"
