#Requires -Version 7.6
# enable_mock_llm.ps1 — die KI-Attrappe im laufenden Test-Verbund scharf schalten
# (Aufruf: .\scripts\dev\enable_mock_llm.ps1 [-Down]). Operiert auf einem bereits
# hochgefahrenen Verbund (scripts/dev/bootstrap_test_stack.ps1) — kein Provisioning-Eingriff, kleiner Blast-Radius.
#
# Die Installation setzt das Modell-Ziel fest auf die Attrappe (Test-Weiche LIFEAGENTS_LLM_UPSTREAM, scripts/lib/test_stack.ps1
# TestStackMockSwitches); hier wird nichts umgebogen. Was es tut (idempotent):
#   1) Die Attrappe <p>-mock-llm (tests/mock_llm/server.js) neu starten (tests/mock_pod/start_mocks.sh llm, Bezugstag MOCK_LLM_TODAY).
#   2) Das Modell-Ziel des Dienstes kern pruefen (Assert statt Hoffnung: ein falsches kostete im Gratis-Tier Credits).
#   3) Einen `mock_llm`-Block ins State-File schreiben (Port/URL/Log-Pfad auf dem Rechner/Container/today).
#
# -Down: Attrappe und State-Block entfernen. Das
#   Modell-Ziel bleibt; Claude-Aufrufe scheitern dann (erfundener Schluessel, keine Kosten).
# Geaenderte Szenarien brauchen keinen Neustart: tests/mock_llm ist eingehaengt, der Stub liest scenarios.json und scenarios_<teil>.json je Anfrage frisch.
#
# Vorbedingung: laufender Verbund (.local/n8ntest_state.<container>.json).
# Exit-Code: 0 = ok; jeder Fehler wirft ($ErrorActionPreference = 'Stop') und bricht das Skript ab (Exit ungleich 0).
param(
    [switch]$Down
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\test_n8n_state.ps1"
$Container, $Target = Get-TestMockContext

$MockLog    = '/tmp/mock_llm.jsonl'
# Bezugstag der Datums-Platzhalter ({{date:..}}) fuer Mock und Harness: der UTC-Tag des Starts; er gilt, bis der Mock neu startet.
# Der Harness liest ihn aus mock_llm.today im State (scripts/lib/date_placeholder.ps1).
$MockToday  = [datetime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)

# --- Attrappe + Pruefung + Block (das Ziel steht seit der Installation) -----------------------------------------------
$MockUrl = $script:TestStackMockSwitches.LIFEAGENTS_LLM_UPSTREAM
$mockC   = "$($Target.Project)-mock-llm"
if ($Down) {
    [void](Invoke-Native docker @('rm', '-fv', $mockC))
    Set-TestN8nStateBlock -Name 'mock_llm' -Block $null
    Write-Host "Mock-LLM-Attrappe $mockC entfernt. Das Modell-Ziel zeigt laut Installation weiter auf ${MockUrl}: Claude-Aufrufe scheitern jetzt (erfundener Schluessel) und erreichen keine echte API."
    return
}
Write-Host "Starte Mock-LLM-Attrappe $mockC (Bezugstag $MockToday) ..."
Start-TestStackMocks -Names (Get-TestStackNames $Target.Project) -RepoRoot $RepoRoot -LogDir (Get-TestStackLogDir $Target.Project) -Which llm -Env @{ MOCK_LLM_TODAY = $MockToday }
$to = Get-TestKernModelUrl $Container
if ($to -cne $MockUrl) { throw "Der Dienst kern zeigt mit Modell-Aufrufen auf '$to' statt $MockUrl (leer = echte API) - die Installation hat die Test-Weiche nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
$hostLog = Resolve-TestMockLogPath -Target $Target -LogFile $MockLog
Set-TestN8nStateBlock -Name 'mock_llm' -Block ([ordered]@{ port = ([uri]$MockUrl).Port; url = $MockUrl; log = $hostLog; container = $mockC; today = $MockToday })
Write-Host "Mock-LLM aktiv (Verbund): $mockC an 127.0.0.1:$(([uri]$MockUrl).Port), Modell-Ziel -> $MockUrl, Log $hostLog"
