#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_send_messages (fertige Nachrichten mit Knoepfen senden) ------------------------------------------------
# Sendet eine Liste {chat_id, text, parts?, buttons:[[{text,data}]], picture?, note?}, die eine DB-fn fertig gebaut hat (KI-Pause:
# core.fn_llm_incident_note, core.fn_llm_probe_result; Antwort eines Knopf-Handlers; „Was ist offen?“ core.fn_open_items_message;
# Morgen-Nachricht core.fn_morning_claim).
# parts [{t, b?}] = derselbe Text in Stuecken, b:true fett; fehlt es, geht text ohne Auszeichnung raus.
# picture {template, lang, data, caption, buttons} = dieselbe Nachricht als Bild mit eigener Zeile und eigenen Knopf-Reihen; text und buttons
# bleiben der Ersatz, wenn es nicht gemalt oder nicht gesendet werden kann. note {agent, msg} = Eintrag in beide Gedaechtnisse
# (agent.fn_note_proactive_turn), damit eine freie Antwort die Nachricht kennt; nur, wenn sie ankam.
# Gerufen vom Orchestrator, von core.cron_morning, core.main_app_serve, core.sub_llm_probe und core.sub_error_notify. Eingang messages =
# JSON-Text (der Aufruf-Knoten wandelt Felder in Text). Ein Sendefehler bricht nicht ab (onError continue), die uebrigen gehen trotzdem
# raus. Ausgang {sent, chat_id} der zuletzt gesendeten Nachricht: wer es braucht, ruft je Nachricht einmal (Mode each).
function Build-CoreSubSendMessages {
    $trig = Build-Trigger @('messages') @(-880, 0)

    # Tastaturen sind in n8n statisch: erlaubte Formen 0, 1, 2 (eine Reihe), 1+1, 1+1+1, 1+1+1+1 (je Reihe
    # einer); jede andere Form wird zu einem Knopf je Reihe (hoechstens vier). Text als HTML-Plain (& < > escapt, parse_mode HTML wie die Relay-Kette).
    $splitJs = @'
let list = [];
try { list = JSON.parse(String($('Start').first().json.messages || '[]')); } catch (e) { list = []; }
if (!Array.isArray(list)) list = [];
const esc = (s) => String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
return list.filter((m) => m && String(m.chat_id || '').match(/^-?[0-9]{1,18}$/) && String(m.text || '').trim()).map((m) => {
  let rows = Array.isArray(m.buttons) ? m.buttons.filter((r) => Array.isArray(r) && r.length) : [];
  let shape = rows.map((r) => r.length).join('+');
  if (rows.length && !['1', '2', '1+1', '1+1+1', '1+1+1+1'].includes(shape)) { rows = rows.flat().slice(0, 4).map((b) => [b]); shape = rows.map((r) => r.length).join('+'); }
  const buttons = rows.flat().map((b) => ({ text: String((b && b.text) || '?'), data: String((b && b.data) || '').slice(0, 64) }));
  const parts = Array.isArray(m.parts) && m.parts.length ? m.parts : null;
  const html = parts ? parts.map((p) => (p && p.b ? '<b>' + esc(p.t) + '</b>' : esc(p && p.t))).join('').trim() : esc(String(m.text).trim());
  const p = m.picture && m.picture.template && m.picture.data ? m.picture : null;
  const pic = p ? { template: String(p.template), lang: String(p.lang || 'en'), data: p.data, caption: String(p.caption || ''),
    rows: (Array.isArray(p.buttons) ? p.buttons : []).map((r) => r.map((b) => ({ text: String(b.text || '?'), data: String(b.data || '').slice(0, 64) }))) } : null;
  const note = m.note && m.note.agent && m.note.msg ? m.note : null;
  return { json: { chat_id: String(m.chat_id), html, shape: shape || '0', buttons, pic, note } };
});
'@
    $split = [ordered]@{
        parameters = [ordered]@{ jsCode = $splitJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-660, 0)
        id = (New-Id); name = 'Split messages'
    }
    # Hinter dem Bild-Weg traegt $json nicht mehr die Nachricht -> alle Knoten danach lesen sie ueber die Paarung.
    $M = "`$('Split messages').item.json"
    $toSelf = "$M.chat_id === String(`$('Start').first().json.chat_id || '')"
    $picture = New-PictureOrTextChain -PicJs "$M.pic" -ChatIdJs "String($M.chat_id)" -Pos @(-440, 0) -SentTarget 'Sent' -TextTarget 'Buttons' `
        -Message 'morning' -ReplyWhenJs $toSelf
    $shape = Build-Switch 'Buttons' @(440, 0) @(
        @{ Left = "={{ $M.shape === '1' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 's1' }
        @{ Left = "={{ $M.shape === '2' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 's2' }
        @{ Left = "={{ $M.shape === '1+1' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 's1_1' }
        @{ Left = "={{ $M.shape === '1+1+1' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 's1_1_1' }
        @{ Left = "={{ $M.shape === '1+1+1+1' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 's1_1_1_1' }
    )
    $chat = "={{ String($M.chat_id) }}"
    $text = "={{ $M.html }}"
    $btn = { param($i) @{ Text = "={{ $M.buttons[$i].text }}"; Data = "={{ $M.buttons[$i].data }}" } }
    $sends = @(
        (New-TelegramInlineKeyboardSendNode 'Send 1' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, -240) $text @( (& $btn 0) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send 2' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, -80) $text @( (& $btn 0), (& $btn 1) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send 1+1' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, 80) $text -Rows @( @( (& $btn 0) ), @( (& $btn 1) ) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send 1+1+1' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, 240) $text -Rows @( @( (& $btn 0) ), @( (& $btn 1) ), @( (& $btn 2) ) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send 1+1+1+1' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, 400) $text -Rows @( @( (& $btn 0) ), @( (& $btn 1) ), @( (& $btn 2) ), @( (& $btn 3) ) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramSendNode 'Send plain' -Message 'llm_pause' -ReplyWhenJs $toSelf @(660, 560) $text -ChatIdExpr $chat -NoEscape -ParseMode 'HTML')
    )
    foreach ($n in $sends) { $n['onError'] = 'continueRegularOutput' }
    # Angenommen hat Telegram nur, was eine message_id bekam (Text: result, Foto ueber das Relay: body.result).
    $sent = Build-Set 'Sent' @(1760, 0) @(
        ,@('sent', "={{ !!(((`$json.result || {}).message_id) || (((`$json.body || {}).result || {}).message_id)) }}", 'boolean')
        ,@('chat_id', $chat, 'string'))
    $ifNote = Build-If 'Note?' @(1980, 0) "={{ `$json.sent === true && !!$M.note }}" 'true' 'equals' 'boolean'
    $note = Build-Pg 'Note turn' @(2200, -120) `
        ("=SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', (`$1::jsonb)->>'agent', 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'orchestrator', 'via', (`$1::jsonb)->>'agent', 'msg', (`$1::jsonb)->'msg')) AS b;") `
        ([ordered]@{ chat_id = "$M.chat_id"; agent = "$M.note.agent"; msg = "$M.note.msg" }) -ContinueOnError
    $result = Build-Set 'Result' @(2420, 0) @(
        ,@('sent', "={{ `$('Sent').item.json.sent }}", 'boolean')
        ,@('chat_id', "={{ `$('Sent').item.json.chat_id }}", 'string'))

    $sticky = Build-Sticky 'Überblick' @(-900, -620) -Header 'Ablauf' `
        'core.sub_send_messages — fertige Nachrichten mit Knöpfen senden (kein LLM)' `
        ('Start (messages = JSON-Text einer Liste {chat_id, text, parts?, buttons, picture?, note?}) -> Split messages (je Nachricht ein Item; ungültige chat_id oder leerer Text fällt weg; Text als HTML-Plain escapt) -> Picture? ' +
         '(nur mit picture: Read cards config -> Paint picture, Bild-Maler 127.0.0.1:8085 -> Painted? -> Send photo, geschützt über das Telegram-Relay, mit eigener Zeile und eigenen Knopf-Reihen; kein Bild oder nicht gesendet -> weiter als Text) -> ' +
         'Buttons (Form der Tastatur: 1 Knopf, 2 nebeneinander, 2 bis 4 untereinander, sonst ohne) -> Send 1 / Send 2 / Send 1+1 / Send 1+1+1 / Send 1+1+1+1 / Send plain -> Sent (hat Telegram eine message_id vergeben?) -> Note? -> Note turn (nur mit note und nur, wenn sie ankam: Eintrag in das Gedächtnis des Beraters und des Orchestrators) -> Result {sent, chat_id}. ' +
         'Fettes kommt als parts [{t, b}], nie als HTML. n8n-Tastaturen haben feste Plätze, darum eine Sende-Node je Form; eine andere Form wird zu höchstens vier Knöpfen untereinander. Texte und Knöpfe baut die DB fertig in der Sprache des Empfängers. Sendefehler: onError continue, die übrigen Nachrichten gehen trotzdem raus. Die Send-Knoten tragen den Schlüssel llm_pause, der Foto-Weg morning; beide klingeln gleich (Antwort im selben Chat immer, sonst nur im Erinnerungs-Fenster).') 420 420

    $nodes = @($trig, $split) + $picture.Nodes + @($shape) + $sends + @($sent, $ifNote, $note, $result, $sticky)
    $conns = $picture.Conns
    foreach ($pair in @(@('Start', 'Split messages'), @('Split messages', $picture.Entry), @('Sent', 'Note?'), @('Note turn', 'Result')) + @($sends | ForEach-Object { ,@($_.name, 'Sent') })) {
        $conns[$pair[0]] = @{ main = @( ,@( E $pair[1] ) ) }
    }
    $conns['Buttons'] = @{ main = @( $sends | ForEach-Object { ,@( E $_.name ) } ) }   # Reihenfolge der Sends = Ausgaenge von Buttons, zuletzt extra
    $conns['Note?'] = @{ main = @( @( E 'Note turn' ), @( E 'Result' ) ) }
    return Build-Workflow 'core.sub_send_messages' $nodes $conns
}
