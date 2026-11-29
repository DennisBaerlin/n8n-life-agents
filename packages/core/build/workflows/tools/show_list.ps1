#Requires -Version 5.1
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.tool_show_list (CROSS-AGENT, Seitenkanal-Versand ohne Write) ---------------------------------------------
# Sendet eine Liste im Chat (docs/package-contract.md §3.13): das Modell waehlt nur den Schluessel (list), das Paket ist
# beim Aufrufer fester Binding-Input (nie $fromAI). core.fn_list_card liefert die Listen-Karte v1 samt Texten in der
# Sprache des Empfaengers; 'Render list' formatiert Geld/Datum (uiRender) und setzt das HTML (cardRender, Zeilenart item).
# Kein Write, kein Gate (Verb show, wie die send_*-Werkzeuge).
function Build-ShowList {
    $trig = Build-Trigger @('list', 'package')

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

    # mode = die eine Stelle fuer eine spaetere Wahl Bild/Text/Tabelle (manifest chat_lists.picture); heute immer Text.
    $renderJs = (Get-UiRenderLibJs) + (Get-CardRenderJs) + @'

const res = JSON.parse($('Read list').item.json.r || '{}');
const mode = 'text';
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
return { json: { mode, html, count: Number(res.count || 0), gaps: res.gaps || { total: 0 } } };
'@
    $render = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $renderJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                          position = @(880, -100); id = (New-Id); name = 'Render list' }

    $L = "`$('Render list').item.json"
    $send = New-TelegramSendNode 'Send list' @(1100, -100) "={{ $L.html }}" `
        -ChatIdExpr "={{ String(`$('Start').item.json.chat_id || '') }}" -NoEscape -ParseMode 'HTML' -OnError 'continueRegularOutput'
    $ifSent = Build-If 'Sent?' @(1320, -100) '={{ !$json.error }}' 'true' 'equals' 'boolean'

    $retSent = Build-Return @(1540, -200) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'true', 'boolean')
        ,@('count', "={{ $L.count }}", 'number')
        ,@('gaps', "={{ $L.gaps }}", 'object')
        ,@('note', 'The list was already sent to the user, together with the question about missing entries when gaps.total is above 0. Your whole reply is exactly the single line NO_REPLY: no sentence about the list, no repeated question, no entry, amount or sum. Only if the user message also asked for something else, answer just that other part instead. gaps names what is missing: if the user agrees in the next message, look up those entries and offer to add the missing data.', 'string')
    ) -Name 'Return sent'
    $retFailed = Build-Return @(1540, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('sent', 'false', 'boolean')
        ,@('reason', 'send_failed', 'string')
        ,@('note', 'The list could not be delivered. Tell the user in one sentence and offer to try again; do not type the list yourself.', 'string')
    ) -Name 'Return not sent'

    $sticky = Build-Sticky 'Doc Liste im Chat' @(120, -420) `
        'Liste im Chat (Seitenkanal-Versand ohne Write)' `
        'Read list ruft core.fn_list_card (Registry core.chat_lists, Schlüssel list + fest gebundenes package; Rolle nur owner/partner, Testchat = Owner; Deckel 40 Zeilen; Texte in der Sprache des Empfängers). Abgelehnt oder DB-Fehler (unknown_list, package_inactive, forbidden ...) -> List refused (Werkzeug-Fehler, Modell korrigiert sich). Leer -> Return empty, nichts gesendet. Sonst Render list: Kopfzeile fett, Note, Gruppen-Überschrift mit „zusammen“ (nur bei mehr als einer Gruppe), je Eintrag eine Zeile (item: Symbol, fetter Name, Wert, Zusatz, Marke) und ein aufklappbarer Kasten „Einzelheiten“ je Gruppe; bei genau einem Eintrag stehen die Einzelheiten direkt darunter. Wäre die Nachricht zu lang, lässt Render list selbst Zeilen weg und hängt „und {n} weitere“ an. Fehlt Einträgen etwas (gaps.total > 0), steht die eine Frage dazu (card.question aus der DB) als letzte Zeile in derselben Nachricht. Nach jeder gesendeten Liste antwortet das Modell nur mit NO_REPLY, der Orchestrator sendet dann nichts weiter. mode = text ist die Stelle für spätere Bild-Karten. Send list (HTML, onError continue) -> Sent? -> Return sent mit count und gaps (bewusst ohne die Zeilen: mit einer Kopie wiederholte das Modell Einträge) bzw. Return not sent.' 340 680

    $nodes = @($trig, $read, $ifOk, $err, $ifAny, $retEmpty, $render, $send, $ifSent, $retSent, $retFailed, $sticky)
    $conns = [ordered]@{
        'Start'             = @{ main = @( ,@( E 'Read list' ) ) }
        'Read list'         = @{ main = @( ,@( E 'List ok?' ) ) }
        'List ok?'          = @{ main = @( @( E 'Anything to show?' ), @( E 'List refused' ) ) }
        'Anything to show?' = @{ main = @( @( E 'Render list' ), @( E 'Return empty' ) ) }
        'Render list'       = @{ main = @( ,@( E 'Send list' ) ) }
        'Send list'         = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'             = @{ main = @( @( E 'Return sent' ), @( E 'Return not sent' ) ) }
    }
    return Build-Workflow 'agent.tool_show_list' $nodes $conns @{ Internal = $true }
}
