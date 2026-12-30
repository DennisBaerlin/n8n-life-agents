#Requires -Version 7.6
# enable_mock_llm.ps1 — die KI-Attrappe im laufenden Test-Verbund scharf schalten
# (Aufruf: .\scripts\dev\enable_mock_llm.ps1 [-Down]). Operiert auf einem bereits
# hochgefahrenen Verbund (scripts/dev/bootstrap_test_stack.ps1) — kein Provisioning-Eingriff, kleiner Blast-Radius.
#
# Die Installation setzt das Modell-Ziel fest auf die Attrappe (Test-Weiche LIFEAGENTS_LLM_UPSTREAM, scripts/lib/test_stack.ps1
# TestStackMockSwitches); hier wird nichts umgebogen. Was es tut (idempotent):
#   1) Die Attrappe <p>-mock-llm (tests/mock_llm/server.js) neu starten (tests/mock_pod/start_mocks.sh llm, Bezugstag MOCK_LLM_TODAY).
#   2) Das Ziel pruefen (Assert statt Hoffnung: ein falsches kostete im Gratis-Tier Credits): das des Dienstes kern, oder solange der Verbund
#      n8n braucht (Test-TestStackNeedsN8n), das des Gateways (/__health.upstream).
#   3) Nur mit n8n, optional: den `host` der Credential 'Google Gemini(PaLM) Api account' (googlePalmApi) auf die Attrappe
#      biegen — nur die Sprach-Transkription nutzt sie. Der Stub transkribiert nur die markierten Test-Dateien
#      (Marker-Liste GEMINI_FILES in tests/mock_llm/server.js) und beantwortet alles andere mit 404 -> eine
#      versehentliche Transkription im Test landet im Fehlerweg (voice_unavailable) statt bei Google.
#      Fehlt TEST_GOOGLE_API_KEY, existiert die Credential nicht -> uebersprungen (der Fehlerweg greift ohnehin).
#   4) Einen `mock_llm`-Block ins State-File schreiben (Port/URL/Log-Pfad auf dem Rechner/Container/cred_id/today).
#
# -Down: Attrappe entfernen, Gemini-host zurueck auf https://generativelanguage.googleapis.com, State-Block entfernen. Das
#   Modell-Ziel bleibt; Claude-Aufrufe scheitern dann (erfundener Schluessel, keine Kosten).
# Geaenderte Szenarien brauchen keinen Neustart: tests/mock_llm ist eingehaengt, der Stub liest scenarios.json und scenarios_<teil>.json je Anfrage frisch.
#
# Vorbedingung: laufender Verbund (.local/n8ntest_state.<container>.json). TEST_GOOGLE_API_KEY ist optional (nur fuer 3).
# Exit-Code: 0 = ok; jeder Fehler wirft ($ErrorActionPreference = 'Stop') und bricht das Skript ab (Exit ungleich 0).
param(
    [switch]$Down
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\test_n8n_state.ps1"
$Container, $N8nUrl, $NeedsN8n, $Headers, $Target = Get-TestMockContext $RepoRoot

$MockLog    = '/tmp/mock_llm.jsonl'
$RealHost   = 'https://generativelanguage.googleapis.com'
$StateFile  = Get-TestN8nStateFile
# Bezugstag der Datums-Platzhalter ({{date:..}}) fuer Mock und Harness: der UTC-Tag des Starts; er gilt, bis der Mock neu startet.
# Der Harness liest ihn aus mock_llm.today im State (scripts/lib/date_placeholder.ps1).
$MockToday  = [datetime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)

# Set-GeminiHost — host (+ apiKey + allowedDomains, vollstaendige data fuer robustes Replace) patchen.
function Set-GeminiHost {
    param([Parameter(Mandatory)][string]$CredId, [Parameter(Mandatory)][string]$HostUrl, [Parameter(Mandatory)][string]$ApiKeyVal)
    $body = @{ name = 'Google Gemini(PaLM) Api account'; type = 'googlePalmApi'; data = @{ host = $HostUrl; apiKey = $ApiKeyVal; allowedDomains = '' } } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri "$N8nUrl/api/v1/credentials/$CredId" -Headers $Headers -Method Patch `
        -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

# --- .env: TEST_GOOGLE_API_KEY optional (Credential-data verlangt apiKey beim PATCH; der Revert stellt ihn wieder her) ----
$GoogleKey = Get-TestEnvValue 'TEST_GOOGLE_API_KEY'   # optional: nur die Transkriptions-Credential (3)

function Read-State { [System.IO.File]::ReadAllText($StateFile) | ConvertFrom-Json }

# Gemini-Credential optional (nur Transkription): nur wenn Key da und Credential vorhanden.
$credId = $null
if ($NeedsN8n -and $GoogleKey) { $credId = Get-TestN8nCredId $N8nUrl $Headers 'googlePalmApi' 'Google Gemini(PaLM) Api account' -AnyName }

# --- Attrappe + Pruefung + Block (das Ziel steht seit der Installation) -----------------------------------------------
$MockUrl = $script:TestStackMockSwitches.LIFEAGENTS_LLM_UPSTREAM
$mockC   = "$($Target.Project)-mock-llm"
if ($Down) {
    [void](Invoke-Native docker @('rm', '-fv', $mockC))
    # Die Transkription geht danach wieder an Google (mit TEST_GOOGLE_API_KEY, den die Installation schon hat).
    $stateBefore = if (Test-Path $StateFile) { Read-State } else { $null }
    if ($credId) { Set-GeminiHost -CredId $credId -HostUrl $RealHost -ApiKeyVal $GoogleKey; Write-Host "Gemini-host -> $RealHost (Transkription geht wieder an Google)." }
    elseif ($stateBefore -and $stateBefore.mock_llm -and $stateBefore.mock_llm.cred_id) {
        Write-Host "[WARN] Gemini-Credential ($($stateBefore.mock_llm.cred_id)) zeigt weiter auf die Attrappe (TEST_GOOGLE_API_KEY fehlt zum Zuruecksetzen). Manuell auf $RealHost setzen." -ForegroundColor Yellow
    }
    if ($stateBefore) { Set-TestN8nStateBlock -Name 'mock_llm' -Block $null }
    Write-Host "Mock-LLM-Attrappe $mockC entfernt. Das Modell-Ziel zeigt laut Installation weiter auf ${MockUrl}: Claude-Aufrufe scheitern jetzt (erfundener Schluessel) und erreichen keine echte API."
    return
}
Write-Host "Starte Mock-LLM-Attrappe $mockC (Bezugstag $MockToday) ..."
Start-TestStackMocks -Names (Get-TestStackNames $Target.Project) -RepoRoot $RepoRoot -LogDir (Get-TestStackLogDir $Target.Project) -Which llm -Env @{ MOCK_LLM_TODAY = $MockToday }
if (-not $NeedsN8n) {
    $to = Get-TestKernModelUrl $Container
    if ($to -cne $MockUrl) { throw "Der Dienst kern zeigt mit Modell-Aufrufen auf '$to' statt $MockUrl (leer = echte API) - die Installation hat die Test-Weiche nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
} elseif (-not ($h = Get-LlmGatewayHealth -Container $Container) -or [string]$h.upstream -ne $MockUrl) {
    throw "LLM-Gateway im Verbund meldet Upstream '$(if ($h) { $h.upstream } else { '(keine Antwort)' })' statt $MockUrl - die Installation hat die Test-Weiche nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset"
}
if ($credId) { Set-GeminiHost -CredId $credId -HostUrl $MockUrl -ApiKeyVal $GoogleKey; Write-Host "Gemini-host -> $MockUrl (Transkriptions-Credential $credId)." }
$hostLog = Resolve-TestMockLogPath -Target $Target -LogFile $MockLog
Set-TestN8nStateBlock -Name 'mock_llm' -Block ([ordered]@{ port = ([uri]$MockUrl).Port; url = $MockUrl; log = $hostLog; container = $mockC
    cred_id = $credId; today = $MockToday })
Write-Host "Mock-LLM aktiv (Verbund): $mockC an 127.0.0.1:$(([uri]$MockUrl).Port), Modell-Ziel -> $MockUrl, Log $hostLog"
