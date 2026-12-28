#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_plan_rollout_next (Geführte Abfolge) --------
# Die eine Stelle, die nach dem Veroeffentlichen den naechsten Schritt sendet: Laufende jeder Orchestrator-Antwort, Tipp in der Morgen-Nachricht und core.cron_morning, wenn er dort die einzige Sache ist.
# Eingang: chat_id, footer_key, skip, agent, run_started_at. Ausgang {sent}. Jeder Knoten laeuft mit onError continue: nichts hier darf eine Antwort an den Nutzer beschaedigen.
function Build-CoreSubPlanRolloutNext {
    $start = [ordered]@{
        parameters  = [ordered]@{ workflowInputs = [ordered]@{ values = @(
            [ordered]@{ name = 'chat_id' }, [ordered]@{ name = 'footer_key' }, [ordered]@{ name = 'skip' },
            [ordered]@{ name = 'agent' }, [ordered]@{ name = 'run_started_at' } ) } }
        type = 'n8n-nodes-base.executeWorkflowTrigger'; typeVersion = 1.1; position = @(-1100, 0); id = (New-Id); name = 'Start'
    }
    $skip = Build-If 'Run?' @(-880, 0) "={{ String(`$json.skip) !== 'true' }}" 'true' 'equals' 'boolean'
    $end = Build-NoOp 'Skipped' @(-660, 200)
    $claim = Build-Pg 'Claim' @(-660, 0) '=SELECT core.fn_plan_rollout_claim($1::jsonb)::text AS r;' `
        ([ordered]@{ chat_id = "String(`$('Start').first().json.chat_id || '')"
            agent = "String(`$('Start').first().json.agent || '')"; run_started_at = "String(`$('Start').first().json.run_started_at || '')" }) -ContinueOnError

    $splitJs = @"
let r = {};
try { r = JSON.parse(`$input.first().json.r || '{}'); } catch (e) { r = {}; }
const list = Array.isArray(r.messages) ? r.messages : [];
const footer = String(`$('Start').first().json.footer_key || '');
// Auch verschachtelte Text-Verweise in params ({kind:'tpl'}, z. B. core.handoff.why_rollout) brauchen ihren Text.
const nested = (x) => (x && typeof x === 'object') ? Object.values(x.params || {}).flatMap(p => (p && typeof p === 'object' && p.kind === 'tpl') ? [p.value, ...nested(p)] : []) : [];
return list.filter(m => Array.isArray(m.buttons) && m.buttons.length > 0).map(m => ({ json: Object.assign({}, m, {
  chat_id: String(m.chat_id), footer_key: footer,
  keys: [...new Set([...(m.msg || []).flatMap(x => [x && x.value, ...nested(x)]), ...m.buttons.map(b => b.text_key), ...(footer ? [footer] : [])])],
  // lines (mehrzeilige Paket-Nachricht, z. B. Bank-Zettel): Keys samt Enum-Werten sammelt fn_ui_texts_for aus doc
  doc: Array.isArray(m.lines) ? m.lines : null
}) }));
"@
    $split = [ordered]@{ parameters = [ordered]@{ jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-440, 0); id = (New-Id); name = 'Split messages'; onError = 'continueRegularOutput' }

    $split['alwaysOutputData'] = $true   # sonst endete der Lauf hier ohne Result
    $ifAny = Build-If 'Anything due?' @(-330, 200) '={{ !!$json.chat_id }}' 'true' 'equals' 'boolean'
    $keysExpr = Get-UiKeysSql $script:UiRenderKeys
    $load = Build-Pg 'Load texts' @(-220, 0) `
        ("=SELECT core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', ((`$1::jsonb)->'ui_keys') || to_jsonb($keysExpr), 'doc', (`$1::jsonb)->'doc'))::text AS ui;") `
        ([ordered]@{ chat_id = '$json.chat_id'; ui_keys = '$json.keys'; doc = '$json.doc' }) -ContinueOnError

    $buildJs = (Get-UiRenderLibJs) + @'

const m = $('Split messages').item.json;
const U = uiRender(JSON.parse($json.ui || '{}'));
let text = Array.isArray(m.lines) ? U.lines(m.lines) : U.msg(m.msg || []);
if (m.footer_key) text += '\n\n' + U.t(m.footer_key);
const buttons = (m.buttons || []).map(b => ({ text: U.fill(U.t(b.text_key), b.params || {}), data: String(b.data) }));
return { json: { chat_id: m.chat_id, text, buttons, latches: (m.latches && m.latches.length) ? m.latches : (m.latch ? [m.latch] : []),
  memory_agent: String(m.memory_agent || ''), msg: m.msg || [], picture: (m.picture && m.picture.domain) ? String(m.picture.domain) : '' } };
'@
    $build = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $buildJs }; type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(0, 0); id = (New-Id); name = 'Build message'; onError = 'continueRegularOutput' }

    # Bild zuerst (nur Schritt 1, wenn die Registry-fn Zeilen geliefert hat): sent true = Foto(s) und die Folge-Zeile sind raus, dann nichts als Text.
    $ifPicture = Build-If 'Picture step?' @(110, 0) '={{ String($json.picture || "") !== "" }}' 'true' 'equals' 'boolean'
    $pic = Build-CallWorkflow 'Send picture' @(220, -240) (Get-RequiredWorkflowId 'core.sub_send_handoff_picture' -Caller 'Build-CoreSubPlanRolloutNext') 'core.sub_send_handoff_picture' ([ordered]@{
        chat_id = "={{ String(`$('Build message').item.json.chat_id) }}"; domain = "={{ String(`$('Build message').item.json.picture) }}"; via = 'rollout'; with_effect = 'true' })
    $pic['onError'] = 'continueRegularOutput'
    $ifPicSent = Build-If 'Picture sent?' @(440, -240) "={{ `$('Send picture').item.json.sent === true }}" 'true' 'equals' 'boolean'

    $two = Build-If 'Two buttons?' @(220, 0) '={{ ($json.buttons || []).length >= 2 }}' 'true' 'equals' 'boolean'
    $chat = "={{ String(`$('Build message').item.json.chat_id) }}"
    $text = "={{ `$('Build message').item.json.text }}"
    $sendOne = New-TelegramInlineKeyboardSendNode 'Send one' -Message 'plan_rollout' @(440, 120) $text @(
        @{ Text = "={{ `$('Build message').item.json.buttons[0].text }}"; Data = "={{ `$('Build message').item.json.buttons[0].data }}" } ) -ChatIdExpr $chat
    $sendTwo = New-TelegramInlineKeyboardSendNode 'Send two' -Message 'plan_rollout' @(440, -120) $text @(
        @{ Text = "={{ `$('Build message').item.json.buttons[0].text }}"; Data = "={{ `$('Build message').item.json.buttons[0].data }}" },
        @{ Text = "={{ `$('Build message').item.json.buttons[1].text }}"; Data = "={{ `$('Build message').item.json.buttons[1].data }}" } ) -ChatIdExpr $chat
    foreach ($n in @($sendOne, $sendTwo)) { $n['onError'] = 'continueRegularOutput' }

    $sent = Build-If 'Sent?' @(660, 0) '={{ !$json.error }}' 'true' 'equals' 'boolean'
    $latchParam = [ordered]@{ latches = "`$('Build message').item.json.latches" }
    $commit = Build-Pg 'Commit latch' @(880, -120) "=SELECT count(core.fn_notify_commit(x->>'source', x->>'key')) AS n FROM jsonb_array_elements((`$1::jsonb)->'latches') x;" $latchParam -ContinueOnError
    $reset = Build-Pg 'Reset latch' @(880, 120) "=SELECT count(core.fn_notify_resolve(x->>'source', x->>'key')) AS n FROM jsonb_array_elements((`$1::jsonb)->'latches') x;" $latchParam -ContinueOnError
    $note = Build-Pg 'Note turn' @(1100, -120) `
        "=SELECT agent.fn_note_proactive_turn(`$1::jsonb) AS a, agent.fn_note_proactive_turn((`$1::jsonb) || jsonb_build_object('agent', 'orchestrator', 'via', (`$1::jsonb)->>'agent')) AS b WHERE ((`$1::jsonb)->>'agent') <> '';" `
        ([ordered]@{ chat_id = "`$('Build message').item.json.chat_id"; agent = "`$('Build message').item.json.memory_agent"; msg = "`$('Build message').item.json.msg" }) -ContinueOnError

    # Der untere Ast laeuft zuletzt; seine letzte Ausgabe ist die Antwort des Subs. Commit latch laeuft nur nach einem angekommenen Senden.
    $result = Build-Set 'Result' @(1320, 320) @( ,@('sent', "={{ `$('Commit latch').isExecuted }}", 'boolean') )
    $result['executeOnce'] = $true
    $sticky = Build-Sticky 'Überblick' @(-1140, -420) 'Geführte Abfolge: genau ein nächster Schritt' `
        'Gerufen am Ende jedes Orchestrator-Laufs (Run plan rollout) (auch nach einem Tipp auf [Nächsten Schritt zeigen] in der Morgen-Nachricht) und von core.cron_morning, wenn der Schritt dort die einzige Sache des Tages ist. Skip true: nichts. Claim = core.fn_plan_rollout_claim: Schalter, offene Karte, Entwurf der letzten 2 Stunden, am Laufende nur, wenn die Antwort zu diesem Plan gehört (Berater hat geantwortet oder der Lauf hat am Plan gearbeitet; sonst nennt ihn die Morgen-Nachricht), dann core.fn_plan_rollout_next je Domain; ein zweiter gleichzeitiger Lauf bekommt nichts. Texte in der Sprache des Empfängers (Split messages lädt auch verschachtelte Text-Verweise aus params, z. B. den Satz mit der Zahl der Einträge der Übergabe-Liste); eine Paket-Nachricht mit lines (Bank-Zettel nach dem Durchgehen) wird zeilenweise gesetzt, ihre Keys samt Enum-Werten kommen über doc, Knopf-Texte dürfen Platzhalter tragen (params). Fußzeile nur in der Morgen-Nachricht. Schritt 1 (Eintrags-Liste) trägt picture, wenn die Registry-fn des Pakets Zeilen geliefert hat: Picture step? -> Send picture (core.sub_send_handoff_picture malt und sendet das Bild samt Folge-Zeile effect als eigener Text-Nachricht) -> Picture sent? ja: Commit latch, nichts als Text; nein: die Text-Fassung wie bisher (Two buttons?), nie Bild und Text zugleich. n8n legt die Knopfzahl je Node fest, darum zwei Sende-Knoten (Paket-Schritte schicken höchstens zwei). Nach dem Senden schreibt Commit latch den Merker fest; scheitert das Senden, setzt Reset latch zurück; stirbt der Lauf dazwischen, läuft die Frist von 30 Minuten aus und der Schritt kommt wieder. Note turn trägt eine einladende Nachricht als Katalog-Schlüssel ins Gedächtnis von Agent und Router, nie als freier Text. Result meldet dem Aufrufer sent (für core.cron_morning). Alle Knoten mit onError continue: Ein Fehler hier darf nie die Antwort an den Nutzer stören.' 340 460

    $nodes = @($start, $skip, $end, $claim, $split, $ifAny, $load, $build, $ifPicture, $pic, $ifPicSent, $two, $sendOne, $sendTwo, $sent, $commit, $reset, $note, $result, $sticky)
    $conns = [ordered]@{
        'Start'          = @{ main = @( ,@( E 'Run?' ) ) }
        'Run?'           = @{ main = @( @( E 'Claim' ), @( E 'Skipped' ) ) }
        'Skipped'        = @{ main = @( ,@( E 'Result' ) ) }
        'Claim'          = @{ main = @( ,@( E 'Split messages' ) ) }
        'Split messages' = @{ main = @( ,@( E 'Anything due?' ) ) }
        'Anything due?'  = @{ main = @( @( E 'Load texts' ), @( E 'Result' ) ) }
        'Load texts'     = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'  = @{ main = @( ,@( E 'Picture step?' ) ) }
        'Picture step?'  = @{ main = @( @( E 'Send picture' ), @( E 'Two buttons?' ) ) }
        'Send picture'   = @{ main = @( ,@( E 'Picture sent?' ) ) }
        'Picture sent?'  = @{ main = @( @( E 'Commit latch' ), @( E 'Two buttons?' ) ) }
        'Two buttons?'   = @{ main = @( @( E 'Send two' ), @( E 'Send one' ) ) }
        'Send one'       = @{ main = @( ,@( E 'Sent?' ) ) }
        'Send two'       = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'          = @{ main = @( @( E 'Commit latch' ), @( E 'Reset latch' ) ) }
        'Commit latch'   = @{ main = @( ,@( (E 'Note turn'), (E 'Result') ) ) }
        'Reset latch'    = @{ main = @( ,@( E 'Result' ) ) }
    }
    return Build-Workflow 'core.sub_plan_rollout_next' $nodes $conns
}
