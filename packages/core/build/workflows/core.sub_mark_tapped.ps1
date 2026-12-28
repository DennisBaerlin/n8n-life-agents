#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_mark_tapped (getippte Nachricht markieren: Auswahl zeigen, Knoepfe weg) ---------------------------------
# Der eine Knopf-Ausgang des Bots (docs/reference/packages.md *Knopf-Ausgang*): nach jedem Tipp
# bleibt der Text der alten Nachricht samt Formatierung stehen, die Knoepfe verschwinden, darunter steht die Auswahl
# (Vergangenheitsform des Knopfs aus dem Katalog oder die Ergebnis-Zeile des Handlers); was darueber hinaus kommt, sendet der Aufrufer als neue Nachricht.
# Gerufen ueber New-MarkTappedCallNode (feuert und wartet nicht: ein haengender Telegram-Send darf weder die Quittung noch
# die Antwort aufhalten). Eingang: message_json = callback_query.message als JSON-Text, data = callback_data,
# append = Ergebnis-Zeile des Handlers (leer = Vergangenheitsform, core.fn_tap_line), mode = choice (Zeile) | plain (nur Knoepfe weg, z. B. veralteter Knopf)
# | rows (Liste mit Knoepfen je Nummer: Text bleibt, rows = JSON-Text der Tastatur, die stehen bleibt, vom Handler aus dem Stand der Datenbank)
# | replace (Foto: die Zeile ersetzt die Bildunterschrift, „Als Text zeigen“ an einer Frage - die Frage steht dann nur in der Text-Fassung; Text-Nachricht wie choice).
# Knopf-Ausgang der festen Orchestrator-Arme (Callback action: confirm/reject/block/unblock/cron/help/onboarding/learn).
# Abgelehnt (DB-Ergebnis ok:false, unbekannte learn-Aktion, veralteter bzw. unbekannter Onboarding-Knopf) heisst veralteter Knopf ->
# plain (nur Knoepfe weg); block/unblock/help/Onboarding-Abschnitt haben kein Ablehnungs-Ergebnis -> Auswahl-Zeile.
# $AppendExpr = Ergebnis-Zeile eines Arms (cron_on/cron_off: die Katalog-Bestaetigung statt einer zweiten Nachricht).
function New-MarkTappedFixedArmsNode([string]$AppendExpr = "''") {
    $ok = (@('Run confirm pairing', 'Run reject pairing', 'Run cron on', 'Run cron off', 'Run approve learn', 'Run reject learn', 'Run undo learn') |
        ForEach-Object { "`$('$_').isExecuted ? (`$('$_').item.json.result || {}).ok === true : " }) -join ''
    $stale = (@('Answer learn unknown', 'Answer stale step', 'Answer unknown onboarding cb') | ForEach-Object { "`$('$_').isExecuted" }) -join ' || '
    New-MarkTappedCallNode 'Mark tapped (fixed arms)' @(-620, 400) "`$('Trigger normalize').item.json.callback_query" -AppendExpr $AppendExpr `
        -ModeExpr "($ok!($stale)) ? 'choice' : 'plain'"
}

# Haengt Mark tapped (fixed arms) an jede Quittung hinter den festen Armen, auch an die der Mitglieder-Onboarding-Route (die
# laeuft ueber dieselben Arme; Mark dispatched? laesst route onboarding deshalb aus). Die Suche endet an Dispatch callback:
# dahinter markiert Mark tapped (dispatched). Positionen: der Mark-Knoten liegt oben -> laeuft vor den Geschwistern, wartet nicht.
function Add-MarkTappedFixedArmEdge($Nodes, $Conns) {
    $resource = @{}; foreach ($n in $Nodes) { $resource[$n.name] = "$($n.parameters.resource)" }
    $seen = @{}; $todo = [System.Collections.Queue]::new()
    foreach ($o in @($Conns['Callback action'].main)) { if (-not (@($o) | Where-Object { $_.node -eq 'Dispatch callback' })) { foreach ($t in @($o)) { $todo.Enqueue($t.node) } } }
    while ($todo.Count) {
        $nm = $todo.Dequeue(); if ($seen[$nm] -or $nm -eq 'Dispatch callback') { continue }; $seen[$nm] = $true
        if ($resource[$nm] -eq 'callback') {
            if (-not $Conns.Contains($nm)) { $Conns[$nm] = @{ main = @( ,@() ) } }
            $Conns[$nm].main[0] = @(@($Conns[$nm].main[0]) + (E 'Mark tapped (fixed arms)'))
        }
        if ($Conns.Contains($nm)) { foreach ($o in @($Conns[$nm].main)) { foreach ($t in @($o)) { if ($t) { $todo.Enqueue($t.node) } } } }
    }
}

# Knopf-Ausgang einer Warte-Karte (n8n sendAndWait, Bestaetigen im Chat): n8n liefert nach dem Tipp data.chatId/messageId/
# approved (hitl/webhook.ts; dieselbe messageId nutzt New-StaleTapGuard), aber weder Text noch Tastatur der Karte -> beides kommt
# vom Aufrufer: $TextJs = der gesendete Text (ohne Markdown-Escape), $YesJs/$NoJs = die Knopf-Texte in der Sprache des Empfaengers.
# Ohne Tipp (Ablauf) oder mit Link-Knoepfen fehlt messageId -> der Baustein tut nichts. postDecisionBehavior removeButtons bleibt
# als Netz, falls der Edit scheitert. Hinter den Sende-Knoten haengen (der Aufrufer verdrahtet), wartet nicht.
function New-MarkWaitCardNode {
    param([Parameter(Mandatory)][string]$SendName, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$TextJs,
          [Parameter(Mandatory)][string]$YesJs, [Parameter(Mandatory)][string]$NoJs)
    $d = "(`$('$SendName').first().json.data || {})"
    $cb = "({ data: 'card', message: { message_id: $d.messageId, chat: { id: $d.chatId }, text: String($TextJs || ''), entities: [], " +
          "reply_markup: { inline_keyboard: [ [ { text: String(($d.approved === true ? $YesJs : $NoJs) || ''), callback_data: 'card' } ] ] } } })"
    New-MarkTappedCallNode "Mark tapped ($SendName)" $Pos $cb
}

function Build-CoreSubMarkTapped {
    $trig = Build-Trigger @('message_json', 'data', 'append', 'mode', 'rows') @(-880, 0)

    # Vergangenheitsform des getippten Knopfs (core.fn_tap_line); der Knopftext kommt aus der Tastatur der Nachricht. Faellt die
    # Abfrage aus, bleibt nur die Zeile des Handlers (oder keine).
    $labelJs = "(() => { try { const m = JSON.parse(String(`$('Start').first().json.message_json || '{}')) || {}; const d = String(`$('Start').first().json.data || ''); " +
        "for (const r of ((m.reply_markup || {}).inline_keyboard || [])) for (const b of (r || [])) if (b && b.callback_data === d) return String(b.text || ''); } catch (e) { } return ''; })()"
    $tap = Build-Pg 'Tap line' @(-770, 160) '=SELECT core.fn_tap_line($1::jsonb) AS r;' ([ordered]@{ label = $labelJs; chat_id = "String(`$('Start').first().json.chat_id || '')" }) -ContinueOnError

    $buildJs = (Get-CardRenderJs) + @'

const S = $('Start').first().json;
let m = {};
try { m = JSON.parse(String(S.message_json || '{}')) || {}; } catch (e) { m = {}; }
const C = cardRender();
const isText = typeof m.text === 'string';
const kb = Array.isArray((m.reply_markup || {}).inline_keyboard) ? m.reply_markup.inline_keyboard : [];

let tl = {};
try { tl = ($('Tap line').first().json || {}).r || {}; if (typeof tl === 'string') tl = JSON.parse(tl); } catch (e) { tl = {}; }
let rows = null;
try { rows = String(S.mode || '') === 'rows' ? JSON.parse(String(S.rows || 'null')) : null; } catch (e) { rows = null; }
const mode = ['plain', 'replace'].includes(String(S.mode || '')) ? String(S.mode) : 'choice';
const own = String(S.append || '').trim();
const line = (mode === 'plain' ? '' : (own || String((tl && tl.line) || '').trim())).slice(0, 1000);
const tail = line ? '\n\n' + C.esc(line) : '';
let html = isText ? C.fromEntities(m.text, m.entities) + tail : '';
// Telegram-Grenze 4096: zu lang -> ohne Formatierung, erst dann am Ende gekuerzt; die Auswahl bleibt.
if (html.length > 4096) {
  let plain = String(m.text); let cut = '';
  while (plain.length > 0 && (C.esc(plain) + cut + tail).length > 4096) { plain = plain.slice(0, Math.max(0, plain.length - 200)).replace(/\s+\S*$/, ''); cut = ' …'; }
  html = C.esc(plain) + cut + tail;
}
// Foto (Bild-Karten: Listen, Kredit, Frage mit Bild): Bildunterschrift samt Formatierung + Zeile ueber das Relay, Telegram-Grenze
// 1024 sichtbare Zeichen. Abschalten am Foto einer offenen Frage nimmt auch deren Knoepfe weg; die Frage gilt dann bis zur
// naechsten Bot-Antwort als offen (on_reply supersede), wer weiter antworten will, schreibt.
const capPhoto = !isText && typeof m.caption === 'string';
const vis = (s) => s.replace(/<[^>]+>/g, '').replace(/&(amp|lt|gt|quot);/g, 'x').length;
// replace: nur die Zeile (ohne Leerzeile davor) statt Bildunterschrift + Zeile; ohne Zeile bleibt es beim Anhaengen
const swap = capPhoto && mode === 'replace' && line.length > 0;
let cap = swap ? C.esc(line) : (capPhoto ? C.fromEntities(m.caption, m.caption_entities) + tail : '');
if (capPhoto && !swap && vis(cap) > 1024) {
  let plain = String(m.caption); let cut = '';
  while (plain.length > 0 && vis(C.esc(plain) + cut + tail) > 1024) { plain = plain.slice(0, Math.max(0, plain.length - 50)).replace(/\s+\S*$/, ''); cut = ' …'; }
  cap = C.esc(plain) + cut + tail;
}
const chat = String((m.chat || {}).id || '');
const idOk = /^-?[0-9]{1,20}$/.test(chat) && /^[0-9]{1,12}$/.test(String(m.message_id || ''));
// Nur eigene Nachrichten mit Knoepfen: ohne Knoepfe ist sie schon markiert (Doppeltipp); eine unzugaengliche Nachricht
// (InaccessibleMessage: weder text noch caption) bleibt.
const list = Array.isArray(rows) && rows.length > 0;
const due = kb.length > 0 && idOk && (list || (isText && html.length > 0) || (capPhoto && cap.length > 0));
return { json: { due, kind: list ? 'rows' : (isText ? 'text' : 'caption'), rows, chat_id: chat, message_id: String(m.message_id || ''), html: isText ? html : cap, line } };
'@
    $build = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $buildJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-660, 0); id = (New-Id); name = 'Build mark'; onError = 'continueRegularOutput' }
    $ifDue = Build-If 'Mark due?' @(-440, 0) '={{ $json.due === true }}' 'true' 'equals' 'boolean'
    $ifCap = Build-If 'Caption?' @(-220, 0) "={{ `$json.kind === 'caption' }}" 'true' 'equals' 'boolean'
    $ifRows = Build-If 'Rows?' @(-330, 240) "={{ `$json.kind === 'rows' }}" 'true' 'equals' 'boolean'
    $editRows = New-TelegramEditKeyboardNode 'Edit tapped rows' @(0, 360) -ChatIdJs 'String($json.chat_id)' -MessageIdJs 'Number($json.message_id)' -ButtonsJs '$json.rows'
    $edit = New-TelegramEditMessageNode 'Edit tapped message' @(0, 120) -ChatIdExpr '={{ String($json.chat_id) }}' `
        -MessageIdExpr '={{ $json.message_id }}' -TextExpr '={{ $json.html }}'
    $editCap = New-TelegramEditCaptionNode 'Edit tapped caption' @(0, -120) -ChatIdJs 'String($json.chat_id)' -MessageIdJs 'Number($json.message_id)' `
        -CaptionHtmlJs '$json.html'

    $sticky = Build-Sticky 'Überblick' @(-900, -520) -Header 'Ablauf' `
        'core.sub_mark_tapped — getippte Nachricht markieren (der eine Knopf-Ausgang)' `
        ('Owner-Standard: nach jedem Tipp zeigt die alte Nachricht die Auswahl, die Antwort kommt als neue Nachricht darunter. Diese Stelle macht den ersten Teil für jeden Knopf: Orchestrator (feste Äste, Registry-Knöpfe, offene Frage). ' +
         'Start (message_json = die getippte Nachricht aus callback_query.message, data = callback_data, append = Ergebnis-Zeile des Handlers, mode) -> Build mark: Text samt Formatierung aus den Telegram-Entities (gemeinsamer Renderer Get-CardRenderJs), darunter die Zeile; ohne eigene Zeile die Vergangenheitsform des getippten Knopfs aus Tap line (core.fn_tap_line: Katalog-Text <key>_done zum Knopftext aus reply_markup, sonst „Gewählt: <Knopftext>“); mode plain = keine Zeile (veralteter Knopf); mode rows = Liste mit Knöpfen je Nummer (Rows? -> Edit tapped rows über das Telegram-Relay: Text und Links bleiben, nur die Reihe des Tipps verschwindet; die übrigen Reihen liefert der Handler aus dem Stand der Datenbank, nie die alte Nachricht). Zu lang für Telegram (4096) -> ohne Formatierung, am Ende gekürzt. ' +
         'Mark due? nur bei einer Text-Nachricht oder einem Foto mit Unterschrift, das noch Knöpfe hat (ohne Knöpfe ist sie schon markiert: Doppeltipp) -> Edit tapped message (editMessageText ohne Tastatur: Telegram nimmt die Knöpfe weg). ' +
         'Nicht fatal: ein gescheiterter Edit kostet nur die Anzeige. Der Aufrufer wartet nicht (New-MarkTappedCallNode), damit ein hängender Send weder Quittung noch Antwort aufhält. Foto (Bild-Karten: Listen, Kredit, Frage mit Bild): Caption? -> Edit tapped caption (Bildunterschrift + Zeile über das Telegram-Relay, höchstens 1024 sichtbare Zeichen, Knöpfe weg; mode replace: nur die Zeile, „Als Text zeigen“ an einer Frage, damit die Frage nur in der Text-Fassung steht).') 460 600

    $nodes = @($trig, $tap, $build, $ifDue, $ifRows, $ifCap, $editRows, $edit, $editCap, $sticky)
    $conns = [ordered]@{
        'Start'      = @{ main = @( ,@( E 'Tap line' ) ) }
        'Tap line'   = @{ main = @( ,@( E 'Build mark' ) ) }
        'Build mark' = @{ main = @( ,@( E 'Mark due?' ) ) }
        'Mark due?'  = @{ main = @( @( E 'Rows?' ), @() ) }
        'Rows?'      = @{ main = @( @( E 'Edit tapped rows' ), @( E 'Caption?' ) ) }
        'Caption?'   = @{ main = @( @( E 'Edit tapped caption' ), @( E 'Edit tapped message' ) ) }
    }
    return Build-Workflow 'core.sub_mark_tapped' $nodes $conns
}
