// Zuordnung Bestaetigungs-Karte (Summary aus New-HitlSummary, scripts/build/lib/hitl.ps1) -> Daten der Vorlage object (object.mjs).
// Reines Skript ohne Import wie list_picture.js: laeuft im Gate hinter uiRender (Get-UiRenderLibJs); pickPictures kommt von dort.
//   objectPicture(S, U, opts) -> { text: reason } | { candidates: [ [ {template, data}, ... ], ... ] }
//     S = Summary, U = uiRender des Empfaengers, opts = { maxImages, stamp (fertiges Datum), requester (fertiger Text, nur Antrag),
//     emoji (gezeichnete Auswahl emoji.txt; ohne Angabe ungeprueft) }.
//   Kopf: kleine Zeile = Aktion (Titel), gross = Wert der Zeile mit object:true, sonst der ersten Namens-Zeile; ohne Namen die Aktion.
//   Unter einer Ueberschrift zaehlt kein Name: Sammel-Karten haben je Block einen, keiner davon steht fuer die ganze Karte.
//   headline:true macht eine Zeile zur grossen Zahl, before (typisierter Wert) zur grauen Zeile darunter. Jede andere Zeile wird Feld.
//   label_params fuellt Platzhalter im Etikett einer Zeile oder Ueberschrift. detail:true = Einzelheit, steht nur in der Text-Fassung.
//   Stufen fuer zu hohe Karten: ein Bild, kompakt, 2 bis maxImages Bilder; passt keine, sendet das Gate die Text-Fassung.
//   Nie kuerzen: was der Maler nicht annimmt (Fliesstext, Wert ueber 200 Zeichen = LIMITS.fieldChars in server.mjs) oder als
//   leere Stelle malt (Emoji ausserhalb der Auswahl), wird Text.
var OBJECT_NAME_LABELS = ['core.label.name', 'finance.label.designation'];
var OBJECT_FIELD_CHARS = 200;
var OBJECT_NO_FIELD = ['note', 'heading', 'raw', 'body'];

function objectPicture(S, U, opts) {
  var o = opts || {};
  if (!S || typeof S !== 'object') return { text: 'no_summary' };
  var lines = (Array.isArray(S.lines) ? S.lines : []).filter(function (l) { return l && l.detail !== true; });
  if (lines.some(function (l) { return l.kind === 'body' && !U.isEmpty(l.value); })) return { text: 'body' };
  var up = function (s) { try { return String(s).toLocaleUpperCase(U.loc); } catch (e) { return String(s).toUpperCase(); } };
  var label = function (l) {
    var s = U.has(l.label) ? U.T[l.label] : String(l.label_fallback || l.label || '');
    return l.label_params ? U.fill(s, l.label_params) : s;
  };
  var value = function (l) { return String(U.val(l)) + (l.is_default ? ' ' + U.t('core.fmt.default_suffix') : ''); };

  var isField = function (l) { return OBJECT_NO_FIELD.indexOf(l.kind) < 0; };
  var firstHeading = lines.findIndex(function (l) { return l.kind === 'heading'; });
  var object = lines.filter(function (l) { return l.object === true; })[0] ||
               (firstHeading < 0 ? lines : lines.slice(0, firstHeading)).filter(function (l) { return isField(l) && OBJECT_NAME_LABELS.indexOf(l.label) >= 0 && !U.isEmpty(l.value); })[0];
  var big = lines.filter(function (l) { return l.headline === true && l !== object; })[0];

  // open = Ueberschrift mit Wert, unter der noch keine Zeile kam: bleibt sie leer, wird sie selbst zur Zeile.
  var notes = []; var flat = []; var band = ''; var open = '';
  var keepOpen = function () { if (open) flat.push({ band: '', field: { label: '', value: open } }); open = ''; };
  var push = function (x) { open = ''; flat.push(x); };
  lines.forEach(function (l) {
    if (l === object || l === big || l.kind === 'body') return;
    if (l.kind === 'note') {
      var text = U.fill(U.t(l.value), l.params); var plain = text.replace(/^\s*(⚠️?|👉|🔔)\s*/u, '');
      var warn = /^\s*⚠/u.test(text);
      notes.push({ text: plain, tone: l.tone || (warn ? (S.card_kind === 'delete' || S.card_kind === 'end' ? 'alert' : 'warn') : 'info') });
    } else if (l.kind === 'heading') {
      keepOpen();
      open = U.isEmpty(l.value) ? '' : label(l) + ': ' + String(l.value);
      band = up(open || label(l));
    } else if (l.kind === 'raw') {
      if (!U.isEmpty(l.value)) push({ band: band, field: { label: '', value: typeof l.value === 'object' ? String(U.val(l.value)) : String(l.value) } });
    } else {
      var f = { label: label(l), value: value(l) };
      if (l.before !== null && l.before !== undefined) f.before = String(U.val(l.before));
      push({ band: band, field: f });
    }
  });
  keepOpen();
  if (!flat.length && !object) return { text: 'empty' };

  var action = S.title ? U.fill(U.t(S.title), S.title_params) : '';
  var base = { requester: o.requester || '', action: object ? action : '', symbol: S.symbol ? String(S.symbol) : '', name: object ? value(object) : action,
               headline: big ? value(big) : '', headline_note: big ? label(big) : '' };
  var stamp = o.stamp ? U.fill(U.t('core.list.stamp'), { date: o.stamp }) : '';
  var texts = [base.requester, base.action, base.name, base.headline, base.headline_note]
    .concat(notes.map(function (n) { return n.text; }));
  flat.forEach(function (x) { texts.push(x.band, x.field.label, x.field.value, x.field.before || ''); });
  if (texts.some(function (t) { return t.length > OBJECT_FIELD_CHARS; })) return { text: 'long_value' };
  // Nur was als Emoji gemalt wird (Emoji_Presentation oder VS16); ™ oder ✓ kommen aus der Schrift.
  var drawn = (o.emoji || []).map(function (e) { return e.replace(/\uFE0F/g, ''); });
  if (o.emoji && texts.some(function (t) {
    return (t.match(/\p{Emoji_Presentation}|\p{Extended_Pictographic}\uFE0F/gu) || []).some(function (e) { return drawn.indexOf(e.replace(/\uFE0F/g, '')) < 0; });
  })) return { text: 'emoji' };

  // Gleiche Baender hintereinander sind ein Abschnitt; ein geteilter Abschnitt traegt sein Band auf jedem Bild.
  var sections = function (part) {
    var out = [];
    part.forEach(function (x) {
      if (!out.length || out[out.length - 1].label !== x.band) out.push({ label: x.band, fields: [] });
      out[out.length - 1].fields.push(x.field);
    });
    return out;
  };
  // Mehrere Bilder: Marke „Bild i von n“ im Kopf, unter jedem Bild vor dem letzten die Zeile core.hitl.caption_part (die
  // Knoepfe kommen erst am letzten; der Satz stimmt auch, wenn statt des naechsten Bilds die Text-Fassung folgt).
  var image = function (part, i, n, compact) {
    var d = Object.assign({}, base, { sections: sections(part), notes: i === n ? notes : [], stamp: stamp, more: '',
                                      part: n > 1 ? U.fill(U.t('core.list.picture_of'), { i: i, n: n }) : '' });
    if (compact) d.compact = true;
    return { template: 'object', data: d, caption: i < n ? U.t('core.hitl.caption_part') : '' };
  };
  var cands = [[image(flat, 1, 1, false)], [image(flat, 1, 1, true)]];
  for (var n = 2; n <= Math.min(Math.max(1, Number(o.maxImages) || 1), flat.length); n++) {
    var per = Math.ceil(flat.length / n); var imgs = [];
    for (var k = 0; k < n; k++) imgs.push(flat.slice(k * per, (k + 1) * per));
    if (imgs.some(function (p) { return !p.length; })) continue;
    cands.push(imgs.map(function (p, j) { return image(p, j + 1, imgs.length, false); }));
  }
  return { candidates: cands };
}
