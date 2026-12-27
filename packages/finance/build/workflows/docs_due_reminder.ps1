#Requires -Version 7.6
# Geteilter Teil der Erinnerungen Monats-Check (cron.reconcile_accounts) und Renten-Check (cron.remind_pension_statement): Lesen,
# Malen, Senden. Helper-Datei ohne Build-* (Builder-Discovery liefert 0 Builder); gelesen nur in Funktionskoerpern.
#
# New-DocsDueReminderNodes -Kind statements|pensions -CredRo <cred> -CredRw <cred> -Slot <budget-slot> -X <x>
#   -> @{ Nodes; Conns; Entry = 'Find due' }. Der Cron verbindet sein Gate (Cron on? true) mit Entry.
# Inhalt allein aus finance.fn_docs_due_message (Struktur mit Text-Verweisen, gerendert per uiRender in der Owner-Sprache):
# Find due (finance_ro) -> Any due? -> Budget claim (finance_rw, Klasse priority) -> Read cards config -> Paint pictures -> Pictures?
#   -> Bild-Folge (New-ListPhotoChain) | Send text (Text-Fassung samt Abschalt-Knopf).
# Der Abschalt-Knopf am Ersatz-Text steht als Literal (cron_toggle_lint liest ihn statisch); am Foto kommt er aus der fn (off_key).
function New-DocsDueReminderNodes {
    param([Parameter(Mandatory)][ValidateSet('statements', 'pensions')][string]$Kind, [Parameter(Mandatory)]$CredRo,
          [Parameter(Mandatory)]$CredRw, [Parameter(Mandatory)][string]$Slot, [int]$X = -240)
    $offKey = if ($Kind -eq 'statements') { 'reconcile_accounts' } else { 'remind_pension_statement' }
    $partKeys = if ($Kind -eq 'statements') {
        @('finance.dialog.monthly_check_pic_head_part', 'finance.dialog.monthly_check_cap_part', 'finance.dialog.monthly_check_cap_part_file',
          'finance.dialog.monthly_check_cap_part_mixed')
    } else { @('finance.dialog.pension_statement_pic_head_part', 'finance.dialog.pension_statement_cap_part') }
    $keys = Get-UiKeysSql (@('core.list.show_text', 'core.list.all_text', 'core.list.pictures_follow', 'core.list.picture_of',
        'core.list.stamp', 'core.reminders.btn_off', 'finance.dialog.docs_pic_flag_open') + $partKeys + $script:UiRenderKeys)
    # Eine Zeile: der Inhalt + alle Texte, die er nennt (Text-Verweise der fn per jsonpath) in der Owner-Sprache.
    $find = Build-Pg 'Find due' @($X, 0) @"
=WITH m AS MATERIALIZED (SELECT finance.fn_docs_due_message('{"kind":"$Kind"}'::jsonb) AS d)
SELECT (m.d->>'count')::int AS due_count, m.d::text AS m,
       core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($keys)
           || COALESCE(jsonb_path_query_array(m.d, 'strict `$.** ? (@.kind == "tpl").value'), '[]'::jsonb))) AS ui
FROM m;
"@ $null -Cred $CredRo
    $ifAny = Build-If 'Any due?' @(($X + 240), 0) "={{ `$json.due_count }}" '0' 'larger' 'number'
    $budget = New-ProactiveBudgetGate -Pos @(($X + 440), -100) -Slot $Slot -Class priority -Cred $CredRw
    $budgetNo = Build-NoOp 'Paused' @(($X + 880), 120)
    $none = Build-NoOp 'Nothing due' @(($X + 440), 120)
    # Bild-Einstellungen getrennt: fehlt ein Wert, scheitert nur dieser Knoten und die Nachricht kommt als Text.
    $cfg = Build-Pg 'Read cards config' @(($X + 880), -100) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'max_images') AS max_images, " +
         "core.fn_config_require('core', 'cards', 'list_max_rows') AS max_rows, core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") `
        ([ordered]@{}) -Cred $CredRo -ContinueOnError

    $listPictureJs = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages/core/build/cards/list_picture.js'), [System.Text.UTF8Encoding]::new($false))
    $sequenceJs = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages/core/build/cards/picture_sequence.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = (Get-UiRenderLibJs) + $listPictureJs + $sequenceJs + @'

// Ausgang {form:'text', text} | {form:'pictures', announce, photos:[{png, text, buttons, ids}], text}. text = Ersatz-Text (immer gebaut).
const F = $('Find due').first().json;
const R = $('Read cards config').first().json;
const m = JSON.parse(F.m || '{}');
const U = uiRender(F.ui || {});
const v = (x) => (x === null || x === undefined || x === '') ? '' : (typeof x === 'string' ? x : U.val(x));
const text = (m.text || []).map((b) => b.map(v).join('\n')).join('\n\n');
const off = { text: U.t('core.reminders.btn_off'), data: 'cron_off:' + m.off_key };
const asText = (why) => [{ json: { form: 'text', why, text } }];
const rows = Array.isArray(m.rows) ? m.rows : [];
const n = rows.length;
if (n < 1) return asText('empty');
if (R.error || !R.theme || !(Number(R.max_images) > 0) || !(Number(R.max_rows) > 0) || !(Number(R.budget_ms) > 0)) return asText('config_missing');
const helpers = this.helpers;
const t0 = Date.now(); let calls = 0;
// Bild-Maler (provisioning/card_renderer, 127.0.0.1:8085); das erste Bild darf das ganze Budget nutzen (Kaltstart), jedes weitere 8,5 s.
const paint = async (spec) => {
  const left = Number(R.budget_ms) - (Date.now() - t0);
  if (!(left > 0)) return { ok: false, reason: 'budget' };
  try {
    const out = await helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(calls++ === 0 ? left : Math.min(8500, left))),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: spec.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: (F.ui && F.ui.lang) || 'en', data: spec.data }) });
    const buf = Buffer.from(out.body);
    if (out.statusCode === 200) return { ok: true, png: buf.toString('base64') };
    let reason = 'paint_failed';
    try { reason = JSON.parse(buf.toString('utf8')).reason || reason; } catch (e) { /* kein JSON */ }
    return { ok: false, reason };
  } catch (e) { return { ok: false, reason: 'unreachable' }; }
};
const row = (r) => ({ symbol: r.symbol || '', name: String(r.name || ''), detail: (r.detail || []).map(v).filter(Boolean).join(' · ') });
// Hoehen-Probe: die hoechste Fassung beim spaeteren Austausch (Chip „fehlt noch“, die laengere der Unterzeilen offen/erledigt)
const probeLine = (r) => (r.probe_details || []).map((l) => (l || []).map(v).filter(Boolean).join(' · '))
  .reduce((a, b) => (b.length >= a.length ? b : a), '');
const probeRow = (r) => ({ symbol: r.symbol || '', name: String(r.name || ''), detail: probeLine(r),
                           flag: { text: U.t('finance.dialog.docs_pic_flag_open'), tone: 'warn' } });
const title = v(m.title), head = v(m.head), note = v(m.note), cap = v(m.cap);
// listPicture setzt den Stand-Text selbst und bekommt das rohe Datum; progress braucht ihn fertig
const today = { kind: 'date', value: $now.toFormat('yyyy-MM-dd') };
const stamp = U.fill(U.t('core.list.stamp'), { date: today });
const btns = (multi) => [[{ text: U.t(multi ? 'core.list.all_text' : 'core.list.show_text'), data: m.text_data }], [off]];
const probeOk = async (specs) => { for (const s of specs) { const p = await paint(s); if (!p.ok) return p.reason; } return 'ok'; };

// Ein Eintrag: keine Hoehen-Probe, denn es gibt keinen Kandidaten mit mehr Bildern (zu hoch hiesse ohnehin: dieses Bild bleibt)
if (n === 1) {
  const spec = { template: 'progress', data: { title, headline: head, subline: note, cells: 0, filled: 0, rows: [row(rows[0])], stamp } };
  const img = await paint(spec);
  if (!img.ok) return asText(img.reason);
  return [{ json: { form: 'pictures', announce: null, text, photos: [{ png: img.png, text: cap, buttons: btns(false), ids: [rows[0].id] }] } }];
}
// listPicture rendert die Zeilen selbst und erwartet detail als Liste roher Werte (ein fertiger Text fiele still weg)
const plan = listPicture({ count: n, card: { title, headline: title, groups: [{ rows: rows.map((r) => ({ symbol: r.symbol, name: r.name, detail: r.detail })) }], stamp: today } }, U,
                         { maxImages: Number(R.max_images), minRows: 2, maxRows: Number(R.max_rows) });
if (plan.text) return asText(plan.text);
const partArt = (part) => part.every((r) => r.file_export) ? 'file' : (part.some((r) => r.file_export) ? 'mixed' : 'pdf');
let chosen = null;
for (const cand of plan.candidates) {
  // Aufteilung der Zeilen auf die Bilder (eine Gruppe, Teile in Reihenfolge)
  let at = 0;
  const parts = cand.map((s) => { const k = s.data.groups.reduce((x, g) => x + g.rows.length, 0); const p = rows.slice(at, at + k); at += k; return p; });
  const multi = cand.length > 1;
  const specs = cand.map((s, i) => ({ template: 'list', data: Object.assign({}, s.data, multi
    ? { title, headline: U.fill(U.t(m.head_part_key), { k: parts[i].length, n }), headline_note: '', part: U.fill(U.t('core.list.picture_of'), { i: i + 1, n: cand.length }), subline: note, sum: '' }
    : { title, headline: head, headline_note: '', subline: note }) }));
  const imgs = [];
  let failed = null;
  for (const s of specs) { const r = await paint(s); if (!r.ok) { failed = r.reason; break; } imgs.push(r.png); }
  if (failed === 'too_tall') continue;
  if (failed) { if (chosen) break; return asText(failed); }
  chosen = { cand, parts, imgs, multi, specs };
  const probe = await probeOk(specs.map((s, i) => ({ template: 'list', data: Object.assign({}, s.data, { groups: [{ label: '', sum: '', rows: parts[i].map(probeRow) }] }) })));
  if (probe !== 'too_tall') break;   // passt, oder Budget/Maler-Fehler: das zuletzt passende Bild bleibt
}
if (!chosen) return asText('too_tall');
const k = chosen.imgs.length;
const photos = chosen.imgs.map((png, i) => ({ png, ids: chosen.parts[i].map((r) => r.id),
  text: k === 1 ? cap : U.fill(U.t(m.cap_part_keys[partArt(chosen.parts[i])]), { i: i + 1, n: k }),
  buttons: i === k - 1 ? btns(k > 1) : null }));
const bad = checkPictureSequence(chosen.specs, photos.map((p) => p.text), U);
if (bad) return asText(bad);
const announce = k > 1 ? { text: U.fill(U.t('core.list.pictures_follow'), { line: cap.replace(/\.$/, ''), n: k }),
                           button: { text: U.t('core.list.all_text'), data: m.text_data } } : null;
return [{ json: { form: 'pictures', announce, photos, text } }];
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(($X + 1100), -100); id = (New-Id); name = 'Paint pictures' }
    $ifPics = Build-If 'Pictures?' @(($X + 1320), -100) "={{ `$json.form === 'pictures' }}" 'true' 'equals' 'boolean'
    $chain = New-ListPhotoChain -Message $offKey -PaintName 'Paint pictures' -ChatIdJs "'__OWNER_CHAT_ID__'" -X ($X + 1540) -Y -300 `
        -DoneTarget 'Sent' -FailTarget 'Send text'
    $sent = Build-NoOp 'Sent' @(($X + 2420), -500)
    # Ersatz-Text: kein Bild oder Foto auch im zweiten Versuch nicht gesendet (New-ListPhotoChain)
    $send = New-TelegramInlineKeyboardSendNode 'Send text' -Message $offKey @(($X + 1540), 100) "={{ `$('Paint pictures').first().json.text }}" `
        @( @{ Text = "={{ `$('Find due').first().json.ui.t['core.reminders.btn_off'] }}"; Data = "cron_off:$offKey" } )

    $sticky = Build-Sticky 'Bild-Karte' @(($X + 880), -900) 'Bild statt Text, Text als Ersatz' `
        ('Find due liest den ganzen Inhalt aus finance.fn_docs_due_message (Zeilen mit Zeichen und Name, Kopf, Satz unter dem Bild, Text-Fassung als Text-Verweise) und alle Texte in der Owner-Sprache; die Zahlen und die Art (Auszug, Umsatz-Datei, gemischt) entscheidet die fn. ' +
         'Paint pictures malt alles, bevor etwas gesendet wird (Bild-Maler 127.0.0.1:8085, Budget cards.paint_budget_ms): ein Eintrag = Vorlage progress, 2 bis cards.list_max_rows = ein Listen-Bild, mehr = gleich große Teile über listPicture (Kopf „k von n“, Marke „Bild i von n“, je Bild ein Satz nach Art der Zeilen; checkPictureSequence aus picture_sequence.js prüft die Folge vor dem Senden, sonst Text).' +
         'Höhen-Probe ab zwei Einträgen (bei einem gibt es keinen Ausweich-Kandidaten): Jedes Bild wird zusätzlich in der höchsten Fassung gemalt, die es beim späteren Austausch zeigen kann (Marke „fehlt noch“ in jeder Zeile, je Zeile die längere Unterzeile offen oder erledigt); passt sie nicht, gilt der nächste Kandidat mit mehr Bildern, sonst bleibt der zuletzt passende. ' +
         'Senden über New-ListPhotoChain: Ankündigung mit „Alles als Text-Liste“ nur bei mehreren Bildern, dann geschützte Fotos; „Als Text zeigen“ (docs:text:<kind> -> finance.fn_handle_docs_text_cb) und Abschalten nur am letzten Bild. ' +
         'Kein Bild (Maler fehlt, Zeitlimit, Einstellung fehlt, zu viele Einträge) oder Foto nicht gesendet (das Relay meldet nicht ok:true, auch nach einem zweiten Versuch 1,5 s später; bei sicherem Nein, 4xx, ohne) -> Send text: Text-Fassung aus fn_docs_due_message mit Abschalt-Knopf. Kam ein Foto trotz Fehlermeldung an, steht die Erinnerung doppelt da.') 520 560

    $nodes = @($find, $ifAny, $budget.Pg, $budget.If, $budgetNo, $none, $cfg, $paint, $ifPics) + $chain.Nodes + @($sent, $send, $sticky)
    $conns = [ordered]@{
        'Find due'          = @{ main = @( ,@( E 'Any due?' ) ) }
        'Any due?'          = @{ main = @( @( E 'Budget claim' ), @( E 'Nothing due' ) ) }
        'Budget claim'      = @{ main = @( ,@( E 'Budget ok?' ) ) }
        'Budget ok?'        = @{ main = @( @( E 'Read cards config' ), @( E 'Paused' ) ) }
        'Read cards config' = @{ main = @( ,@( E 'Paint pictures' ) ) }
        'Paint pictures'    = @{ main = @( ,@( E 'Pictures?' ) ) }
        'Pictures?'         = @{ main = @( @( E $chain.Entry ), @( E 'Send text' ) ) }
    }
    foreach ($k in $chain.Conns.Keys) { $conns[$k] = $chain.Conns[$k] }
    @{ Nodes = $nodes; Conns = $conns; Entry = 'Find due' }
}
