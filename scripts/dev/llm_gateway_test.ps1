#Requires -Version 7.6
# llm_gateway_test.ps1 -- Gratis-Tier fuer den lokalen LLM-Gateway (provisioning/llm_gateway/server.js).
#
# Prueft die Gateway-Logik deterministisch im laufenden Verbund (bootstrap_test_stack.ps1). Der startet kein Gateway mehr: Die Suite richtet es
# mit dem ausgelieferten Schritt ein und raeumt es danach ab. Geprueft wird in Wegwerf-Containern ("Einheiten") im Netz-Namensraum des anchor;
# die Gateways aus Abbild und Code (/gw/server.js) des eingerichteten, die Stubs im master-Abbild; das Journal einer Einheit ist `docker logs`:
#   n8ntest-gwt-mock  = tests/mock_llm/server.js auf 127.0.0.1:8096 (Upstream-Stub, zeichnet `markers` auf)
#   n8ntest-gwt       = der installierte Gateway-Code auf 127.0.0.1:8095, Upstream = der Stub
#   n8ntest-gwt-dead  = Gateway auf 127.0.0.1:8097, Upstream = toter Port (Ausfallverhalten)
#   n8ntest-gwt-real  = Gateway auf 127.0.0.1:8098, Upstream = api.anthropic.com (nur Fall h, count_tokens = gratis)
#   weitere Gateways fuer einzelne Faelle: n8ntest-gwt-par 8094 (j2), n8ntest-gwt-ka 8099 (k), n8ntest-gwt-reuse 8104 (o),
#   n8ntest-gwt-tg 8102 mit Mock-Telegram n8ntest-gwt-tgmock 8103 (m)
#
# Faelle: (a) Agenten-Anfrage -> 3 Haltepunkte (Werkzeug+System 1h, oben 5m) · (b1) eigene Block-Marker -> keine
# statischen · (b2) nur oberer Marker -> statische trotzdem, oben unveraendert · (c) ohne eigene Werkzeuge (auch nur
# web_search) -> nichts eingefuegt · (d) Streaming durchgereicht + usage gemessen · (e) Upstream tot -> 502 + fester
# Fehlercode · (f) Kanarien-Text + Test-Schluessel nie im Journal (auch bei kaputtem JSON) · (g) 400 mit cache_control
# -> einmal ohne Einfuegen wiederholt (fallback) · (i) ungueltiges Anfrage-Ziel -> 400 ohne Absturz · (j) Agenten-Anfrage ->
# tool_choice auto + disable_parallel_tool_use, eigener Wert unveraendert; (j2) Schalter LLM_GATEWAY_SERIAL_TOOLS=0 = nichts
# eingefuegt · (k) Keep-Alive (eigene Unit, Takt 1,5 s):
# Agenten-Anfang mit max_tokens 0 angestupst, Einmal-Aufruf nicht gemerkt, KEEPALIVE_HOURS=0 = aus; (k2) Anstupser ohne Antwort -> Zeitlimit · (l) Workflow-Kennung
# (Kosten-Report): Kennzeile `<<la-wf:NAME>>` und Header x-lifeagents-workflow erreichen upstream nie, wf steht in usage; GET /__usage
# blaettert, Keep-Alive-Schluessel gleich · (h) echter Upstream: POST /v1/messages/count_tokens (kostenlos)
# mit TEST_ANTHROPIC_API_KEY (fehlt er oder ist er der CI-Platzhalter ci-dummy-key -> SKIP), dazu eine echte 401 mit erfundenem Schluessel (kostenlos) -> Code auth. (m) Telegram-Relay (eigene Units: Mock-Telegram 8103, Gateway 8102):
# Reaktion durchgereicht (❤ ohne VS16, dazu 👀 🙏 😁), Methoden-Allowlist (404, kein Anthropic-Forward), Pfad mit Query -> 404, kaputtes Token -> 400,
# Sticker erst Upload (multipart, Dateiname) dann file_id, Sticker-Name ausserhalb des Musters -> 400, Token nie im Journal.
# (o) still tote Keep-Alive-Verbindung: Standard frisch je Anfrage; Wiederverwendung (Unit 8104): Limit greift, Abbruch ohne Wiederholung.
# (p) Anbieter-Fehler (tests/mock_llm/anthropic_errors.json): Code + Datum, x-should-retry, /__llm_status, Stream-Fehler, Netz weg.
# (q) leere Router-Antwort (auch Leerraum, nur Denk-Block, nur Signal-Zeile, SSE): genau ein Neuversuch, sonst nie.
# (r) unbekanntes Werkzeug (Messgeraet): tool_miss mit Name, sonst unlisted, fremde Form invalid; Antwort unveraendert.
# (s) Form der Antwort (lib/llm_gateway_stop_case.ps1). (n) Der echte Gateway-Container <p>-gateway wird am Ende neu gestartet und auf Gesundheit und Privacy-Log geprueft.
#
# Kein LLM-Credit (count_tokens ist laut Anthropic kostenlos). Exit = Anzahl FAIL.
# Usage:  .\scripts\dev\llm_gateway_test.ps1 [-Verbose]   (-Verbose gibt am Ende das Journal des Test-Gateways aus).
param([switch]$Verbose)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\test_n8n_state.ps1"
. "$PSScriptRoot\..\lib\dotenv.ps1"
. "$PSScriptRoot\..\lib\test_stack.ps1"; . "$PSScriptRoot\..\lib\mock_scenarios.ps1"   # Get-KernToolName
$conn = Get-TestN8nConnection
$Container = $conn.Container
Assert-TestSuiteStateRuntime -State (Get-TestN8nState)
$target = Get-TestN8nTarget -Container $Container

# Gateway-Code unter /gw (Volume gw_code, im master und im Gateway gleich); Attrappen-Dateien in /tmp ihres eigenen Containers.
$GwJs      = '/gw/server.js'
$StickerDir = '/gw/stickers'
$MockDir   = '/tmp'
$TgDir     = '/tmp'
$MockLog  = '/tmp/gwtest_mock.jsonl'
$UsageDir = '/tmp/gwtest_usage'
$Units    = @{ mock = 'n8ntest-gwt-mock'; gw = 'n8ntest-gwt'; dead = 'n8ntest-gwt-dead'; real = 'n8ntest-gwt-real'; ka = 'n8ntest-gwt-ka'; tgmock = 'n8ntest-gwt-tgmock'; tg = 'n8ntest-gwt-tg'; par = 'n8ntest-gwt-par'; reuse = 'n8ntest-gwt-reuse' }
$Canary   = 'CANARY_7f3a9c_PROMPT'
$FakeKey  = 'sk-ant-test-CANARYKEY-0000'

. "$PSScriptRoot\..\lib\test_common.ps1"
function Invoke-InC([string[]]$CmdArgs) { Invoke-Native docker (@('exec', $Container) + $CmdArgs) }
# Invoke-InU <einheit> <befehl> -- im eigenen Container der Einheit (dort liegen Stub-Log, Zaehler und Telegram-Log; das
# Gateway-Abbild ist Alpine, `cat`/`wc` genuegen).
function Invoke-InU([string]$Unit, [string[]]$CmdArgs) {
    return (Invoke-Native docker (@('exec', (Get-TestStackUnitName -Project $target.Project -Unit $Unit)) + $CmdArgs))
}

$passed = 0; $failed = 0; $skipped = 0
function Pass([string]$m) { $script:passed++; Write-Host "    [PASS] $m" -ForegroundColor Green }
function Fail([string]$m) { $script:failed++; Write-Host "    [FAIL] $m" -ForegroundColor Red }
function Skip([string]$m) { $script:skipped++; Write-Host "    [SKIP] $m" -ForegroundColor Yellow }

# --- Vorbedingungen ------------------------------------------------------------------------------------------
$MasterImage = ((Invoke-Native docker @('inspect', '-f', '{{.Config.Image}}', $target.Master)).Output -join '').Trim()
if (-not $MasterImage) { throw "Abbild von $($target.Master) nicht lesbar (laeuft der Verbund?)." }
# Zuerst abraeumen: Ein Rest eines abgebrochenen Laufs zaehlte sonst als eingerichtet. Mit gateway.env, denn install_kern.sh liest sie mit.
function Remove-TestGateway {
    [void](Invoke-Native docker @('rm', '-fv', $target.Gateway))
    [void](Invoke-InC @('sh', '-c', 'find /gw /var/lib/lifeagents-llm-gateway -mindepth 1 -delete'))
}
function Install-TestGateway {
    Remove-TestGateway; $m = $script:TestStackMockSwitches
    $r = Invoke-InC @('env', "LIFEAGENTS_LLM_UPSTREAM=$($m.LIFEAGENTS_LLM_UPSTREAM)", "LIFEAGENTS_TELEGRAM_API=$($m.LIFEAGENTS_TELEGRAM_API)", 'LLM_GATEWAY_KEEPALIVE_HOURS=0', 'bash', '-c',
        'set -euo pipefail; SCRIPT_DIR=/opt/lifeagents/provisioning; INSTALL_ENV_FILE=/etc/lifeagents/core.env; . $SCRIPT_DIR/lib/common.sh; . $SCRIPT_DIR/lib/install_llm_gateway.sh; install_llm_gateway')
    if ($r.Code -ne 0) { throw "Gateway nicht eingerichtet: $(@($r.Output | Select-Object -Last 6) -join ' | ')" }
    $script:GwImage = ((Invoke-Native docker @('inspect', '-f', '{{.Config.Image}}', $target.Gateway)).Output -join '').Trim()
}

function Stop-TestUnits {
    foreach ($u in $Units.Values) { [void](Invoke-Native docker @('rm', '-fv', (Get-TestStackUnitName -Project $target.Project -Unit $u))) }
}
# Start-TestUnit <einheit> <env> <js> <port> [-Files @{ rechner-pfad = ziel-pfad }] -- ein Container: -Js = der Gateway-Code
# -> Gateway-Einheit, sonst eine Attrappe (create, cp, start).
function Start-TestUnit([string]$Unit, [string[]]$Env, [string]$Js, [int]$Port, [hashtable]$Files = @{}) {
    $name = Get-TestStackUnitName -Project $target.Project -Unit $Unit
    [void](Invoke-Native docker @('rm', '-fv', $name))
    if ($Js -eq $GwJs) {
        $r = Invoke-Native docker (Get-TestStackGatewayUnitArgs -Project $target.Project -Unit $Unit -Image $GwImage -Env $Env -RepoRoot $RepoRoot)
    } else {
        $r = Invoke-Native docker (Get-TestStackNodeUnitCreateArgs -Project $target.Project -Unit $Unit -Image $MasterImage -Env $Env -ScriptPath $Js -RepoRoot $RepoRoot)
        foreach ($f in $Files.Keys) {
            if ($r.Code -ne 0) { break }
            $r = Invoke-Native docker @('cp', $f, "${name}:$($Files[$f])")
        }
        if ($r.Code -eq 0) { $r = Invoke-Native docker @('start', $name) }
    }
    if ($r.Code -ne 0) { throw "Container $name fehlgeschlagen: $($r.Output -join ' ')" }
    for ($i = 0; $i -lt 25; $i++) {
        $p = Invoke-InC @('sh', '-c', "curl -sf http://127.0.0.1:$Port/__health >/dev/null && echo ok || echo no")
        if ((($p.Output -join '').Trim()) -eq 'ok') { return }
        Start-Sleep -Milliseconds 300
    }
    throw "$Unit wurde nicht bereit (docker logs $name)."
}
# Get-UnitIdentity -- aendert sich, wenn der Prozess neu gestartet wurde oder endete (Zustand + Start-Zeit des Containers).
function Get-UnitIdentity([string]$Unit) {
    return ((Invoke-Native docker @('inspect', '-f', '{{.State.Running}} {{.State.StartedAt}}', (Get-TestStackUnitName -Project $target.Project -Unit $Unit))).Output -join '').Trim()
}
# Sendet einen Body (String, roh) an einen Gateway-Port; liefert @{ Status; Body }.
$script:reqN = 0
function Send-Gw([int]$Port, [string]$Path, [string]$RawBody, [string]$ApiKey = $FakeKey, [string]$Workflow = '', [int]$MaxTime = 60) {
    $script:reqN++
    $hostFile = Join-Path $env:TEMP "gwtest_req_$($script:reqN).json"
    [System.IO.File]::WriteAllText($hostFile, $RawBody, $Utf8NoBom)
    $inC = "/tmp/gwtest_req_$($script:reqN).json"
    Invoke-Native docker @('cp', $hostFile, "${Container}:$inC") | Out-Null
    Remove-Item $hostFile -ErrorAction SilentlyContinue
    # Schluessel per curl-Config auf stdin (nie im argv, /proc/<pid>/cmdline ist lesbar).
    $cfg = "header = `"x-api-key: $ApiKey`"`nheader = `"anthropic-version: 2023-06-01`"`nheader = `"content-type: application/json`"`n"
    if ($Workflow) { $cfg += "header = `"x-lifeagents-workflow: $Workflow`"`n" }
    # Seconds = Dauer laut curl (time_total), ohne den docker-exec-Aufwand.
    $r = Invoke-Native docker @('exec', '-i', $Container, 'curl', '-s', '-K', '-', '-m', [string]$MaxTime, '-o', '/tmp/gwtest_resp', '-w', '%{http_code} %{time_total}',
        '-X', 'POST', "http://127.0.0.1:$Port$Path", '--data-binary', "@$inC") -StdIn $cfg
    $body = ((Invoke-InC @('cat', '/tmp/gwtest_resp')).Output -join "`n")
    $hash = (((Invoke-InC @('sha256sum', '/tmp/gwtest_resp')).Output -join '') -split ' ')[0]   # Body oben ist zeilenweise; der Hash vergleicht Bytes
    Invoke-InC @('rm', '-f', $inC, '/tmp/gwtest_resp') | Out-Null
    $w = (($r.Output -join '').Trim()) -split ' '
    $secs = 0.0
    [void][double]::TryParse($w[-1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$secs)
    return [pscustomobject]@{ Status = $w[0]; Body = $body; Hash = $hash; Seconds = $secs }
}
function Clear-MockLog { Invoke-InU $Units.mock @('sh', '-c', ": > $MockLog") | Out-Null }
# Letzte echte Anfrage am Stub: Keep-Alive-Anstupser (max_tokens 0) der Unit aus Fall (k) laufen im Hintergrund weiter
# und landen im selben Log -> auslassen, sonst liest ein spaeterer Fall den Anstupser statt seiner Anfrage.
function Get-MockEntries {
    @((Invoke-InU $Units.mock @('cat', $MockLog)).Output | Where-Object { $_ -match '"dialect":"anthropic"' } |
        ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.max_tokens -ne 0 })
}
function Get-LastMockEntry { return (Get-MockEntries | Select-Object -Last 1) }
function Get-UnitJournal([string]$Unit) {
    return (Invoke-Native docker @('logs', (Get-TestStackUnitName -Project $target.Project -Unit $Unit))).Output
}
function Get-LastUsage([string]$Unit) {
    $u = @(Get-UnitJournal $Unit | Where-Object { $_ -match '"ev":"usage"' })
    if ($u.Count -eq 0) { return $null }
    return ($u[-1] | ConvertFrom-Json)
}
function ConvertTo-Body($obj) { $obj | ConvertTo-Json -Depth 12 -Compress }

$tool1 = [ordered]@{ name = 'tool_a'; description = 'A'; input_schema = [ordered]@{ type = 'object'; properties = @{} } }
$tool2 = [ordered]@{ name = 'tool_b'; description = 'B'; input_schema = [ordered]@{ type = 'object'; properties = @{} } }
$msgs  = @(@{ role = 'user'; content = "hallo $Canary" })

# --- Setup ------------------------------------------------------------------------------------------------------
Write-Host ''
Write-Host "LLM-Gateway-Test (gratis) -- Container $Container"
Write-Host ('-' * 64)
try {
Suspend-TestTimers -Container $Container   # der Dienst kern belegt Port 8095
Stop-TestUnits; Install-TestGateway
$emptyScenarios = Join-Path $env:TEMP 'gwtest_scenarios.json'
[System.IO.File]::WriteAllText($emptyScenarios, '[]', $Utf8NoBom)
Start-TestUnit $Units.mock @('MOCK_LLM_PORT=8096', "MOCK_LLM_LOG=$MockLog", "MOCK_LLM_SCENARIOS=$MockDir/scenarios.json") "$MockDir/server.js" 8096 `
    -Files @{ (Join-Path $RepoRoot 'tests\mock_llm\server.js') = "$MockDir/server.js"; $emptyScenarios = "$MockDir/scenarios.json"
        (Join-Path $RepoRoot 'tests\mock_llm\anthropic_errors.json') = "$MockDir/anthropic_errors.json" }
Remove-Item $emptyScenarios -ErrorAction SilentlyContinue
# Zaehler-Ordner: ein tmpfs je Gateway-Einheit (Get-TestStackGatewayUnitArgs).
Start-TestUnit $Units.gw @('LLM_GATEWAY_PORT=8095', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8096', 'LLM_GATEWAY_KEEPALIVE_HOURS=0', "LLM_GATEWAY_USAGE_DIR=$UsageDir") $GwJs 8095
Start-TestUnit $Units.dead @('LLM_GATEWAY_PORT=8097', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:1', 'LLM_GATEWAY_KEEPALIVE_HOURS=0') $GwJs 8097
# (j2) Schalter LLM_GATEWAY_SERIAL_TOOLS=0 (Probelauf parallele Werkzeug-Aufrufe), sonst identisch.
Start-TestUnit $Units.par @('LLM_GATEWAY_PORT=8094', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8096', 'LLM_GATEWAY_KEEPALIVE_HOURS=0', 'LLM_GATEWAY_SERIAL_TOOLS=0', "LLM_GATEWAY_USAGE_DIR=$UsageDir") $GwJs 8094
# (o) Schalter LLM_GATEWAY_UPSTREAM_IDLE_MS=4000 (Upstream-Verbindungen wiederverwenden, Leerlauf-Limit 4 s), sonst identisch.
Start-TestUnit $Units.reuse @('LLM_GATEWAY_PORT=8104', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8096', 'LLM_GATEWAY_KEEPALIVE_HOURS=0', 'LLM_GATEWAY_UPSTREAM_IDLE_MS=4000') $GwJs 8104
# (k) Keep-Alive mit verkuerztem Takt (1,5 s statt 55 Min), sonst identisch.
Start-TestUnit $Units.ka @('LLM_GATEWAY_PORT=8099', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8096', 'LLM_GATEWAY_KEEPALIVE_HOURS=1', 'LLM_GATEWAY_KEEPALIVE_EVERY_MS=1500', 'LLM_GATEWAY_KEEPALIVE_TIMEOUT_MS=1500') $GwJs 8099

    # (a) Agenten-Anfrage
    Write-Host '  (a) Agenten-Anfrage -> Werkzeug+System 1h, oben 5m'
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1, $tool2); messages = $msgs }))
    $m = Get-LastMockEntry
    if ($res.Status -eq '200' -and $m -and $m.markers.tool -eq '1h' -and $m.markers.system -eq '1h' -and $m.markers.top -eq '5m') { Pass 'drei Haltepunkte gesetzt' }
    else { Fail "Status=$($res.Status) markers=$($m.markers | ConvertTo-Json -Compress)" }
    $u = Get-LastUsage $Units.gw
    if ($u -and $u.cached -eq $true -and $u.cache_read_input_tokens -eq 50 -and $u.ephemeral_1h_input_tokens -eq 80 -and $u.model -eq 'claude-sonnet-5-5') { Pass 'usage gemessen (JSON)' }
    else { Fail "usage-Zeile: $($u | ConvertTo-Json -Compress)" }

    # (b1) eigene Block-Marker
    Write-Host '  (b1) eigene Block-Marker -> keine statischen Haltepunkte'
    Clear-MockLog
    $t1m = [ordered]@{ name = 'tool_a'; description = 'A'; input_schema = @{ type = 'object' }; cache_control = @{ type = 'ephemeral' } }
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($t1m, $tool2); messages = $msgs }))
    $m = Get-LastMockEntry
    if ($m -and $null -eq $m.markers.system -and $m.markers.tool -eq '5m' -and $m.markers.top -eq '5m') { Pass 'eigener Marker respektiert, oben ergaenzt' }
    else { Fail "markers=$($m.markers | ConvertTo-Json -Compress)" }

    # (b2) nur oberer Marker (z. B. n8n >= 2.37 eingebaute Option)
    Write-Host '  (b2) nur oberer Marker -> statische trotzdem, oben unveraendert'
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; cache_control = [ordered]@{ type = 'ephemeral'; ttl = '1h' }; system = 'SYS'; tools = @($tool1); messages = $msgs }))
    $m = Get-LastMockEntry
    if ($m -and $m.markers.tool -eq '1h' -and $m.markers.system -eq '1h' -and $m.markers.top -eq '1h') { Pass 'statische ergaenzt, oberer Marker unveraendert' }
    else { Fail "markers=$($m.markers | ConvertTo-Json -Compress)" }

    # (c) ohne eigene Werkzeuge / nur Server-Werkzeug
    Write-Host '  (c) Einmal-Aufrufe (ohne eigene Werkzeuge) -> nichts eingefuegt'
    $ok = $true
    foreach ($b in @(
            [ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; messages = $msgs },
            [ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; tools = @([ordered]@{ type = 'web_search_20260209'; name = 'web_search'; max_uses = 1 }); messages = $msgs })) {
        Clear-MockLog
        $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body $b)
        $m = Get-LastMockEntry
        if (-not $m -or $m.markers.top -or $m.markers.tool -or $m.markers.system) { $ok = $false }
    }
    $u = Get-LastUsage $Units.gw
    if ($ok -and $u -and $u.cached -eq $false) { Pass 'unveraendert durchgereicht, trotzdem gemessen (cached=false)' } else { Fail 'Einmal-Aufruf wurde veraendert oder nicht gemessen' }

    # (d) Streaming
    Write-Host '  (d) Streaming (SSE) durchgereicht + usage aus message_start/message_delta'
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-opus-5-5'; max_tokens = 10; stream = $true; system = 'SYS'; tools = @($tool1); messages = $msgs }))
    $u = Get-LastUsage $Units.gw
    if ($res.Status -eq '200' -and $res.Body -match 'event: message_stop' -and $u.stream -eq $true -and $u.cache_creation_input_tokens -eq 100 -and $u.output_tokens -eq 1) { Pass 'SSE vollstaendig, usage gemessen' }
    else { Fail "Status=$($res.Status) usage=$($u | ConvertTo-Json -Compress)" }

    # (e) Upstream tot
    Write-Host '  (e) Upstream nicht erreichbar -> 502 + fester Fehlercode'
    $res = Send-Gw 8097 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; messages = $msgs }))
    $j = @(Get-UnitJournal $Units.dead)
    if ($res.Status -eq '502' -and ($j -match '"code":"ECONNREFUSED"')) { Pass '502 + code ECONNREFUSED' } else { Fail "Status=$($res.Status) journal=$($j -join ' | ')" }

    # (g) 400 mit cache_control -> Wiederholung ohne
    Write-Host '  (g) Anthropic lehnt Haltepunkte ab (400) -> einmal ohne Einfuegen wiederholt'
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1); messages = @(@{ role = 'user'; content = '__mock_400_cache_control__' }) }))
    $u = Get-LastUsage $Units.gw
    $m = Get-LastMockEntry
    if ($res.Status -eq '200' -and $u.fallback -eq $true -and $u.cached -eq $false -and -not $m.markers.top) { Pass 'Wiederholung ohne Haltepunkte, fallback=true' }
    else { Fail "Status=$($res.Status) usage=$($u | ConvertTo-Json -Compress)" }

    # (j) ein Werkzeug je Antwort: Agenten-Anfrage -> tool_choice auto + disable_parallel_tool_use; eigener Wert bleibt
    Write-Host '  (j) Agenten-Anfrage -> hoechstens ein Werkzeug je Antwort; eigenes tool_choice unveraendert'
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1, $tool2); messages = $msgs }))
    $m1 = Get-LastMockEntry
    Clear-MockLog
    $res2 = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1); tool_choice = [ordered]@{ type = 'none' }; messages = $msgs }))
    $m2 = Get-LastMockEntry
    Clear-MockLog
    $res3 = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; messages = $msgs }))
    $m3 = Get-LastMockEntry
    if ($res.Status -eq '200' -and $m1.tool_choice.type -eq 'auto' -and $m1.tool_choice.disable_parallel_tool_use -eq $true -and
        $res2.Status -eq '200' -and $m2.tool_choice.type -eq 'none' -and $null -eq $m2.tool_choice.disable_parallel_tool_use -and
        $res3.Status -eq '200' -and $null -eq $m3.tool_choice) { Pass 'auto+disable_parallel_tool_use gesetzt; none unveraendert; Einmal-Aufruf ohne tool_choice' }
    else { Fail "tool_choice: agent=$($m1.tool_choice | ConvertTo-Json -Compress) none=$($m2.tool_choice | ConvertTo-Json -Compress) einmal=$($m3.tool_choice | ConvertTo-Json -Compress)" }

    # (j2) Schalter aus: Agenten-Anfrage ohne tool_choice bleibt ohne (parallele Aufrufe erlaubt), Caching laeuft weiter;
    #      ein eigenes tool_choice bleibt auch hier unveraendert.
    Write-Host '  (j2) LLM_GATEWAY_SERIAL_TOOLS=0 -> kein tool_choice eingefuegt, Haltepunkte weiter gesetzt'
    Clear-MockLog
    $res = Send-Gw 8094 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1, $tool2); messages = $msgs }))
    $p1 = Get-LastMockEntry
    Clear-MockLog
    $res2 = Send-Gw 8094 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1); tool_choice = [ordered]@{ type = 'none' }; messages = $msgs }))
    $p2 = Get-LastMockEntry
    if ($res.Status -eq '200' -and $p1 -and $null -eq $p1.tool_choice -and $p1.markers.tool -eq '1h' -and $p1.markers.top -eq '5m' -and
        $res2.Status -eq '200' -and $p2.tool_choice.type -eq 'none') { Pass 'Schalter 0: kein disable_parallel_tool_use, Caching unveraendert, eigener Wert bleibt' }
    else { Fail "Schalter 0: agent=$($p1.tool_choice | ConvertTo-Json -Compress) markers=$($p1.markers | ConvertTo-Json -Compress) none=$($p2.tool_choice | ConvertTo-Json -Compress)" }

    # (k) Keep-Alive: Agenten-Anfang wird mit max_tokens 0 angestupst (gleiche Haltepunkte, ohne oberen Marker und ohne
    #     Gespraech); Einmal-Aufrufe werden nicht gemerkt; KEEPALIVE_HOURS=0 schaltet es ab.
    Write-Host '  (k) Keep-Alive: Agenten-Anfang angestupst (max_tokens 0), Einmal-Aufruf nicht, 0 = aus'
    $null = Send-Gw 8099 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1, $tool2); messages = $msgs }))
    $null = Send-Gw 8099 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; messages = $msgs }))
    Clear-MockLog
    Start-Sleep -Seconds 4
    $kaReq = @((Invoke-InU $Units.mock @('cat', $MockLog)).Output | Where-Object { $_ -match '"dialect":"anthropic"' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.max_tokens -eq 0 })
    $hKa = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8099/__health')).Output -join '') | ConvertFrom-Json
    $hOff = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8095/__health')).Output -join '') | ConvertFrom-Json
    $kaUse = @(Get-UnitJournal $Units.ka | Where-Object { $_ -match '"keepalive":true' } | ForEach-Object { $_ | ConvertFrom-Json })
    $k0 = if ($kaReq.Count -gt 0) { $kaReq[0] } else { $null }
    if ($k0 -and $k0.markers.tool -eq '1h' -and $k0.markers.system -eq '1h' -and -not $k0.markers.top -and $k0.tool_choice.disable_parallel_tool_use -eq $true -and
        $hKa.keepalive.on -eq $true -and $hKa.keepalive.entries -eq 1 -and $hOff.keepalive.on -eq $false -and
        $kaUse.Count -ge 1 -and $kaUse[0].status -eq 200) {
        Pass "angestupst ($($kaReq.Count)x in 4 s), Haltepunkte gleich, oben keiner, 1 Eintrag, usage keepalive:true; Port 8095 (0 h) aus"
    }
    else { Fail "keepalive-Anfragen=$($kaReq.Count) erste=$($k0 | ConvertTo-Json -Compress -Depth 5) health=$($hKa | ConvertTo-Json -Compress -Depth 4) aus=$($hOff.keepalive | ConvertTo-Json -Compress) usage=$($kaUse.Count)" }

    # (k2) Ein Anstupser ohne Antwort endet am Zeitlimit; sonst bliebe der Eintrag fuer immer beschaeftigt und ohne Auffrischung.
    $null = Send-Gw 8099 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'HAENGT __mock_keepalive_hang__'; tools = @($tool1); messages = $msgs }))
    Start-Sleep -Seconds 5
    $hKaT = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8099/__health')).Output -join '') | ConvertFrom-Json
    $kaT = @(Get-UnitJournal $Units.ka | Where-Object { $_ -match 'keepalive_timeout' })
    if ($kaT.Count -ge 1 -and $hKaT.keepalive.entries -eq 1) { Pass '(k2) Anstupser ohne Antwort: Zeitlimit greift, Eintrag weg' }
    else { Fail "(k2) keepalive_timeout=$($kaT.Count) entries=$($hKaT.keepalive.entries) (erwartet 1)" }

    # (l) Workflow-Kennung (Kosten-Report): Kennzeile + Header erreichen upstream nie, wf wird gemessen
    Write-Host '  (l) Workflow-Kennung: Kennzeile/Header nie upstream, wf in usage + usage.jsonl, /__usage, Keep-Alive-Schluessel stabil'
    $lOk = $true; $lWhy = @()
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = "<<la-wf:agent.demo_agent>>`nSYS persona: butler"; tools = @($tool1); messages = $msgs }))
    $m = Get-LastMockEntry; $u = Get-LastUsage $Units.gw
    if (-not ($res.Status -eq '200' -and $m.wf_tag_seen -eq $false -and $m.system_tail -eq 'SYS persona: butler' -and $m.markers.system -eq '1h' -and $u.wf -eq 'agent.demo_agent')) { $lOk = $false; $lWhy += "string mock=$($m | ConvertTo-Json -Compress -Depth 4) wf=$($u.wf)" }
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = @([ordered]@{ type = 'text'; text = "<<la-wf:agent.guide>>`nBLOCK" }); tools = @($tool1); messages = $msgs }))
    $m = Get-LastMockEntry; $u = Get-LastUsage $Units.gw
    if (-not ($m.wf_tag_seen -eq $false -and $m.system_tail -eq 'BLOCK' -and $u.wf -eq 'agent.guide')) { $lOk = $false; $lWhy += "block mock=$($m | ConvertTo-Json -Compress -Depth 4)" }
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = "<<la-wf:agent.advisor.cron_review>>`n"; messages = $msgs }))
    $m = Get-LastMockEntry; $u = Get-LastUsage $Units.gw
    if (-not ($m.wf_tag_seen -eq $false -and $m.has_system -eq $false -and $u.wf -eq 'agent.advisor.cron_review')) { $lOk = $false; $lWhy += "kette mock=$($m | ConvertTo-Json -Compress -Depth 4)" }
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = 'SYS'; messages = $msgs })) -Workflow 'agent.tool_web_search'
    $m = Get-LastMockEntry; $u = Get-LastUsage $Units.gw
    if (-not ($m.wf_header_seen -eq $false -and $u.wf -eq 'agent.tool_web_search')) { $lOk = $false; $lWhy += "header mock=$($m | ConvertTo-Json -Compress -Depth 4) wf=$($u.wf)" }
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = "<<la-wf:agent.demo_agent>>`nSYS"; tools = @($tool1); messages = @(@{ role = 'user'; content = '__mock_400_cache_control__' }) }))
    $all = @(Get-MockEntries)
    $u = Get-LastUsage $Units.gw
    if (-not ($res.Status -eq '200' -and $all.Count -eq 2 -and @($all | Where-Object { $_.wf_tag_seen }).Count -eq 0 -and $u.fallback -eq $true -and $u.wf -eq 'agent.demo_agent')) { $lOk = $false; $lWhy += "400 n=$($all.Count) fallback=$($u.fallback)" }
    # usage.jsonl + /__usage (Seite 1 von 2, dann der Rest)
    $p1 = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8095/__usage?limit=2')).Output -join '') | ConvertFrom-Json
    $p2 = ((Invoke-InC @('curl', '-s', "http://127.0.0.1:8095/__usage?limit=5000&after=$($p1.next_after)")).Output -join '') | ConvertFrom-Json
    $fileN = [int](((Invoke-InU $Units.gw @('sh', '-c', "wc -l < $UsageDir/usage.jsonl")).Output -join '').Trim())
    if (-not ($p1.rows.Count -eq 2 -and $p1.has_more -eq $true -and ($p1.rows.Count + $p2.rows.Count) -eq $fileN -and $p2.has_more -eq $false -and
              @($p2.rows | Where-Object { $_.wf -eq 'agent.tool_web_search' }).Count -eq 1 -and $p1.rows[0].id -match '^[0-9]{13}-[0-9a-f]{6}-[0-9]{6}$')) {
        $lOk = $false; $lWhy += "usage p1=$($p1.rows.Count)/$($p1.has_more) p2=$($p2.rows.Count) datei=$fileN" }
    # Keep-Alive-Schluessel: derselbe Anfang wie (k), jetzt mit Kennzeile -> weiterhin genau 1 Eintrag
    $null = Send-Gw 8099 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = "<<la-wf:agent.monitor>>`nSYS"; tools = @($tool1, $tool2); messages = $msgs }))
    $hKa2 = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8099/__health')).Output -join '') | ConvertFrom-Json
    if ($hKa2.keepalive.entries -ne 1) { $lOk = $false; $lWhy += "keepalive entries=$($hKa2.keepalive.entries) (erwartet 1)" }
    if ($lOk) { Pass 'Kennzeile (String/Block/Kette/400) + Header nie upstream; wf gemessen; /__usage blaettert; 1 Keep-Alive-Eintrag' }
    else { Fail ($lWhy -join ' | ') }

    # (o) still tote Keep-Alive-Verbindung: die Attrappe beantwortet auf einer Verbindung nur die erste Anfrage mit Marker,
    #     danach kommt dort nie ein Byte (kein FIN, kein RST). Standard: jede Anfrage auf frischer Verbindung -> auch direkt
    #     nach einer Antwort kein Haenger. Wiederverwendung (Unit 8104, LLM_GATEWAY_UPSTREAM_IDLE_MS=4000): nach dem Limit
    #     frische Verbindung, eine lange Antwort auf wiederverwendeter Verbindung wird nicht abgebrochen, ein Abbruch des
    #     Aufrufers loest keine zweite Anfrage aus.
    Write-Host '  (o) still tote Keep-Alive-Verbindung -> frische Verbindung; Wiederverwendung mit Limit; Abbruch ohne Wiederholung'
    $bh = ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; messages = @(@{ role = 'user'; content = '__mock_blackhole_reuse__' }) })
    $quick = ConvertTo-Body ([ordered]@{ model = 'claude-opus-5-5'; max_tokens = 10; system = 'SYS'; messages = @(@{ role = 'user'; content = 'kurz' }) })
    function Test-FreshAfterBlackhole([int]$Port, [int]$PauseMs, [string]$Label) {
        Clear-MockLog
        $r1 = Send-Gw $Port '/v1/messages' $bh
        if ($PauseMs -gt 0) { Start-Sleep -Milliseconds $PauseMs }
        $r2 = Send-Gw $Port '/v1/messages' $bh -MaxTime 20
        $e = @(Get-MockEntries)
        $answered = @($e | Where-Object { $_.decision -ne 'blackhole' })
        if ($r1.Status -eq '200' -and $r2.Status -eq '200' -and $r2.Seconds -lt 3 -and $answered.Count -eq 2 -and $answered[0].conn -ne $answered[1].conn -and
            @($e | Where-Object { $_.decision -eq 'blackhole' }).Count -eq 0) {
            Pass "${Label}: frische Verbindung, Antwort in $($r2.Seconds) s (kein Haenger)"
        }
        else { Fail "${Label}: Status=$($r1.Status)/$($r2.Status) Dauer=$($r2.Seconds)s stub=$($e | Select-Object conn, decision | ConvertTo-Json -Compress)" }
    }
    Test-FreshAfterBlackhole 8095 0 'Standard, Folge-Anfrage sofort'
    $h0 = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8095/__health')).Output -join '') | ConvertFrom-Json
    $h1 = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8104/__health')).Output -join '') | ConvertFrom-Json
    if ($h0.upstream_idle_ms -eq 0 -and $h1.upstream_idle_ms -eq 4000) { Pass '/__health meldet upstream_idle_ms (Standard 0, Schalter 4000)' }
    else { Fail "health upstream_idle_ms: $($h0.upstream_idle_ms) / $($h1.upstream_idle_ms)" }
    Test-FreshAfterBlackhole 8104 5500 'Wiederverwendung, nach Leerlauf-Limit'

    $slow = ConvertTo-Body ([ordered]@{ model = 'claude-opus-5-5'; max_tokens = 10; system = 'SYS'; messages = @(@{ role = 'user'; content = '__mock_delay_ms_6500__' }) })
    Clear-MockLog
    $errBefore = @(Get-UnitJournal $Units.reuse | Where-Object { $_ -match '"ev":"error"' }).Count
    $null = Send-Gw 8104 '/v1/messages' $quick
    $r3 = Send-Gw 8104 '/v1/messages' $slow -MaxTime 30
    $e = @(Get-MockEntries)
    $errs = @(Get-UnitJournal $Units.reuse | Where-Object { $_ -match '"ev":"error"' } | Select-Object -Skip $errBefore)
    if ($r3.Status -eq '200' -and $r3.Seconds -ge 6 -and $e.Count -eq 2 -and $e[0].conn -eq $e[1].conn -and $errs.Count -eq 0) {
        Pass "lange Antwort ($($r3.Seconds) s) auf wiederverwendeter Verbindung nicht abgebrochen, kein Fehler-Ereignis"
    }
    else { Fail "lange Antwort: Status=$($r3.Status) Dauer=$($r3.Seconds)s conns=$(@($e | ForEach-Object { $_.conn }) -join ',') fehler=$($errs -join ' | ')" }

    # Aufrufer bricht ab (n8n): auf wiederverwendeter Verbindung meldet das Abbrechen ECONNRESET; das darf keine zweite
    # (bezahlte) Anfrage ausloesen, die niemand liest.
    $slow4 = ConvertTo-Body ([ordered]@{ model = 'claude-opus-5-5'; max_tokens = 10; system = 'SYS'; messages = @(@{ role = 'user'; content = '__mock_delay_ms_4000__' }) })
    Clear-MockLog
    $errBefore = @(Get-UnitJournal $Units.reuse | Where-Object { $_ -match '"ev":"error"' }).Count
    $null = Send-Gw 8104 '/v1/messages' $quick
    $r4 = Send-Gw 8104 '/v1/messages' $slow4 -MaxTime 1
    Start-Sleep -Seconds 4
    $e = @(Get-MockEntries)
    $errs = @(Get-UnitJournal $Units.reuse | Where-Object { $_ -match '"ev":"error"' } | Select-Object -Skip $errBefore)
    if ($r4.Status -eq '000' -and $e.Count -eq 2 -and $e[0].conn -eq $e[1].conn -and @($errs -match 'stale_socket_retry').Count -eq 0 -and @($errs -match '"code":"client_closed"').Count -eq 1) {
        Pass 'Abbruch des Aufrufers: keine zweite Anfrage upstream, nur client_closed'
    }
    else { Fail "Abbruch: Status=$($r4.Status) stub=$($e.Count) conns=$(@($e | ForEach-Object { $_.conn }) -join ',') fehler=$($errs -join ' | ')" }

    # (p) Anbieter-Fehler sortieren (aufgezeichnete Anthropic-Antworten, tests/mock_llm/anthropic_errors.json): fester Code +
    #     Datum im angereicherten Fehler (error.details.lifeagents_code/resume_at, Header x-lifeagents-llm-error), dauerhafte
    #     Codes mit x-should-retry:false, Status und error.type unveraendert, err in der usage-Zeile, Zustand unter /__llm_status;
    #     ein Erfolg danach setzt last_ok_at; der Anbieter-Text erreicht das Journal nie.
    Write-Host '  (p) Anbieter-Fehler: fester Code, Datum, kein Wiederholen bei dauerhaften Codes, /__llm_status'
    function Get-GwStatus([int]$Port) {
        try { return (((Invoke-InC @('curl', '-s', "http://127.0.0.1:$Port/__llm_status")).Output -join '') | ConvertFrom-Json) } catch { return $null }
    }
    # ConvertFrom-Json macht aus ISO-Zeitstempeln ein [datetime], "$x" ergibt dann ein Kultur-Datum
    # ("12/01/2026 00:00:00"). Vergleich darum immer in der ISO-Form des Gateways.
    function ConvertTo-IsoUtc($v) {
        if ($v -is [datetime]) { return $v.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
        return "$v"
    }
    $pCases = @(
        @{ n = 'spend_limit';           st = '400'; code = 'spend_limit';    resume = '2026-12-01T00:00:00Z'; perm = $true }
        @{ n = 'spend_limit_workspace'; st = '400'; code = 'spend_limit';    resume = '2026-12-01T00:00:00Z'; perm = $true }
        @{ n = 'tier_cap';              st = '429'; code = 'spend_limit';    resume = $null;                  perm = $true }
        @{ n = 'credit_400';            st = '400'; code = 'credit_empty';   resume = $null;                  perm = $true }
        @{ n = 'billing_402';           st = '402'; code = 'credit_empty';   resume = $null;                  perm = $true }
        @{ n = 'auth_401';              st = '401'; code = 'auth';           resume = $null;                  perm = $true }
        @{ n = 'overloaded_529';        st = '529'; code = 'overloaded';     resume = $null;                  perm = $false }
        @{ n = 'api_500';               st = '500'; code = 'upstream_error'; resume = $null;                  perm = $false }
        @{ n = 'timeout_504';           st = '504'; code = 'upstream_error'; resume = $null;                  perm = $false }
        @{ n = 'rate_429';              st = '429'; code = 'rate_limited';   resume = $null;                  perm = $false }
        @{ n = 'invalid_400';           st = '400'; code = 'other';          resume = $null;                  perm = $false }
    )
    foreach ($pc in $pCases) {
        # Agenten-Anfrage (eigenes Werkzeug): laeuft ueber den 400-Rueckfallpfad (cache_control) -> beide Wege sortieren gleich.
        $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = 'SYS'; tools = @($tool1)
                    messages = @(@{ role = 'user'; content = "$Canary __mock_upstream_err_$($pc.n)__" }) }))
        $j = $null; try { $j = $res.Body | ConvertFrom-Json } catch { }
        $u = Get-LastUsage $Units.gw
        $s = Get-GwStatus 8095
        $why = @()
        if ($res.Status -ne $pc.st) { $why += "Status $($res.Status)" }
        if (-not $j -or $j.type -ne 'error' -or -not $j.error.type) { $why += 'Umschlag fehlt' }
        if ($j.error.details.lifeagents_code -ne $pc.code) { $why += "code=$($j.error.details.lifeagents_code)" }
        if ((ConvertTo-IsoUtc $j.error.details.resume_at) -ne "$($pc.resume)") { $why += "resume_at=$(ConvertTo-IsoUtc $j.error.details.resume_at)" }
        if (-not $u -or $u.err -ne $pc.code -or "$($u.status)" -ne $pc.st) { $why += "usage err=$($u.err) status=$($u.status)" }
        if (-not $s -or $s.last_error.code -ne $pc.code -or (ConvertTo-IsoUtc $s.last_error.resume_at) -ne "$($pc.resume)") { $why += "status-endpunkt=$($s | ConvertTo-Json -Compress -Depth 4)" }
        if ($why.Count -eq 0) { Pass "$($pc.n) -> $($pc.code)" } else { Fail "$($pc.n): $($why -join '; ')" }
    }
    # Header (curl -D): x-lifeagents-llm-error immer, x-should-retry:false nur bei dauerhaften Codes; fremdes x-should-retry bleibt.
    $hdrOk = $true
    foreach ($pc in @(@{ n = 'spend_limit'; perm = 'false' }, @{ n = 'overloaded_529'; perm = '' }, @{ n = 'api_500_noretry'; perm = 'false' })) {
        $hb = ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; messages = @(@{ role = 'user'; content = "__mock_upstream_err_$($pc.n)__" }) })
        [System.IO.File]::WriteAllText((Join-Path $env:TEMP 'gwtest_hdr.json'), $hb, $Utf8NoBom)
        Invoke-Native docker @('cp', (Join-Path $env:TEMP 'gwtest_hdr.json'), "${Container}:/tmp/gwtest_hdr.json") | Out-Null
        $hr = Invoke-InC @('curl', '-s', '-D', '-', '-o', '/dev/null', '-H', 'content-type: application/json', '-X', 'POST', 'http://127.0.0.1:8095/v1/messages', '--data-binary', '@/tmp/gwtest_hdr.json')
        $hText = ($hr.Output -join "`n").ToLowerInvariant()
        $sr = if ($hText -match 'x-should-retry:\s*(\S+)') { $Matches[1] } else { '' }
        if ($hText -notmatch 'x-lifeagents-llm-error:\s*\S+' -or $sr -ne $pc.perm) { $hdrOk = $false; Write-Host "    $($pc.n): x-should-retry='$sr' (erwartet '$($pc.perm)')" }
    }
    if ($hdrOk) { Pass 'Header: Code immer, x-should-retry:false bei dauerhaften Codes, sonst unberuehrt' } else { Fail 'Header falsch' }
    # Stream: event:error nach HTTP 200 -> Zustand overloaded, usage err (die Antwort ist schon unterwegs, bleibt unveraendert).
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; stream = $true; messages = @(@{ role = 'user'; content = '__mock_upstream_err_sse_overloaded__' }) }))
    $u = Get-LastUsage $Units.gw; $s = Get-GwStatus 8095
    if ($res.Status -eq '200' -and $res.Body -match 'event: error' -and $u.err -eq 'overloaded' -and $s.last_error.code -eq 'overloaded') { Pass 'Stream-Fehler nach 200 erkannt' }
    else { Fail "Stream: Status=$($res.Status) err=$($u.err) zustand=$($s.last_error.code)" }
    # Erfolg danach: last_ok_at juenger als last_error.at; usage ohne err.
    $null = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; messages = $msgs }))
    $u = Get-LastUsage $Units.gw; $s = Get-GwStatus 8095
    # last_ok_started_at = Start der erfolgreichen Anfrage (nur ein danach begonnener Erfolg beweist die Erholung, core.sub_llm_probe).
    if ($s -and $s.last_ok_at -and $s.last_ok_started_at -and ([datetime]$s.last_ok_started_at) -ge ([datetime]$s.last_error.at) -and
        ([datetime]$s.last_ok_started_at) -le ([datetime]$s.last_ok_at) -and $null -eq $u.err) { Pass 'Erfolg danach: last_ok_at + last_ok_started_at aktuell, usage ohne err' }
    else { Fail "nach Erfolg: $($s | ConvertTo-Json -Compress -Depth 4) err=$($u.err)" }
    # Netz weg (Gateway-eigener 502): Code unreachable im Body und im Zustand.
    $res = Send-Gw 8097 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; messages = $msgs }))
    $j = $null; try { $j = $res.Body | ConvertFrom-Json } catch { }
    $s = Get-GwStatus 8097
    if ($res.Status -eq '502' -and $j.error.details.lifeagents_code -eq 'unreachable' -and $s.last_error.code -eq 'unreachable') { Pass 'Netz weg -> unreachable' }
    else { Fail "Netz weg: Status=$($res.Status) body=$($res.Body) zustand=$($s | ConvertTo-Json -Compress -Depth 4)" }
    # Kein Anbieter-Text im Journal (nur Codes und das Datum).
    $jt = (@(Get-UnitJournal $Units.gw) -join "`n")
    # -cnotmatch: der feste Code 'overloaded' ist erlaubt, der Anbieter-Text 'Overloaded' nicht.
    if ($jt -cnotmatch 'regain access|credit balance|invalid x-api-key|Overloaded') { Pass 'Anbieter-Fehlertext nie im Journal' } else { Fail 'Anbieter-Fehlertext im Journal' }

    # (q) leere Router-Antwort: die Attrappe antwortet auf Marker leer (tests/mock_llm/server.js, emptyReply).
    Write-Host '  (q) leere Router-Antwort -> genau ein Neuversuch'
    $routerTag = "<<la-wf:agent.orchestrator.main_route>>`nSYS"
    function Send-Q([string]$Text, [string]$System = $routerTag, $Messages = $null, [switch]$Stream) {
        if ($null -eq $Messages) { $Messages = @(@{ role = 'user'; content = "$Text $Canary" }) }
        $b = [ordered]@{ model = 'claude-sonnet-5-5'; max_tokens = 10; system = $System; tools = @($tool1); messages = @($Messages) }
        if ($Stream) { $b['stream'] = $true }
        Clear-MockLog
        $before = @(Get-UnitJournal $Units.gw)
        $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body $b)
        $new = @(Get-UnitJournal $Units.gw | Select-Object -Skip $before.Count)
        $json = $null
        if (-not $Stream) { try { $json = $res.Body | ConvertFrom-Json } catch { } }
        return [pscustomobject]@{ Status = $res.Status; Body = $res.Body; Json = $json; Upstream = @(Get-MockEntries).Count
            Usage = @($new | Where-Object { $_ -match '"ev":"usage".*"wf":"agent\.' }).Count
            Retries = @($new | Where-Object { $_ -match '"code":"empty_reply_retry"' }).Count }
    }
    function Get-QInfo($q) { "Status=$($q.Status) upstream=$($q.Upstream) usage=$($q.Usage) retry=$($q.Retries) body=$($q.Body)" }

    $okAll = $true
    foreach ($kind in @('', '_blank', '_thinking', '_signal', '_signalmood', '_toolname')) {
        $q = Send-Q "q1$kind __mock_empty_once${kind}__"
        if ($q.Status -ne '200' -or $q.Upstream -ne 2 -or $q.Usage -ne 2 -or $q.Retries -ne 1 -or $q.Json.content[0].text -ne 'done') { $okAll = $false; Write-Host "  einmal$kind : $(Get-QInfo $q)" }
    }
    if ($okAll) { Pass 'einmal leer (nichts / Leerraum / nur Denk-Block / nur FRAME bzw. NOFRAME / Aufruf als Text) -> zweite Antwort, 2 Aufrufe, 2 Messzeilen' } else { Fail 'einmal leer: siehe oben' }
    # Klasse C2: stop_reason tool_use, aber kein tool_use-Block und kein Text; n8n beendet den Agenten dann ohne Ausgabe.
    $q = Send-Q 'q1c __mock_empty_once_tooluse__'
    if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Usage -eq 2 -and $q.Retries -eq 1 -and $q.Json.content[0].text -eq 'done') { Pass 'einmal tool_use ohne Werkzeug-Block -> zweite Antwort, 2 Aufrufe, 2 Messzeilen' }
    else { Fail "einmal tool_use ohne Werkzeug-Block: $(Get-QInfo $q)" }
    $q = Send-Q 'q2 __mock_empty_always__'
    $q2 = Send-Q 'q3 __mock_empty_always_thinking__'
    if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and @($q.Json.content).Count -eq 0 -and
        $q2.Upstream -eq 2 -and $q2.Json.content[0].type -eq 'thinking') { Pass 'bleibt leer -> genau ein Neuversuch, zweite Antwort unveraendert weiter' }
    else { Fail "bleibt leer: $(Get-QInfo $q) / $(Get-QInfo $q2)" }
    $q = Send-Q 'q4 __mock_empty_once__' -Stream
    if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and $q.Body -match 'text_delta' -and [regex]::Matches($q.Body, 'event: message_start').Count -eq 1) { Pass 'Streaming: nur die zweite Antwort kommt an' }
    else { Fail "Streaming: $(Get-QInfo $q)" }
    $q = Send-Q 'q4b __mock_empty_once_signal__' -Stream
    $q2 = Send-Q 'q4c __mock_empty_always_signal__'
    if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and $q.Body -notmatch 'FRA' -and
        $q2.Status -eq '200' -and $q2.Upstream -eq 2 -and $q2.Retries -eq 1 -and (@($q2.Json.content | Where-Object { $_.type -eq 'text' }).text -join '') -eq 'FRAME') { Pass 'nur Signal-Zeile: im Stream kommt nur die zweite Antwort an; bleibt sie, geht sie nach einem Neuversuch unveraendert weiter' }
    else { Fail "nur Signal-Zeile: $(Get-QInfo $q) / $(Get-QInfo $q2)" }
    $toolTurn = @(
        @{ role = 'user'; content = 'q5' }
        @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'toolu_q5'; name = 'tool_a'; input = @{} }) }
        @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'toolu_q5'; content = 'ok __mock_empty_always__' }) })
    # Nach einem Werkzeug ist die Signal-Zeile die richtige Antwort (Router-Regel 6): nie neu fragen.
    $signalTurn = @($toolTurn[0], $toolTurn[1], @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'toolu_q5'; content = 'ok __mock_empty_always_signal__' }) })
    $no = [ordered]@{
        'anderer Workflow'          = (Send-Q 'q6 __mock_empty_always__' -System "<<la-wf:agent.guide>>`nSYS")
        'ohne Kennung'              = (Send-Q 'q7 __mock_empty_always__' -System 'SYS')
        'nach Werkzeug-Ergebnis'    = (Send-Q '' -Messages $toolTurn)
        'Signal nach Werkzeug'      = (Send-Q '' -Messages $signalTurn)
        'Signal mit Satz'           = (Send-Q 'q8b __mock_empty_always_signaltext__')
        'Signal mit Abgabe'         = (Send-Q 'q8c __mock_empty_always_signalhand__')
        'stop_reason max_tokens'    = (Send-Q 'q8 __mock_empty_always_maxtokens__')
        'Antwort mit Text'          = (Send-Q 'q9') }
    $bad = @($no.Keys | Where-Object { $no[$_].Status -ne '200' -or $no[$_].Upstream -ne 1 -or $no[$_].Retries -ne 0 })
    if ($bad.Count -eq 0) { Pass 'kein Neuversuch: anderer Workflow, ohne Kennung, nach Werkzeug-Ergebnis (auch Signal-Zeile), Signal mit Satz oder Abgabe an ein Ziel, max_tokens, Antwort mit Text' }
    else { Fail "Neuversuch zu viel: $(($bad | ForEach-Object { "$_ : $(Get-QInfo $no[$_])" }) -join ' | ')" }

    # (r) Messgeraet unbekanntes Werkzeug: die Attrappe ruft den Namen aus __mock_unknown_tool[<name>]__ (tests/mock_llm/server.js).
    Write-Host '  (r) unbekanntes Werkzeug -> tool_miss in der usage-Zeile, Antwort unveraendert'
    $routeTool = [ordered]@{ name = 'Call_agent_test_'; description = 'R'; input_schema = [ordered]@{ type = 'object'; properties = @{} } }
    $rSystem = "<<la-wf:agent.orchestrator.main_route>>`nSYS Use tool_named_in_prompt when asked. Plainword and some_handle stay here."
    function Send-R([string]$Name, $History = @(), [switch]$Stream) {
        $msgs = @($History) + @(@{ role = 'user'; content = "r $Canary __mock_unknown_tool[$Name]__" })
        $b = [ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = $rSystem; tools = @($routeTool); messages = $msgs }
        if ($Stream) { $b['stream'] = $true }
        $before = @(Get-UnitJournal $Units.gw)
        $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body $b)
        $rows = @(Get-UnitJournal $Units.gw | Select-Object -Skip $before.Count | Where-Object { $_ -match '"ev":"usage"' } | ForEach-Object { $_ | ConvertFrom-Json })
        $j = $null
        if (-not $Stream) { try { $j = $res.Body | ConvertFrom-Json } catch { } }
        return [pscustomobject]@{ Status = $res.Status; Body = $res.Body; Json = $j; Rows = $rows }
    }
    function Get-RInfo($r) { "Status=$($r.Status) rows=$($r.Rows.Count) miss=$($r.Rows | ForEach-Object { "$($_.tool_miss)/$($_.tool_miss_name)" })" }
    $r1 = Send-R 'tool_named_in_prompt'
    if ($r1.Status -eq '200' -and $r1.Rows.Count -eq 1 -and $r1.Rows[0].tool_miss -eq 'unknown_tool' -and $r1.Rows[0].tool_miss_name -eq 'tool_named_in_prompt' -and
        @($r1.Json.content | Where-Object { $_.type -eq 'tool_use' })[0].name -eq 'tool_named_in_prompt') { Pass 'Name aus dem System-Prompt -> tool_miss + Name, Antwort durchgereicht' }
    else { Fail "Name aus dem Prompt: $(Get-RInfo $r1)" }
    $hist = @(
        @{ role = 'user'; content = 'r0' }
        @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'toolu_r0'; name = 'Call_agent_gone_'; input = @{} }) }
        @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'toolu_r0'; content = 'ok' }) }
        @{ role = 'assistant'; content = 'NOFRAME' })
    $r1b = Send-R 'Call_agent_gone_' -History $hist
    $r1c = Send-R 'tool_made_up_somewhere'
    if ($r1b.Rows[0].tool_miss_name -eq 'Call_agent_gone_' -and $r1c.Rows[0].tool_miss -eq 'unknown_tool' -and $r1c.Rows[0].tool_miss_name -eq 'unlisted') {
        Pass 'Name aus dem Verlauf -> Name; Name nirgends in Prompt oder Verlauf -> unlisted' }
    else { Fail "Verlauf/unlisted: $(Get-RInfo $r1b) | $(Get-RInfo $r1c)" }
    # Gespeicherte Docs im System-Prompt: ein Wort daraus (auch mit Unterstrich) oder ein Teilstueck eines Namens wird nie mitgeschrieben.
    $r1d = Send-R 'Plainword'
    $r1e = Send-R 'tool_named'
    $r1f = Send-R 'some_handle'
    if ($r1d.Rows[0].tool_miss_name -eq 'unlisted' -and $r1e.Rows[0].tool_miss_name -eq 'unlisted' -and $r1f.Rows[0].tool_miss_name -eq 'unlisted') {
        Pass 'Wort aus dem Prompt ohne Werkzeug-Form (auch mit Unterstrich) und Teilstueck eines Namens -> unlisted' }
    else { Fail "Wort/Teilstueck: $(Get-RInfo $r1d) | $(Get-RInfo $r1e) | $(Get-RInfo $r1f)" }
    # Werkzeug-Form (OWN_TOOL_PREFIXES/OWN_TOOL_NAMES in server.js) gegen die ai_tool-Knoten aller Workflows (n8n ersetzt im Knotennamen
    # jede Folge anderer Zeichen durch _) und die Werkzeuge der Pakete im Dienst kern. Gegenprobe: ohne einen Listen-Namen rot.
    $gwSrc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/llm_gateway/server.js'))
    $listOf = { param($c) @([regex]::Matches([regex]::Match($gwSrc, "const $c = \[([^\]]*)\]").Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }) }
    $ownPre = & $listOf 'OWN_TOOL_PREFIXES'; $ownNames = & $listOf 'OWN_TOOL_NAMES'
    $wfTools = @(Get-KernToolName $RepoRoot; foreach ($wfFile in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Recurse -Filter *.json | Where-Object { $_.Directory.Name -eq 'workflows' })) {
        $wfj = [System.IO.File]::ReadAllText($wfFile.FullName) | ConvertFrom-Json -AsHashtable
        if ($wfj -isnot [System.Collections.IDictionary] -or -not $wfj['connections']) { continue }
        foreach ($cn in $wfj['connections'].GetEnumerator()) { if ($cn.Value.ContainsKey('ai_tool')) { $cn.Key -replace '[^A-Za-z0-9_-]+', '_' } }
    }) | Sort-Object -Unique
    $shapeMiss = { param($names) @($wfTools | Where-Object { $t = $_; -not (@($ownPre | Where-Object { $t.StartsWith($_, [StringComparison]::Ordinal) }).Count) -and $t -cnotin $names }) }
    $missNow = & $shapeMiss $ownNames
    $missCounter = & $shapeMiss @($ownNames | Select-Object -Skip 1)
    if ($wfTools.Count -gt 10 -and $ownPre.Count -eq 2 -and $ownNames.Count -ge 1 -and $missNow.Count -eq 0 -and $missCounter.Count -ge 1) {
        Pass "Werkzeug-Form deckt alle $($wfTools.Count) Werkzeug-Namen der Workflows und des Dienstes kern; ohne '$($ownNames[0])' rot" }
    elseif ($missNow.Count) { Fail "Werkzeug-Name ohne Praefix tool_/Call_agent_: $($missNow -join ', ') -> in OWN_TOOL_NAMES in provisioning/llm_gateway/server.js aufnehmen" }
    else { Fail "Werkzeug-Form: $($wfTools.Count) Namen, Praefixe $($ownPre -join '/'), Liste $($ownNames.Count); Gegenprobe ohne '$($ownNames[0])' blieb gruen" }
    $r2 = Send-R 'Call_agent_test_'
    $r2b = Send-Q 'r2b'
    if ($r2.Status -eq '200' -and $r2.Rows.Count -eq 1 -and $null -eq $r2.Rows[0].tool_miss -and (@(Get-UnitJournal $Units.gw | Where-Object { $_ -match '"ev":"usage"' })[-1] -notmatch 'tool_miss')) {
        Pass 'angebotenes Werkzeug und Text-Antwort -> kein tool_miss' }
    else { Fail "angeboten: $(Get-RInfo $r2) / Text: $($r2b.Status)" }
    $r3 = Send-R 'bad name!'
    $r3b = Send-R ('t' * 65)
    $r3c = Send-R 'Call_agent_test_: wq/zx'
    function Get-RInv($r) { $w = $r.Rows[0]; "$($w.tool_miss_name)|$($w.tool_miss_len)|$($w.tool_miss_chars)|$($w.tool_miss_near)" }
    if ((Get-RInv $r3) -ceq 'invalid|9|space+other|none' -and (Get-RInv $r3b) -ceq 'invalid|65|none|none' -and
        (Get-RInv $r3c) -ceq 'invalid|23|space+colon+slash|Call_agent_test_') { Pass 'fremde Zeichen oder ueber 64 Zeichen -> invalid mit Laenge, Zeichen-Marken, naechstem angebotenen Namen' }
    else { Fail "invalid: $(Get-RInv $r3) / $(Get-RInv $r3b) / $(Get-RInv $r3c)" }
    $mangled = @(Get-UnitJournal $Units.gw) + @((Invoke-InU $Units.gw @('cat', "$UsageDir/usage.jsonl")).Output)
    if (@($mangled | Where-Object { $_ -match 'bad name|wq/zx|t{65}' }).Count -eq 0) { Pass 'der verstuemmelte Name steht nie in Journal oder usage.jsonl' }
    else { Fail 'verstuemmelter Name in Journal oder usage.jsonl' }
    $r4 = Send-R 'tool_named_in_prompt' -Stream
    if ($r4.Status -eq '200' -and $r4.Rows.Count -eq 1 -and $r4.Rows[0].tool_miss_name -eq 'tool_named_in_prompt' -and $r4.Body -match '"name":"tool_named_in_prompt"') {
        Pass 'Streaming -> gleiches Ergebnis, Antwort durchgereicht' }
    else { Fail "Streaming: $(Get-RInfo $r4)" }
    $uf = @((Invoke-InU $Units.gw @('cat', "$UsageDir/usage.jsonl")).Output | Where-Object { $_ -match '"tool_miss"' })
    if ($uf.Count -ge 5 -and @($uf | Where-Object { $_ -match 'CANARY|made_up' }).Count -eq 0) { Pass 'usage.jsonl traegt tool_miss, nie den Nachrichtentext oder einen erfundenen Namen' }
    else { Fail "usage.jsonl: $($uf.Count) Zeilen mit tool_miss: $($uf -join ' | ')" }

    . (Join-Path $PSScriptRoot 'lib\llm_gateway_stop_case.ps1')   # (s)

    # (f) Privacy: Kanarien + Schluessel nie im Journal (inkl. kaputtem JSON)
    Write-Host '  (f) Privacy: Prompt-Inhalt und Schluessel nie im Journal'
    $res = Send-Gw 8095 '/v1/messages' ('{"model":"x","messages":[{"role":"user","content":"' + $Canary + '"}')   # kaputtes JSON
    $all = @(Get-UnitJournal $Units.gw) + @(Get-UnitJournal $Units.dead) + @(Get-UnitJournal $Units.ka) + @((Invoke-InU $Units.gw @('cat', "$UsageDir/usage.jsonl")).Output)
    $leak = @($all | Where-Object { $_ -match 'CANARY' })
    if ($leak.Count -eq 0 -and (@($all) -match '"code":"parse_error"')) { Pass 'kein Inhalt/Schluessel im Journal + usage.jsonl, kaputtes JSON nur als parse_error' }
    else { Fail "Journal enthaelt Inhalt/Schluessel: $($leak -join ' | ')" }

    # (i) ungueltiges Anfrage-Ziel ('//host/…') -> 400, Prozess lebt weiter (kein uncaughtException-Neustart)
    Write-Host '  (i) ungueltiges Anfrage-Ziel -> 400, Dienst laeuft weiter'
    $pidBefore = Get-UnitIdentity $Units.gw
    $r = Invoke-InC @('curl', '-s', '-o', '/dev/null', '-w', '%{http_code}', '--request-target', '//evil.example/v1/messages', '-X', 'POST', 'http://127.0.0.1:8095/')
    $pidAfter = Get-UnitIdentity $Units.gw
    if ((($r.Output -join '').Trim()) -eq '400' -and $pidBefore -eq $pidAfter -and $pidAfter -ne '0' -and $pidAfter -notmatch '^false') { Pass '400 + gleicher Prozess' }
    else { Fail "Status=$($r.Output -join '') PID $pidBefore -> $pidAfter" }

    # (h) echter Upstream, gratis (count_tokens)
    Write-Host '  (h) echter Upstream: /v1/messages/count_tokens (kostenlos)'
    $realKey = Get-TestEnvValue 'TEST_ANTHROPIC_API_KEY'
    if (-not $realKey) { Skip 'TEST_ANTHROPIC_API_KEY fehlt in .env' }
    elseif ($realKey -eq 'ci-dummy-key') { Skip 'erfundener Schluessel (CI free-gates.yml), kein Fall gegen die echte API' }
    else {
        Start-TestUnit $Units.real @('LLM_GATEWAY_PORT=8098') $GwJs 8098
        $res = Send-Gw 8098 '/v1/messages/count_tokens' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; messages = @(@{ role = 'user'; content = 'Hallo' }) })) $realKey
        $jr = @(Get-UnitJournal $Units.real)
        $keyLeak = @($jr | Where-Object { $_.Contains($realKey) })
        if ($res.Status -eq '200' -and $res.Body -match '"input_tokens"\s*:\s*[1-9]' -and $keyLeak.Count -eq 0) { Pass 'TLS/Host/Auth/Kompression ok (count_tokens 200)' }
        else { Fail "Status=$($res.Status) body=$($res.Body.Substring(0, [Math]::Min(200, $res.Body.Length)))" }
        # Echte Anbieter-Ablehnung, kostenlos (falscher Schluessel -> 401, keine Tokens): sortiert als auth, Zustand gesetzt.
        $res = Send-Gw 8098 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 1; messages = @(@{ role = 'user'; content = 'Hallo' }) })) 'test-fake-invalid-key'
        $j = $null; try { $j = $res.Body | ConvertFrom-Json } catch { }
        $s = $null; try { $s = ((Invoke-InC @('curl', '-s', 'http://127.0.0.1:8098/__llm_status')).Output -join '') | ConvertFrom-Json } catch { }
        if ($res.Status -eq '401' -and $j.error.type -eq 'authentication_error' -and $j.error.details.lifeagents_code -eq 'auth' -and $s.last_error.code -eq 'auth') {
            Pass 'echte 401 von Anthropic -> auth (Code im Fehler und unter /__llm_status)'
        }
        else { Fail "echte 401: Status=$($res.Status) code=$($j.error.details.lifeagents_code) zustand=$($s.last_error.code)" }
    }

    # (m) Telegram-Relay
    Write-Host '  (m) Telegram-Relay: Allowlist, Token-Form, Reaktion, Sticker Upload -> file_id, kein Leck'
    $TgLog = '/tmp/gwtest_tg.jsonl'
    $TgToken = '12345:test-fake-telegram-bot-token-000000'
    Start-TestUnit $Units.tgmock @('N8NTEST_MOCK_TG_PORT=8103', "N8NTEST_MOCK_TG_LOG=$TgLog") "$TgDir/server.js" 8103 `
        -Files @{ (Join-Path $RepoRoot 'tests\mock_telegram\server.js') = "$TgDir/server.js" }
    Start-TestUnit $Units.tg @('LLM_GATEWAY_PORT=8102', 'LLM_GATEWAY_UPSTREAM=http://127.0.0.1:8096', 'LLM_GATEWAY_KEEPALIVE_HOURS=0',
        'LLM_GATEWAY_TELEGRAM_API=http://127.0.0.1:8103', "LLM_GATEWAY_STICKER_DIR=$StickerDir") $GwJs 8102
    function Send-Tg([string]$Path, [string]$RawBody, [string]$Token = $TgToken) {
        $script:reqN++
        $hostFile = Join-Path $env:TEMP "gwtest_tg_$($script:reqN).json"
        [System.IO.File]::WriteAllText($hostFile, $RawBody, $Utf8NoBom)
        $inC = "/tmp/gwtest_tg_$($script:reqN).json"
        Invoke-Native docker @('cp', $hostFile, "${Container}:$inC") | Out-Null
        Remove-Item $hostFile -ErrorAction SilentlyContinue
        $cfg = "header = `"x-telegram-bot-token: $Token`"`nheader = `"content-type: application/json`"`n"
        $r = Invoke-Native docker @('exec', '-i', $Container, 'curl', '-s', '-K', '-', '-o', '/tmp/gwtest_tg_resp', '-w', '%{http_code}',
            '-X', 'POST', "http://127.0.0.1:8102$Path", '--data-binary', "@$inC") -StdIn $cfg
        $body = ((Invoke-InC @('cat', '/tmp/gwtest_tg_resp')).Output -join "`n")
        Invoke-InC @('rm', '-f', $inC, '/tmp/gwtest_tg_resp') | Out-Null
        return [pscustomobject]@{ Status = (($r.Output -join '').Trim()); Body = $body }
    }
    function Get-TgEntries { @((Invoke-InU $Units.tgmock @('cat', $TgLog)).Output | Where-Object { $_ -match '"method"' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.method -ne '__start' }) }

    $res = Send-Tg '/__telegram/setMessageReaction' '{"chat_id":"4242","message_id":77}'
    $e = @(Get-TgEntries)
    if ($res.Status -eq '200' -and $res.Body -match '"ok":true' -and $e.Count -eq 1 -and $e[0].method -eq 'setMessageReaction' -and
        $e[0].body.message_id -eq 77 -and $e[0].body.reaction[0].emoji -eq [string][char]0x2764) { Pass 'Reaktion ❤ (ohne VS16) an Telegram durchgereicht' }
    else { Fail "Reaktion: Status=$($res.Status) body=$($res.Body) log=$($e | ConvertTo-Json -Compress -Depth 6)" }

    Clear-MockLog
    $res = Send-Tg '/__telegram/sendMessage' '{"chat_id":"4242","text":"x"}'
    $res2 = Send-Tg '/__telegram/setMessageReaction?x=1' '{"chat_id":"4242","message_id":1}'
    $res3 = Send-Tg '/__telegram/setMessageReaction/x' '{"chat_id":"4242","message_id":1}'
    if ($res.Status -eq '404' -and $res2.Status -eq '404' -and $res3.Status -eq '404' -and @(Get-MockEntries).Count -eq 0 -and @(Get-TgEntries).Count -eq 1) { Pass 'nicht erlaubte Methode/Query/Pfad -> abgelehnt, nichts an Anthropic oder Telegram' }
    else { Fail "Allowlist: $($res.Status)/$($res2.Status)/$($res3.Status) anthropic=$(@(Get-MockEntries).Count) tg=$(@(Get-TgEntries).Count)" }

    $res = Send-Tg '/__telegram/setMessageReaction' '{"chat_id":"4242","message_id":1}' 'kaputt/../x'
    $res2 = Send-Tg '/__telegram/setMessageReaction' '{"chat_id":"4242","message_id":1,"emoji":"💩"}'
    if ($res.Status -eq '400' -and $res2.Status -eq '400' -and @(Get-TgEntries).Count -eq 1) { Pass 'kaputtes Token / nicht erlaubtes Emoji -> 400, kein Aufruf' }
    else { Fail "Token/Emoji: $($res.Status)/$($res2.Status)" }

    # Lebenszeichen + Stimmungen (agent.fn_claim_reaction): 👀 🙏 😁 kommen durch (Zeichen per Codepoint, Datei-Kodierung egal)
    $tgBefore = @(Get-TgEntries).Count   # Clear-MockLog leert nur die Anthropic-Attrappe
    $okAll = $true
    foreach ($cp in @(0x1F440, 0x1F64F, 0x1F601)) {
        $em = [char]::ConvertFromUtf32($cp)
        $r = Send-Tg '/__telegram/setMessageReaction' ('{"chat_id":"4242","message_id":5,"emoji":"' + $em + '"}')
        $last = @(Get-TgEntries) | Select-Object -Last 1
        if ($r.Status -ne '200' -or -not $last -or $last.body.reaction[0].emoji -ne $em) { $okAll = $false; Write-Host "  U+$('{0:X}' -f $cp): $($r.Status)" }
    }
    $tgNew = @(Get-TgEntries).Count - $tgBefore
    if ($okAll -and $tgNew -eq 3) { Pass 'Reaktionen 👀 🙏 😁 durchgereicht' } else { Fail "neue Reaktionen: $tgNew statt 3 Telegram-Aufrufe" }

    $res = Send-Tg '/__telegram/sendSticker' '{"chat_id":"4242","sticker":"butler_top"}'
    $res2 = Send-Tg '/__telegram/sendSticker' '{"chat_id":"4242","sticker":"butler_top"}'
    $st = @(Get-TgEntries | Where-Object { $_.method -eq 'sendSticker' })
    if ($res.Status -eq '200' -and $res2.Status -eq '200' -and $st.Count -eq 2 -and $st[0].body.sticker_file -eq 'butler_top.webp' -and
        [string]$st[0].body.chat_id -eq '4242' -and $st[1].body.sticker -eq 'mock_fid_butler_top.webp') { Pass 'Sticker: erst Upload (Datei aus dem Ordner), dann file_id' }
    else { Fail "Sticker: $($res.Status)/$($res2.Status) log=$($st | ConvertTo-Json -Compress -Depth 6)" }

    $res = Send-Tg '/__telegram/sendSticker' '{"chat_id":"4242","sticker":"../../etc/passwd"}'
    $res2 = Send-Tg '/__telegram/sendSticker' '{"chat_id":"4242","sticker":"pirate_hallo"}'
    if ($res.Status -eq '400' -and $res2.Status -eq '404') { Pass 'Sticker-Name ausserhalb des Musters -> 400, fehlende Datei -> 404' }
    else { Fail "Sticker-Name: $($res.Status)/$($res2.Status)" }

    # Bild-Karte (agent.tool_show_list): PNG als base64, protect_content setzt der Gateway selbst (auch wenn der Aufrufer false schickt)
    $png1 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='
    $res = Send-Tg '/__telegram/sendPhoto' ('{"chat_id":"4242","photo":"' + $png1 + '","caption":"6 Konten &amp; mehr","protect_content":false,"buttons":[[{"text":"Frage","data":"plan:ask:pkg:k:1"}],[{"text":"Als Text zeigen","data":"list:pkg:key"}]]}')
    $ph = @(Get-TgEntries | Where-Object { $_.method -eq 'sendPhoto' }) | Select-Object -Last 1
    if ($res.Status -eq '200' -and $ph -and "$($ph.body.protect_content)" -eq 'true' -and -not $ph.body.disable_notification -and $ph.body.doc_png -eq $true -and $ph.body.parse_mode -eq 'HTML' -and
        $ph.body.caption -eq '6 Konten &amp; mehr' -and @($ph.body.reply_markup.inline_keyboard).Count -eq 2 -and $ph.body.reply_markup.inline_keyboard[1][0].callback_data -eq 'list:pkg:key') { Pass 'Foto: geschuetzt (protect_content fest), PNG, Unterschrift HTML, Knopf-Reihen, mit Ton' }
    else { Fail "Foto: $($res.Status) log=$($ph | ConvertTo-Json -Compress -Depth 8)" }
    $n = @(Get-TgEntries | Where-Object { $_.method -eq 'sendPhoto' }).Count
    $res = Send-Tg '/__telegram/sendPhoto' '{"chat_id":"4242","photo":"bm9wbmc="}'
    $res2 = Send-Tg '/__telegram/sendPhoto' ('{"chat_id":"4242","photo":"' + $png1 + '","buttons":[[{"text":"x","data":"' + ('d' * 65) + '"}]]}')
    $res3 = Send-Tg '/__telegram/sendPhoto' ('{"chat_id":"4242","photo":"' + $png1 + '","buttons":[[],[{"text":"x","data":"y"}]]}')
    $res4 = Send-Tg '/__telegram/sendPhoto' ('{"chat_id":"4242","photo":"' + $png1 + '","button":{"text":"x","data":"y"}}')
    if ($res.Status -eq '400' -and $res2.Status -eq '400' -and $res3.Status -eq '400' -and $res4.Status -eq '400' -and @(Get-TgEntries | Where-Object { $_.method -eq 'sendPhoto' }).Count -eq $n) { Pass 'Foto ohne PNG-Kennung / Knopf-Daten ueber 64 Bytes / leere Reihe / altes Feld button -> 400, kein Aufruf' }
    else { Fail "Foto-Grenzen: $($res.Status)/$($res2.Status)/$($res3.Status)/$($res4.Status)" }

    # Offene Frage mit Bild: sendPhoto meldet die message_id zurueck; editMessageCaption setzt die Unterschrift und nimmt ohne
    # buttons die Knoepfe weg (kein reply_markup); „message is not modified“ = ok; Grenzen wie bei sendPhoto. disable_notification = ohne Ton.
    $res = Send-Tg '/__telegram/sendPhoto' ('{"chat_id":"4242","photo":"' + $png1 + '","caption":"Frage","disable_notification":true,"buttons":[[{"text":"Ja","data":"q:7:take"}]]}')
    $quiet = "$((@(Get-TgEntries | Where-Object { $_.method -eq 'sendPhoto' }) | Select-Object -Last 1).body.disable_notification)"; $mid = $null; try { $mid = ($res.Body | ConvertFrom-Json).result.message_id } catch { }
    if ($res.Status -eq '200' -and $mid -match '^\d+$' -and $quiet -eq 'true') { Pass "Foto: Antwort traegt result.message_id ($mid), ohne Ton" } else { Fail "Foto message_id/ohne Ton ('$quiet'): $($res.Status) $($res.Body)" }
    $res = Send-Tg '/__telegram/editMessageCaption' ('{"chat_id":"4242","message_id":' + $mid + ',"caption":"<b>Frage</b>\n\n✓ Betrag ge&amp;aendert"}')
    $ed = @(Get-TgEntries | Where-Object { $_.method -eq 'editMessageCaption' }) | Select-Object -Last 1
    if ($res.Status -eq '200' -and $ed -and [string]$ed.body.message_id -eq [string]$mid -and $ed.body.parse_mode -eq 'HTML' -and
        $ed.body.caption -eq "<b>Frage</b>`n`n✓ Betrag ge&amp;aendert" -and -not ($ed.body.PSObject.Properties.Name -contains 'reply_markup')) { Pass 'Unterschrift bearbeitet: HTML, ohne reply_markup (Knoepfe weg)' }
    else { Fail "editMessageCaption: $($res.Status) log=$($ed | ConvertTo-Json -Compress -Depth 8)" }
    $n = @(Get-TgEntries | Where-Object { $_.method -eq 'editMessageCaption' }).Count
    $res = Send-Tg '/__telegram/editMessageCaption' '{"chat_id":"4242","message_id":"x1","caption":"a"}'
    $res2 = Send-Tg '/__telegram/editMessageCaption' '{"chat_id":"4242","message_id":5,"caption":""}'
    $res3 = Send-Tg '/__telegram/editMessageCaption' ('{"chat_id":"4242","message_id":5,"caption":"' + ('a' * 1025) + '"}')
    $res4 = Send-Tg '/__telegram/editMessageCaption' ('{"chat_id":"4242","message_id":5,"caption":"' + ('&amp;' * 1024) + '"}')
    if ($res.Status -eq '400' -and $res2.Status -eq '400' -and $res3.Status -eq '400' -and $res4.Status -eq '200' -and
        @(Get-TgEntries | Where-Object { $_.method -eq 'editMessageCaption' }).Count -eq ($n + 1)) { Pass 'Unterschrift: falsche message_id / leer / ueber 1024 sichtbare Zeichen -> 400; 1024 escapte Zeichen gehen durch' }
    else { Fail "Unterschrift-Grenzen: $($res.Status)/$($res2.Status)/$($res3.Status)/$($res4.Status)" }

    # Liste mit Knoepfen je Nummer: nur die Tastatur wird ersetzt; ohne Knoepfe oder mit sechs Reihen abgelehnt.
    $kb = { param($n) '{"chat_id":"4242","message_id":5,"buttons":[' + ((@('[{"text":"Nr. 2","data":"job:up:7:20260102:0"},{"text":"Nr. 3","data":"job:down:7:20260102:0"}]') * $n) -join ',') + ']}' }
    $codes = @(5, 6, 0 | ForEach-Object { (Send-Tg '/__telegram/editMessageReplyMarkup' (& $kb $_)).Status }) -join '/'
    $ed = @(Get-TgEntries | Where-Object { $_.method -eq 'editMessageReplyMarkup' }); $sentKb = @($ed[0].body.reply_markup.inline_keyboard)
    if ($codes -eq '200/400/400' -and $ed.Count -eq 1 -and $sentKb.Count -eq 5 -and $sentKb[0][1].callback_data -eq 'job:down:7:20260102:0' -and -not $ed[0].body.text) { Pass 'Tastatur ersetzt, Text unberuehrt; ohne Knoepfe oder sechs Reihen -> 400' }
    else { Fail "editMessageReplyMarkup: $codes, $($ed.Count) Aufrufe" }

    $jr = @(Get-UnitJournal $Units.tg)
    if (@($jr | Where-Object { $_.Contains('test-fake-telegram-bot-token') }).Count -eq 0) { Pass 'Bot-Token nie im Journal' } else { Fail 'Bot-Token im Journal' }
    $h = $null
    $hr = Invoke-InC @('curl', '-fsS', 'http://127.0.0.1:8102/__health')
    try { $h = ($hr.Output -join '') | ConvertFrom-Json } catch { }
    if ($h -and $h.telegram.upstream -eq 'http://127.0.0.1:8103' -and $h.telegram.sticker_dir -eq $true) { Pass '/__health meldet Telegram-Upstream + Sticker-Ordner' }
    else { Fail "health: $($hr.Output -join '')" }

    # Produktiver Gateway gesund?
    $h = Get-LlmGatewayHealth -Container $Container
    if ($h -and $h.ok) { Pass "produktiver Gateway gesund (upstream $($h.upstream), static_ttl $($h.static_ttl))" } else { Fail 'produktiver Gateway /__health nicht ok' }

    # (n) Der echte Gateway-Container (nicht eine Wegwerf-Einheit): ein kaputter Body mit Pruefinhalt erreicht sein Log nicht
    # (nur der feste Code parse_error; der Body geht roh an den Upstream weiter, hier die Attrappe des Verbunds, darum nur bei lokalem
    # Upstream); nach einem Neustart liest er seine Umgebung aus gateway.env neu und ist gesund.
    Write-Host '  (n) Verbund: echter Gateway-Container: Pruefinhalt nie im Log, Neustart gesund'
    if (-not ($h -and "$($h.upstream)" -match '^http://127\.0\.0\.1:')) { Fail "echter Gateway hat keinen lokalen Upstream ($($h.upstream)): kein Pruefinhalt gesendet" }
    else {
        $resReal = Send-Gw 8090 '/v1/messages' ('{"model":"x","messages":[{"role":"user","content":"' + $Canary + '"}')
        Restart-TestLlmGateway -Container $Container
        $h2 = Get-LlmGatewayHealth -Container $Container
        $realLog = @((Invoke-Native docker @('logs', $target.Gateway)).Output)
        $canaryLines = @($realLog | Where-Object { $_ -match 'CANARY' }).Count
        if ($h2 -and $h2.ok -and $canaryLines -eq 0 -and (@($realLog) -match '"code":"parse_error"')) { Pass "$($target.Gateway): kaputter Body nur als parse_error geloggt, kein Pruefinhalt; nach Neustart gesund" }
        else { Fail "echter Gateway: Status=$($resReal.Status) health=$($h2 | ConvertTo-Json -Compress) canary-zeilen=$canaryLines" }
    }
} finally {
    if ($Verbose) { Write-Host ((Get-UnitJournal $Units.gw) -join "`n") -ForegroundColor DarkGray }
    Stop-TestUnits; Remove-TestGateway
    Resume-TestTimers -Container $Container
}

Write-Host ''
Write-Host ('-' * 64)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed bestanden, $failed fehlgeschlagen, $skipped uebersprungen." -ForegroundColor $color
exit $failed
