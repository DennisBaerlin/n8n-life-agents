#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_send_chat_prompt (offene Frage: Karte senden) ---------------------------------------------------------
# Die eine Stelle, die Karten der offenen Frage (agent.chat_prompts) an Telegram gibt. Gerufen
# vom Orchestrator am Ende jedes Laufs (send_next, replied, run_started_at, agent = wer den Lauf beantwortet hat; bei Antwort-Knoepfen choice_json) und im
# Knopf-Arm q: (note_text = Rueckfrage mit Eingabefeld, send_next = naechste Zeile des
# Stapels ohne Modell-Lauf; die getippte Karte markiert core.sub_mark_tapped). Ausgang: { sent } (eine Karte oder Antwort mit Knoepfen ist rausgegangen).
function Build-CoreSubSendChatPrompt {
    # send_next: 'true' = faellige Frage senden, 'text' = die offene Frage ohne Bild erneut (Knopf Als Text zeigen, then:'text'),
    # 'notice' = der Zeitplan eines Pakets sendet seine wartende Meldung (und nichts anderes).
    $trig = Build-Trigger @('replied', 'run_started_at', 'send_next', 'note_text', 'choice_json', 'agent', 'asked') @(-1100, 0)

    # Read prompt und Build prompt lesen $('Start').first(): mehrere Eintraege in einem Lauf schickten die Frage des ersten Chats mehrfach
    # und die der anderen nie. Darum laut abbrechen (ohne onError, vor jedem Zustandswechsel); wer je Chat sendet, ruft mit Mode each.
    $one = [ordered]@{
        parameters = [ordered]@{ jsCode = @'
const n = $input.all().length;
if (n !== 1) throw new Error('core.sub_send_chat_prompt: expects exactly one item per call, got ' + n + ' (call it with executeWorkflow mode each)');
return $input.all();
'@ }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-990, 0)
        id = (New-Id); name = 'One item'
    }

    # core.fn_next_chat_prompt aendert den Zustand (queued -> open, Sweep) -> Schreib-Cred. Die Karte kommt aus core.fn_render_prompt
    # schon in der Sprache des Chats. Fehlt die fn oder scheitert sie -> onError continue: nichts gesendet, die Antwort davor kam.
    $read = Build-Pg 'Read prompt' @(-880, 0) `
        ("=SELECT (CASE WHEN (`$1::jsonb)->>'send_next' IN ('true', 'text', 'notice') THEN core.fn_next_chat_prompt(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', " +
         "'replied', (`$1::jsonb)->>'replied' = 'true', 'run_started_at', NULLIF((`$1::jsonb)->>'run_started_at', ''), 'agent', NULLIF((`$1::jsonb)->>'agent', ''), " +
         "'asked', (`$1::jsonb)->>'asked' = 'true', 'text_only', (`$1::jsonb)->>'send_next' = 'text', 'notice', (`$1::jsonb)->>'send_next' = 'notice')) ELSE jsonb_build_object('send', false) END)::text AS r;") `
        ([ordered]@{
            chat_id        = "String(`$('Start').first().json.chat_id || '')"
            replied        = "String(`$('Start').first().json.replied || '')"
            run_started_at = "String(`$('Start').first().json.run_started_at || '')"
            send_next      = "String(`$('Start').first().json.send_next || '')"
            agent          = "String(`$('Start').first().json.agent || '')"
            asked          = "String(`$('Start').first().json.asked || '')"
        }) -ContinueOnError

    $buildJs = (Get-CardRenderJs) + @'

const S = $('Start').first().json;
const parse = (s, d) => { try { return s ? JSON.parse(s) : d; } catch (e) { return d; } };
const r = parse($json.r, {}) || {};
const C = cardRender();
// Antwort-Knoepfe (core.fn_create_choice_prompt) haengen an der Antwort des Beraters selbst; sonst die faellige Karte.
const ch = parse(S.choice_json, null);
let send = null;
if (ch && ch.prompt_id && String(ch.text || '').trim()) send = { id: ch.prompt_id, html: C.esc(String(ch.text).trim()), rows: ch.buttons };
else if (r.send === true && r.prompt_id && r.card) send = { id: r.prompt_id, html: C.html(r.card), rows: r.buttons };
// Die n8n-Tastatur hat feste Plaetze: erlaubt sind 1-3 Knoepfe in einer Reihe oder 1-3 Reihen mit je einem Knopf;
// jede andere Form wird zu einem Knopf je Reihe (hoechstens drei).
let rows = (send && Array.isArray(send.rows)) ? send.rows.filter((x) => Array.isArray(x) && x.length) : [];
let shape = rows.map((x) => x.length).join('+');
if (rows.length && !['1', '2', '3', '1+1', '1+1+1'].includes(shape)) { rows = rows.flat().slice(0, 3).map((b) => [b]); shape = rows.map((x) => x.length).join('+'); }
const buttons = rows.flat().map((b) => ({ text: String((b && b.text) || '?'), data: String((b && b.data) || '').slice(0, 64) }));
const note = String(S.note_text || '').trim();
// Veraltete Knoepfe: Text-Nachricht neu zeichnen, Foto ueber seine Bildunterschrift (photo, caption aus der DB).
const stale = (Array.isArray(r.stale) ? r.stale : []).filter((x) => x && x.message_id && (x.photo ? x.caption : x.card))
  .map((x) => ({ message_id: String(x.message_id), photo: !!x.photo, html: x.photo ? C.esc(String(x.caption)) : C.html(x.card) }));
// Frage mit Bild (core.fn_render_prompt picture): Antwort-Knoepfe zu zweit je Reihe (Relay: hoechstens 4 Reihen zu 2), dazu
// Als-Text-zeigen und zuletzt ggf. Abschalten (cron_off, docs/reference/ui.md *Frage mit Bild*); passt das nicht, bleibt es
// bei der Text-Fassung. Tests: tests/cards/send_prompt_picture.test.mjs
let pic = null;
if (send && !ch && r.picture && r.picture.template && r.picture.data) {
  const isOff = (b) => b.data.startsWith('cron_off:');
  const ans = buttons.filter((b) => !isOff(b));
  const prow = [];
  for (let i = 0; i < ans.length; i += 2) prow.push(ans.slice(i, i + 2));
  const extra = (Array.isArray(r.picture.buttons_extra) ? r.picture.buttons_extra : []).filter((x) => Array.isArray(x) && x.length);
  const rows2 = prow.concat(extra.map((x) => x.map((b) => ({ text: String(b.text || '?'), data: String(b.data || '').slice(0, 64) }))),
                            buttons.filter(isOff).map((b) => [b]));
  if (rows2.length <= 4) pic = { template: String(r.picture.template), lang: String(r.picture.lang || 'en'), data: r.picture.data,
                                 caption: String(r.picture.caption || ''), rows: rows2 };
}
return { json: {
  chat_id: String(S.chat_id || ''), note_html: note ? C.esc(note) : '',
  send: !!send, id: send ? send.id : null, html: send ? send.html : '', shape: send ? shape : '', buttons, stale, pic
} };
'@
    $build = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $buildJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-660, 0); id = (New-Id); name = 'Build prompt'; onError = 'continueRegularOutput' }

    $B = "`$('Build prompt').first().json"
    $chat = "={{ String($B.chat_id) }}"
    $ifNote = Build-If 'Note?' @(0, 0) "={{ !!$B.note_html }}" 'true' 'equals' 'boolean'
    # Nur der Zeitplan-Lauf (notice) kommt ungefragt; sonst steht die Karte im laufenden Gespraech oder ist die Antwort selbst.
    $inTalk = "String(`$('Start').first().json.send_next || '') !== 'notice'"
    $note = New-TelegramSendNode 'Send note' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(220, -120) "={{ $B.note_html }}" -ChatIdExpr $chat -NoEscape -ParseMode 'HTML' `
        -ForceReply -OnError 'continueRegularOutput'
    $ifSend = Build-If 'Send?' @(440, 0) "={{ $B.send === true }}" 'true' 'equals' 'boolean'
    # Frage mit Bild: Einstellungen getrennt (fehlt ein Wert, scheitert nur dieser Knoten und die Frage kommt als Text), Malen mit
    # Budget, geschuetztes Foto ueber das Relay; kein Bild, Gateway ohne Antwort oder sicher abgelehnt -> Text-Fassung, nie beides.
    $ifPic = Build-If 'Picture?' @(560, -700) "={{ !!$B.pic }}" 'true' 'equals' 'boolean'
    $cfg = Build-Pg 'Read cards config' @(700, -820) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, " +
         "core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") ([ordered]@{}) -ContinueOnError
    $sequenceJs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\cards\picture_sequence.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = $sequenceJs + @'
const R = $('Read cards config').first().json;
const P =$('Build prompt').first().json.pic || {};
let png = null;
if (!R.error && R.theme && Number(R.budget_ms) > 0) {
  try {
    const res = await this.helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(Number(R.budget_ms))),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: P.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: P.lang || 'en', data: P.data }) });
    if (res.statusCode === 200) png = Buffer.from(res.body).toString('base64');
  } catch (e) { png = null; }
}
// ein Bild: keine Marke „Bild i von n“ (sonst Text-Fassung)
if (png && checkPictureSequence([P], [String(P.caption || '')])) png = null;
return [{ json: { png } }];
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(880, -820); id = (New-Id); name = 'Paint picture' }
    $ifPainted = Build-If 'Painted?' @(1060, -820) '={{ !!$json.png }}' 'true' 'equals' 'boolean'
    $photo = New-TelegramPhotoSendChain -Message 'prompt_kind' -ReplyWhenJs $inTalk @(1240, -900) -ItemJs "`$('Paint picture').first().json" -OnSent 'Record message' -OnFailed 'Buttons' -ChatIdJs "String($B.chat_id)" -PhotoJs '$json.png' `
        -CaptionJs "$B.pic.caption" -ButtonsJs "$B.pic.rows"
    $shapes = @('1', '2', '3', '1+1', '1+1+1')
    $count = Build-Switch 'Buttons' @(660, -120) @($shapes | ForEach-Object {
        @{ Left = "={{ $B.shape === '$_' }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = ('s' + ($_ -replace '\+', '_')) }
    })
    $text = "={{ $B.html }}"
    $btn = { param($i) @{ Text = "={{ $B.buttons[$i].text }}"; Data = "={{ $B.buttons[$i].data }}" } }
    $sends = @(
        (New-TelegramInlineKeyboardSendNode 'Send card 1' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, -520) $text @( (& $btn 0) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send card 2' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, -380) $text @( (& $btn 0), (& $btn 1) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send card 3' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, -240) $text @( (& $btn 0), (& $btn 1), (& $btn 2) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send card 1+1' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, -100) $text -Rows @( @( (& $btn 0) ), @( (& $btn 1) ) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramInlineKeyboardSendNode 'Send card 1+1+1' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, 40) $text -Rows @( @( (& $btn 0) ), @( (& $btn 1) ), @( (& $btn 2) ) ) -ChatIdExpr $chat -NoEscape -ParseMode 'HTML'),
        (New-TelegramSendNode 'Send card plain' -Message 'prompt_kind' -ReplyWhenJs $inTalk @(880, 180) $text -ChatIdExpr $chat -NoEscape -ParseMode 'HTML')
    )
    foreach ($n in $sends) { $n['onError'] = 'continueRegularOutput' }
    # message_id: Text-Sends liefern result.message_id, das Relay-Foto body.result.message_id (fullResponse); photo merkt den Weg
    # fuer spaetere Bearbeitungen (Bildunterschrift statt Text).
    $record = Build-Pg 'Record message' @(1600, -120) '=SELECT core.fn_chat_prompt_sent($1::jsonb) AS r, NULLIF(($1::jsonb)->>''message_id'', '''') AS message_id;' `
        ([ordered]@{ prompt_id = "String($B.id)"
                     message_id = "String(((`$json.result) || {}).message_id || (((`$json.body) || {}).result || {}).message_id || '')"
                     photo = "String(!!(`$json.body && `$json.statusCode))" }) -ContinueOnError

    # Alte Nachrichten, deren Knoepfe veraltet sind (die DB nennt sie mit ihrer Karte): ohne Knoepfe neu zeichnen. n8n kennt kein
    # editMessageReplyMarkup, Knoepfe entfernen geht nur mit Text.
    # Lehnt Telegram das Wiederholen ab, behaelt die eigene fruehere Nachricht (own) ihre Knoepfe: sonst waere die Frage nirgends tippbar.
    $staleJs = "($B.stale || []).filter((x) => !x.own || (`$('Record message').isExecuted && !!(`$('Record message').first().json || {}).message_id))"
    $ifStale = Build-If 'Stale?' @(1320, 0) "={{ $staleJs.length > 0 }}" 'true' 'equals' 'boolean'
    $splitStale = [ordered]@{ parameters = [ordered]@{ jsCode = "return $staleJs.map((x) => ({ json: x }));" }
                              type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(1540, -120); id = (New-Id); name = 'Split stale' }
    $ifStalePhoto = Build-If 'Stale photo?' @(1760, -120) '={{ $json.photo === true }}' 'true' 'equals' 'boolean'
    $clearStaleCap = New-TelegramEditCaptionNode 'Clear stale photo buttons' @(1980, -200) -ChatIdJs "String($B.chat_id)" `
        -MessageIdJs 'Number($json.message_id)' -CaptionHtmlJs '$json.html'
    $clearStale = New-TelegramEditMessageNode 'Clear stale buttons' @(1980, -40) -ChatIdExpr $chat -MessageIdExpr '={{ $json.message_id }}' `
        -TextExpr '={{ $json.html }}'
    # sent = Telegram hat die Nachricht angenommen (message_id da), nicht nur geplant: sonst sendet der Orchestrator den festen Hinweis.
    # prompt_id = die gesendete Frage (ein Aufrufer, der eine bestimmte Frage angelegt hat, prueft damit, ob genau sie hinausging).
    $result = Build-Set 'Result' @(2200, 0) @(
        ,@('sent', "={{ `$('Record message').isExecuted && !!((`$('Record message').first().json || {}).message_id) }}", 'boolean')
        ,@('prompt_id', "={{ `$('Record message').isExecuted && `$('Build prompt').first().json.id ? String(`$('Build prompt').first().json.id) : '' }}", 'string') )
    $result['executeOnce'] = $true

    $sticky = Build-Sticky 'Überblick' @(-1140, -500) -Header 'Ablauf' 'Offene Frage: Karte senden' `
        ('Die eine Stelle, die Karten der offenen Frage (agent.chat_prompts) sendet; der Orchestrator ruft sie am Ende jedes Laufs und im Knopf-Arm q:. ' +
         'Read prompt: core.fn_next_chat_prompt (nur bei send_next; agent = wer den Lauf beantwortet hat, schweigt ein Berater, kommt seine wartende Frage neu; eine wartende Zeile wird offen und gesendet, eine ältere nie unter eine Antwort: sie bleibt oben stehen, ein Hinweis wird vorher aufgefrischt oder zurückgezogen; eine Auswahl-Frage, deren Senden nie bestätigt wurde, ersetzt sie nach 10 Minuten, damit die Schlange weiterläuft). Die Karte (core.fn_render_prompt) kommt fertig übersetzt als Zeilen. ' +
         'Build prompt: der gemeinsame Renderer (Get-CardRenderJs) macht daraus Telegram-HTML und escapt jeden Wert. Hat der Berater Antwort-Knöpfe geschrieben (choice_json aus core.fn_create_choice_prompt), geht seine Antwort selbst mit den Knöpfen raus. ' +
         'Die getippte Karte markiert der gemeinsame Knopf-Ausgang core.sub_mark_tapped (Orchestrator), nicht diese Stelle. Reihenfolge: Rückfrage „Was soll anders sein?“ mit Eingabefeld (ForceReply) -> neue Karte; die Knopf-Form (1 bis 3 in einer Reihe oder je einer pro Reihe) wählt den passenden Send-Knoten, weil die n8n-Tastatur feste Plätze hat -> Record message (core.fn_chat_prompt_sent merkt die Nachricht) -> Clear stale buttons: alte Nachrichten mit veralteten Knöpfen ohne Knöpfe neu zeichnen. ' +
         'One item bricht laut ab, wenn mehr als ein Eintrag ankommt (je Chat ein Aufruf, executeWorkflow mode each). Sonst jeder Knoten onError continue: ein Fehler hier kostet nur die Karte, nie die Antwort davor. Result.sent sagt dem Orchestrator, ob etwas rausging (sonst sendet er bei leerer Berater-Antwort den festen Hinweis).') 420 620

    $stickyPic = Build-Sticky 'Frage mit Bild' @(560, -1120) 'Bild statt Text, Text als Ersatz' `
        ('Trägt die Karte ein Bild (card.picture, core.fn_render_prompt: Vorlage, gerenderte Daten, eine Zeile, Knöpfe Als Text zeigen und Abschalten): Read cards config -> Paint picture (Bild-Maler 127.0.0.1:8085, Budget cards.paint_budget_ms) -> Send photo (geschützt über das Telegram-Relay, Antwort-Knöpfe zu zweit je Reihe, höchstens 4 Reihen). ' +
         'Kein Bild (Maler fehlt, Zeitlimit, Einstellung fehlt) -> Buttons (Text-Fassung). Gesendet ist das Foto nur, wenn das Relay ok:true meldet (Photo sent?); jede andere Antwort bekommt nach 1,5 s einen zweiten Versuch (nicht bei sicherem Nein, 4xx), scheitert er -> Buttons (Text-Fassung). Kam das Foto trotz Fehlermeldung an, steht die Frage doppelt da. ' +
         'Record message merkt message_id und photo (core.fn_chat_prompt_sent): Knopf-Ausgang und veraltete Knöpfe nehmen dann die Bildunterschrift (Stale photo? -> Clear stale photo buttons, Relay editMessageCaption). Als Text zeigen (q:<id>:text) kommt mit send_next = text zurück (text_only): dieselbe offene Frage ohne Bild.') 420 420
    $nodes = @($trig, $one, $read, $build, $ifNote, $note, $ifSend, $ifPic, $cfg, $paint, $ifPainted) + $photo.Nodes + @($count) + $sends +
        @($record, $ifStale, $splitStale, $ifStalePhoto, $clearStale, $clearStaleCap, $result, $sticky, $stickyPic)
    $conns = [ordered]@{
        'Start'            = @{ main = @( ,@( E 'One item' ) ) }
        'One item'         = @{ main = @( ,@( E 'Read prompt' ) ) }
        'Read prompt'      = @{ main = @( ,@( E 'Build prompt' ) ) }
        'Build prompt'     = @{ main = @( ,@( E 'Note?' ) ) }
        'Note?'            = @{ main = @( @( E 'Send note' ), @( E 'Send?' ) ) }
        'Send note'        = @{ main = @( ,@( E 'Send?' ) ) }
        'Send?'            = @{ main = @( @( E 'Picture?' ), @( E 'Stale?' ) ) }
        'Picture?'         = @{ main = @( @( E 'Read cards config' ), @( E 'Buttons' ) ) }
        'Read cards config' = @{ main = @( ,@( E 'Paint picture' ) ) }
        'Paint picture'    = @{ main = @( ,@( E 'Painted?' ) ) }
        'Painted?'         = @{ main = @( @( E 'Send photo' ), @( E 'Buttons' ) ) }
        'Buttons'          = @{ main = @( @( E 'Send card 1' ), @( E 'Send card 2' ), @( E 'Send card 3' ), @( E 'Send card 1+1' ), @( E 'Send card 1+1+1' ), @( E 'Send card plain' ) ) }
        'Record message'   = @{ main = @( ,@( E 'Stale?' ) ) }
        'Stale?'           = @{ main = @( @( E 'Split stale' ), @( E 'Result' ) ) }
        'Split stale'      = @{ main = @( ,@( E 'Stale photo?' ) ) }
        'Stale photo?'     = @{ main = @( @( E 'Clear stale photo buttons' ), @( E 'Clear stale buttons' ) ) }
        'Clear stale buttons' = @{ main = @( ,@( E 'Result' ) ) }
        'Clear stale photo buttons' = @{ main = @( ,@( E 'Result' ) ) }
    }
    foreach ($n in $sends) { $conns[$n.name] = @{ main = @( ,@( E 'Record message' ) ) } }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    return Build-Workflow 'core.sub_send_chat_prompt' $nodes $conns
}
