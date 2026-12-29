#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_run_tapped (ein Knopf startet einen Dienst) ------------------------------------------------------------
# Ein Knopf-Handler (core.fn_handle_open_cb, core.fn_answer_chat_prompt) gibt run {service, args, tap?} zurueck. Der Orchestrator ruft diesen
# Baustein nach der Quittung (Registry run?) und wartet nicht: der Chat bleibt frei, auch wenn der Dienst eine Minute braucht.
# Pruefen und Ausfuehren macht der Dienst kern (POST /services, provisioning/kern/src/tapped.ts); er antwortet erst mit dem Ergebnis. Senden
# bleibt hier: Sendete er selbst, kaemen nach einer verlorenen Antwort zwei Nachrichten oder keine. Was in den Chat geht, entscheidet
# core.fn_tap_result (nie Stille).
function Build-CoreSubRunTapped {
    $trig = Build-Trigger @('service', 'args', 'tap') @(-1100, 0)
    $S = "`$('Start').first().json"
    $chat = "={{ String($S.chat_id || '') }}"
    $runId = Build-Pg 'Run id' @(-880, 0) 'SELECT gen_random_uuid()::text AS run_id;' -ContinueOnError
    # Laenger als jeder Dienst laufen darf (timeoutS hoechstens 300).
    $run = New-KernHttpNode 'Run service' @(-660, 0) 'http://127.0.0.1:8095/services' 330000 `
        "={{ JSON.stringify({ run_id: `$('Run id').first().json.run_id, service: String($S.service || ''), args: JSON.parse($S.args || '{ }'), chat_id: String($S.chat_id || '') }) }}"
    $answered = Build-If 'Answered?' @(-440, 0) "={{ Number(`$json.statusCode) === 200 }}" 'true' 'equals' 'boolean'
    # Ein Neustart des Dienstes dauert Sekunden. Eine Ablehnung (4xx) wird beim naechsten Mal nicht besser.
    $retry = Build-If 'Retry?' @(-440, 200) `
        "={{ !(Number(`$json.statusCode) >= 400 && Number(`$json.statusCode) < 500) && `$runIndex < 9 }}" 'true' 'equals' 'boolean'
    $pause = Build-WaitSeconds 'Pause' @(-660, 200) 3
    $result = Build-Pg 'Tap result' @(-220, 0) '=SELECT core.fn_tap_result($1::jsonb) AS r;' `
        ([ordered]@{ chat_id = "String($S.chat_id || '')"; tap = "String($S.tap || '')"; result = '(Number($json.statusCode) === 200 && $json.body) || null' })
    $ifQuestion = Build-If 'Question?' @(0, 0) '={{ ($json.r || {}).question === true }}' 'true' 'equals' 'boolean'
    $sendQuestion = Build-CallWorkflow 'Send question' @(220, -120) (Get-RequiredWorkflowId 'core.sub_send_chat_prompt' -Caller 'Build-CoreSubRunTapped') 'core.sub_send_chat_prompt' `
        ([ordered]@{ chat_id = $chat; replied = 'false'; run_started_at = ''; send_next = 'true'; note_text = ''; choice_json = ''; agent = '' })
    $sendText = Build-CallWorkflow 'Send answer' @(220, 120) (Get-RequiredWorkflowId 'core.sub_send_messages' -Caller 'Build-CoreSubRunTapped') 'core.sub_send_messages' `
        ([ordered]@{ messages = '={{ JSON.stringify(($json.r || {}).messages || []) }}'; chat_id = $chat })
    $sticky = Build-Sticky 'Überblick' @(-1120, -420) -Header 'Ablauf' 'Ein Knopf startet einen Dienst' `
        ('Der Orchestrator (Registry run?) ruft diesen Baustein, wenn ein Knopf-Handler run {service, args, tap} zurückgibt, und wartet nicht. Run service: Der Dienst kern prüft Paket und Absender (core.fn_resolve_service), führt aus und antwortet mit dem Ergebnis; startet er gerade neu, wird bis zu neunmal mit derselben run_id gefragt. ' +
         'Tap result (core.fn_tap_result): eine bereitgelegte Frage -> Send question; Zeilen -> Send answer; Fehler oder leere Antwort -> die feste Zeile core.open.run_failed. Danach darf derselbe Knopf wieder starten. Heute: Kurs suchen (finance:search_price).') 260 1060

    $nodes = @($trig, $runId, $run, $answered, $retry, $pause, $result, $ifQuestion, $sendQuestion, $sendText, $sticky)
    $conns = [ordered]@{
        'Start'       = @{ main = @( ,@( E 'Run id' ) ) }
        'Run id'      = @{ main = @( ,@( E 'Run service' ) ) }
        'Run service' = @{ main = @( ,@( E 'Answered?' ) ) }
        'Answered?'   = @{ main = @( @( E 'Tap result' ), @( E 'Retry?' ) ) }
        'Retry?'      = @{ main = @( @( E 'Pause' ), @( E 'Tap result' ) ) }
        'Pause'       = @{ main = @( ,@( E 'Run service' ) ) }
        'Tap result'  = @{ main = @( ,@( E 'Question?' ) ) }
        'Question?'   = @{ main = @( @( E 'Send question' ), @( E 'Send answer' ) ) }
    }
    return Build-Workflow 'core.sub_run_tapped' $nodes $conns
}
