#Requires -Version 7.6
# Teil des Orchestrators (agent.orchestrator.ps1), in Build-AgentOrchestrator dot-gesourct: die Liste „Was ist offen?“
# (core.fn_open_items_message, gesendet ueber core.sub_send_messages). Zwei Eingaenge, eine Liste:
#   (a) Command router: /open, /offen und die festen Saetze aus core.open.phrases (alle Katalogsprachen, ganzer Text ohne
#       Satzzeichen am Ende) -> ohne Modell-Lauf, sofort und kostenlos;
#   (b) jede andere Formulierung: der Router antwortet nur mit der Zeile OPEN_ITEMS (Instruktion Regel 1a). 'Open list asked?' steht
#       direkt hinter Relay compose, die Zeile selbst wird nie gesendet.
# Setzt: $openCase (Fall fuer den Command router, Ausgang 'Open list'), $openNodes, $openConns.
$openPhrases = @(foreach ($f in (Get-ChildItem (Join-Path $RepoRoot 'packages\core\locales') -Filter '*.json' | Sort-Object Name)) {
    $t = ([System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom) | ConvertFrom-Json).'core.open.phrases'
    if (-not $t) { throw "open_list.ps1: core.open.phrases fehlt in $($f.Name)" }
    $t -split '\|' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ }
}) | Select-Object -Unique
$openMsgJs = "String(`$('Trigger normalize').item.json.message.text || '')"
$openCase = @{ Left = "={{ ['/open','/offen'].includes($openMsgJs.trim().split(/\s+/)[0].toLowerCase()) || $(ConvertTo-Json @($openPhrases) -Compress).includes($openMsgJs.toLowerCase().replace(/[\u2018\u2019]/g, `"'`").replace(/[?!.\s]+`$/, '').replace(/\s+/g, ' ').trim()) }}"
    Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 'open' }

$openChat = "String(`$('Trigger normalize').first().json.message.chat.id)"
$nOpenAsked = Build-If 'Open list asked?' @(1480, 160) `
    "={{ `$('Relay compose').first().json.tool_called !== true && /^[\W_]*OPEN_ITEMS[\W_]*`$/m.test(String(`$('Relay compose').first().json.raw_output || '')) }}" 'true' 'equals' 'boolean'
# Haupt-Verbindung: die Paket-fn_open_items laufen mit den Rechten des Aufrufers.
$nOpenList = Build-Pg 'Open list' @(224, 1500) 'SELECT core.fn_open_items_message(($1::jsonb)->>''chat_id'') AS r;' ([ordered]@{ chat_id = $openChat })
$nOpenSend = Build-CallWorkflow 'Send open list' @(448, 1500) (Resolve-Id 'core.sub_send_messages') 'core.sub_send_messages' ([ordered]@{
    messages = "={{ JSON.stringify([`$json.r]) }}"; chat_id = "={{ $openChat }}" })
$nOpenSend['alwaysOutputData'] = $true
$nOpenByModel = Build-If 'Open list by model?' @(672, 1500) "={{ `$('Relay compose').isExecuted }}" 'true' 'equals' 'boolean'
$stOpen = Build-Sticky 'Doc: Was ist offen' @(224, 1680) -Header 'Ablauf' `
    '„Was ist offen?“: dieselbe Liste wie oben in der Übersicht' `
    'Open list liest core.fn_open_items_message: was gerade auf diese Person wartet, höchstens drei Sachen mit je einem Knopf (open:<Schlüssel>, core.fn_handle_open_cb), der Rest hinter open:more. Es sind dieselben Einträge wie die Hinweise oben in der Übersicht-App. /open, /offen und die festen Sätze (core.open.phrases) kommen direkt vom Command router, ohne Sprachmodell. Bei jeder anderen Formulierung antwortet der Router mit der Zeile OPEN_ITEMS; Open list asked? fängt sie direkt hinter Relay compose ab, danach schließt der Lauf wie jede Antwort über Router memory signal ab.' 460 300
$openNodes = @($nOpenAsked, $nOpenList, $nOpenSend, $nOpenByModel, $stOpen)
$openConns = [ordered]@{
    'Relay compose'       = @{ main = @( ,@( E 'Open list asked?' ) ) }
    'Open list asked?'    = @{ main = @( @( E 'Open list' ), @( E 'Choice prompt' ) ) }
    'Open list'           = @{ main = @( ,@( E 'Send open list' ) ) }
    'Send open list'      = @{ main = @( ,@( E 'Open list by model?' ) ) }
    'Open list by model?' = @{ main = @( @( E 'Router memory signal' ), @() ) }
}
