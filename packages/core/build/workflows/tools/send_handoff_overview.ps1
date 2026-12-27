#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.tool_send_handoff_overview (CROSS-AGENT, Seitenkanal-Versand ohne Write) ---------------------------------
# Uebersicht der im Plan-Gespraech vereinbarten, noch offenen Eintraege (agent.handoff_tasks) mit dem Knopf
# [Jetzt eintragen] = handoff:<domain>:<max_task_id>. Aufrufer ist nur der
# Berater als Tool, wenn der Nutzer vor dem Publish eintragen will oder das Gespraech ohne Publish endet; nach dem Publish
# schickt Schritt 1 von core.fn_plan_rollout_next dieselbe Liste. domain ist beim
# Aufrufer fixer Binding-Input (nie $fromAI). Kein Write, kein Gate: der Knopf startet nur das Durchgehen, jede Buchung
# kommt danach mit ihrer eigenen Karte.
function Build-SendHandoffOverview {
    $trig = Build-Trigger @('domain')

    # Text-Schluessel aus der Struktur selbst (auch verschachtelte tpl wie since/why), wie Split messages in core.sub_plan_rollout_next.
    $read = Build-Pg 'Read overview' @(220, 0) `
        ("=WITH o AS (SELECT core.fn_handoff_overview(jsonb_build_object('domain', (`$1::jsonb)->>'domain', 'chat_id', (`$1::jsonb)->>'chat_id', 'via', 'advisor')) AS ov) " +
         "SELECT o.ov::text AS ov, core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb(" +
         (Get-UiKeysSql (@('core.handoff.btn_go') + $script:UiRenderKeys)) + ") || jsonb_path_query_array(o.ov->'msg', 'strict `$.** ? (@.kind == ""tpl"").value')))::text AS ui FROM o;") `
        ([ordered]@{
            domain  = "String(`$('Start').item.json.domain || '')"
            chat_id = "String(`$('Start').item.json.chat_id || '')"
        })
    $OV = "JSON.parse(`$('Read overview').item.json.ov || '{}')"

    $ifOpen = Build-If 'Anything open?' @(440, 0) "={{ Number($OV.count || 0) > 0 }}" 'true' 'equals' 'boolean'

    # Bild zuerst (core.sub_send_handoff_picture, dieselbe Mal-Stelle wie Schritt 1 der Abfolge): sent true = Foto(s) angekommen, dann NICHTS als Text
    # (nie Bild und Text zugleich); sent false oder Fehler = nichts gesendet, es folgt die Text-Fassung wie bisher.
    $pic = Build-CallWorkflow 'Send picture' @(440, -300) (Get-RequiredWorkflowId 'core.sub_send_handoff_picture' -Caller 'Build-SendHandoffOverview') 'core.sub_send_handoff_picture' ([ordered]@{
        chat_id = "={{ String(`$('Start').item.json.chat_id || '') }}"; domain = "={{ String(`$('Start').item.json.domain || '') }}"; via = 'advisor'; with_effect = 'false' })
    $pic['onError'] = 'continueRegularOutput'
    $ifPic = Build-If 'Picture sent?' @(550, -300) "={{ `$('Send picture').item.json.sent === true }}" 'true' 'equals' 'boolean'

    # Dieselbe Text-Struktur (ov.msg) und derselbe Renderer wie Schritt 1 in core.sub_plan_rollout_next: ein Text, zwei Sender.
    $renderJs = (Get-UiRenderLibJs) + @"

const ov = $OV;
const U = uiRender(JSON.parse(`$('Read overview').item.json.ui || '{}'));
return { json: { text: U.msg([ov.msg]), btn: U.t('core.handoff.btn_go') } };
"@
    $render = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $renderJs }; type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(550, -100); id = (New-Id); name = 'Render overview' }

    $send = New-TelegramInlineKeyboardSendNode 'Send overview' -Message 'reply' @(660, -100) `
        "={{ `$('Render overview').item.json.text }}" `
        @( @{ Text = "={{ `$('Render overview').item.json.btn }}";
              Data = "={{ 'handoff:' + String(`$('Start').item.json.domain || '') + ':' + String($OV.max_task_id || '') }}" } ) `
        -ChatIdExpr "={{ String(`$('Start').item.json.chat_id || '') }}"
    $send['onError'] = 'continueRegularOutput'   # Komfort-Nachricht: ein Send-Fehler darf den Berater-Lauf nie scheitern lassen

    # Der Merker gilt nur fuer eine Liste, die ankam (wie 'Sent?' in core.sub_plan_rollout_next): sonst hielte die Abfolge sie fuer gezeigt.
    $ifSent = Build-If 'Sent?' @(770, -100) '={{ !$json.error }}' 'true' 'equals' 'boolean'

    $mark = Build-Pg 'Mark overview' @(880, -200) '=SELECT core.fn_handoff_overview_mark($1::jsonb) AS r;' `
        ([ordered]@{ domain = "String(`$('Start').item.json.domain || '')"; chat_id = "String(`$('Start').item.json.chat_id || '')"; max_task_id = "String($OV.max_task_id || '')" }) -ContinueOnError

    $retSent = Build-Return @(1100, -200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'true', 'boolean')
        ,@('open_count', "={{ Number($OV.count || 0) }}", 'number')
    ) -Name 'Return sent'
    $retFailed = Build-Return @(880, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('open_count', "={{ Number($OV.count || 0) }}", 'number')
        ,@('reason', 'send_failed', 'string')
    ) -Name 'Return not sent'
    $retNone = Build-Return @(660, 120) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('open_count', '0', 'number')
        ,@('reason', "={{ Number($OV.planned || 0) > 0 ? 'after_publishing' : 'nothing_open' }}", 'string')
    ) -Name 'Return nothing open'

    $sticky = Build-Sticky 'Doc Handoff-Uebersicht' @(120, -360) `
        'Übersicht vereinbarter Einträge (Seitenkanal-Versand ohne Write)' `
        'Send picture (core.sub_send_handoff_picture) versucht zuerst das Bild: sent true -> Picture sent? -> Mark overview, nichts als Text; sonst weiter wie unten mit der Text-Fassung (nie Bild und Text zugleich). Read overview liest core.fn_handoff_overview (offene Aufgaben dieser Person und Domain, Person aus chat_id, nie LLM; dieselbe Text-Struktur wie Schritt 1 der geführten Abfolge) und die Texte in der Sprache des Empfängers. Nichts offen -> Return nothing open (sent false; reason after_publishing, wenn im Entwurf neben gültigem Plan etwas vereinbart ist, sonst nothing_open). Sonst Render overview (gemeinsamer Renderer) und Send overview: nummerierte Liste der Sätze und der Knopf Jetzt eintragen = handoff:<domain>:<max_task_id> (Orchestrator: core.fn_handle_handoff_cb beansprucht nur bis max_task_id, danach startet der Buchhalter; jede Buchung kommt mit eigener Karte). Kein [Später]-Knopf: Nicht-Tippen ist später, die Aufgaben verfallen nicht. Bewusste enge Ausnahme zu tool = keine Seitenkanal-I/O: reiner Hinweis, kein Domänen-Write, darum kein HITL-Gate. Send mit onError continue -> Sent? (kam die Nachricht an): ja -> Mark overview setzt den Merker von Schritt 1, damit die Abfolge dieselbe Liste nicht noch einmal schickt -> Return sent; nein -> Return not sent (sent false, reason send_failed, open_count bleibt), kein Merker: die Liste gilt nicht als gezeigt, Schritt 1 der Abfolge schickt sie nach dem Veröffentlichen.' 340 600

    $nodes = @($trig, $read, $ifOpen, $pic, $ifPic, $render, $send, $ifSent, $mark, $retSent, $retFailed, $retNone, $sticky)
    $conns = [ordered]@{
        'Start'          = @{ main = @( ,@( E 'Read overview' ) ) }
        'Read overview'  = @{ main = @( ,@( E 'Anything open?' ) ) }
        'Anything open?' = @{ main = @(
            @( E 'Send picture' ),
            @( E 'Return nothing open' )
        ) }
        'Send picture'   = @{ main = @( ,@( E 'Picture sent?' ) ) }
        'Picture sent?'  = @{ main = @(
            @( E 'Mark overview' ),
            @( E 'Render overview' )
        ) }
        'Render overview' = @{ main = @( ,@( E 'Send overview' ) ) }
        'Send overview'  = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'          = @{ main = @(
            @( E 'Mark overview' ),
            @( E 'Return not sent' )
        ) }
        'Mark overview'  = @{ main = @( ,@( E 'Return sent' ) ) }
    }
    return Build-Workflow 'agent.tool_send_handoff_overview' $nodes $conns @{ Internal = $true }
}
