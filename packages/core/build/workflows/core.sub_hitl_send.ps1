#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_hitl_send (Karte des HITL-Gates malen und senden) ------------------------------------------------------
# Mal- und Sende-Teil von New-HitlCardWait (scripts/build/lib/hitl.ps1). Aufrufer nur das Gate und core.sub_hitl_tap (mode text, Knopf
# "Als Text zeigen"); Waechter scripts/lib/workflow_lint_hitl_card.ps1. Eingang: token und mode. Empfaenger, Texte, Knoepfe und Bilddaten
# liest er aus der Karten-Zeile (agent.fn_get_hitl_card_message, ohne Weck-Adresse), nie aus Eingaben. Entscheidet, wartet, schliesst nichts.
# Ausgang {ok:true, form: picture|text}. Ein Foto gilt nur mit ok:true als gesendet, sonst nach einem zweiten Versuch die Text-Fassung
# (New-TelegramPhotoSendChain). Scheitert auch sie oder ein anderer Schritt, bricht der Lauf ab; das Gate endet dann ohne Write.
function Build-CoreSubHitlSend {
    $trig = Build-Trigger @('token', 'mode') @(-1320, 0)
    $read = Build-Pg 'Read card' @(-1100, 0) '=SELECT agent.fn_get_hitl_card_message($1::jsonb) AS c;' ([ordered]@{ token = "String(`$('Start').first().json.token || '')" })
    $C = "`$('Read card').first().json.c"
    $chat = "={{ String($C.card_chat_id || '') }}"
    $isPicture = Build-If 'Picture wanted?' @(-880, 0) "={{ String(`$('Start').first().json.mode || '') !== 'text' && Array.isArray($C.picture) && $C.picture.length > 0 }}" 'true' 'equals' 'boolean'
    # Fehlt ein Wert, scheitert nur dieser Knoten und es bleibt bei der Text-Fassung (wie core.sub_send_handoff_picture).
    $cfg = Build-Pg 'Read cards config' @(-660, -160) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'confirm_picture') AS confirm_picture, " +
         "core.fn_config_require('core', 'cards', 'confirm_budget_ms') AS budget_ms, core.fn_config_require('core', 'cards', 'max_images') AS max_images;") ([ordered]@{}) -ContinueOnError

    $listPictureJs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\cards\list_picture.js'), [System.Text.UTF8Encoding]::new($false))
    $sequenceJs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\cards\picture_sequence.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = $listPictureJs + $sequenceJs + @'

// Ausgang {form:'text'} = Text-Fassung senden; {form:'picture', photos}. Alle Bilder eines Kandidaten sind gemalt, bevor eines rausgeht.
const C = $('Read card').first().json.c;
const R = $('Read cards config').first().json;
if (R.error || String(R.confirm_picture) !== 'true' || !(Number(R.budget_ms) > 0)) return [{ json: { form: 'text', why: R.error ? 'config_missing' : 'switched_off' } }];
const helpers = this.helpers;
const t0 = Date.now();
// Der Bild-Maler (provisioning/card_renderer) lauscht im Pod auf 127.0.0.1:8085; das Budget gilt fuer alle Bilder zusammen.
const paint = async (spec) => {
  const left = Number(R.budget_ms) - (Date.now() - t0);
  if (!(left > 0)) return { ok: false, reason: 'budget' };
  try {
    const out = await helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(left)),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: spec.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: C.lang || 'en', data: spec.data }) });
    const buf = Buffer.from(out.body);
    if (out.statusCode === 200) return { ok: true, png: buf.toString('base64') };
    let reason = 'paint_failed';
    try { reason = JSON.parse(buf.toString('utf8')).reason || reason; } catch (e) { /* kein JSON */ }
    return { ok: false, reason };
  } catch (e) { return { ok: false, reason: 'unreachable' }; }
};
const cands = C.picture.filter((c) => c.length <= Number(R.max_images));
const pick = await pickPictures(cands, paint);
if (!pick.images) return [{ json: { form: 'text', why: pick.text, ms: Date.now() - t0 } }];
// Knoepfe und die Zeile der Karte nur am letzten Bild; davor traegt jedes Bild die Marke im Kopf und die Zeile
// core.hitl.caption_part (spec.caption aus object_picture.js).
const specs = cands[pick.candidate];
const rows = (C.buttons || []).map((r) => r.map((b) => ({ text: String(b.text), data: 'hitl:' + C.token + ':' + b.choice })));
const last = pick.images.length - 1;
const texts = specs.map((s, i) => (i === last ? String(C.caption || '') : String(s.caption || '')));
const bad = checkPictureSequence(specs, texts);
if (bad) return [{ json: { form: 'text', why: bad, ms: Date.now() - t0 } }];
return [{ json: { form: 'picture', ms: Date.now() - t0, photos: pick.images.map((img, i) => ({ png: img.png, text: texts[i], buttons: i === last ? rows : null, last: i === last })) } }];
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-440, -160); id = (New-Id); name = 'Paint card' }
    $painted = Build-If 'Painted?' @(-220, -160) "={{ `$json.form === 'picture' }}" 'true' 'equals' 'boolean'
    $split = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = "return `$('Paint card').first().json.photos.map((p) => ({ json: p }));" }
                         type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(0, -240); id = (New-Id); name = 'Split photos' }
    $loop = Build-Loop 'Loop photos' @(220, -240)
    $photo = New-TelegramPhotoSendChain -Message 'approval_request' -ReplyWhenJs "$C.for_asker === true" @(440, -160) -ChatIdJs "String($C.card_chat_id || '')" -PhotoJs '$json.png' -CaptionJs '$json.text' -ButtonsJs '$json.buttons' `
        -ItemJs "`$('Loop photos').first(1).json" -OnSent 'Remember photo' -OnFailed 'Split card text'
    $pace = Build-WaitSeconds 'Pace photos' @(1320, -320) 1.2

    # Text-Fassung: alle Teile in Reihenfolge, Knoepfe nur am letzten. Tastaturen sind in n8n statisch -> je Form ein Knoten; der Switch
    # gibt die Teile ohne Knoepfe am ersten Ausgang aus, sie gehen deshalb vor dem letzten raus. Knopf t gehoert nur ans Bild.
    $textJs = @'
const C = $('Read card').first().json.c;
const btn = (C.buttons || []).flat().filter((b) => ['a', 'e', 'd'].includes(b.choice)).map((b) => ({ text: String(b.text), data: 'hitl:' + C.token + ':' + b.choice }));
const parts = (C.card_parts || []).map(String).filter((p) => p.trim());
if (!parts.length) throw new Error('hitl card without text version');
return parts.map((text, i) => ({ json: { text, buttons: btn, shape: i < parts.length - 1 || btn.length < 2 ? 'plain' : (btn.length === 3 ? 'three' : 'two') } }));
'@
    $splitText = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $textJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                             position = @(-220, 240); id = (New-Id); name = 'Split card text' }
    $shape = Build-Switch 'Buttons' @(0, 240) @(
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'plain'; OutputKey = 'plain' }
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'two'; OutputKey = 'two' }
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'three'; OutputKey = 'three' }
    )
    $btn = { param($i) @{ Text = "={{ `$json.buttons[$i].text }}"; Data = "={{ `$json.buttons[$i].data }}" } }
    $plain = New-TelegramSendNode 'Send text part' -Message 'approval_request' -ReplyWhenJs "$C.for_asker === true" @(220, 80) '={{ $json.text }}' -ChatIdExpr $chat
    $two = New-TelegramInlineKeyboardSendNode 'Send text (two buttons)' -Message 'approval_request' -ReplyWhenJs "$C.for_asker === true" @(220, 240) '={{ $json.text }}' -Buttons @((& $btn 0), (& $btn 1)) -ChatIdExpr $chat
    $three = New-TelegramInlineKeyboardSendNode 'Send text (three buttons)' -Message 'approval_request' -ReplyWhenJs "$C.for_asker === true" @(220, 400) '={{ $json.text }}' -Rows @(@((& $btn 0), (& $btn 1)), @(, (& $btn 2))) -ChatIdExpr $chat

    # Nur Nachrichten mit Knoepfen kommen an die Karte (Zeile bzw. Text dazu), damit sie nach dem Tipp markiert werden koennen.
    $keepPhoto = Build-Pg 'Remember photo' @(1100, -320) '=SELECT agent.fn_set_hitl_card_message($1::jsonb) AS r;' ([ordered]@{ token = "String($C.token)"
        messages = "[{ id: Number((((`$json.body || {}).result || {}).message_id) || 0), kind: 'photo', text: String($C.caption || '') }].filter((m) => m.id > 0 && `$('Loop photos').first(1).json.last === true)" }) -ContinueOnError
    $keepText = Build-Pg 'Remember text' @(440, 320) '=SELECT agent.fn_set_hitl_card_message($1::jsonb) AS r;' ([ordered]@{ token = "String($C.token)"
        messages = "[{ id: Number(((`$json.result || {}).message_id) || 0), kind: 'text', text: String(((`$json.result || {}).text) || '') }].filter((m) => m.id > 0)" }) -ContinueOnError

    # Je Tupel eine Zeile (Save-WorkflowFile bricht sonst ab): auf einer Zeile verschachtelt PowerShell sie.
    $retPicture = Build-Return @(440, -400) @(
        ,@('ok', 'true', 'boolean')
        ,@('form', 'picture', 'string')
    ) -Name 'Return picture'
    $retPicture['executeOnce'] = $true   # nach der Foto-Schleife kommen n Items an
    $retText = Build-Return @(660, 240) @(
        ,@('ok', 'true', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return text'
    $retText['executeOnce'] = $true

    $sticky = Build-Sticky 'Überblick' @(-1340, -620) -Header 'Ablauf' 'Bestätigungs-Karte malen und senden' `
        ('Mal- und Sende-Teil der Bestätigungs-Karten (New-HitlCardWait). Aufrufer sind nur das Gate (agent.tool_human_approval) und core.sub_hitl_tap (Knopf Als Text zeigen), ein Wächter in workflow_lint prüft das. ' +
         'EINGANG: nur token und mode. Read card liest Empfänger, Text-Fassung, Knöpfe, Bildzeile und Bilddaten aus agent.hitl_cards (agent.fn_get_hitl_card_message); die Weck-Adresse ist nicht dabei. Geschlossene oder unbekannte Karte: Fehler, es geht nichts raus. ' +
         'BILD: Paint card malt alle Bilder, bevor eines gesendet wird (Stufen aus object_picture.js, zusammen höchstens cards.confirm_budget_ms). Knöpfe nur am letzten Bild; mehrere Bilder tragen im Kopf die Marke Bild i von n, jedes vor dem letzten darunter die Zeile core.hitl.caption_part. Vor dem Senden prüft checkPictureSequence (picture_sequence.js) Marken und Zeilen, sonst Text-Fassung. Kein Bild möglich, Dienst aus, zu langsam oder cards.confirm_picture nicht true: Text-Fassung, nie beides. ' +
         'FOTO GESCHEITERT: Gesendet ist ein Foto nur, wenn das Relay ok:true meldet (Photo sent?). Jede andere Antwort (5xx, 504, keine Antwort) bekommt nach 1,5 s einen zweiten Versuch, ein sicheres Nein (4xx) nicht; scheitert er, kommt die Text-Fassung mit Knöpfen. Waren schon frühere Bilder einer Folge da, stehen sie ohne Knöpfe darüber. Kam das Foto trotz Fehlermeldung an, steht die Karte doppelt da; ein Tipp auf eine von beiden gilt. ' +
         'Entscheidet, wartet und schließt nichts. Scheitert auch die Text-Fassung oder ein anderer Schritt, bricht der Lauf ab (kein onError): Das Gate endet dann ohne Write, der Fehler-Workflow meldet es.') 380 760

    $nodes = @($trig, $read, $isPicture, $cfg, $paint, $painted, $split, $loop) + $photo.Nodes + @($keepPhoto, $pace, $splitText, $shape, $plain, $two, $three, $keepText, $retPicture, $retText, $sticky)
    $conns = [ordered]@{
        'Start'                     = @{ main = @( ,@( E 'Read card' ) ) }
        'Read card'                 = @{ main = @( ,@( E 'Picture wanted?' ) ) }
        'Picture wanted?'           = @{ main = @( @( E 'Read cards config' ), @( E 'Split card text' ) ) }
        'Read cards config'         = @{ main = @( ,@( E 'Paint card' ) ) }
        'Paint card'                = @{ main = @( ,@( E 'Painted?' ) ) }
        'Painted?'                  = @{ main = @( @( E 'Split photos' ), @( E 'Split card text' ) ) }
        'Split photos'              = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Loop photos'               = @{ main = @( @( E 'Return picture' ), @( E 'Send photo' ) ) }

        'Remember photo'            = @{ main = @( ,@( E 'Pace photos' ) ) }
        'Pace photos'               = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Split card text'           = @{ main = @( ,@( E 'Buttons' ) ) }
        'Buttons'                   = @{ main = @( @( E 'Send text part' ), @( E 'Send text (two buttons)' ), @( E 'Send text (three buttons)' ), @() ) }
        'Send text part'            = @{ main = @( ,@( E 'Return text' ) ) }
        'Send text (two buttons)'   = @{ main = @( ,@( E 'Remember text' ) ) }
        'Send text (three buttons)' = @{ main = @( ,@( E 'Remember text' ) ) }
        'Remember text'             = @{ main = @( ,@( E 'Return text' ) ) }
    }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    return Build-Workflow 'core.sub_hitl_send' $nodes $conns
}
