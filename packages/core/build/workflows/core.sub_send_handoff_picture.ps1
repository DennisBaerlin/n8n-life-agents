#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_send_handoff_picture (Eintrags-Liste als Bild) --------------------------------------------------------
# Die eine Mal- und Sende-Stelle der Eintrags-Liste (Bild statt Text). Zwei Aufrufer, ein Weg: agent.tool_send_handoff_overview
# (Berater) und Schritt 1 der gefuehrten Abfolge (core.sub_plan_rollout_next). Der Knopf-Weg bleibt unveraendert
# (handoff:<domain>:<max_task_id> -> core.fn_handle_handoff_cb); das Bild ist nur eine andere Darstellung derselben Liste.
# Eingang: chat_id, domain, via ('rollout' | 'advisor'), with_effect ('true' = die Folge-Zeile effect als eigene Text-Nachricht
# nach dem Bild, nur die Abfolge), mode ('text' = nur die Text-Fassung samt Knopf Jetzt eintragen senden: Knopf Als Text zeigen,
# gerufen vom Orchestrator-Arm 'Handoff text route?'). Ausgang: sent true = Foto(s) sind angekommen, der Aufrufer sendet NICHTS mehr (nie Bild und
# Text zugleich); sent false = nichts gesendet (kein Bild moeglich: keine Zeilen-fn, zu wenige oder zu viele Eintraege,
# Maler fehlt oder zu langsam, Foto abgelehnt) -> der Aufrufer sendet die Text-Fassung wie bisher.
# Grenzen aus core.config (cards.list_min_rows/list_max_rows/max_images/paint_budget_ms), nie feste Zahlen im Code.
function Build-CoreSubSendHandoffPicture {
    $start = [ordered]@{
        parameters  = [ordered]@{ workflowInputs = [ordered]@{ values = @(
            [ordered]@{ name = 'chat_id' }, [ordered]@{ name = 'domain' }, [ordered]@{ name = 'via' }, [ordered]@{ name = 'with_effect' }, [ordered]@{ name = 'mode' } ) } }
        type = 'n8n-nodes-base.executeWorkflowTrigger'; typeVersion = 1.1; position = @(-1100, 0); id = (New-Id); name = 'Start'
    }

    # Texte der Karte, der Knoepfe und aller Bausteine in den Zeilen (verschachtelte tpl wie per_month, from, amount_open).
    $keysExpr = Get-UiKeysSql (@('core.handoff.btn_go', 'core.handoff.pic_title', 'core.handoff.pic_note', 'core.handoff.pic_caption',
        'core.handoff.why_advisor', 'core.list.show_text', 'core.list.all_text', 'core.list.pictures_follow', 'core.list.caption',
        'core.list.sum', 'core.list.stamp', 'core.list.picture_of', 'core.list.part_of', 'core.list.all_sum', 'core.list.kid_excluded',
        'core.list.more', 'core.list.details', 'core.list.joint') + $script:UiRenderKeys)
    $read = Build-Pg 'Read overview' @(-880, 0) `
        ("=WITH o AS (SELECT core.fn_handoff_overview(jsonb_build_object('domain', (`$1::jsonb)->>'domain', 'chat_id', (`$1::jsonb)->>'chat_id', 'via', (`$1::jsonb)->>'via')) AS ov) " +
         "SELECT o.ov::text AS ov, to_jsonb(core.fn_ui_date(core.fn_today()))::text AS today, core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb($keysExpr) || " +
         "COALESCE(jsonb_path_query_array(o.ov->'rows', 'strict `$.** ? (@.kind == ""tpl"").value'), '[]'::jsonb) || " +
         "COALESCE(jsonb_path_query_array(o.ov->'effect', 'strict `$.** ? (@.kind == ""tpl"").value'), '[]'::jsonb)))::text AS ui FROM o;") `
        ([ordered]@{
            domain  = "String(`$('Start').first().json.domain || '')"
            chat_id = "String(`$('Start').first().json.chat_id || '')"
            via     = "String(`$('Start').first().json.via || '')"
        }) -ContinueOnError
    # Text-Fassung auf Wunsch (mode = text): dieselbe Text-Struktur wie die Sender, dazu der Knopf Jetzt eintragen (nach dem Tipp auf
    # Als Text zeigen hat das Bild keine Knoepfe mehr). Beansprucht nichts, der Merker bleibt wie er ist.
    $ifText = Build-If 'Text mode?' @(-770, 100) "={{ String(`$('Start').first().json.mode || '') === 'text' }}" 'true' 'equals' 'boolean'
    $renderTextJs = (Get-UiRenderLibJs) + @'

let ov = {};
try { ov = JSON.parse($('Read overview').first().json.ov || '{}'); } catch (e) { ov = {}; }
const U = uiRender(JSON.parse($('Read overview').first().json.ui || '{}'));
const open = Number(ov.count || 0) > 0 && !!ov.msg;
return [{ json: { text: open ? U.msg([ov.msg]) : '', btn: U.t('core.handoff.btn_go'), data: 'handoff:' + String($('Start').first().json.domain || '') + ':' + String(ov.max_task_id || '') } }];
'@
    $renderText = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $renderTextJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                              position = @(-550, 300); id = (New-Id); name = 'Render text' }
    $ifTextReady = Build-If 'Text ready?' @(-330, 300) "={{ String(`$json.text || '') !== '' }}" 'true' 'equals' 'boolean'
    $sendText = New-TelegramInlineKeyboardSendNode 'Send text' @(-110, 240) "={{ `$('Render text').first().json.text }}" `
        @( @{ Text = "={{ `$('Render text').first().json.btn }}"; Data = "={{ `$('Render text').first().json.data }}" } ) -ChatIdExpr "={{ String(`$('Start').first().json.chat_id || '') }}"
    $sendText['onError'] = 'continueRegularOutput'
    $ifTextSent = Build-If 'Text sent?' @(110, 240) '={{ !$json.error }}' 'true' 'equals' 'boolean'
    $retTextSent = Build-Return @(330, 200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'true', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return text sent'
    $retTextNot = Build-Return @(330, 380) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return text not sent'

    # Bild-Einstellungen getrennt: fehlt ein Wert, scheitert nur dieser Knoten und es bleibt beim Text (wie tool_show_list).
    $cfg = Build-Pg 'Read cards config' @(-660, 0) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'max_images') AS max_images, core.fn_config_require('core', 'cards', 'list_min_rows') AS min_rows, core.fn_config_require('core', 'cards', 'list_max_rows') AS max_rows, " +
         "core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") ([ordered]@{}) -ContinueOnError

    $listPictureJs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\cards\list_picture.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = (Get-UiRenderLibJs) + $listPictureJs + @'

// Ausgang {form:'text'} = nichts senden (der Aufrufer schickt die Text-Fassung); {form:'pictures', announce, photos, effect}.
const S = $('Start').first().json;
const R = $('Read cards config').first().json;
let ov = {};
try { ov = JSON.parse($('Read overview').first().json.ov || '{}'); } catch (e) { ov = {}; }
const rows = Array.isArray(ov.rows) ? ov.rows : null;
if (!rows || Number(ov.count || 0) < 1 || rows.length !== Number(ov.count)) return [{ json: { form: 'text', why: 'no_rows' } }];
if (R.error || !R.max_images || !R.min_rows || !R.max_rows || !R.budget_ms) return [{ json: { form: 'text', why: 'config_missing' } }];
const U = uiRender(JSON.parse($('Read overview').first().json.ui || '{}'));
const n = rows.length;
const card = { title: U.t('core.handoff.pic_title'), headline: String(n), headline_note: U.t('core.handoff.pic_note'),
               groups: [{ rows: rows }], stamp: JSON.parse($('Read overview').first().json.today || 'null') };
const plan = listPicture({ count: n, card: card }, U, { maxImages: Number(R.max_images), minRows: Number(R.min_rows), maxRows: Number(R.max_rows) });
if (plan.text) return [{ json: { form: 'text', why: plan.text } }];
const helpers = this.helpers;
// Der Bild-Maler (provisioning/card_renderer) lauscht im Pod auf 127.0.0.1:8085; ohne Dienst lehnt der Port sofort ab.
const paint = async (spec, ms) => {
  try {
    const out = await helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(ms)),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: spec.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: (JSON.parse($('Read overview').first().json.ui || '{}').lang) || 'en', data: spec.data }) });
    const buf = Buffer.from(out.body);
    if (out.statusCode === 200) return { ok: true, png: buf.toString('base64') };
    let reason = 'paint_failed';
    try { reason = JSON.parse(buf.toString('utf8')).reason || reason; } catch (e) { /* kein JSON */ }
    return { ok: false, reason };
  } catch (e) { return { ok: false, reason: 'unreachable' }; }
};
// Mal-Budget wie pictureMessages: das erste Bild darf das ganze Budget nutzen (Kaltstart), jedes weitere hoechstens 8,5 s.
const t0 = Date.now(); let calls = 0;
const budgeted = (spec) => {
  const left = Number(R.budget_ms) - (Date.now() - t0);
  if (!(left > 0)) return Promise.resolve({ ok: false, reason: 'budget' });
  return paint(spec, calls++ === 0 ? left : Math.min(8500, left));
};
const pick = await pickPictures(plan.candidates, budgeted);
if (!pick.images) return [{ json: { form: 'text', why: pick.text } }];

const caption = S.via === 'rollout' ? U.fill(U.t('core.handoff.pic_caption'), { n: n }) : U.t('core.handoff.why_advisor');
const data = 'handoff:' + String(S.domain) + ':' + String(ov.max_task_id);
const go = { text: U.t('core.handoff.btn_go'), data: data };
const txt = { text: U.t(pick.images.length === 1 ? 'core.list.show_text' : 'core.list.all_text'), data: data + ':text' };
const specs = plan.candidates[pick.candidate];
const k = pick.images.length;
const photos = pick.images.map((img, i) => ({ png: img.png, text: k === 1 ? caption : specs[i].caption,
  buttons: i === k - 1 ? (k === 1 ? [[go], [txt]] : [[go]]) : null }));
const followLine = U.fill(U.t('core.list.pictures_follow'), { line: caption, n: k });
const announce = k > 1 ? { line: followLine, button: txt } : null;
const effect = (String(S.with_effect) === 'true' && ov.effect) ? U.msg([ov.effect]) : '';
return [{ json: { form: 'pictures', announce: announce, photos: photos, effect: effect } }];
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-440, 0); id = (New-Id); name = 'Paint pictures' }
    $ifPics = Build-If 'Pictures?' @(-220, 0) "={{ `$json.form === 'pictures' }}" 'true' 'equals' 'boolean'
    $P = "`$('Paint pictures').first().json"
    $chat = "={{ String(`$('Start').first().json.chat_id || '') }}"
    $ifAnn = Build-If 'Announce?' @(0, -100) "={{ !!$P.announce }}" 'true' 'equals' 'boolean'
    $ann = New-TelegramInlineKeyboardSendNode 'Send announce' @(220, -200) `
        "={{ String($P.announce.line || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;') }}" `
        -Buttons @(@{ Text = "={{ $P.announce.button.text }}"; Data = "={{ $P.announce.button.data }}" }) `
        -ChatIdExpr $chat -NoEscape -ParseMode 'HTML' -MaxTries 1 -OnError 'continueRegularOutput'
    $splitJs = @'
const p = $('Paint pictures').first().json;
const photos = Array.isArray(p.photos) ? p.photos : [];
return photos.map((ph, k) => ({ json: { k, n: photos.length, png: ph.png, text: ph.text, buttons: ph.buttons || null } }));
'@
    $split = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(440, -100); id = (New-Id); name = 'Split photos' }
    $loop = Build-Loop 'Loop photos' @(660, -100)
    $photo = New-TelegramPhotoSendChain @(880, 0) -ChatIdJs "String(`$('Start').first().json.chat_id || '')" `
        -PhotoJs '$json.png' -CaptionJs '$json.text' -ButtonsJs '$json.buttons' `
        -ItemJs "`$('Loop photos').first(1).json" -OnSent 'Pace photos' -OnFailed 'Return photo failed'
    $pace = Build-WaitSeconds 'Pace photos' @(1540, -80) 1.2
    $ifEff = Build-If 'Effect line?' @(880, -200) "={{ String($P.effect || '') !== '' }}" 'true' 'equals' 'boolean'
    $eff = New-TelegramSendNode 'Send effect' @(1100, -300) "={{ $P.effect }}" -ChatIdExpr $chat -OnError 'continueRegularOutput'

    $retSent = Build-Return @(1320, -200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'true', 'boolean')
        ,@('form', 'pictures', 'string')
    ) -Name 'Return sent'
    $retSent['executeOnce'] = $true   # nach der Foto-Schleife kommen n Items an; der Aufrufer bekommt genau eine Antwort
    $retText = Build-Return @(-220, 200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return text'
    $retRejected = Build-Return @(1320, 200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return photo failed'
    $retRejected['executeOnce'] = $true

    $sticky = Build-Sticky 'Überblick' @(-1140, -420) 'Eintrags-Liste als Bild' `
        'Die eine Mal- und Sende-Stelle der Eintrags-Liste für beide Sender (Berater-Werkzeug und Schritt 1 der geführten Abfolge). Read overview liest core.fn_handoff_overview (rows kommen aus der Registry-fn handoff_item_fn des Pakets, nie aus dem Freitext der Aufgabe) samt Texten in der Sprache des Empfängers; Read cards config die Grenzen aus core.config (fehlt ein Wert, bleibt es beim Text). Paint pictures malt ALLE Bilder, bevor etwas gesendet wird (listPicture aus list_picture.js über den Bild-Maler 127.0.0.1:8085, Mal-Budget cards.paint_budget_ms): ein Bild bis cards.list_max_rows Zeilen, mehr in gleich große Teile mit Ankündigung. Ohne Zeilen, zu wenige oder zu viele Einträge, Malfehler oder Zeitlimit: Return text (sent false), der Aufrufer schickt die Text-Fassung wie bisher, nie Bild und Text zugleich. Je Bild genau eine Zeile Unterschrift (core.handoff.pic_caption bzw. die Zeile des Beraters); Knöpfe: ein Bild trägt Jetzt eintragen und Als Text zeigen, mehrere Bilder Jetzt eintragen nur am letzten (die Ankündigung trägt Alles als Text-Liste). Beide Knöpfe tragen den Callback handoff:<domain>:<max_task_id> bzw. dasselbe mit :text; der Knopf-Weg im Orchestrator bleibt. Fotos nur über das Telegram-Relay (geschützt), Pace photos 1,2 s. Gesendet ist ein Foto nur, wenn das Relay ok:true meldet; sonst folgt nach 1,5 s ein zweiter Versuch (nicht bei sicherem Nein, 4xx). Scheitert er, bricht die Folge ab (Return photo failed, sent false: Ankündigung und frühere Bilder bleiben stehen, die Text-Fassung folgt). Die Folge-Zeile effect (nur Abfolge) kommt als eigene Text-Nachricht nach dem letzten Bild. mode = text (Knopf Als Text zeigen, Orchestrator-Arm Handoff text route?): Text mode? -> Render text -> Send text sendet nur die Text-Fassung samt Knopf Jetzt eintragen, beansprucht nichts.' 480 560

    $nodes = @($start, $read, $ifText, $renderText, $ifTextReady, $sendText, $ifTextSent, $retTextSent, $retTextNot, $cfg, $paint, $ifPics, $ifAnn, $ann, $split, $loop) + $photo.Nodes + @($pace,$ifEff, $eff, $retSent, $retText, $retRejected, $sticky)
    $conns = [ordered]@{
        'Start'            = @{ main = @( ,@( E 'Read overview' ) ) }
        'Read overview'    = @{ main = @( ,@( E 'Text mode?' ) ) }
        'Text mode?'       = @{ main = @( @( E 'Render text' ), @( E 'Read cards config' ) ) }
        'Render text'      = @{ main = @( ,@( E 'Text ready?' ) ) }
        'Text ready?'      = @{ main = @( @( E 'Send text' ), @( E 'Return text not sent' ) ) }
        'Send text'        = @{ main = @( ,@( E 'Text sent?' ) ) }
        'Text sent?'       = @{ main = @( @( E 'Return text sent' ), @( E 'Return text not sent' ) ) }
        'Read cards config'= @{ main = @( ,@( E 'Paint pictures' ) ) }
        'Paint pictures'   = @{ main = @( ,@( E 'Pictures?' ) ) }
        'Pictures?'        = @{ main = @( @( E 'Announce?' ), @( E 'Return text' ) ) }
        'Announce?'        = @{ main = @( @( E 'Send announce' ), @( E 'Split photos' ) ) }
        'Send announce'    = @{ main = @( ,@( E 'Split photos' ) ) }
        'Split photos'     = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Loop photos'      = @{ main = @( @( E 'Effect line?' ), @( E 'Send photo' ) ) }
        'Effect line?'     = @{ main = @( @( E 'Send effect' ), @( E 'Return sent' ) ) }
        'Send effect'      = @{ main = @( ,@( E 'Return sent' ) ) }
        'Pace photos'      = @{ main = @( ,@( E 'Loop photos' ) ) }
    }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    return Build-Workflow 'core.sub_send_handoff_picture' $nodes $conns
}
