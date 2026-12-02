#Requires -Version 7.6
# enable_mock_llm.ps1 — die KI-Attrappe im laufenden Test-Verbund scharf schalten
# (Aufruf: .\scripts\dev\enable_mock_llm.ps1 [-Down] [-UpdateScenarios]). Operiert auf einem bereits
# hochgefahrenen Verbund (scripts/dev/bootstrap_test_stack.ps1) — kein Provisioning-Eingriff, kleiner Blast-Radius.
#
# Die Installation setzt das Gateway-Ziel fest auf die Attrappe (Test-Weiche LIFEAGENTS_LLM_UPSTREAM, scripts/lib/test_stack.ps1
# TestStackMockSwitches); hier wird nichts umgebogen. Was es tut (idempotent):
#   1) Die Attrappe <p>-mock-llm (tests/mock_llm/server.js) neu starten (tests/mock_pod/start_mocks.sh llm, Bezugstag MOCK_LLM_TODAY).
#   2) Das Gateway-Ziel pruefen (/__health.upstream = Attrappe; Assert statt Hoffnung: ein falsches Ziel kostete im Gratis-Tier Credits).
#   3) Optional den `host` der Credential 'Google Gemini(PaLM) Api account' (googlePalmApi) auf die Attrappe
#      biegen — nur die Sprach-Transkription nutzt sie. Der Stub transkribiert nur die markierten Test-Dateien
#      (Marker-Liste GEMINI_FILES in tests/mock_llm/server.js) und beantwortet alles andere mit 404 -> eine
#      versehentliche Transkription im Test landet im Fehlerweg (voice_unavailable) statt bei Google.
#      Fehlt TEST_GOOGLE_API_KEY, existiert die Credential nicht -> uebersprungen (der Fehlerweg greift ohnehin).
#   4) Einen `mock_llm`-Block ins State-File schreiben (Port/URL/Log-Pfad auf dem Rechner/Container/cred_id/today).
#
# -Down: Attrappe entfernen, Gemini-host zurueck auf https://generativelanguage.googleapis.com, State-Block entfernen. Das
#   Gateway-Ziel bleibt; Claude-Aufrufe scheitern dann (erfundener Schluessel, keine Kosten).
# -UpdateScenarios: tests/mock_llm ist eingehaengt, der Stub liest scenarios.json und scenarios_<teil>.json pro Request frisch -> nichts zu tun.
#
# Vorbedingung: laufender Verbund (.local/n8ntest_state.<container>.json). TEST_GOOGLE_API_KEY ist optional (nur fuer 3).
# Exit-Code: 0 = ok; jeder Fehler wirft ($ErrorActionPreference = 'Stop') und bricht das Skript ab (Exit ungleich 0).
param(
    [switch]$Down,
    [switch]$UpdateScenarios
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

$MockLog    = '/tmp/mock_llm.jsonl'
$RealHost   = 'https://generativelanguage.googleapis.com'
$StateFile  = Get-TestN8nStateFile
# Bezugstag der Datums-Platzhalter ({{date:..}}) fuer Mock und Harness: der UTC-Tag des Starts; er gilt, bis der Mock neu startet
# (-UpdateScenarios startet nicht neu). Harness liest ihn aus mock_llm.today im State (scripts/lib/date_placeholder.ps1).
$MockToday  = [datetime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
$Headers    = @{ 'X-N8N-API-KEY' = $ApiKey }
$Target     = Get-TestN8nTarget -Container $Container

# --- googlePalmApi-Credential-ID (Laufzeit-id; inject_credentials remappt die getrackte id) finden ----
function Get-GeminiCredId {
    $resp = Invoke-RestMethod -Uri "$N8nUrl/api/v1/credentials?limit=250" -Headers $Headers -Method Get
    $c = $resp.data | Where-Object { $_.type -eq 'googlePalmApi' -and $_.name -eq 'Google Gemini(PaLM) Api account' } | Select-Object -First 1
    if (-not $c) { $c = $resp.data | Where-Object { $_.type -eq 'googlePalmApi' } | Select-Object -First 1 }
    return $c.id
}

# Set-GeminiHost — host (+ apiKey + allowedDomains, vollstaendige data fuer robustes Replace) patchen.
function Set-GeminiHost {
    param([Parameter(Mandatory)][string]$CredId, [Parameter(Mandatory)][string]$HostUrl, [Parameter(Mandatory)][string]$ApiKeyVal)
    $body = @{ name = 'Google Gemini(PaLM) Api account'; type = 'googlePalmApi'; data = @{ host = $HostUrl; apiKey = $ApiKeyVal; allowedDomains = '' } } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri "$N8nUrl/api/v1/credentials/$CredId" -Headers $Headers -Method Patch `
        -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

# --- .env: TEST_GOOGLE_API_KEY optional (Credential-data verlangt apiKey beim PATCH; der Revert stellt ihn wieder her) ----
$GoogleKey = Get-TestEnvValue 'TEST_GOOGLE_API_KEY'   # optional: nur die Transkriptions-Credential (3)

function Read-State { [System.IO.File]::ReadAllText($StateFile, $Utf8NoBom) | ConvertFrom-Json }

# Gemini-Credential optional (nur Transkription): nur wenn Key da und Credential vorhanden.
$credId = $null
if ($GoogleKey) { $credId = Get-GeminiCredId }

# --- Attrappe + Pruefung + Block (das Ziel steht seit der Installation) -----------------------------------------------
$MockUrl = $script:TestStackMockSwitches.LIFEAGENTS_LLM_UPSTREAM
$mockC   = "$($Target.Project)-mock-llm"
if ($UpdateScenarios) { Write-Host "Die Szenarien sind in $mockC eingehaengt; der Stub liest scenarios.json und scenarios_<teil>.json pro Request frisch."; return }
if ($Down) {
    [void](Invoke-Native docker @('rm', '-fv', $mockC))
    # Die Transkription geht danach wieder an Google (mit TEST_GOOGLE_API_KEY, den die Installation schon hat).
    $stateBefore = if (Test-Path $StateFile) { Read-State } else { $null }
    if ($credId) { Set-GeminiHost -CredId $credId -HostUrl $RealHost -ApiKeyVal $GoogleKey; Write-Host "Gemini-host -> $RealHost (Transkription geht wieder an Google)." }
    elseif ($stateBefore -and $stateBefore.mock_llm -and $stateBefore.mock_llm.cred_id) {
        Write-Host "[WARN] Gemini-Credential ($($stateBefore.mock_llm.cred_id)) zeigt weiter auf die Attrappe (TEST_GOOGLE_API_KEY fehlt zum Zuruecksetzen). Manuell auf $RealHost setzen." -ForegroundColor Yellow
    }
    if ($stateBefore) { Set-TestN8nStateBlock -Name 'mock_llm' -Block $null }
    Write-Host "Mock-LLM-Attrappe $mockC entfernt. Das Gateway zeigt laut Installation weiter auf ${MockUrl}: Claude-Aufrufe scheitern jetzt (erfundener Schluessel) und erreichen keine echte API."
    return
}
Write-Host "Starte Mock-LLM-Attrappe $mockC (Bezugstag $MockToday) ..."
Start-TestStackMocks -Names (Get-TestStackNames $Target.Project) -RepoRoot $RepoRoot -LogDir (Get-TestStackLogDir $Target.Project) -Which llm -Env @{ MOCK_LLM_TODAY = $MockToday }
$h = Get-LlmGatewayHealth -Container $Container
if (-not $h -or [string]$h.upstream -ne $MockUrl) {
    throw "LLM-Gateway im Verbund meldet Upstream '$(if ($h) { $h.upstream } else { '(keine Antwort)' })' statt $MockUrl - die Installation hat die Test-Weiche nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
}
if ($credId) { Set-GeminiHost -CredId $credId -HostUrl $MockUrl -ApiKeyVal $GoogleKey; Write-Host "Gemini-host -> $MockUrl (Transkriptions-Credential $credId)." }
$hostLog = Resolve-TestMockLogPath -Target $Target -LogFile $MockLog
Set-TestN8nStateBlock -Name 'mock_llm' -Block ([ordered]@{ port = ([uri]$MockUrl).Port; url = $MockUrl; log = $hostLog; container = $mockC
    cred_id = $credId; gateway_upstream = $MockUrl; today = $MockToday })
Write-Host "Mock-LLM aktiv (Verbund): $mockC an 127.0.0.1:$(([uri]$MockUrl).Port), Gateway -> $MockUrl, Log $hostLog"
