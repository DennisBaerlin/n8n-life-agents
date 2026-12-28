#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_run_tapped (ein Knopf startet einen Dienst) ------------------------------------------------------------
# Ein Knopf-Handler (core.fn_handle_open_cb, core.fn_answer_chat_prompt) gibt run {service, args, tap?} zurueck. Der Orchestrator ruft diesen
# Baustein nach der Quittung (Registry run?) und wartet nicht: der Chat bleibt frei, auch wenn der Dienst eine Minute braucht.
# Ob der Dienst laufen darf, prueft agent.sub_dispatch_tool; was in den Chat geht, entscheidet core.fn_tap_result (nie Stille).
function Build-CoreSubRunTapped {
    $trig = Build-Trigger @('service', 'args', 'tap') @(-660, 0)
    $S = "`$('Start').first().json"
    $chat = "={{ String($S.chat_id || '') }}"
    $run = Build-CallWorkflow 'Run service' @(-440, 0) (Get-RequiredWorkflowId 'agent.sub_dispatch_tool' -Caller 'Build-CoreSubRunTapped') 'agent.sub_dispatch_tool' `
        ([ordered]@{ service = "={{ String($S.service || '') }}"; args = "={{ String($S.args || '') }}"; chat_id = $chat })
    $run['onError'] = 'continueRegularOutput'; $run['alwaysOutputData'] = $true
    $result = Build-Pg 'Tap result' @(-220, 0) '=SELECT core.fn_tap_result($1::jsonb) AS r;' `
        ([ordered]@{ chat_id = "String($S.chat_id || '')"; tap = "String($S.tap || '')"; result = '$json' })
    $ifQuestion = Build-If 'Question?' @(0, 0) '={{ ($json.r || {}).question === true }}' 'true' 'equals' 'boolean'
    $sendQuestion = Build-CallWorkflow 'Send question' @(220, -120) (Get-RequiredWorkflowId 'core.sub_send_chat_prompt' -Caller 'Build-CoreSubRunTapped') 'core.sub_send_chat_prompt' `
        ([ordered]@{ chat_id = $chat; replied = 'false'; run_started_at = ''; send_next = 'true'; note_text = ''; choice_json = ''; agent = '' })
    $sendText = Build-CallWorkflow 'Send answer' @(220, 120) (Get-RequiredWorkflowId 'core.sub_send_messages' -Caller 'Build-CoreSubRunTapped') 'core.sub_send_messages' `
        ([ordered]@{ messages = '={{ JSON.stringify(($json.r || {}).messages || []) }}'; chat_id = $chat })
    $sticky = Build-Sticky 'Überblick' @(-680, -420) -Header 'Ablauf' 'Ein Knopf startet einen Dienst' `
        ('Der Orchestrator (Registry run?) ruft diesen Baustein, wenn ein Knopf-Handler run {service, args, tap} zurückgibt, und wartet nicht. Run service: agent.sub_dispatch_tool prüft Paket und Absender (core.fn_resolve_service) und ruft den Dienst. ' +
         'Tap result (core.fn_tap_result): eine bereitgelegte Frage -> Send question; Zeilen -> Send answer; Fehler oder leere Antwort -> die feste Zeile core.open.run_failed. Danach darf derselbe Knopf wieder starten. Heute: Kurs suchen (finance:search_price).') 260 620

    $nodes = @($trig, $run, $result, $ifQuestion, $sendQuestion, $sendText, $sticky)
    $conns = [ordered]@{
        'Start'       = @{ main = @( ,@( E 'Run service' ) ) }
        'Run service' = @{ main = @( ,@( E 'Tap result' ) ) }
        'Tap result'  = @{ main = @( ,@( E 'Question?' ) ) }
        'Question?'   = @{ main = @( @( E 'Send question' ), @( E 'Send answer' ) ) }
    }
    return Build-Workflow 'core.sub_run_tapped' $nodes $conns
}
