#Requires -Version 7.6
# Workflow-Struktur-/Logik-Lint. Kein LLM, kein Live-Trigger: prueft kritische Workflows,
# die nicht bequem live testbar sind, gegen ihre getrackte Definition.
#
# Schwerpunkt core.sub_error_notify (die systemweite Sicherheitsleine: jeder Prod-Workflow zeigt per
# settings.errorWorkflow darauf). Bricht sie still (Node umbenannt, Telegram-Credential entfernt,
# Verdrahtung kaputt), fallen alle Workflows lautlos aus, kein Alert kommt mehr an. Da der Eingang
# ein n8n errorTrigger ist (feuert nur bei echten Fehlern, nicht via executeWorkflow ansteuerbar),
# prueft das Lint deterministisch die Definition:
#   (1) Struktur: erwartete Nodes/Typen + Verdrahtung On Error -> Load alert texts -> Read LLM status -> Note LLM pause
#       -> Format Message -> Keep for morning -> Kept? -> Send Telegram Alert; die drei Lese-Knoten laufen mit onError=continue + alwaysOutputData (der
#       Alarm haengt nie an DB oder Gateway), Load alert texts ohne Retry
#   (2) Send-Node: chatId gesetzt + Telegram-Credential + appendAttribution:false + Retry On Fail; der Format-Message-Code
#       referenziert execution/workflow/error, escapt _ * ` [ und filtert Harness-Executions (Test Webhook)
#   (3) Format-Message-Logik: der JS-Code baut aus einem synthetischen Error-Payload korrekt die Alert-Nachricht
#       (Workflow, Fehlermeldung, Node) und unterdrueckt eine Harness-Execution (via node ausgefuehrt: lokal installiert
#       oder per Docker) -> faengt Code-Regressions.
#
# Weitere Einzel-Workflows:
#   (HITL-Gate) agent.tool_human_approval: sendAndWait-Node vorhanden, Message escapt _ * ` [ (parse_mode dort fest Markdown).
#   (Karten-Renderer) core.sub_send_chat_prompt: Logik-Test des Codes 'Build prompt' gegen erfundene Karten (via node).
#
# Zusaetzlich Querschnitts-Gesetze ueber alle getrackten Workflows (Fehlerklasse "Prod-Pfad
# crasht, alle Tests gruen"):
#   (4) chat_id-Typsicherheit: Telegram liefert message.chat.id als Zahl, Test-Harnesses
#       uebergeben Strings ('test_...') -> typ-unsichere String-Ops auf chat_id crashen nur
#       produktiv (strict-IF: NodeOperationError "Wrong type ... is a number"; Expression:
#       TypeError .startsWith auf Zahl). Gesetz: jede String-Condition (IF/Switch/Filter) und
#       jede .startsWith-Expression auf chat_id ist String()-gewrappt; der Orchestrator (die
#       Quelle) stringifiziert chat_id in jedem workflowInputs-Binding.
#   (5) Code-Node-Return-Shape: mode=runOnceForEachItem muss ein Einzel-Item { json: {...} }
#       returnen; ein Array-Return [{...}] wirft "A 'json' property isn't an object".
#   (Stickies) jeder Workflow traegt >= 1 Sticky-Note (Workflows sind die primaere Doku, Root-CLAUDE.md);
#       deterministischer Backstop der Prosa-Pflicht.
#   (Sprachmodelle) kein Gemini-Chat-Node; Google-Gemini (Node/Credential/URL) nur im Transkriptions-Tool
#       (Chat-Modelle laufen nur ueber Claude).
#   (Kosten-Kennung) jeder Claude-Aufruf traegt seinen Workflow-Namen fuer den Kosten-Report: Kennzeile vorn in der
#       System-Nachricht (Agent/Kette) bzw. Header x-lifeagents-workflow (Gateway-HTTP-Knoten).
#   (Ausdrucks-Syntax) jeder {{ … }}-Ausdruck in Node-Parametern ist gueltiges JavaScript (via node lokal oder per Docker;
#       in der CI Pflicht, fehlt node dort, failt der Check statt still zu ueberspringen). n8n akzeptiert einen
#       kaputten Ausdruck beim Publish und scheitert erst zur Laufzeit mit "invalid syntax". Auch $fromAI(…)-Ausdruecke:
#       ein "}}" im Beschreibungstext beendet den Ausdruck vorzeitig (z. B. ein JSON-Beispiel in einer Tool-Beschreibung).
#       Ausgenommen nur Code-Nodes (eigenes jsCode).
#   (4c) kein "prototype" in n8n-Ausdruecken (n8n 2.x sperrt es zur Laufzeit).
#   (6) jeder Telegram-Send (ausser resource file/callback) hat appendAttribution=false und retryOnFail (sendMessageDraft ausgenommen).
#   (7) dynamischer Telegram-Text ({{ }}) escapt _ * ` [ (Ausnahmen $tgEscapeAllow/$tgEscapeAllowLike, HTML-Plain-Fallback); kein
#       leeres parse_mode.
#   (8) Connections: jede Quelle/jedes Ziel ist ein Node; main = Array von Arrays (n8n-Import-Form).
#   (9) sendAndWait mit Chat-Bestaetigung: approverIds nicht leer, kein .item-Ausdruck darin.
#   (10) mehrere Chat-Bestaetigungs-Fragen je Workflow nur mit Doppel-Tipp-Schutz '<Frage> (tap check)' (Ausnahme $staleTapExempt).
#   (11) sendAndWait: Wartegrenze limitWaitTime nur unter options (top-level ignoriert n8n).
#   (12) produktive Webhooks (nicht *.test_harness): Pfad ist ein Deploy-Platzhalter __<NAME>_PATH__.
#   (Formatter) Betraege/Daten in Telegram-Texten und in 'Build Approval Summary' ueber Fmt-MoneyJs/Fmt-DateJs; die Summary ist
#       ein object (New-HitlSummary), kein String.
#   (Textkatalog) sichtbare Telegram-Texte ohne Ersatz-Umlaute.
#   (Test-Startpunkt) jeder Cron traegt 'Schedule (cron from config)' und genau einen 'Test run' (executeWorkflowTrigger) mit
#       denselben Kanten.
#   (Naht) kein Workflow traegt die literale workflowId eines Workflows eines fremden Nicht-Core-Pakets.
#   (Begruessung) 'Send welcome new' im Orchestrator hat dieselben callback_data wie core.fn_render_welcome (Reihenfolge).
#   (Frei-SQL) jedes postgresTool mit $fromAI-query traegt den Guard gegen ein fehlendes Argument.
#   (Knoten-Bezug) $('X').first()/last()/all() ohne Ausgangs-Nummer nur, wenn genau ein Ausgang von X zum Knoten fuehrt;
#       sonst waehlt n8n den naechsten Ausgang statisch und liefert still undefined (lib/workflow_lint_node_refs.ps1).
#
# Usage:  .\scripts\workflow_lint.ps1 [-Verbose]
# Voraussetzung: node lokal oder Docker (Node-Abbild in der Hauptversion NODE_MAJOR aus provision.sh, wird bei Bedarf gezogen)
#   fuer (3), den Karten-Renderer und die Ausdrucks-Syntax; fehlt beides, failt der jeweilige Check.
# Exit-Code = Anzahl fehlgeschlagener Checks.
param([switch]$Verbose)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot  = git -C $PSScriptRoot rev-parse --show-toplevel

# Node fuer die JS-Checks (Format-Message-Logik, Ausdrucks-Syntax): installiert (CI-Runner) -> direkt; sonst ueber
# Docker (lokal ohnehin Pflicht fuer db_test) in der Node-Hauptversion, unter der n8n laeuft, damit lokal ein Check statt
# eines stillen Uebersprungs laeuft (ein lokal uebersprungener Check war sonst nur in der CI rot).
# Beide Wege arbeiten nur mit Dateien unter .local/lint_tmp und Repo-relativen Pfaden (im Container = /repo).
. (Join-Path $PSScriptRoot 'lib\version_pins.ps1')
$LintNodeImage = "node:$((Get-RuntimePins $RepoRoot).Node)-alpine"
$LintTmpRel    = '.local/lint_tmp'
$LintNode = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { 'local' } else {
    # Probe darf den Lint nie abbrechen (EAP=Stop + stderr / fehlende docker-CLI), sonst greift der Fehl-Check unten nicht.
    try { $null = & docker info --format '{{.ServerVersion}}' 2>$null; if ($LASTEXITCODE -eq 0) { 'docker' } else { $null } }
    catch { $null }
}
function Invoke-LintNode([string[]]$RelArgs) {
    if ($LintNode -eq 'local') {
        Push-Location $RepoRoot
        try { & node @RelArgs 2>&1 | Out-String } finally { Pop-Location }
    } else {
        $null = & docker image inspect $LintNodeImage 2>$null
        if ($LASTEXITCODE -ne 0) {
            . (Join-Path $PSScriptRoot 'lib\ci_retry.ps1')
            try { Install-DockerImage $LintNodeImage } catch { Write-Host "  [WARN] $($_.Exception.Message)" }   # der Lauf danach meldet den Fehler wie bisher
        }
        & docker run --rm -v "${RepoRoot}:/repo" -w /repo $LintNodeImage node @RelArgs 2>&1 | Out-String
    }
}
function New-LintTmpFile([string]$Ext) {
    $dir = Join-Path $RepoRoot $LintTmpRel
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $name = 'wf_' + [guid]::NewGuid().ToString('N') + $Ext
    @{ Full = (Join-Path $dir $name); Rel = "$LintTmpRel/$name" }
}
. (Join-Path $RepoRoot 'scripts\build\lib\umlaut.ps1')   # Ersatz-Umlaut-Erkennung (Textkatalog)

# Workflow-Quellen: jedes Paket unter packages/<pkg>/workflows/. Get-WfDirs = Such-Liste;
# Resolve-WfPath findet '<id>-<name>.json' ueber alle Dirs (kein hardcodiertes ID-Literal).
function Get-WfDirs {
    $dirs = @()
    foreach ($p in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue)) {
        $w = Join-Path $p.FullName 'workflows'; if (Test-Path $w) { $dirs += $w }
    }
    return @($dirs)
}
function Resolve-WfPath([string]$Name) {
    foreach ($d in (Get-WfDirs)) {
        $hit = Get-ChildItem (Join-Path $d "*-$Name.json") -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}
function Get-AllWfFiles {
    Get-WfDirs | ForEach-Object { Get-ChildItem (Join-Path $_ '*.json') -File -ErrorAction SilentlyContinue } |
        Where-Object { $_.Name -notlike '_*' }
}

$failed = 0
function Check([string]$Name, [scriptblock]$Test) {
    try {
        if (& $Test) { Write-Host "  [PASS] $Name" -ForegroundColor Green }
        else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
    } catch { Write-Host "  [FAIL] $Name -- $($_.Exception.Message)" -ForegroundColor Red; $script:failed++ }
}

Write-Host ""
Write-Host "Workflow-Lint (kritische, nicht-live-testbare Workflows)"
Write-Host ("-" * 60)

# --- core.sub_error_notify ---
Write-Host "core.sub_error_notify (globale Fehler-Sicherheitsleine):"
$enPath = Resolve-WfPath 'core.sub_error_notify'
Check 'Workflow-Datei vorhanden' { [bool]$enPath -and (Test-Path $enPath) }
$en = $null
if ($enPath -and (Test-Path $enPath)) { $en = [System.IO.File]::ReadAllText($enPath, $Utf8NoBom) | ConvertFrom-Json }

if ($en) {
    $nodes = $en.nodes
    $onErr  = $nodes | Where-Object { $_.type -eq 'n8n-nodes-base.errorTrigger' } | Select-Object -First 1
    $fmt    = $nodes | Where-Object { $_.name -eq 'Format Message' } | Select-Object -First 1
    $send   = $nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegram' } | Select-Object -First 1

    Check 'Error-Trigger vorhanden (On Error)'      { $null -ne $onErr }
    Check 'Format-Message-Code-Node vorhanden'      { $null -ne $fmt -and $fmt.type -eq 'n8n-nodes-base.code' }
    Check 'Telegram-Send-Node vorhanden'            { $null -ne $send }
    Check 'Send: chatId gesetzt'                    { $null -ne $send -and -not [string]::IsNullOrWhiteSpace("$($send.parameters.chatId)") }
    Check 'Send: Telegram-Credential gebunden'      { $null -ne $send -and $null -ne $send.credentials.telegramApi.id }
    Check 'Send: appendAttribution=false'           { $null -ne $send -and $send.parameters.additionalFields.appendAttribution -eq $false }
    Check 'Send: Retry On Fail aktiv'               { $null -ne $send -and $send.retryOnFail -eq $true }

    # Verdrahtung On Error -> Load alert texts (Owner-Sprache) -> Format Message -> Send. Der
    # Text-Read darf den Alarm nie aufhalten: onError=continue + alwaysOutputData, kein Retry.
    $c = $en.connections
    $lt = $nodes | Where-Object { $_.name -eq 'Load alert texts' } | Select-Object -First 1
    # Dazwischen die KI-Pause-Erkennung (Read LLM status -> Note LLM pause, beide onError continue + alwaysOutputData).
    Check 'Verdrahtung: On Error -> Load alert texts -> Read LLM status -> Note LLM pause -> Format Message' {
        $c.'On Error'.main[0][0].node -eq 'Load alert texts' -and $c.'Load alert texts'.main[0][0].node -eq 'Read LLM status' -and
        $c.'Read LLM status'.main[0][0].node -eq 'Note LLM pause' -and $c.'Note LLM pause'.main[0][0].node -eq 'Format Message'
    }
    Check 'KI-Pause-Erkennung: onError=continue + alwaysOutputData (der Alarm haengt nie an Gateway oder DB)' {
        @($nodes | Where-Object { $_.name -in @('Read LLM status', 'Note LLM pause') -and $_.onError -eq 'continueRegularOutput' -and $_.alwaysOutputData -eq $true }).Count -eq 2
    }
    Check 'Load alert texts: onError=continue, alwaysOutputData, kein Retry' {
        $null -ne $lt -and $lt.onError -eq 'continueRegularOutput' -and $lt.alwaysOutputData -eq $true -and -not $lt.retryOnFail
    }
    $kp = $nodes | Where-Object { $_.name -eq 'Keep for morning' } | Select-Object -First 1; $dj = "$($fmt.parameters.jsCode)"
    Check 'Ablage fuer den Morgen haelt den Alarm nur mit bestaetigtem ok zurueck, Fehler der Morgen-Nachricht und ihrer Sender nie' {
        "$($c.'Format Message'.main[0][0].node)|$($c.'Keep for morning'.main[0][0].node)|$(@($c.'Kept?'.main[0]).Count)|$($c.'Kept?'.main[1][0].node)" -eq "Keep for morning|Kept?|0|$($send.name)" -and
        $kp.onError -eq 'continueRegularOutput' -and $kp.alwaysOutputData -eq $true -and "$($kp.parameters.query)" -match "'direct' = 'false' THEN core\.fn_morning_note" -and
        @('core.cron_morning', 'core.sub_send_messages', 'core.sub_send_chat_prompt' | Where-Object { -not $dj.Contains("'$_'") }).Count -eq 0
    }

    # Format-Message-Code referenziert die Error-Trigger-Felder (sonst leere/falsche Alerts)
    $js = "$($fmt.parameters.jsCode)"
    Check 'Code referenziert execution + workflow + error.message' {
        $js -match 'execution' -and $js -match 'workflow' -and $js -match 'error'
    }
    # Rohe _ * ` [ (Workflow- und Node-Namen) verschluckt Telegram oder lehnt den Alarm ab ("can't parse entities").
    Check 'Code escapt Markdown-Entities (_ * ` [)' { $js -match 'replace\(/\[_\*' }
    # Abgebrochene Laeufe der Test-Skripte (Root-Trigger 'Test Webhook') duerfen den Owner nie alarmieren.
    Check 'Code filtert Harness-Executions (Test Webhook)' { $js -match 'Test Webhook' }

    # (3) Logik-Test: Format-Message-JS gegen synthetische Payloads ausfuehren (node lokal oder per Docker, Invoke-LintNode).
    if ($LintNode) {
        $tmpF = New-LintTmpFile '.js'; $tmp = $tmpF.Full
        $payload = '{"execution":{"error":{"message":"connection refused"},"lastNodeExecuted":"Finance Agent","url":"https://n8n.example/exec/1"},"workflow":{"name":"agent.finance"}}'
        # Harness-Payload: Root-Trigger = Test Webhook -> muss unterdrueckt werden (leeres Array).
        $payloadH = '{"execution":{"error":{"message":"This operation was aborted"},"lastNodeExecuted":"Finance Agent","executionContext":{"triggerNode":{"name":"Test Webhook","type":"n8n-nodes-base.webhook"}}},"workflow":{"name":"agent.finance"}}'
        # Fakes fuer $('On Error') und $('Load alert texts'); dessen Texte leer -> englische Ersatztexte wie bei einem DB-Ausfall.
        $script = "const __p = $payload;`nconst __h = $payloadH;`n" +
                  "const fn = (`$input, `$) => {`n$js`n};`n" +
                  "const mk = (p) => ({ item: { json: p }, all: () => [ { json: p } ], first: () => ({ json: p }) });`n" +
                  "const mkS = (p) => (n) => (n === 'On Error' ? mk(p) : { item: { json: {} }, all: () => [ { json: {} } ], first: () => ({ json: {} }) });`n" +
                  "const out = fn(mk(__p), mkS(__p));`nconst item = Array.isArray(out) ? out[0] : out;`nprocess.stdout.write(item.json.text);`n" +
                  "const outH = fn(mk(__h), mkS(__h));`nconst n = Array.isArray(outH) ? outH.length : 1;`nprocess.stdout.write('|HARNESS_SUPPRESSED=' + (n === 0 ? 'OK' : 'NO'));"
        [System.IO.File]::WriteAllText($tmp, $script, $Utf8NoBom)
        $out = ''
        try { $out = Invoke-LintNode @($tmpF.Rel) } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
        if (-not ($out -match 'HARNESS_SUPPRESSED')) { Write-Host "    node-Ausgabe: $out" -ForegroundColor DarkGray }
        if ($Verbose) { Write-Host "    Format-Output:`n$out" -ForegroundColor DarkGray }
        Check 'Logik: Output enthaelt Workflow-Name'    { $out -match 'agent\.finance' }
        Check 'Logik: Output enthaelt Fehlermeldung'    { $out -match 'connection refused' }
        Check 'Logik: Output enthaelt fehlerhaften Node'{ $out -match 'Finance Agent' }
        Check 'Logik: Harness-Execution wird unterdrueckt' { $out -match 'HARNESS_SUPPRESSED=OK' }
    } else {
        Check 'Logik: node lokal oder Docker verfuegbar (sonst liefe der Format-Message-Logik-Test nicht)' { $false }
    }
}

# --- agent.tool_human_approval (HITL-Gate) ---
# Das Gate hat keinen Test-Bypass; alle Tiers loesen die echte Karte ueber das abgefangene Mock-Telegram auf (hitl_gate_test,
# hitl_card_test). Hier nur die statische Definition: die Text-Fassung (core.sub_hitl_send) geht mit Telegrams Legacy-Markdown raus und
# muss die 4 Entities (_ * ` [) escapen, sonst crasht jede Karte mit rohen Underscores (DB-Werte/Nutzerdaten) mit "can't parse entities".
Write-Host ""
Write-Host "agent.tool_human_approval (HITL-Gate):"
$gatePath = Resolve-WfPath 'agent.tool_human_approval'
Check 'Workflow-Datei vorhanden' { [bool]$gatePath -and (Test-Path $gatePath) }
if ($gatePath -and (Test-Path $gatePath)) {
    $gate = [System.IO.File]::ReadAllText($gatePath, $Utf8NoBom) | ConvertFrom-Json
    Check 'fuenf wartende Karten (New-HitlCardWait) und die Einweg-Info an den Owner' {
        @($gate.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.wait' -and $_.parameters.resume -eq 'webhook' }).Count -eq 5 -and
        @($gate.nodes | Where-Object { $_.parameters.workflowId.cachedResultName -eq 'core.sub_hitl_send' }).Count -eq 6
    }
    $sendWf = [System.IO.File]::ReadAllText((Resolve-WfPath 'core.sub_hitl_send'), $Utf8NoBom) | ConvertFrom-Json
    Check 'Text-Fassung der Karte escapt Markdown-Entities (_ * ` [) an jedem Text-Send' {
        $txt = @($sendWf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegram' })
        $txt.Count -eq 3 -and @($txt | Where-Object { "$($_.parameters.text)" -notmatch 'replace\(/\[_\*' }).Count -eq 0
    }
}

# --- core.sub_send_chat_prompt (Karten der offenen Frage) ---
# Logik-Test des ausgelieferten Renderers ('Build prompt' = Get-CardRenderJs) gegen erfundene Karten in der Form von
# core.fn_render_prompt (Themen-Karte, Pruefpunkt, Antwort-Knoepfe, Rechnung): HTML-Form, Escaping jedes Werts, Knopf-Form,
# Laengengrenze 4096, Rueckfrage, veraltete Knoepfe. Kein Telegram, keine DB.
Write-Host ""
Write-Host "core.sub_send_chat_prompt (Karten-Renderer):"
$promptPath = Resolve-WfPath 'core.sub_send_chat_prompt'
Check 'Workflow-Datei vorhanden' { [bool]$promptPath -and (Test-Path $promptPath) }
if ($promptPath -and (Test-Path $promptPath) -and $LintNode) {
    $pw = [System.IO.File]::ReadAllText($promptPath, $Utf8NoBom) | ConvertFrom-Json
    $pjs = "$(($pw.nodes | Where-Object { $_.name -eq 'Build prompt' } | Select-Object -First 1).parameters.jsCode)"
    $fixture = @'
const v1 = { lines: [
  { kind: 'head', text: 'Teil 3 von 9 · Notgroschen' },
  { kind: 'quote', text: 'Stand heute, aus deinen Daten' }, { kind: 'quote', text: 'Tagesgeld: 6.200 €' },
  { kind: 'label', text: 'Das halten wir fest:' },
  { kind: 'text', text: 'Der Notgroschen soll 3 Monatsausgaben decken. <script>&' },
  { kind: 'expand', title: 'Warum?', text: 'Weil unerwartete Ausgaben kommen k\u00f6nnen.' },
  { kind: 'hint', text: 'Etwas anders? Schreib es mir einfach.' },
  { kind: 'bogus', text: 'Unbekannte Art' }, { kind: 'text', text: '' } ] };
const v3 = { lines: [ { kind: 'row', text: 'Einnahmen: 3.400 €' }, { kind: 'row', text: 'minus Alltag: 1.400 €' },
  { kind: 'total', text: 'Bleibt: 150 €' }, { kind: 'warning', text: 'Knapp' }, { kind: 'warning', text: '\u26a0\ufe0f Schon markiert' },
  { kind: 'list', items: [ { state: 'done', text: 'Sparziel' }, { state: 'current', text: 'Sparplan' }, { state: 'open', text: 'Dauerauftrag' } ] } ] };
const row = (n, id) => Array.from({ length: n }, (_, i) => ({ text: 'B' + i, data: 'q:' + id + ':k' + i }));
const run = (start, j) => (new Function('$json', '$', __CODE__))(j, () => ({ first: () => ({ json: start }) })).json;
const out = {};
const a = run({ chat_id: '42' }, { r: JSON.stringify({ ok: true, send: true, prompt_id: 17, card: v1, buttons: [ row(2, 17) ] }) });
Object.assign(out, { v1: a.html, v1shape: a.shape, v1b: a.buttons, v1send: a.send });
out.v2shape = run({ chat_id: '42' }, { r: JSON.stringify({ send: true, prompt_id: 18, card: v1, buttons: row(3, 18).map((b) => [b]) }) }).shape;
out.oddshape = run({ chat_id: '42' }, { r: JSON.stringify({ send: true, prompt_id: 19, card: v1, buttons: [ row(2, 19), row(2, 19) ] }) }).shape;
out.v3 = run({ chat_id: '42' }, { r: JSON.stringify({ send: true, prompt_id: 20, card: v3, buttons: [] }) }).html;
const long = run({ chat_id: '42' }, { r: JSON.stringify({ send: true, prompt_id: 21, card: { lines: [ { kind: 'head', text: 'Kopf' }, { kind: 'text', text: 'Wort '.repeat(1200) } ] }, buttons: [] }) });
Object.assign(out, { longLen: long.html.length, longHead: long.html.indexOf('<b>Kopf</b>') === 0, longShape: long.shape });
const ch = run({ chat_id: '42', choice_json: JSON.stringify({ prompt_id: 22, text: 'Welches Ziel? <b>', buttons: [ row(3, 22) ] }), send_next: 'false' }, { r: JSON.stringify({ send: false }) });
Object.assign(out, { choice: ch.html, choiceShape: ch.shape, choiceId: ch.id });
const e = run({ chat_id: '42', note_text: 'Was soll anders sein?' },
  { r: JSON.stringify({ send: false, stale: [ { message_id: 5, card: { lines: [ { kind: 'head', text: 'Alt' } ] } } ] }) });
Object.assign(out, { note: e.note_html, esend: e.send, stale: e.stale });
out.broken = run({ chat_id: '42' }, { r: 'kaputt' }).send;
process.stdout.write(JSON.stringify(out));
'@
    $tmpF = New-LintTmpFile '.js'
    [System.IO.File]::WriteAllText($tmpF.Full, $fixture.Replace('__CODE__', ($pjs | ConvertTo-Json -Compress)), $Utf8NoBom)
    $raw = ''
    try { $raw = Invoke-LintNode @($tmpF.Rel) } finally { Remove-Item $tmpF.Full -ErrorAction SilentlyContinue }
    $o = $null; try { $o = $raw | ConvertFrom-Json } catch { Write-Host "    node-Ausgabe: $raw" -ForegroundColor DarkGray }
    if ($Verbose -and $o) { Write-Host "    V1:`n$($o.v1)`n    V3:`n$($o.v3)" -ForegroundColor DarkGray }
    Check 'Renderer: Kopf fett, Zitat-Zeilen in einem Block ohne Leerzeile davor/danach' {
        $o -and $o.v1.StartsWith("<b>Teil 3 von 9 · Notgroschen</b>`n<blockquote>Stand heute, aus deinen Daten`nTagesgeld: 6.200 €</blockquote>`n<b>Das halten wir fest:</b>")
    }
    Check 'Renderer: Modell-Text escapt (& < >)'           { $o -and $o.v1.Contains('&lt;script&gt;&amp;') -and -not $o.v1.Contains('<script>') }
    Check 'Renderer: Warum aufklappbar'                     { $o -and $o.v1.Contains("<blockquote expandable><b>Warum?</b>`nWeil unerwartete") }
    Check 'Renderer: Hinweis kursiv, unbekannte Art als Absatz, leere Zeile entfaellt' { $o -and $o.v1.Contains('<i>Etwas anders?') -and $o.v1.EndsWith("`n`nUnbekannte Art") }
    Check 'Renderer: Knopf-Form 2 in einer Reihe, Daten unveraendert' { $o -and $o.v1shape -eq '2' -and $o.v1b[1].data -eq 'q:17:k1' -and $o.v1send -eq $true }
    Check 'Renderer: je ein Knopf pro Reihe; unbekannte Form -> je einer pro Reihe, hoechstens drei' { $o -and $o.v2shape -eq '1+1+1' -and $o.oddshape -eq '1+1+1' }
    Check 'Renderer: Rechnung (Zeilen ohne Leerzeile, Summe fett, Warnung, Liste mit Marken)' {
        $o -and $o.v3.StartsWith("Einnahmen: 3.400 €`nminus Alltag: 1.400 €`n`n<b>Bleibt: 150 €</b>") -and $o.v3.Contains('⚠️ Knapp') -and $o.v3.Contains("

⚠️ Schon markiert") -and $o.v3.EndsWith("✅ Sparziel`n▶️ Sparplan`n◻️ Dauerauftrag")
    }
    Check 'Renderer: lange Karte <= 4096, Kopf bleibt, ohne Knoepfe' { $o -and $o.longLen -le 4096 -and $o.longLen -gt 3000 -and $o.longHead -and $o.longShape -eq '' }
    Check 'Renderer: Antwort-Knoepfe haengen an der Berater-Antwort (escapt)' { $o -and $o.choice -eq 'Welches Ziel? &lt;b&gt;' -and $o.choiceShape -eq '3' -and $o.choiceId -eq 22 }
    Check 'Renderer: Rueckfrage escapt, veraltete Karte ohne Knoepfe, nichts Neues gesendet' {
        $o -and $o.note -eq 'Was soll anders sein?' -and $o.esend -eq $false -and @($o.stale).Count -eq 1 -and $o.stale[0].html -eq '<b>Alt</b>'
    }
    Check 'Renderer: kaputte DB-Antwort -> nichts senden, kein Absturz' { $o -and $o.broken -eq $false }
} elseif ($promptPath -and -not $LintNode) {
    Check 'Renderer: node lokal oder Docker verfuegbar' { $false }
}

. (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')   # Ausnahmelisten aus scripts/build/<lint>_allowlist.json
. (Join-Path $PSScriptRoot 'lib\workflow_lint_hitl_card.ps1')   # Bestaetigungs-Karten nur ueber New-HitlCardWait
. (Join-Path $PSScriptRoot 'lib\workflow_lint_node_refs.ps1')   # Falle $('X').first() ohne Ausgangs-Nummer
. (Join-Path $PSScriptRoot 'lib\workflow_lint_show_list.ps1')   # Chat-Renderer: agent.tool_show_list + Knopf-Ausgang core.sub_mark_tapped

# --- Querschnitts-Gesetze (alle getrackten Workflows) ---
Write-Host ""
Write-Host "Querschnitt (alle Workflows): chat_id-Typsicherheit + Code-Node-Return-Shape:"

# Rekursive Walker: (a) alle Condition-Objekte (IF/Switch/Filter: leftValue+operator),
# (b) alle String-Werte der Node-Parameter.
function Get-ConditionObject($obj) {
    if ($null -eq $obj -or $obj -is [string] -or $obj -is [System.ValueType]) { return }
    if ($obj -is [System.Management.Automation.PSCustomObject]) {
        if ($obj.PSObject.Properties['leftValue'] -and $obj.PSObject.Properties['operator']) { $obj }
        foreach ($p in $obj.PSObject.Properties) { Get-ConditionObject $p.Value }
        return
    }
    if ($obj -is [System.Collections.IEnumerable]) { foreach ($e in $obj) { Get-ConditionObject $e } }
}
function Get-StringValue($obj) {
    if ($null -eq $obj) { return }
    if ($obj -is [string]) { $obj; return }
    if ($obj -is [System.ValueType]) { return }
    if ($obj -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $obj.PSObject.Properties) { Get-StringValue $p.Value }
        return
    }
    if ($obj -is [System.Collections.IEnumerable]) { foreach ($e in $obj) { Get-StringValue $e } }
}

# Rohe (unformatierte) Betraege/Daten in einer nutzersichtbaren Nachricht/Summary-Expression erkennen:
# Geld = eine Geld-Feld-Referenz (.amount/.balance/..., geschlossenes Vokabular, nicht .shares/.count/IDs) ohne
# die Formatter-Signatur toLocaleString( (Fmt-MoneyJs). Datum = eine *_date/period_*-Referenz ohne die Signatur
# toLocaleDateString( (Fmt-DateJs, Intl im Empfaenger-Locale). Feld-Vokabular statt Blind-"+ zahl +", damit
# Stueckzahlen/IDs nicht false-positiven; das 'EUR'-Fallback des Formatters ist durch toLocaleString gedeckt.
function Test-RawMoneyDate([string]$Text) {
    if ($Text -notmatch '\{\{') { return $false }
    $moneyRef = $Text -match '\.(?:amount|balance|annual_premium|premium|principal|monthly_annuity|annuity|target_amount|current_amount|monthly_savings_rate|savings_rate|market_value|net_worth|price_per_share|order_fee|opening_balance|plan_amount|computed|actual_amount|shortfall)\b'
    $rawMoney = ($moneyRef -and ($Text -notmatch 'toLocaleString\('))
    $rawDate  = (($Text -match '\.(?:\w+_date|period_end|period_start|value_date|due_date)\b') -and ($Text -notmatch 'toLocaleDateString\('))
    return ($rawMoney -or $rawDate)
}

$ORCH_ID = 'A6iPk9ezRzKzLbTj'
$vNodeRef = @(); $vChatCond = @(); $vChatExpr = @(); $vExprProto = @(); $vCodeShape = @(); $vSrcBind = @(); $vWebhookPath = @()
$vTgAttr = @(); $vTgRetry = @(); $vTgEscape = @(); $vConnRef = @(); $vConnShape = @(); $vCronTestRun = @(); $vTgFmt = @(); $vNoSticky = @(); $vTgApprover = @(); $vStaleTap = @(); $vHitlStruct = @(); $vUmlaut = @(); $vTgWaitLimit = @(); $vTgEmptyParse = @(); $vTgPhotoProtect = @(); $vTgCaptionEdit = @(); $vTgPhotoOk = @()
# Bildunterschrift bearbeiten (Relay editMessageCaption) nur in den Workflows der offenen Frage mit Bild: der Knopf-Ausgang und der
# Versand mit veralteten Knoepfen; die uebrigen Bild-Karten bleiben nach einem Tipp bewusst unveraendert (Owner-Entscheid).
$CaptionEditWorkflows = @('core.sub_mark_tapped', 'core.sub_send_chat_prompt')
function Test-CaptionEditViolation([string]$WfName, $Node) {
    return ($Node.type -eq 'n8n-nodes-base.httpRequest' -and "$($Node.parameters.url)" -match '/__telegram/editMessageCaption' -and $CaptionEditWorkflows -notcontains $WfName)
}
# Foto ueber das Relay: Erfolg nur, wenn der Gateway 200 mit body.ok === true meldet (New-TelegramPhotoSendChain). Ausgang [0] muss
# allein in ein IF mit genau dieser Pruefung fuehren, Ausgang [1] (keine Antwort) belegt sein; sonst gilt ein 502 still als gesendet.
$PhotoOkJs = '={{ Number($json.statusCode) === 200 && ($json.body || {}).ok === true }}'
function Test-PhotoOkViolation($Wf, $Node) {
    if (-not ($Node.type -eq 'n8n-nodes-base.httpRequest' -and "$($Node.parameters.url)" -match '/__telegram/sendPhoto$')) { return $false }
    $out = $Wf.connections.($Node.name).main
    $ok = @(@($out)[0] | Where-Object { $_ }); $err = @(@($out)[1] | Where-Object { $_ })
    if ($ok.Count -eq 0 -or $err.Count -eq 0) { return $true }
    foreach ($e in $ok) {
        $t = @($Wf.nodes | Where-Object { $_.name -eq $e.node })[0]
        $c = @($t.parameters.conditions.conditions)
        if (-not $t -or $t.type -ne 'n8n-nodes-base.if' -or $c.Count -ne 1 -or "$($c[0].leftValue)" -ne $PhotoOkJs) { return $true }
    }
    $false
}
# Ausnahmen vom Stale-Tap-Guard (10), je mit Grund:
$staleTapExempt = Get-LintAllowNames 'workflow_lint' 'staleTapExempt'

# (6/7) Telegram-Gesetze: jeder Send (nicht nur error_notify/Gate) braucht appendAttribution=false
# + retryOnFail; jeder dynamische Text ({{...}}) muss die 4 Legacy-Markdown-Entities escapen
# (parse_mode: sendAndWait hartkodiert 'Markdown', sendMessage wirksamer Default -> "can't parse
# entities"-Klasse). Neue Sends entstehen nur via New-TelegramSendNode/-SendAndWaitNode
# (lib/build_helpers.ps1) und erfuellen das strukturell; dieser Lint ist der Backstop.
# Escape-Allowlist (bewusst unescapte dynamische Texte, je mit Grund):
$tgEscapeAllow = Get-LintAllowNames 'workflow_lint' 'tgEscapeAllow'
# Muster-Allowlist: die build-time pro Paket generierten Relay-Ketten (New-TelegramRelayChain, Text im
# '<Name> split'-Code-Node HTML-escapt, parse_mode=HTML); ein neues Paket dockt an, ohne dass diese Liste editiert
# werden muss. 'Relay onboarding *' = Onboarding-Arme (inkl. cb); 'Relay command *' = Command-Arme (/notfall).
$tgEscapeAllowLike = Get-LintAllowNames 'workflow_lint' 'tgEscapeAllowLike'
# Formatter-Allowlist (bewusst unformatierte Betraege/Daten in einer Nachricht/Summary, je mit Grund; Form +
# Key-Konvention 'wf :: node' wie $tgEscapeAllow). Leer = jede Geld-/Datums-Anzeige muss Fmt-MoneyJs/Fmt-DateJs nutzen.
$tgFmtAllow = Get-LintAllowNames 'workflow_lint' 'tgFmtAllow'
$tgFmtAllowLike = Get-LintAllowNames 'workflow_lint' 'tgFmtAllowLike'

foreach ($wfFile in (Get-AllWfFiles)) {
    $w = [System.IO.File]::ReadAllText($wfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($h in (Find-NodeRefBranchTraps $w)) { $vNodeRef += "$($w.name) :: $h" }
    # (Stickies) Workflows sind die Doku: jeder Workflow traegt >= 1 Sticky-Note (Ueberblick), deterministischer
    # Backstop der Sticky-Pflicht (Root-CLAUDE.md, Arbeitsweise).
    if (@($w.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.stickyNote' }).Count -eq 0) { $vNoSticky += "$($w.name)" }
    foreach ($n in $w.nodes) {
        if ($n.type -eq 'n8n-nodes-base.stickyNote') { continue }

        # (4a) String-Conditions auf chat_id ohne String()-Wrap (strict-IF crasht bei Zahl)
        foreach ($c in (Get-ConditionObject $n.parameters)) {
            $lv = "$($c.leftValue)"
            if ($c.operator.type -eq 'string' -and $lv -match 'chat_id|chat\.id' -and $lv -notmatch 'String\(') {
                $vChatCond += "$($w.name) :: $($n.name)"
            }
        }

        # (4b) .startsWith-Expressions auf chat_id ohne String()-Wrap (TypeError bei Zahl)
        foreach ($s in (Get-StringValue $n.parameters)) {
            if ($s -match 'chat_id' -and $s -match '\.startsWith\(' -and $s -notmatch 'String\(') {
                $vChatExpr += "$($w.name) :: $($n.name)"
            }
            # (4c) n8n-Ausdruecke ({{ }}) duerfen das Wort "prototype" nicht enthalten: n8n 2.x bricht sie zur Laufzeit
            # mit 'Cannot access "prototype" due to security concerns' ab (Code-Nodes sind nicht betroffen).
            if ($s.StartsWith('=') -and $s.Contains('{{') -and $s -match 'prototype') {
                $vExprProto += "$($w.name) :: $($n.name)"
            }
        }

        # (Textkatalog) sichtbare deutsche Texte mit echten Umlauten: jede Telegram-Textquelle (Literal bzw. die
        # String-Literale eines Ausdrucks; Knoten-Referenzen zaehlen nicht): Nachricht, Caption, Toast, Knoepfe, Popup.
        if ($n.type -eq 'n8n-nodes-base.telegram') {
            $tp = $n.parameters
            $vis = @($tp.text, $tp.message, $tp.caption, $tp.additionalFields.caption, $tp.additionalFields.text,
                     $tp.unauthorizedReplyText, $tp.approvalOptions.values.approveLabel, $tp.approvalOptions.values.disapproveLabel)
            foreach ($row in @($tp.inlineKeyboard.rows)) { foreach ($b in @($row.row.buttons)) { $vis += $b.text } }
            foreach ($t in $vis) {
                if (-not $t) { continue }
                $s = [string]$t
                $parts = if ($s.StartsWith('=')) { Get-JsStringLiteral $s } else { @($s) }
                foreach ($x in $parts) {
                    $h = @(Find-UmlautSubstitute $x)
                    if ($h.Count) { $vUmlaut += "$($w.name) :: $($n.name) ($($h -join ', '))" }
                }
            }
        }

        # (12) Produktiver Webhook (Mini-App, docs/package-contract.md §3.12): der Pfad ist ein Deploy-Platzhalter
        # __<NAME>_PATH__ (deploy_workflows.sh setzt die Adresse je Instanz ein), nie ein Literal im oeffentlichen Repo;
        # Test-Harnesses (*.test_harness, nur Test-Instanzen) sind ausgenommen. Builder: New-WebhookNode.
        if ($n.type -eq 'n8n-nodes-base.webhook' -and "$($w.name)" -notlike '*.test_harness' -and
            "$($n.parameters.path)" -notmatch '^__[A-Z][A-Z0-9_]*_PATH__$') {
            $vWebhookPath += "$($w.name) :: $($n.name)"
        }

        # (5) runOnceForEachItem-Code-Node darf kein Array returnen
        if ($n.type -eq 'n8n-nodes-base.code' -and $n.parameters.mode -eq 'runOnceForEachItem' -and
            "$($n.parameters.jsCode)" -match 'return\s*\[') {
            $vCodeShape += "$($w.name) :: $($n.name)"
        }

        if (Test-CaptionEditViolation $w.name $n) { $vTgCaptionEdit += "$($w.name) :: $($n.name)" }
        if (Test-PhotoOkViolation $w $n) { $vTgPhotoOk += "$($w.name) :: $($n.name)" }

        # (6) Telegram-Sends: appendAttribution=false (sendAndWait: options, sonst additionalFields)
        #     + retryOnFail; (7) dynamischer Text/Message escapt Markdown-Entities (oder Allowlist).
        #     resource 'file' (Vision-Download) und 'callback' (answerCallbackQuery: kein Message-Body,
        #     keine Attribution/kein parse_mode -> Toast-Text plain <=200 Zeichen) sind ausgenommen.
        #     operation 'sendMessageDraft' (New-TelegramDraftNode, "Bot denkt nach"-Platzhalter) ist nur von Attribution
        #     und Retry ausgenommen (keine Nachricht, bewusst ohne Retry + onError=continue); Text-Escape/Formatter gelten.
        if ($n.type -eq 'n8n-nodes-base.telegram' -and "$($n.parameters.resource)" -notin @('file','callback')) {
            $key = "$($w.name) :: $($n.name)"
            $isSAW = ("$($n.parameters.operation)" -eq 'sendAndWait')
            $isDraft = ("$($n.parameters.operation)" -eq 'sendMessageDraft')
            # sendDocument traegt seinen Text nicht in .text, sondern in additionalFields.caption
            # (New-TelegramSendDocumentNode, Notfallmappe-Egress); sonst prueft der Escape-Check die
            # Caption gar nicht. Attribution/Retry sind node-unabhaengig.
            $isDoc = ("$($n.parameters.operation)" -eq 'sendDocument')
            # Fotos nur ueber New-TelegramSendPhotoNode (Grund im Kopf des Helfers): ein nativer sendPhoto ist immer ein Verstoss.
            if ("$($n.parameters.operation)" -eq 'sendPhoto') { $vTgPhotoProtect += $key }
            $attr = if ($isSAW) { $n.parameters.options.appendAttribution } else { $n.parameters.additionalFields.appendAttribution }
            if ($attr -ne $false -and -not $isDraft) { $vTgAttr += $key }
            if ($n.retryOnFail -ne $true -and -not $isDraft) { $vTgRetry += $key }
            $txt = if ($isSAW) { "$($n.parameters.message)" } elseif ($isDoc) { "$($n.parameters.additionalFields.caption)" } else { "$($n.parameters.text)" }
            # Der Plain-Fallback sendet parse_mode='HTML' mit &/</> als Entities; Legacy-Markdown-Entities
            # sind dort bedeutungslos, Escaping gegenstandslos -> ausgenommen. Ein leeres parse_mode ist verboten:
            # n8n macht daraus still 'Markdown', der "Plain"-Send crasht dann wie der Primary.
            $af = $n.parameters.additionalFields
            if ($af -and $af.PSObject.Properties['parse_mode'] -and "$($af.parse_mode)" -eq '') { $vTgEmptyParse += $key }
            $isPlain = ($af -and "$($af.parse_mode)" -eq 'HTML' -and $txt -match "replace\(/</g, '&lt;'\)")
            if ($txt -match '\{\{' -and $txt -notmatch 'replace\(/\[_\*' -and -not $isPlain -and $tgEscapeAllow -notcontains $key `
                -and -not ($tgEscapeAllowLike | Where-Object { $key -like $_ })) {
                $vTgEscape += $key
            }
            # (9) Bestaetigen im Chat: ein sendAndWait mit chatApproval (Deploy-Platzhalter oder true) braucht
            #     nicht-leere approverIds (leer = jeder darf bestaetigen) und keinen .item-Ausdruck darin (im
            #     Webhook-Kontext ohne Item-Index ausgewertet); Backstop zu New-TelegramSendAndWaitNode.
            if ($isSAW -and ($n.parameters.chatApproval -eq $true -or "$($n.parameters.chatApproval)" -eq '__HITL_CHAT_APPROVAL__')) {
                $ap = "$($n.parameters.approverIds)"
                if ([string]::IsNullOrWhiteSpace($ap) -or $ap -match '\.item\b') { $vTgApprover += $key }
            }
            # (11) Wartegrenze nur unter options: Telegram liest options.limitWaitTime (configureWaitTillDate), ein
            #      top-level limitWaitTime wird still ignoriert -> Karte wartet unbegrenzt; Backstop zu New-TelegramSendAndWaitNode.
            if ($isSAW -and $n.parameters.PSObject.Properties['limitWaitTime']) { $vTgWaitLimit += $key }
            # Formatter-Zwang: rohe Betraege/Daten in der Telegram-Nachricht -> Fmt-MoneyJs/Fmt-DateJs.
            if ((Test-RawMoneyDate $txt) -and $tgFmtAllow -notcontains $key `
                -and -not ($tgFmtAllowLike | Where-Object { $key -like $_ })) {
                $vTgFmt += $key
            }
        }

        # HITL-Summary-Set-Node 'Build Approval Summary': die Summary ist strukturiert (New-HitlSummary,
        # Zuweisung summary vom Typ object); das Gate rendert sie je Empfaenger-Sprache, Betraege/Daten formatiert Intl.
        # (a) eine String-Summary ist verboten; (b) ein Geld-/Datums-Feld darf nicht als roher
        # kind 'text'-Wert stehen (dann fehlte die Formatierung), Feld-Vokabular wie Test-RawMoneyDate.
        if ($n.type -eq 'n8n-nodes-base.set' -and "$($n.name)" -eq 'Build Approval Summary') {
            $skey = "$($w.name) :: $($n.name)"
            $asg = @($n.parameters.assignments.assignments | Where-Object { $_.name -eq 'summary' })
            if ($asg.Count -ne 1 -or "$($asg[0].type)" -ne 'object') { $vHitlStruct += $skey }
            foreach ($a in $asg) {
                # zwei Schreibweisen: New-HitlLine "kind: 'text', value: (<expr>)" und -LinesExpr-JS "kind: 'text', value: <expr>"
                $pat = "kind: 'text', value: (?:\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)|([^,}\r\n]+))"
                foreach ($m in [regex]::Matches("$($a.value)", $pat)) {
                    $inner = '{{ ' + $(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }) + ' }}'
                    if ((Test-RawMoneyDate $inner) -and $tgFmtAllow -notcontains $skey `
                        -and -not ($tgFmtAllowLike | Where-Object { $skey -like $_ })) { $vTgFmt += $skey }
                }
            }
        }

        # (4c) Quelle: Orchestrator stringifiziert chat_id in jedem workflowInputs-Binding
        if ($w.id -eq $ORCH_ID -and $n.parameters.PSObject.Properties['workflowInputs']) {
            $bind = $n.parameters.workflowInputs.value
            if ($bind -and $bind.PSObject.Properties['chat_id'] -and $bind.chat_id -is [string] -and
                $bind.chat_id -match '^=\{\{' -and $bind.chat_id -notmatch 'String\(') {
                $vSrcBind += "$($w.name) :: $($n.name)"
            }
        }
    }

    # (10) Mehrere Chat-Bestaetigungs-Fragen in EINEM Workflow: n8n bindet einen Tipp an die Execution, nicht an die
    #      Nachricht -> ein Doppel-Tipp beantwortete die naechste wartende Frage. Jede Frage braucht dann den Guard
    #      New-StaleTapGuard (Folge-Node '<Frage> (tap check)'). Ausnahme mit Grund: $staleTapExempt.
    $chatAsks = @($w.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegram' -and "$($_.parameters.operation)" -eq 'sendAndWait' -and `
        ($_.parameters.chatApproval -eq $true -or "$($_.parameters.chatApproval)" -eq '__HITL_CHAT_APPROVAL__') })
    if ($chatAsks.Count -ge 2 -and $staleTapExempt -notcontains "$($w.name)") {
        foreach ($a in $chatAsks) {
            $next = @(); try { $next = @($w.connections."$($a.name)".main | ForEach-Object { $_ } | ForEach-Object { $_.node }) } catch { }
            if ($next -notcontains "$($a.name) (tap check)") { $vStaleTap += "$($w.name) :: $($a.name)" }
        }
    }

    # (8) Connection-Konsistenz: jede Connection-Quelle und jedes -Ziel referenziert einen existierenden Node.
    #     n8n import:workflow lehnt sonst den ganzen Workflow ab (z. B. ein build-time generierter Dispatch-Arm,
    #     dessen Nodes nicht ins $nodes-Array gemerged wurden; build.ps1 validiert das nicht). Generisch ueber
    #     alle Workflows, faengt die Klasse pre-push (gratis) statt erst beim Deploy.
    $nodeNames = @($w.nodes | ForEach-Object { $_.name })
    if ($w.connections) {
        foreach ($srcProp in $w.connections.PSObject.Properties) {
            if ($nodeNames -notcontains $srcProp.Name) { $vConnRef += "$($w.name) :: Quelle '$($srcProp.Name)'" }
            foreach ($ctypeProp in $srcProp.Value.PSObject.Properties) {
                # Form: main = Array von Ausgaengen, jeder Ausgang ein Array (auch leer). Ein Ein-Element-Array, das
                # PowerShell beim Build zu einem Objekt entpackt, lehnt n8n import:workflow ab ("main[0] Expected array,
                # received object"; New-TelegramRelayChain) -> hier gratis statt erst beim Deploy.
                if ($ctypeProp.Value -isnot [System.Array]) { $vConnShape += "$($w.name) :: '$($srcProp.Name)'.$($ctypeProp.Name) ist kein Array" }
                else { $oi = 0; foreach ($o in $ctypeProp.Value) { if ($null -ne $o -and $o -isnot [System.Array]) { $vConnShape += "$($w.name) :: '$($srcProp.Name)'.$($ctypeProp.Name)[$oi] ist kein Array" }; $oi++ } }
                foreach ($outputs in $ctypeProp.Value) {
                    foreach ($c in $outputs) {
                        if ($c -and $c.node -and $nodeNames -notcontains $c.node) {
                            $vConnRef += "$($w.name) :: Ziel '$($c.node)' (von '$($srcProp.Name)')"
                        }
                    }
                }
            }
        }
    }
    # (Test-Startpunkt) Jeder Cron (Name *.cron_* oder Zeitplan-Knoten) traegt genau einen 'Test run' (executeWorkflowTrigger
    # ueber Build-Trigger, nie passthrough) mit denselben Kanten wie der Zeitplan (Build-Workflow) -> cron_text_test und
    # hitl_gate_test starten ihn ueber core.cron_run.test_harness. Ein Cron mit anders benanntem Zeitplan-Knoten bekaeme
    # keinen Einstieg und fiele sonst erst als Timeout im Test auf.
    if (($w.name -match '\.cron_' -and $w.name -notlike '*.test_harness') -or $nodeNames -contains 'Schedule (cron from config)') {
        $tr = @($w.nodes | Where-Object { $_.name -eq 'Test run' })
        if ($nodeNames -notcontains 'Schedule (cron from config)') {
            $vCronTestRun += "$($w.name) :: Cron ohne Zeitplan-Knoten 'Schedule (cron from config)' (Build-ScheduleTrigger)"
        } elseif ($tr.Count -ne 1 -or $tr[0].type -ne 'n8n-nodes-base.executeWorkflowTrigger' -or $tr[0].parameters.inputSource -eq 'passthrough') {
            $vCronTestRun += "$($w.name) :: 'Test run' fehlt oder ist kein executeWorkflowTrigger mit workflowInputs"
        } elseif (($w.connections.'Test run' | ConvertTo-Json -Depth 8 -Compress) -ne ($w.connections.'Schedule (cron from config)' | ConvertTo-Json -Depth 8 -Compress)) {
            $vCronTestRun += "$($w.name) :: 'Test run' hat andere Kanten als der Zeitplan"
        }
    }
}

foreach ($v in ($vChatCond + $vChatExpr + $vExprProto + $vCodeShape + $vNodeRef + $vSrcBind + $vTgAttr + $vTgRetry + $vTgEscape + $vConnRef + $vConnShape + $vTgFmt + $vNoSticky + $vTgApprover + $vStaleTap + $vHitlStruct + $vUmlaut + $vTgWaitLimit + $vTgEmptyParse + $vTgPhotoProtect + $vTgPhotoOk + $vCronTestRun + $vWebhookPath | Sort-Object -Unique)) {
    Write-Host "    OFFENDER: $v" -ForegroundColor Yellow
}
Check 'Stickies: jeder Workflow traegt >= 1 Sticky-Note (Workflows sind die Doku)' { $vNoSticky.Count -eq 0 }
Check 'chat_id: String-Conditions String()-gewrappt (IF/Switch/Filter)' { $vChatCond.Count -eq 0 }
Check 'chat_id: .startsWith-Expressions String()-gewrappt'              { $vChatExpr.Count -eq 0 }
Check 'Ausdruecke: kein "prototype" (n8n sperrt es zur Laufzeit)'      { $vExprProto.Count -eq 0 }
Check 'chat_id: Orchestrator-Bindings stringifiziert (Quelle)'          { $vSrcBind.Count -eq 0 }
Check 'Code-Nodes: runOnceForEachItem returnt Einzel-Item (kein Array)' { $vCodeShape.Count -eq 0 }
Check 'Knoten-Bezug: $(''X'').first()/last()/all() ohne Nummer nur bei genau einem Weg von X (sonst .first(0))' { $vNodeRef.Count -eq 0 }
Check 'Produktive Webhooks: Pfad ist ein Deploy-Platzhalter __<NAME>_PATH__ (New-WebhookNode)' { $vWebhookPath.Count -eq 0 }
Check 'Telegram: appendAttribution=false an JEDEM Send'                 { $vTgAttr.Count -eq 0 }
Check 'Telegram: retryOnFail an JEDEM Send'                             { $vTgRetry.Count -eq 0 }
Check 'Telegram: dynamischer Text escapt Markdown-Entities (_ * ` [)'   { $vTgEscape.Count -eq 0 }
Check 'Telegram/Summary: Betraege/Daten formatiert (Fmt-MoneyJs/Fmt-DateJs)' { $vTgFmt.Count -eq 0 }
Check 'HITL-Summary strukturiert (New-HitlSummary, je Empfaenger-Sprache gerendert)' { $vHitlStruct.Count -eq 0 }
Check 'Sichtbare Telegram-Texte: echte Umlaute statt Ersatzschreibweise' { $vUmlaut.Count -eq 0 }
Check 'Telegram: Bestaetigen im Chat nur mit approverIds (nie leer, kein .item)' { $vTgApprover.Count -eq 0 }
Check 'Telegram: mehrere Chat-Fragen je Workflow nur mit Doppel-Tipp-Schutz (tap check)' { $vStaleTap.Count -eq 0 }
Check 'Telegram: sendAndWait-Wartegrenze unter options (top-level limitWaitTime wird ignoriert)' { $vTgWaitLimit.Count -eq 0 }
Check 'Telegram: kein nativer sendPhoto (Schutz dort nur ein Schalter mit Vorgabe aus; Fotos nur ueber New-TelegramSendPhotoNode/Gateway)' { $vTgPhotoProtect.Count -eq 0 }
# Gegenprobe: ein Caption-Edit ausserhalb der erlaubten Workflows muss auffallen, innerhalb nicht
$capNode = [pscustomobject]@{ type = 'n8n-nodes-base.httpRequest'; parameters = [pscustomobject]@{ url = 'http://127.0.0.1:8090/__telegram/editMessageCaption' } }
if (-not (Test-CaptionEditViolation 'agent.tool_show_list' $capNode) -or (Test-CaptionEditViolation 'core.sub_mark_tapped' $capNode)) { $vTgCaptionEdit += 'SELBST-ASSERT: Pruefung editMessageCaption ist defekt' }
Check 'Telegram: Bildunterschrift nur in der offenen Frage mit Bild bearbeiten (editMessageCaption nur core.sub_mark_tapped/core.sub_send_chat_prompt)' { $vTgCaptionEdit.Count -eq 0 }
# Gegenprobe: die alte Form (nur 4xx gilt als gescheitert) faellt auf, die Kette nicht
$phN = [pscustomobject]@{ name = 'Send photo'; type = 'n8n-nodes-base.httpRequest'; parameters = [pscustomobject]@{ url = 'http://127.0.0.1:8090/__telegram/sendPhoto' } }
$phIf = { param($js) [pscustomobject]@{ name = 'Next'; type = 'n8n-nodes-base.if'; parameters = [pscustomobject]@{ conditions = [pscustomobject]@{ conditions = @([pscustomobject]@{ leftValue = $js }) } } } }
$phWf = { param($js) [pscustomobject]@{ nodes = @($phN, (& $phIf $js)); connections = [pscustomobject]@{ 'Send photo' = [pscustomobject]@{ main = @(@([pscustomobject]@{ node = 'Next' }), @([pscustomobject]@{ node = 'Next' })) } } } }
if ((Test-PhotoOkViolation (& $phWf $PhotoOkJs) $phN) -or -not (Test-PhotoOkViolation (& $phWf '={{ Number($json.statusCode) >= 400 }}') $phN)) { $vTgPhotoOk += 'SELBST-ASSERT: Pruefung Foto ok:true ist defekt' }
Check 'Telegram: Foto gilt nur mit ok:true als gesendet, sonst Ersatz (New-TelegramPhotoSendChain)' { $vTgPhotoOk.Count -eq 0 }
Check "Telegram: kein leeres parse_mode (n8n macht daraus 'Markdown'; Plain = HTML + Escape)" { $vTgEmptyParse.Count -eq 0 }
# Bestaetigungs-Karten nur ueber New-HitlCardWait (Regeln und Grund: lib/workflow_lint_hitl_card.ps1, Rot/Gruen: dev/hitl_card_lint_test.ps1)
$hcAllow = Get-LintAllowNames 'workflow_lint' 'sendAndWaitAllow'
$hcWfs = @(Get-AllWfFiles | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) | ConvertFrom-Json })
$hcSendId = [regex]::Match([System.IO.Path]::GetFileName((Resolve-WfPath 'core.sub_hitl_send')), '^[A-Za-z0-9]{16}').Value
$hcFiles = @{}
foreach ($f in @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object { Join-Path $_.FullName 'build' } | Where-Object { Test-Path $_ }) + @(Join-Path $RepoRoot 'scripts\build')) {
    foreach ($x in (Get-ChildItem $f -Recurse -Filter '*.ps1')) { $hcFiles[$x.FullName.Substring(([string]$RepoRoot).Length + 1).Replace('\', '/')] = [System.IO.File]::ReadAllText($x.FullName, $Utf8NoBom) }
}
$vHitlCard = @($hcWfs | ForEach-Object { Get-HitlCardViolation $_ $hcAllow $hcSendId }) + @(Get-HitlCardDeadAllow $hcWfs $hcAllow) + @(Get-HitlCardSourceViolation $hcFiles)
$vHitlCard | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
Check 'Bestaetigungs-Karten nur ueber New-HitlCardWait (sendAndWait, Wait, Aufrufer von core.sub_hitl_send, Build-Quellen)' { $vHitlCard.Count -eq 0 }
Check 'Connections: jede Quelle/jedes Ziel referenziert einen Node'     { $vConnRef.Count -eq 0 }
Check 'Connections: main = Array von Arrays (n8n-Import-Form)'           { $vConnShape.Count -eq 0 }
Check 'Crons: Test-Startpunkt Test run (Build-Trigger, Kanten wie der Zeitplan)' { $vCronTestRun.Count -eq 0 }

# (Naht) Paket-Modularitaet: kein Core-Workflow traegt eine literale Workflow-ID eines
# Paket-Workflows (executeWorkflow oder toolWorkflow). n8n aktiviert einen Workflow nur, wenn alle literal
# referenzierten Ziele existieren und published sind; ein solcher Verweis machte den Bot ohne das Paket taub
# (und `package uninstall` + Neustart ebenso). Paket-Agenten ruft der Core nur ueber den Vermittler
# agent.sub_dispatch_agent (Ausdrucks-ID); die Ziel-ID darf dort als Daten-Eingabe stehen, nie als workflowId.
# Dieselbe Naht gilt zwischen Paketen: ein Paket-Workflow traegt nie die literale ID eines Workflows
# eines fremden Nicht-Core-Pakets (sonst aktiviert n8n ihn ohne das andere Paket nicht). Paket-Werkzeuge fuer fremde
# Agenten laufen ueber agent.sub_dispatch_tool (Laufzeit-Lookup der ID aus core.services).
$pkgWfIds = @{}   # id -> @{ File; Pkg } (nur Nicht-Core-Pakete)
foreach ($pf in (Get-AllWfFiles)) {
    if ($pf.Directory.Parent.Name -eq 'core') { continue }
    if ($pf.Name -match '^([A-Za-z0-9]{16})-') { $pkgWfIds[$Matches[1]] = @{ File = $pf.Name; Pkg = $pf.Directory.Parent.Name } }
}
$vSeam = @()
foreach ($cf in (Get-AllWfFiles)) {
    $callerPkg = $cf.Directory.Parent.Name
    $cw = [System.IO.File]::ReadAllText($cf.FullName, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
    foreach ($n in $cw.nodes) {
        $wid = $n.parameters.workflowId
        $val = if ($wid -is [string]) { $wid } elseif ($wid) { [string]$wid.value } else { '' }
        if ($val -and $pkgWfIds.ContainsKey($val) -and $pkgWfIds[$val].Pkg -ne $callerPkg) { $vSeam += "$($cw.name) :: $($n.name) -> $($pkgWfIds[$val].File)" }
    }
}
foreach ($v in $vSeam) { Write-Host "    OFFENDER: $v" -ForegroundColor Yellow }
Check 'Naht: kein Workflow referenziert einen Workflow eines fremden Pakets literal (nur via agent.sub_dispatch_agent/_tool)' { $pkgWfIds.Count -gt 0 -and $vSeam.Count -eq 0 }

# (Begruessung) Die Owner-Begruessung hat zwei Sender mit einer Textquelle
# (core.fn_render_welcome): der Orchestrator bei /start (statische Knoepfe, n8n kann keine Ausdrucks-Tastatur,
# Issue #19955) und der Installer nach dem Pairing (Knoepfe aus der fn). Die Knopf-Ziele (callback_data) muessen
# deshalb in beiden gleich sein: 'Send welcome new' im Orchestrator == die callback_data-Literale der fn (Reihenfolge).
$welcomeSql = Join-Path $RepoRoot 'packages/core/db/migrations/R__fn_render_welcome.sql'
$fnBtns = @()
if (Test-Path $welcomeSql) {
    $fnBtns = @([regex]::Matches([System.IO.File]::ReadAllText($welcomeSql, $Utf8NoBom), "'callback_data',\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
}
$wfBtns = @()
$orchPath = Resolve-WfPath 'agent.orchestrator.main_route'
if ($orchPath) {
    $ow = [System.IO.File]::ReadAllText($orchPath, $Utf8NoBom) | ConvertFrom-Json
    $wn = $ow.nodes | Where-Object { $_.name -eq 'Send welcome new' } | Select-Object -First 1
    if ($wn) {
        foreach ($r in @($wn.parameters.inlineKeyboard.rows)) {
            foreach ($b in @($r.row.buttons)) { $wfBtns += [string]$b.additionalFields.callback_data }
        }
    }
}
if ($Verbose -or (($fnBtns -join '|') -ne ($wfBtns -join '|'))) { Write-Host "    fn: $($fnBtns -join ', ')  |  Orchestrator: $($wfBtns -join ', ')" -ForegroundColor DarkGray }
Check 'Begruessung: Orchestrator-Knoepfe (Send welcome new) == Knopf-Vertrag von core.fn_render_welcome' { $fnBtns.Count -gt 0 -and (($fnBtns -join '|') -eq ($wfBtns -join '|')) }

# (Sprachmodelle) Chat-Modelle laufen nur ueber Claude. Ein Gemini-Chat-Node (lmChatGoogleGemini) ist
# ueberall verboten; ein Google-Gemini-Aufruf (googleGemini-Node, googlePalmApi-Credential,
# generativelanguage-URL) nur im Transkriptions-Tool (Claude versteht kein Audio).
$geminiAllow = Get-LintAllowNames 'workflow_lint' 'geminiAllow'
$vGemini = @()
foreach ($wfFile in (Get-AllWfFiles)) {
    $w = [System.IO.File]::ReadAllText($wfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($n in $w.nodes) {
        if ($n.type -eq 'n8n-nodes-base.stickyNote') { continue }
        $raw = $n | ConvertTo-Json -Depth 30 -Compress
        if ($n.type -eq '@n8n/n8n-nodes-langchain.lmChatGoogleGemini') { $vGemini += "$($w.name) :: $($n.name) (Gemini-Chat-Node)" }
        elseif ($geminiAllow -notcontains $w.name -and $raw -match 'googleGemini|googlePalmApi|generativelanguage') {
            $vGemini += "$($w.name) :: $($n.name)"
        }
    }
}
if ($vGemini.Count) { $vGemini | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
Check 'Sprachmodelle: kein Gemini-Chat-Node; Google-Gemini nur im Transkriptions-Tool' { $vGemini.Count -eq 0 }

# (Frei-SQL) Ein postgresTool ohne query-Argument laesst n8n intern werfen ("reading 'match'").
# Jedes postgresTool, dessen query das LLM per $fromAI liefert, kommt aus New-PostgresSelectToolNode und traegt den
# Guard (leere query -> SELECT ... AS error). Nicht betroffen: load_context (query fest, $fromAI nur im Parameter).
$vSqlGuard = @()
foreach ($wfFile in (Get-AllWfFiles)) {
    $w = [System.IO.File]::ReadAllText($wfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($n in @($w.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.postgresTool' })) {
        $q = [string]$n.parameters.query
        if ($q -match '\$fromAI\(' -and $q -notmatch "\|\|\s*`"SELECT false AS ok") { $vSqlGuard += "$($w.name) :: $($n.name)" }
    }
}
if ($vSqlGuard.Count) { $vSqlGuard | ForEach-Object { Write-Host "    $_ (Frei-SQL ohne Guard -> New-PostgresSelectToolNode)" -ForegroundColor DarkGray } }
Check 'Frei-SQL: jedes postgresTool mit $fromAI-query traegt den Guard gegen fehlendes Argument' { $vSqlGuard.Count -eq 0 }

# (Kosten-Kennung) Kosten-Report /kosten: jeder Claude-Aufruf traegt seinen Workflow-Namen, sonst landet er unter
# "Sonstige". Agenten/Ketten an einem lmChatAnthropic: System-Nachricht beginnt mit `<<la-wf:<Workflow-Name>>>` + Umbruch
# (Add-LlmWorkflowTag in Save-WorkflowFile), die eines Agenten endet mit der Sprachregel; HTTP-Knoten auf den Gateway: Header
# x-lifeagents-workflow. Kennung und Header entfernt der Gateway (provisioning/llm_gateway/server.js).
$vWfTag = @()
foreach ($wfFile in (Get-AllWfFiles)) {
    $w = [System.IO.File]::ReadAllText($wfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    $tag = "<<la-wf:$($w.name)>>`n"; $byName = @{}; foreach ($n in $w.nodes) { $byName[[string]$n.name] = $n }
    $queue = New-Object 'System.Collections.Generic.Queue[string]'; $seenN = @{}; $roots = @{}
    foreach ($n in @($w.nodes | Where-Object { $_.type -eq '@n8n/n8n-nodes-langchain.lmChatAnthropic' })) { $queue.Enqueue([string]$n.name) }
    while ($queue.Count -gt 0) {
        $src = $queue.Dequeue(); if ($seenN.ContainsKey($src)) { continue }; $seenN[$src] = $true
        $cn = $w.connections.PSObject.Properties[$src]
        if (-not $cn -or -not $cn.Value.ai_languageModel) { continue }
        foreach ($grp in @($cn.Value.ai_languageModel)) { foreach ($e in @($grp)) {
            $t = $byName[[string]$e.node]; if (-not $t) { continue }
            if ($t.type -eq '@n8n/n8n-nodes-langchain.modelSelector') { $queue.Enqueue([string]$t.name) } else { $roots[[string]$t.name] = $t }
        } }
    }
    foreach ($r in $roots.Values) {
        $sysText = if ($r.type -eq '@n8n/n8n-nodes-langchain.agent') { [string]$r.parameters.options.systemMessage }
                   else { [string](@($r.parameters.messages.messageValues | Where-Object { $_.type -eq 'SystemMessagePromptTemplate' }) | Select-Object -First 1).message }
        if ($sysText.StartsWith('=')) { $sysText = $sysText.Substring(1) }
        if (-not $sysText.StartsWith($tag)) { $vWfTag += "$($w.name) :: $($r.name) (System-Nachricht ohne Kennzeile)" }
        if ($r.type -eq '@n8n/n8n-nodes-langchain.agent' -and $sysText -cnotmatch '\}\}\n\n## Language of your reply\n[^{}#]+$') { $vWfTag += "$($w.name) :: $($r.name) (System-Nachricht endet nicht mit der Sprachregel)" }
    }
    foreach ($n in @($w.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.httpRequest' -and [string]$_.parameters.url -match '127\.0\.0\.1:8090/v1/messages' })) {
        $hdr = @($n.parameters.headerParameters.parameters | Where-Object { $_.name -eq 'x-lifeagents-workflow' })
        if ($hdr.Count -ne 1 -or [string]$hdr[0].value -ne '={{ $workflow.name }}') { $vWfTag += "$($w.name) :: $($n.name) (Gateway-HTTP ohne Header x-lifeagents-workflow)" }
    }
}
if ($vWfTag.Count) { $vWfTag | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
Check 'Kosten-Kennung: jede Claude-System-Nachricht beginnt mit <<la-wf:Workflow>> (Agenten: endet mit der Sprachregel), jeder Gateway-HTTP-Knoten sendet x-lifeagents-workflow' { $vWfTag.Count -eq 0 }

# --- Ausdrucks-Syntax: jeder {{ … }}-Ausdruck ist gueltiges JavaScript (node lokal oder per Docker) ---
if ($LintNode) {
    $exprJs = @'
const fs = require('fs');
const files = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const params = ['$', '$json', '$input', '$node', '$now', '$today', '$execution', '$workflow', '$vars', '$items', '$prevNode', '$runIndex', '$binary', '$env', '$fromAI'];
const visit = (v, cb) => { if (typeof v === 'string') cb(v); else if (Array.isArray(v)) v.forEach(x => visit(x, cb)); else if (v && typeof v === 'object') Object.values(v).forEach(x => visit(x, cb)); };
let checked = 0; const bad = [];
for (const f of files) {
  const wf = JSON.parse(fs.readFileSync(f, 'utf8'));
  for (const n of (wf.nodes || [])) {
    if (n.type === 'n8n-nodes-base.code' || n.type === 'n8n-nodes-base.stickyNote') continue;
    visit(n.parameters, (s) => {
      if (!s.startsWith('=') || !s.includes('{{')) return;
      // Zerlegt wie n8n: jeder Ausdruck endet am ERSTEN "}}" (auch innerhalb eines Strings).
      const re = /\{\{([\s\S]*?)\}\}/g; let m;
      while ((m = re.exec(s)) !== null) {
        checked++;
        try { new Function(...params, 'return (' + m[1] + '\n);'); }
        catch (e) { bad.push(wf.name + ' :: ' + n.name + ' :: ' + e.message); }
      }
    });
  }
}
process.stdout.write(JSON.stringify({ checked, bad }));
'@
    $tmpJs = New-LintTmpFile '.js'; $tmpList = New-LintTmpFile '.json'
    $rootLen = ([string]$RepoRoot).Replace('/', '\').TrimEnd('\').Length + 1
    [System.IO.File]::WriteAllText($tmpJs.Full, $exprJs, $Utf8NoBom)
    [System.IO.File]::WriteAllText($tmpList.Full, (ConvertTo-Json -InputObject @(Get-AllWfFiles | ForEach-Object { $_.FullName.Substring($rootLen).Replace('\', '/') }) -Compress), $Utf8NoBom)
    $exprRes = $null
    try {
        $exprOut = Invoke-LintNode @($tmpJs.Rel, $tmpList.Rel)
        try { $exprRes = $exprOut | ConvertFrom-Json } catch { Write-Host "    node-Ausgabe unlesbar: $exprOut" -ForegroundColor DarkGray }
    } finally { Remove-Item $tmpJs.Full, $tmpList.Full -ErrorAction SilentlyContinue }
    if ($exprRes) { @($exprRes.bad) | ForEach-Object { if ($_) { Write-Host "    $_" -ForegroundColor DarkGray } } }
    Check "Ausdruecke: jeder {{ }}-Ausdruck ist gueltiges JavaScript ($(if ($exprRes) { $exprRes.checked } else { '?' }) geprueft)" { $null -ne $exprRes -and @($exprRes.bad).Count -eq 0 }
} else {
    # CI-Runner bringen node mit, lokal laeuft er ueber Docker: fehlt beides, ist das ein Fehler statt stillem Ueberspringen.
    Check 'Ausdruecke: node lokal oder Docker verfuegbar (sonst liefe der Syntax-Check nicht)' { $false }
}

Write-Host ("-" * 60)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$failed Workflow-Lint-Check(s) fehlgeschlagen." -ForegroundColor $color
Write-Host ""
exit $failed
