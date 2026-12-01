#Requires -Version 5.1
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.tool_show_list (CROSS-AGENT, Seitenkanal-Versand ohne Write) ---------------------------------------------
# Sendet eine Liste im Chat (docs/package-contract.md §3.13): das Modell waehlt nur den Schluessel (list), das Paket ist
# beim Aufrufer fester Binding-Input (nie $fromAI). core.fn_list_card liefert die Listen-Karte v1 samt Texten in der
# Sprache des Empfaengers; 'Render list' formatiert Geld/Datum (uiRender) und setzt das HTML (cardRender, Zeilenart item).
# Bild-Karten: traegt die Liste einen Vorlagen-Schluessel (picture), malt 'Paint pictures' ueber den lokalen Bild-Maler
# (pictureMessages aus packages/core/build/cards/list_picture.js) und sendet geschuetzte Fotos; jeder Fehlschlag -> Text-Liste.
# mode = 'text' setzt nur der Knopf-Weg des Orchestrators (List route?), die Agent-Bindung kennt den Eingang nicht.
# Kein Write, kein Gate (Verb show, wie die send_*-Werkzeuge).
function Build-ShowList {
    $trig = Build-Trigger @('list', 'package', 'mode')

    # Host-Recht (Default-Cred): die Listen-fns der Pakete sind DEFINER ohne PUBLIC-EXECUTE, die Registry liegt in core.
    # -ContinueOnError: ein DB-Fehler ausserhalb des Verteilers endet als List refused, nicht als abgebrochener Lauf.
    $read = Build-Pg 'Read list' @(220, 0) `
        "=SELECT core.fn_list_card(jsonb_build_object('list', (`$1::jsonb)->>'list', 'package', (`$1::jsonb)->>'package', 'chat_id', (`$1::jsonb)->>'chat_id'))::text AS r;" `
        ([ordered]@{
            list    = "String(`$('Start').item.json.list || '').trim().toLowerCase()"
            package = "String(`$('Start').item.json.package || '')"
            chat_id = "String(`$('Start').item.json.chat_id || '')"
        }) -ContinueOnError
    $R ="JSON.parse(`$('Read list').item.json.r || '{}')"

    $ifOk = Build-If 'List ok?' @(440, 0) "={{ $R.ok === true }}" 'true' 'equals' 'boolean'
    $err = Build-ToolError 'List refused' @(660, 200) `
        "={{ 'List not shown: ' + ($R.reason || $R.code || 'unknown') + '. Allowed keys are named in the tool description; on forbidden say nothing about other people and do not list anything yourself.' }}"
    $ifAny = Build-If 'Anything to show?' @(660, 0) "={{ Number($R.count || 0) > 0 }}" 'true' 'equals' 'boolean'
    $retEmpty = Build-Return @(880, 160) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('count', '0', 'number')
        ,@('note', 'This list is empty, nothing was sent. Say so in one short sentence and ask one question (for example whether to add the first entry).', 'string')
    ) -Name 'Return empty'

    $renderJs = (Get-UiRenderLibJs) + (Get-CardRenderJs) + @'

const res = JSON.parse($('Read list').item.json.r || '{}');
const U = uiRender(res.ui || {});
const C = cardRender();
const v = (x) => (x === null || x === undefined || x === '') ? '' : U.val(x);
const card = res.card || {};
const groups = Array.isArray(card.groups) ? card.groups : [];
const shown = groups.reduce((n, g) => n + (Array.isArray(g.rows) ? g.rows.length : 0), 0);
const total = shown + Number((card.more && card.more.params && card.more.params.n && card.more.params.n.value) || 0);
const detailText = (r) => (Array.isArray(r.detail) ? r.detail : []).map(v).filter(Boolean).join(' · ');
// limit = hoechstens so viele Zeilen; die restlichen nennt der Hinweis „und {n} weitere“.
function build(limit) {
  const lines = [ { kind: 'head', text: v(card.headline) } ];
  if (card.headline_note) lines.push({ kind: 'text', text: v(card.headline_note) });
  let left = limit; let last = '';
  for (const g of groups) {
    const rows = (Array.isArray(g.rows) ? g.rows : []).slice(0, Math.max(0, left));
    left -= rows.length;
    if (!rows.length) continue;
    if (g.label) {
      const sum = g.sum ? ' · ' + U.fill(U.t('core.list.sum'), { sum: g.sum }) + (g.sum_note ? ' ' + v(g.sum_note) : '') : '';
      lines.push({ kind: 'label', text: v(g.label) + sum });
    }
    for (const r of rows) { lines.push({ kind: 'item', symbol: r.symbol, name: r.name, value: v(r.value), note: v(r.note), flag: r.flag ? v(r.flag.text) : '' }); last = String(r.name).trim(); }
    const det = rows.map((r) => { const d = detailText(r); return d ? String(r.name) + ': ' + d : ''; }).filter(Boolean);
    if (det.length && total === 1) lines.push({ kind: 'text', text: detailText(rows[0]) });
    else if (det.length) lines.push({ kind: 'expand', title: U.t('core.list.details'), text: det.join('\n') });
  }
  const more = total - Math.min(limit, shown);
  const hint = more > 0 ? U.fill(U.t('core.list.more'), { n: { kind: 'number', value: more, digits: 0 } }) : '';
  if (hint) lines.push({ kind: 'hint', text: hint });
  const q = card.question ? v(card.question) : '';
  if (q) lines.push({ kind: 'text', text: q });
  const out = C.html({ lines });
  // vollstaendig = die letzte Zeile (Frage, Hinweis bzw. letzter Eintrag) steht noch da
  return { html: out, whole: out.includes(q ? C.esc(q) : hint ? C.esc(hint) : '<b>' + C.esc(last) + '</b>') };
}
// cardRender kuerzt bei Ueberlaenge von hinten: dann fehlten Zeilen ohne Hinweis. Lieber selbst Zeilen weglassen und zaehlen.
let res2 = build(shown);
for (let n = shown - 1; n > 0 && !res2.whole; n--) res2 = build(n);
const html = res2.html;
return { json: { html, count: Number(res.count || 0), gaps: res.gaps || { total: 0 } } };
'@
    $render = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $renderJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                          position = @(880, -100); id = (New-Id); name = 'Render list' }

    # Bild-Einstellungen getrennt von der Liste: fehlt ein Wert, scheitert nur dieser Knoten (-ContinueOnError) und Paint pictures
    # schickt die Text-Liste; eine Text-Liste haengt so nie an den Bild-Werten.
    $cfg = Build-Pg 'Read cards config' @(1100, -300) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'max_images') AS max_images, core.fn_config_require('core', 'cards', 'list_min_rows') AS min_rows, core.fn_config_require('core', 'cards', 'list_max_rows') AS max_rows, " +
         "core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") ([ordered]@{}) -ContinueOnError
    # Bild-Folge: erst alles malen (pictureMessages), dann senden; nie eine halbe Folge, jeder Fehlschlag -> Text-Liste.
    $listPictureJs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\cards\list_picture.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = (Get-UiRenderLibJs) + $listPictureJs + @'

const res = JSON.parse($('Read list').first().json.r || '{}');
const R = $('Read cards config').first().json;
const S = $('Start').first().json;
if (String(S.mode || '') === 'text' || !res.picture) return [{ json: { form: 'text' } }];
if (R.error || !R.max_images || !R.min_rows || !R.max_rows || !R.budget_ms) return [{ json: { form: 'text', why: 'config_missing' } }];
const U = uiRender(res.ui || {});
const helpers = this.helpers;
// Der Bild-Maler (provisioning/card_renderer, Standard-Port 8085) lauscht im Pod auf 127.0.0.1; ohne Dienst lehnt der Port sofort ab.
// stepMs 8500 = Malzeit-Grenze des Malers (8 s) plus Weg; das Gesamt-Budget kommt aus core.config (cards.paint_budget_ms).
const paint = async (spec, ms) => {
  try {
    const out = await helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(ms)),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: spec.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: (res.ui && res.ui.lang) || 'en', data: spec.data }) });
    const buf = Buffer.from(out.body);
    if (out.statusCode === 200) return { ok: true, png: buf.toString('base64') };
    let reason = 'paint_failed';
    try { reason = JSON.parse(buf.toString('utf8')).reason || reason; } catch (e) { /* kein JSON */ }
    return { ok: false, reason };
  } catch (e) { return { ok: false, reason: 'unreachable' }; }
};
const m = await pictureMessages(res, U, { maxImages: Number(R.max_images), minRows: Number(R.min_rows), maxRows: Number(R.max_rows), budgetMs: Number(R.budget_ms), stepMs: 8500,
                                          pkg: String(S.package || ''), list: String(S.list || '').trim().toLowerCase() }, paint);
if (m.text) return [{ json: { form: 'text', why: m.text } }];
return [{ json: { form: 'pictures', announce: m.announce, photos: m.photos } }];
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(1100, -100); id = (New-Id); name = 'Paint pictures' }
    $ifPics = Build-If 'Pictures?' @(1320, -100) "={{ `$json.form === 'pictures' }}" 'true' 'equals' 'boolean'
    $P = "`$('Paint pictures').first().json"
    $chat = "={{ String(`$('Start').first().json.chat_id || '') }}"
    $ifAnn = Build-If 'Announce?' @(1540, -300) "={{ !!$P.announce }}" 'true' 'equals' 'boolean'
    $ann = New-TelegramInlineKeyboardSendNode 'Send announce' @(1760, -400) `
        "={{ String($P.announce.text || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;') }}" `
        -Buttons @(@{ Text = "={{ $P.announce.button.text }}"; Data = "={{ $P.announce.button.data }}" }) `
        -ChatIdExpr $chat -NoEscape -ParseMode 'HTML' -MaxTries 1 -OnError 'continueRegularOutput'
    $splitJs = @'
const p = $('Paint pictures').first().json;
const photos = Array.isArray(p.photos) ? p.photos : [];
return photos.map((ph, k) => ({ json: { k, n: photos.length, png: ph.png, text: ph.text, button: ph.button || null } }));
'@
    $split = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(1980, -300); id = (New-Id); name = 'Split photos' }
    $loop = Build-Loop 'Loop photos' @(2200, -300)
    $photo = New-TelegramSendPhotoNode 'Send photo' @(2420, -200) -ChatIdJs "String(`$('Start').first().json.chat_id || '')" `
        -PhotoJs '$json.png' -CaptionJs '$json.text' -ButtonsJs '($json.button ? [[$json.button]] : null)'
    $rejected = New-PhotoRejectedIf 'Photo rejected?' @(2640, -200)
    $pace = Build-WaitSeconds 'Pace photos' @(2860, -200) 1.2

    $L = "`$('Render list').first().json"
    $send = New-TelegramSendNode 'Send list' @(1540, 100) "={{ $L.html }}" `
        -ChatIdExpr $chat -NoEscape -ParseMode 'HTML' -OnError 'continueRegularOutput'
    $ifSent = Build-If 'Sent?' @(1760, 100) '={{ !$json.error }}' 'true' 'equals' 'boolean'

    $retSent = Build-Return @(3080, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'true', 'boolean')
        ,@('count', "={{ $L.count }}", 'number')
        ,@('gaps', "={{ $L.gaps }}", 'object')
        ,@('note', 'The list was already sent to the user, together with the question about missing entries when gaps.total is above 0. Your whole reply is exactly the single line NO_REPLY: no sentence about the list, no repeated question, no entry, amount or sum. Only if the user message also asked for something else, answer just that other part instead. gaps names what is missing: if the user agrees in the next message, look up those entries and offer to add the missing data.', 'string')
    ) -Name 'Return sent'
    $retSent['executeOnce'] = $true   # nach der Foto-Schleife kommen n Items an; das Modell bekommt genau eine Antwort
    $retFailed = Build-Return @(1980, 200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('reason', 'send_failed', 'string')
        ,@('note', 'The list could not be delivered. Tell the user in one sentence and offer to try again; do not type the list yourself.', 'string')
    ) -Name 'Return not sent'

    $sticky = Build-Sticky 'Doc Liste im Chat' @(120, -420) `
        'Liste im Chat (Seitenkanal-Versand ohne Write)' `
        'Read list ruft core.fn_list_card (Registry core.chat_lists, Schlüssel list + fest gebundenes package; Rolle nur owner/partner, Testchat = Owner; Deckel 40 Zeilen; Texte in der Sprache des Empfängers). Abgelehnt oder DB-Fehler (unknown_list, package_inactive, forbidden ...) -> List refused (Werkzeug-Fehler, Modell korrigiert sich). Leer -> Return empty, nichts gesendet. Sonst Render list (immer, ist der Ersatz): Kopfzeile fett, Note, Gruppen-Überschrift mit „zusammen“ (nur bei mehr als einer Gruppe), je Eintrag eine Zeile (item: Symbol, fetter Name, Wert, Zusatz, Marke) und ein aufklappbarer Kasten „Einzelheiten“ je Gruppe; bei genau einem Eintrag stehen die Einzelheiten direkt darunter. Wäre die Nachricht zu lang, lässt Render list selbst Zeilen weg und hängt „und {n} weitere“ an. Fehlt Einträgen etwas (gaps.total > 0), steht die eine Frage dazu (card.question aus der DB) als letzte Zeile. Dann Read cards config (cards.theme, cards.max_images, cards.paint_budget_ms; fehlt einer -> Text-Liste) und Paint pictures: ohne Vorlagen-Schlüssel (picture) oder mit mode = text (Knopf „Als Text zeigen“) -> Text-Liste (Send list). Sonst Bild-Karten, siehe Notiz daneben. Nach jeder gesendeten Liste antwortet das Modell nur mit NO_REPLY, der Orchestrator sendet dann nichts weiter. Send list (HTML, onError continue) -> Sent? -> Return sent mit count und gaps (bewusst ohne die Zeilen: mit einer Kopie wiederholte das Modell Einträge; Bild oder Text sieht das Modell nicht) bzw. Return not sent.' 340 760
    $stickyPics = Build-Sticky 'Doc Bild-Karten' @(1080, -760) `
        'Bild-Karten (geschützte Fotos, Ersatz Text-Liste)' `
        'Paint pictures malt ALLE Bilder, bevor etwas gesendet wird (pictureMessages aus packages/core/build/cards/list_picture.js über den Bild-Maler 127.0.0.1:8085): erster passender Kandidat (ein Bild, kompakt, je Gruppe, gleiche Teile), höchstens cards.max_images Bilder. Text-Liste statt Bildern bei 0/1 Eintrag, zu vielen Bildern, Malfehler (missing_glyph, kein Dienst, Zeitlimit) oder aufgebrauchtem Mal-Budget (das erste Bild darf das ganze Budget nutzen: Kaltstart des Mal-Prozesses). Unterschrift genau eine Zeile: Kopfzeile, bei Lücken statt ihrer die Nachfrage; Knopf „Als Text zeigen“ (list:<package>:<list>, Callback-Registry core.fn_handle_list_cb) nur am letzten Bild. Mehrere Bilder: zuerst Send announce mit Knopf „Alles als Text-Liste“, dann Split photos -> Loop photos -> je Bild ein geschütztes Foto (New-TelegramSendPhotoNode über das Telegram-Relay des Gateways, das protect_content fest setzt; der n8n-Telegram-Knoten verwirft das Feld) -> Pace photos (1,2 s, Telegram erlaubt etwa eine Nachricht je Sekunde) -> zurück. Lehnt Gateway oder Telegram ein Foto ab (Photo rejected?: Gateway-Prüfung oder Telegram mit 4xx, Gateway meldet das als 502 upstream_4xx) oder antwortet der Gateway gar nicht, bricht die Folge ab und die Text-Liste folgt; Ankündigung und frühere Bilder bleiben stehen. Ein Zeitlimit oder ein 5xx von Telegram kann trotzdem zugestellt sein: dann geht die Folge weiter, keine doppelte Liste. Return sent läuft einmal (executeOnce).' 480 520

    $nodes = @($trig, $read, $ifOk, $err, $ifAny, $retEmpty, $render, $cfg, $paint, $ifPics, $ifAnn, $ann, $split, $loop, $photo, $rejected, $pace,
               $send, $ifSent, $retSent, $retFailed, $sticky, $stickyPics)
    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Read list' ) ) }
        'Read list'              = @{ main = @( ,@( E 'List ok?' ) ) }
        'List ok?'               = @{ main = @( @( E 'Anything to show?' ), @( E 'List refused' ) ) }
        'Anything to show?'      = @{ main = @( @( E 'Render list' ), @( E 'Return empty' ) ) }
        'Render list'            = @{ main = @( ,@( E 'Read cards config' ) ) }
        'Read cards config'      = @{ main = @( ,@( E 'Paint pictures' ) ) }
        'Paint pictures'         = @{ main = @( ,@( E 'Pictures?' ) ) }
        'Pictures?'              = @{ main = @( @( E 'Announce?' ), @( E 'Send list' ) ) }
        'Announce?'              = @{ main = @( @( E 'Send announce' ), @( E 'Split photos' ) ) }
        'Send announce'          = @{ main = @( ,@( E 'Split photos' ) ) }
        'Split photos'           = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Loop photos'            = @{ main = @( @( E 'Return sent' ), @( E 'Send photo' ) ) }
        'Send photo'             = @{ main = @( @( E 'Photo rejected?' ), @( E 'Send list' ) ) }
        'Photo rejected?'        = @{ main = @( @( E 'Send list' ), @( E 'Pace photos' ) ) }
        'Pace photos'            = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Send list'              = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'                  = @{ main = @( @( E 'Return sent' ), @( E 'Return not sent' ) ) }
    }
    return Build-Workflow 'agent.tool_show_list' $nodes $conns @{ Internal = $true }
}
