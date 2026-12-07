// Zuordnung Listen-Karte v1 (core.fn_list_card, docs/package-contract.md §3.13) -> Daten der Vorlage list (list.mjs).
// Reines Skript ohne Import, damit es in einem n8n-Code-Knoten hinter uiRender (Get-UiRenderLibJs) laufen kann; Verbraucher:
// scripts/dev/card_preview.ps1 und tests/cards. Formatiert alles (Geld, Datum, Woerter in der
// Sprache des Empfaengers); die Vorlage rechnet und formatiert nichts. Die Hoehe kennt nur der Maler: die Funktion liefert
// geordnete Kandidaten, der Aufrufer malt Kandidat fuer Kandidat und nimmt den ersten ohne too_tall (pickPictures).
//   listPicture(res, U, opts) -> { text: reason } | { candidates: [ [ {template, data}, ... ], ... ] }
//     res = Antwort von core.fn_list_card, U = uiRender(res.ui), opts.maxImages = hoechstens so viele Bilder je Antwort
//     (Wert aus core.config liest der Aufrufer), opts.minRows = Bild erst ab so vielen Eintraegen (core.config cards.list_min_rows,
//     Owner-Regel 2), opts.maxRows = hoechstens so viele Zeilen je Bild (cards.list_max_rows, 7). Text statt Bild: weniger Eintraege (0 oder 1 Eintrag nach der Regel der Text-Liste: Einzelheiten
//     direkt), mehr Eintraege als maxImages x 7, kein Kandidat mit hoechstens maxImages Bildern.
//   Kandidaten (docs/reference/ui.md *Bild-Karten*): ein Bild bei hoechstens 7 Eintraegen (eine Zeilenform mit Unterzeile,
//   mehr passen nicht in 1.280 Pixel); dann je Gruppe ein Bild, eine Gruppe mit mehr Eintraegen als die Teil-Groesse (7, 5)
//   in gleich grosse Teile. Liste ohne Gruppen-Namen = eine Gruppe.
var LIST_PICTURE_MAX_ROWS = 7;
var LIST_PICTURE_PART_SIZES = [7, 5];

function listPicture(res, U, opts) {
  var maxImages = Math.max(1, Number((opts && opts.maxImages) || 4));
  var minRows = Math.max(2, Number((opts && opts.minRows) || 2));
  // hoechstens so viele Zeilen je Bild (core.config cards.list_max_rows); mehr als 7 passen nie in 1.280 Pixel
  var maxRows = Math.min(LIST_PICTURE_MAX_ROWS, Number((opts && opts.maxRows) || LIST_PICTURE_MAX_ROWS));
  var card = (res && res.card) || {};
  var groups = (Array.isArray(card.groups) ? card.groups : []).filter(function (g) { return Array.isArray(g.rows) && g.rows.length; });
  var shown = groups.reduce(function (n, g) { return n + g.rows.length; }, 0);
  var total = Number(res && res.count) || shown;
  if (shown < minRows) return { text: shown === 0 ? 'empty' : (shown === 1 ? 'single' : 'few') };
  if (total > maxImages * maxRows) return { text: 'too_long' };

  var v = function (x) { return (x === null || x === undefined || x === '') ? '' : U.val(x); };
  var up = function (s) { try { return String(s).toLocaleUpperCase(U.loc); } catch (e) { return String(s).toUpperCase(); } };
  var join = function (parts) { return parts.filter(function (p) { return p; }).join(' · '); };
  var sumWord = function (sumNote) { return join([U.fill(U.t('core.list.sum'), { sum: '' }).trim() + (sumNote ? ' ' + v(sumNote) : '')]); };
  var row = function (r) {
    var o = { symbol: r.symbol || '', name: String(r.name || ''), detail: join((Array.isArray(r.detail) ? r.detail : []).map(v)),
              value: v(r.value), note: v(r.note) };
    if (r.flag) o.flag = { text: v(r.flag.text), tone: r.flag.tone === 'alert' ? 'alert' : 'warn' };
    if (r.kid) o.kid = true;
    if (r.progress && r.progress.pct !== null && r.progress.pct !== undefined) o.progress = { pct: Number(r.progress.pct) };
    return o;
  };
  var bandSum = function (g) {
    if (g.kid) return U.t('core.list.kid_excluded');
    return g.sum ? U.fill(U.t('core.list.sum'), { sum: g.sum }) + (g.sum_note ? ' ' + v(g.sum_note) : '') : '';
  };
  var stamp = card.stamp ? U.fill(U.t('core.list.stamp'), { date: card.stamp }) : '';
  var title = v(card.headline) || v(card.title);

  // Kandidat 1: alles in einem Bild
  var cands = [];
  if (shown <= maxRows) {
    cands.push([{ template: 'list', data: {
      title: title,
      headline: card.sum ? v(card.sum) : '',
      headline_note: card.sum ? v(card.sum_note) : '',
      subline: card.sum ? '' : v(card.headline_note),
      groups: groups.map(function (g) { return { label: g.label ? up(v(g.label)) : '', sum: g.label ? bandSum(g) : '', rows: g.rows.map(row) }; }),
      more: v(card.more), stamp: stamp } }]);
  }
  // Weitere Kandidaten: je Gruppe ein Bild, grosse Gruppen in gleich grosse Teile
  [maxRows].concat(LIST_PICTURE_PART_SIZES.filter(function (s) { return s < maxRows; })).forEach(function (size) {
    var specs = [];
    groups.forEach(function (g) {
      var parts = Math.ceil(g.rows.length / size);
      var per = Math.ceil(g.rows.length / parts);
      for (var i = 0; i < parts; i++) specs.push({ g: g, i: i + 1, parts: parts, rows: g.rows.slice(i * per, (i + 1) * per) });
    });
    if (specs.length < 2 || specs.length > maxImages) return;
    var key = specs.map(function (s) { return s.rows.length; }).join(',');
    if (cands.some(function (c) { return c.key === key; })) return;
    // Nur Dauerauftraege tragen Gruppen-Summen; traegt eine einzige Gruppe (ohne Kinder) alle Eintraege, ist ihre Summe die der Karte
    var adults = groups.filter(function (g) { return !g.kid; });
    var cardSum = function (g) { return !g.sum && !g.kid && adults.length === 1 && card.sum ? { sum: card.sum, note: card.sum_note } : null; };
    var imgs = specs.map(function (s, k) {
      var label = s.g.label ? v(s.g.label) : '';
      var cs = cardSum(s.g);
      var sum = s.g.sum || (cs && cs.sum);
      var sumNote = s.g.sum ? s.g.sum_note : (cs && cs.note);
      // Kopf = die Gruppe: oben ihr Name, gross ihre Summe; bei Teilen die Summe der ganzen Gruppe, gesagt als
      // „alle {n} zusammen“ samt Zeitraum (ui.md Regeln 4 und 6). Darunter die ganze Liste und der Teil der Gruppe; die
      // Zaehlung der Folge steht in der Marke (part). Traegt eine einzige Gruppe alle Bilder, waeren Teil und Bild dieselbe
      // Zahl: dann nur die Marke, und die Zeile darunter sagt „Bild i von n“ (gleiches Wort wie die Marke).
      var picture = U.fill(U.t('core.list.picture_of'), { i: k + 1, n: specs.length });
      var partOf = s.parts > 1 && groups.length > 1 ? U.fill(U.t('core.list.part_of'), { i: s.i, n: s.parts }) : '';
      var where = join([label ? title : '', partOf, s.g.kid ? U.t('core.list.kid_excluded') : '']);
      // caption = die eine Zeile unter diesem Bild (pictureMessages): Gruppe, Teil, Summe wie im Band („zusammen …“).
      // Eigene Gruppen-Summe: „zusammen {sum}“ + Zeitraum; Summe der Karte (cs): ihre Notiz beginnt schon mit „zusammen“
      // (card.sum_note), darum Betrag + Notiz. Teile nennen „alle {n} zusammen“, die Karten-Notiz dann nicht noch einmal.
      var capSum = !sum ? (s.g.kid ? U.t('core.list.kid_excluded') : '')
        : s.parts > 1 ? U.fill(U.t('core.list.all_sum'), { n: s.g.count || s.g.rows.length }) + ' ' + v(sum) + (s.g.sum && sumNote ? ' ' + v(sumNote) : '')
        : s.g.sum ? U.fill(U.t('core.list.sum'), { sum: sum }) + (sumNote ? ' ' + v(sumNote) : '')
        : v(sum) + (sumNote ? ' ' + v(sumNote) : '');
      var caption = join([label || title, partOf || (s.parts > 1 ? picture : ''), capSum]);
      return { template: 'list', caption: caption, data: {
        title: label || title,
        headline: sum ? v(sum) : '',
        headline_note: !sum ? '' : s.parts > 1 ? U.fill(U.t('core.list.all_sum'), { n: s.g.count || s.g.rows.length }) + (s.g.sum && sumNote ? ' ' + v(sumNote) : '')
                                 : (s.g.sum ? sumWord(sumNote) : v(sumNote)),
        subline: where, part: picture,
        groups: [{ label: '', sum: '', rows: s.rows.map(row) }],
        more: k === specs.length - 1 ? v(card.more) : '', stamp: stamp } };
    });
    imgs.key = key;
    cands.push(imgs);
  });
  if (!cands.length) return { text: 'too_many_images' };
  return { candidates: cands };
}

// Malt Kandidat fuer Kandidat (paint(spec) -> {ok, png?, reason?}); erst alle Bilder eines Kandidaten, dann senden (nie eine
// halbe Folge). too_tall -> naechster Kandidat; jeder andere Grund -> Text-Liste mit diesem Grund.
async function pickPictures(cands, paint) {
  for (var c = 0; c < cands.length; c++) {
    var out = [];
    for (var k = 0; k < cands[c].length; k++) {
      var r = await paint(cands[c][k]);
      if (!r || !r.ok) {
        if (r && r.reason === 'too_tall') { out = null; break; }
        return { text: (r && r.reason) || 'paint_failed' };
      }
      out.push(r);
    }
    if (out) return { images: out, candidate: c };
  }
  return { text: 'too_tall' };
}

// Nachrichten der Bild-Folge fuer agent.tool_show_list (docs/package-contract.md §3.13 *Picture cards*). Malt ueber
// pickPictures und gibt erst danach Nachrichten zurueck (nie eine halbe Folge). Je Bild genau eine Zeile Unterschrift:
//   - ein Bild: die Kopfzeile der Text-Liste; Knopf „Als Text zeigen“;
//   - mehrere Bilder: Ankuendigung mit Knopf „Alles als Text-Liste“, je Bild spec.caption (Gruppe, Teil, Summe); der Knopf
//     (gleiche Beschriftung wie an der Ankuendigung) nur am letzten Bild;
//   - fehlt Eintraegen etwas: am (letzten) Bild ersetzt card.picture_question die Zeile.
// Knopf-Daten list:<pkg>:<list>
// (core.fn_handle_list_cb). Texte kommen roh; escapt wird im Sende-Knoten (New-TelegramSendPhotoNode, parse_mode HTML).
//   pictureMessages(res, U, opts, paint, now) -> { text: reason } | { announce: {text, button} | null, photos: [{png, text, button}], specs }
//     opts: { maxImages, minRows, maxRows, budgetMs, stepMs, pkg, list }; paint(spec, timeoutMs) -> {ok, png?, reason?}; now() -> Millisekunden.
//   Mal-Budget: der erste Aufruf darf das ganze Budget nutzen (Kaltstart des Mal-Prozesses), jeder weitere hoechstens stepMs;
//   aufgebraucht -> { text: 'budget' }.
async function pictureMessages(res, U, opts, paint, now) {
  var o = opts || {};
  var plan = listPicture(res, U, { maxImages: o.maxImages, minRows: o.minRows, maxRows: o.maxRows });
  if (plan.text) return { text: plan.text };
  var clock = now || function () { return Date.now(); };
  var start = clock(); var calls = 0;
  var budgeted = function (spec) {
    var left = Number(o.budgetMs) - (clock() - start);
    if (!(left > 0)) return Promise.resolve({ ok: false, reason: 'budget' });
    var ms = calls++ === 0 ? left : Math.min(Number(o.stepMs) || 8500, left);
    return paint(spec, ms);
  };
  var pick = await pickPictures(plan.candidates, budgeted);
  if (!pick.images) return { text: pick.text };

  var v = function (x) { return (x === null || x === undefined || x === '') ? '' : U.val(x); };
  var card = (res && res.card) || {};
  var head = v(card.headline) || v(card.title);
  var note = v(card.headline_note);
  var headLine = note ? U.fill(U.t('core.list.caption'), { head: head, note: note }) : head;
  var question = v(card.picture_question);
  var data = 'list:' + o.pkg + ':' + o.list;
  var specs = plan.candidates[pick.candidate];
  var n = pick.images.length;
  var photos = pick.images.map(function (img, k) {
    var last = k === n - 1;
    var line = n === 1 ? headLine : specs[k].caption;
    if (last && question) line = question;
    return { png: img.png, text: line, button: last ? { text: U.t(n === 1 ? 'core.list.show_text' : 'core.list.all_text'), data: data } : null };
  });
  var announce = n > 1 ? { text: U.fill(U.t('core.list.pictures_follow'), { line: headLine, n: n }),
                           button: { text: U.t('core.list.all_text'), data: data } } : null;
  return { announce: announce, photos: photos, specs: specs };
}
