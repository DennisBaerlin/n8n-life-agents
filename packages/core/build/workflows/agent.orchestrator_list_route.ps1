#Requires -Version 5.1
# Dot-gesourct von build.ps1 (keine Build-*-Funktion; Muster cron.advisor_common.ps1). Teil des Orchestrators
# (agent.orchestrator.ps1), ausgelagert, damit dessen Datei unter ihrer Groessen-Decke bleibt.
# New-OrchListRoute -- Knopf „Als Text zeigen“ / „Alles als Text-Liste“ (list:<package>:<list>) unter Listen-Bildern.
#   -TextMap = Ausdruck der t-Map des Tippenden ($('Resolve callback sender').item.json.t).
#   Rueckgabe @{ Nodes; Conns }; der Aufrufer haengt 'List route?' an das Ende der route-Kette (false-Ausgang von
#   'Handoff route?'/'Plan route?') und nimmt $OrchListKeys in die Texte des Tippenden auf.
$OrchListKeys = @('core.list.text_unavailable', 'core.list.text_empty', 'core.list.text_refused')
function New-OrchListRoute {
    param([Parameter(Mandatory)][string]$TextMap)
    $showListId = Get-RequiredWorkflowId 'agent.tool_show_list' 'New-OrchListRoute'
    # Letztes Glied der route-Kette vor 'Answer dispatched cb'; kein eigener Ast hinter 'Dispatch callback', der wuerde den
    # Tipp doppelt quittieren (toast_action_unavailable). core.fn_handle_list_cb hat Privatchat und Registry-Zeile geprueft;
    # Rolle und Paket prueft core.fn_list_card im Werkzeug. Kein Modell-Lauf: agent.tool_show_list mit mode = text an den
    # Tippenden. Kommt nichts an, bekommt er eine Nachricht (der Toast ist leer): abgelehnt (Rolle, Paket aus) oder Werkzeug-Fehler -> text_refused,
    # Liste leer -> text_empty, Versand gescheitert -> text_unavailable (nochmal fragen hilft nur dort).
    $RL = "((`$('Dispatch callback').item.json.result || {}))"
    $nListRoute = Build-If 'List route?' @(260, 1400) `
        "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').startsWith('list:') && ($RL.route) === 'list' }}" 'true' 'equals' 'boolean'
    $nListAns = New-TelegramAnswerCallbackNode 'Answer list cb' @(480, 1320) "={{ `$('Trigger normalize').item.json.callback_query.id }}" -MaxTries 1
    $nListAns['onError'] = 'continueRegularOutput'
    $nListRun = Build-CallWorkflow 'Run list as text' @(700, 1320) $showListId 'agent.tool_show_list' ([ordered]@{
        list    = "={{ String($RL.list || '') }}"
        package = "={{ String($RL.package || '') }}"
        chat_id = "={{ String(`$('Trigger normalize').first().json.callback_query.from.id || '') }}"
        mode    = 'text'
    })
    $nListRun['onError'] = 'continueErrorOutput'
    $nListSent = Build-If 'List text missing?' @(920, 1320) '={{ $json.sent !== true }}' 'true' 'equals' 'boolean'
    $nListFail = New-TelegramSendNode 'Notify list text failed' @(1140, 1400) `
        ("={{ (`$json.ok !== true) ? " + (Get-UiTextJs $TextMap 'core.list.text_refused') + " : (Number(`$json.count || 0) === 0 && `$json.reason !== 'send_failed') ? " +
         (Get-UiTextJs $TextMap 'core.list.text_empty') + ' : ' + (Get-UiTextJs $TextMap 'core.list.text_unavailable') + ' }}') `
        -ChatIdExpr "={{ String(`$('Trigger normalize').first().json.callback_query.from.id || '') }}" -MaxTries 1
    $nListFail['onError'] = 'continueRegularOutput'
    $sticky = Build-Sticky 'Doc Liste als Text' @(260, 1160) 'Liste als Text (Knopf unter Listen-Bildern)' `
        'list:<package>:<list> vom Knopf Als Text zeigen unter einem Listen-Bild bzw. Alles als Text-Liste an der Ankündigung. core.fn_handle_list_cb (Registry, member_permeable) prüft Privatchat und Registry-Zeile und gibt route=list. List route? ist das letzte Glied der route-Kette vor Answer dispatched cb, damit der Tipp genau einmal quittiert wird: Answer list cb ohne Toast -> Run list as text = agent.tool_show_list mit mode text an den Tippenden, kein Modell-Lauf -> kam nichts an: Notify list text failed mit core.list.text_refused (abgelehnt oder Werkzeug-Fehler), core.list.text_empty (Liste leer) bzw. core.list.text_unavailable (Versand gescheitert).' 360 300
    $nodes = @($sticky, $nListRoute, $nListAns, $nListRun, $nListSent, $nListFail)
    $conns = [ordered]@{
        'List route?'      = @{ main = @( @( E 'Answer list cb' ), @( E 'Answer dispatched cb' ) ) }
        'Answer list cb'   = @{ main = @( ,@( E 'Run list as text' ) ) }
        'Run list as text'   = @{ main = @( @( E 'List text missing?' ), @( E 'Notify list text failed' ) ) }
        'List text missing?' = @{ main = @( ,@( E 'Notify list text failed' ) ) }
    }
    return @{ Nodes = $nodes; Conns = $conns }
}
