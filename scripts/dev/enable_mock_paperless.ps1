#Requires -Version 7.6
# enable_mock_paperless.ps1 — die Paperless-Attrappe im laufenden Test-Verbund scharf schalten
# (Aufruf: .\scripts\dev\enable_mock_paperless.ps1 [-Down]). Operiert auf einem bereits hochgefahrenen
# Verbund (scripts/dev/bootstrap_test_stack.ps1) — der Install-Pfad bleibt unberuehrt.
#
# Die Installation setzt Adresse (paperless_url) und Mock-Token als Antworten (scripts/lib/test_stack.ps1 TestStackMockAnswers).
# Was es tut (idempotent): die Attrappe <p>-mock-pl (tests/mock_paperless/server.js) neu starten (tests/mock_pod/start_mocks.sh pl),
# die Adresse pruefen und einen `mock_paperless`-Block mit dem Log-Pfad auf dem Rechner ins State-File schreiben
# (Faelle mit requires=mock_paperless).
#
# -Down: Attrappe und State-Block entfernen; die Adresse bleibt (Aufrufe scheitern dann).
#
# Vorbedingung: laufender Verbund mit installiertem paperless-Paket, mit n8n (Test-TestStackNeedsN8n) samt der Credential 'Paperless-NGX API'.
# Exit-Code: 0 = ok; jeder Fehler wirft ($ErrorActionPreference = 'Stop') und bricht das Skript ab (Exit ungleich 0).
param(
    [switch]$Down
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\test_n8n_state.ps1"
$Container, $N8nUrl, $NeedsN8n, $Headers, $Target = Get-TestMockContext $RepoRoot

$MockLog    = '/tmp/mock_paperless.jsonl'
$CredName   = 'Paperless-NGX API'

# paperless_url lesen (Container-psql, Superuser).
function Get-PaperlessUrl {
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-t', '-A', '-c', "SELECT value FROM core.config WHERE category='general' AND key='paperless_url';")
    if ($r.Code -ne 0) { throw "paperless_url lesen fehlgeschlagen: $($r.Output -join "`n")" }
    return (($r.Output -join '').Trim())
}

$credId = if ($NeedsN8n) { Get-TestN8nCredId $N8nUrl $Headers 'httpHeaderAuth' $CredName }
if ($NeedsN8n -and -not $credId) { throw "Keine Credential '$CredName' gefunden — Verbund neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }

# --- Attrappe + Pruefung + Block (Adresse und Token stehen seit der Installation) -----------------------------------
$MockUrl = $script:TestStackMockAnswers.CONFIG_GENERAL_PAPERLESS_URL
$mockC   = "$($Target.Project)-mock-pl"
if ($Down) {
    [void](Invoke-Native docker @('rm', '-fv', $mockC))
    Set-TestN8nStateBlock -Name 'mock_paperless' -Block $null
    Write-Host "Mock-Paperless-Attrappe $mockC entfernt; paperless_url bleibt laut Installation $MockUrl (Aufrufe scheitern jetzt)."
    return
}
Write-Host "Starte Mock-Paperless-Attrappe $mockC ..."
Start-TestStackMocks -Names (Get-TestStackNames $Target.Project) -RepoRoot $RepoRoot -LogDir (Get-TestStackLogDir $Target.Project) -Which pl
$now = Get-PaperlessUrl
if ($now -ne $MockUrl) { throw "paperless_url im Verbund ist '$now' statt $MockUrl - die Installation hat die Antwort nicht gesetzt. Neu bauen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
$hostLog = Resolve-TestMockLogPath -Target $Target -LogFile $MockLog
Set-TestN8nStateBlock -Name 'mock_paperless' -Block ([ordered]@{ port = ([uri]$MockUrl).Port; url = $MockUrl; log = $hostLog; container = $mockC; cred_id = $credId })
Write-Host "Mock-Paperless aktiv (Verbund): $mockC an $MockUrl, Log $hostLog"
