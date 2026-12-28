#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.cron_morning ----------------------------------------------------------------------------------------------------
# Die eine Morgen-Nachricht je Person (schedule.morning, alle 15 Minuten im Erinnerungs-Fenster). Alles entscheidet core.fn_morning_claim: wer heute
# noch keine hatte, ob im Chat Ruhe ist, was dran ist, Text und Knoepfe. Der Workflow sendet nur und meldet zurueck, ob es ankam
# (core.fn_morning_done: angekommen = gemerkt, sonst kommt es am naechsten Tag wieder). Deterministisch, kein Modell. Ungegatet ausser core aktiv:
# abgeschaltet wird je Sache (cron_enable, /reminders), dann bleibt die Nachricht leer.
function Build-CoreCronMorning {
    $trig = Build-ScheduleTrigger @(-1100, 0) -ScheduleKey 'morning'
    $gate = Build-Pg 'Core active?' @(-880, 0) "=SELECT core.fn_package_active('core') AS enabled" $null
    $ifOn = Build-If 'Active?' @(-660, 0) '={{ $json.enabled }}' 'true' 'equals' 'boolean'

    # Reihenfolge wie im Einrichtungs-Menue und beim naechsten Schritt des Orchestrators (build-time)
    $nextOrder = Get-NextStepOrder $RepoRoot
    $sqlArray = { param($Items) 'jsonb_build_array(' + ((@($Items) | ForEach-Object { "'" + $_ + "'" }) -join ', ') + ')' }
    $order = & $sqlArray $nextOrder.Order
    $planOrder = & $sqlArray $nextOrder.PlanOrder
    $claim = Build-Pg 'Claim morning' @(-440, 0) `
        "=WITH c AS MATERIALIZED (SELECT core.fn_morning_claim(jsonb_build_object('order', $order, 'plan_order', $planOrder)) AS r) SELECT c.r::text AS r FROM c;" $null

    $splitJs = @'
let r = {};
try { r = JSON.parse($input.first().json.r || '{}'); } catch (e) { r = {}; }
return (Array.isArray(r.items) ? r.items : []).map((i) => ({ json: {
  chat_id: String(i.chat_id), latches: i.latches || [], prompt_id: i.prompt_id ? String(i.prompt_id) : '', rollout_agent: String(i.rollout_agent || ''),
  messages: i.message ? JSON.stringify([Object.assign({ chat_id: String(i.chat_id) }, i.message)]) : '[]'
} }));
'@
    $split = [ordered]@{ parameters = [ordered]@{ jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-220, 0); id = (New-Id); name = 'Split people' }
    $ifPrompt = Build-If 'Question?' @(0, 0) '={{ !!$json.prompt_id }}' 'true' 'equals' 'boolean'

    # Die einzige Sache ist eine Frage: genau sie kommt neu (wie beim Tipp unter „Was ist offen?“); ist sie inzwischen beantwortet, geht nichts raus.
    $P = "`$('Split people').item.json"
    $recall = Build-Pg 'Recall question' @(220, -140) `
        "=SELECT COALESCE(core.fn_chat_prompt_recall_id(((`$1::jsonb)->>'prompt_id')::bigint), '') AS how;" `
        ([ordered]@{ prompt_id = "$P.prompt_id" }) -ContinueOnError
    $sendQuestion = Build-CallWorkflow 'Send question' @(440, -140) (Get-RequiredWorkflowId 'core.sub_send_chat_prompt' -Caller 'Build-CoreCronMorning') 'core.sub_send_chat_prompt' ([ordered]@{
        chat_id = "={{ $P.chat_id }}"; replied = 'false'; run_started_at = ''; send_next = "={{ `$json.how === 'due' ? 'morning' : '' }}"
        note_text = ''; choice_json = ''; agent = '' }) -Mode 'each'
    # Die einzige Sache ist der naechste Schritt nach einem Plan: er kommt selbst, mit seinen eigenen Knoepfen und als Bild, wenn es eins gibt.
    $ifRollout = Build-If 'Plan step?' @(220, 140) '={{ !!$json.rollout_agent }}' 'true' 'equals' 'boolean'
    $sendStep = Build-CallWorkflow 'Send plan step' @(440, 0) (Get-RequiredWorkflowId 'core.sub_plan_rollout_next' -Caller 'Build-CoreCronMorning') 'core.sub_plan_rollout_next' ([ordered]@{
        chat_id = "={{ $P.chat_id }}"; footer_key = 'core.morning.footer'; skip = 'false'; agent = "={{ $P.rollout_agent }}"; run_started_at = '' }) -Mode 'each'
    # chat_id leer: niemand hat gefragt, die Nachricht klingelt nur im Erinnerungs-Fenster
    $sendMessage = Build-CallWorkflow 'Send message' @(440, 140) (Get-RequiredWorkflowId 'core.sub_send_messages' -Caller 'Build-CoreCronMorning') 'core.sub_send_messages' ([ordered]@{
        messages = "={{ $P.messages }}"; chat_id = '' }) -Mode 'each'
    foreach ($n in @($sendQuestion, $sendStep, $sendMessage)) { $n['onError'] = 'continueRegularOutput' }
    $done = Build-Pg 'Settle' @(660, 0) "=SELECT core.fn_morning_done(`$1::jsonb) AS r;" `
        ([ordered]@{ latches = "$P.latches"; sent = "(`$json.sent === true && (!$P.prompt_id || String(`$json.prompt_id || '') === $P.prompt_id))" })

    # Eine kaputte Quelle haelt die Nachricht nicht auf, darf aber nicht still bleiben: nach dem Senden wirft der Lauf, core.sub_error_notify meldet
    # es (die DB nennt jede Quelle hoechstens einmal am Tag). Steht unter dem Sende-Ast -> laeuft danach.
    $reportJs = @'
let r = {};
try { r = JSON.parse($input.first().json.r || '{}'); } catch (e) { r = { errors: ['core.fn_morning_claim: unreadable result'] }; }
if (Array.isArray(r.errors) && r.errors.length) throw new Error(r.errors.join(' | '));
return [];
'@
    $report = [ordered]@{ parameters = [ordered]@{ jsCode = $reportJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                          position = @(-220, 420); id = (New-Id); name = 'Report broken sources' }

    $sticky = Build-Sticky 'Überblick' @(-1120, -460) -Header 'Ablauf' `
        'core.cron_morning — eine Morgen-Nachricht je Person (kein LLM)' `
        ('Schedule (schedule.morning, alle 15 Minuten im Erinnerungs-Fenster) -> Core active? -> Claim morning (core.fn_morning_claim: höchstens eine Nachricht je Person und Tag, erst nach Ruhe im Chat; sammelt über <pkg>.fn_morning_due alles, was heute dran ist und nicht eilt, und reserviert die Merker) -> Split people (je Person ein Item) -> Question? ' +
         '-> Send message (core.sub_send_messages: gemeinsame Nachricht mit einem Knopf je Sache, oder die eine Sache direkt, auch als Bild) bzw. Recall question -> Send question (die eine Sache ist eine offene Frage, core.sub_send_chat_prompt mit send_next = morning) bzw. Plan step? -> Send plan step (die eine Sache ist der nächste Schritt nach einem Plan, core.sub_plan_rollout_next) -> Settle (core.fn_morning_done: angekommen = gemerkt, sonst kommt alles am nächsten Tag wieder). ' +
         'Report broken sources läuft danach und lässt den Lauf scheitern, wenn eine Quelle warf: core.sub_error_notify meldet es, die übrigen Sachen sind trotzdem raus. War der Rechner um 10 Uhr aus, kommt die Nachricht beim ersten Lauf danach.') 460 520

    $nodes = @($trig, $gate, $ifOn, $claim, $split, $ifPrompt, $recall, $sendQuestion, $ifRollout, $sendStep, $sendMessage, $done, $report, $sticky)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Core active?' ) ) }
        'Core active?'                = @{ main = @( ,@( E 'Active?' ) ) }
        'Active?'                     = @{ main = @( @( E 'Claim morning' ), @() ) }
        'Claim morning'               = @{ main = @( ,@( (E 'Split people'), (E 'Report broken sources') ) ) }
        'Split people'                = @{ main = @( ,@( E 'Question?' ) ) }
        'Question?'                   = @{ main = @( @( E 'Recall question' ), @( E 'Plan step?' ) ) }
        'Plan step?'                  = @{ main = @( @( E 'Send plan step' ), @( E 'Send message' ) ) }
        'Send plan step'              = @{ main = @( ,@( E 'Settle' ) ) }
        'Recall question'             = @{ main = @( ,@( E 'Send question' ) ) }
        'Send question'               = @{ main = @( ,@( E 'Settle' ) ) }
        'Send message'                = @{ main = @( ,@( E 'Settle' ) ) }
    }
    return (Build-Workflow 'core.cron_morning' $nodes $conns)
}
