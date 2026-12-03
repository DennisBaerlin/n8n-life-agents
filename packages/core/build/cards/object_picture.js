// Zuordnung Bestaetigungs-Karte (Summary aus New-HitlSummary, scripts/build/lib/hitl.ps1) -> Daten der Vorlage object (object.mjs).
// Reines Skript ohne Import wie list_picture.js: laeuft im Gate hinter uiRender (Get-UiRenderLibJs); pickPictures kommt von dort.
//   objectPicture(S, U, opts) -> { text: reason } | { candidates: [ [ {template, data}, ... ], ... ] }
//     S = Summary, U = uiRender des Empfaengers, opts = { maxImages, stamp (fertiges Datum), requester (fertiger Text, nur Antrag) }.
//   Kopf: kleine Zeile = Aktion (Titel), gross = Wert der Zeile mit object:true, sonst der ersten Namens-Zeile; ohne Namen die Aktion.
//   headline:true macht eine Zeile zur grossen Zahl, before (typisierter Wert) zur grauen Zeile darunter. Jede andere Zeile wird Feld.
//   Stufen fuer zu hohe Karten (Owner-Entscheid): ein Bild, kompakt, 2 bis maxImages Bilder; passt keine, sendet das Gate die Text-Fassung.
//   Nie kuerzen: was der Maler nicht annimmt (Fliesstext, Wert ueber 200 Zeichen = LIMITS.fieldChars in server.mjs), wird Text.
var OBJECT_NAME_LABELS = ['core.label.name', 'finance.label.designation'];
var OBJECT_FIELD_CHARS = 200;
var OBJECT_NO_FIELD = ['note', 'heading', 'raw', 'body'];

function objectPicture(S, U, opts) {
  var o = opts || {};
  if (!S || typeof S !== 'object') return { text: 'no_summary' };
  var lines = (Array.isArray(S.lines) ? S.lines : []).filter(Boolean);
  if (lines.some(function (l) { return l.kind === 'body' && !U.isEmpty(l.value); })) return { text: 'body' };
  var up = function (s) { try { return String(s).toLocaleUpperCase(U.loc); } catch (e) { return String(s).toUpperCase(); } };
  var label = function (l) { return U.has(l.label) ? U.T[l.label] : String(l.label_fallback || l.label || ''); };
  var value = function (l) { return String(U.val(l)) + (l.is_default ? ' ' + U.t('core.fmt.default_suffix') : ''); };

  var isField = function (l) { return OBJECT_NO_FIELD.indexOf(l.kind) < 0; };
  var object = lines.filter(function (l) { return l.object === true; })[0] ||
               lines.filter(function (l) { return isField(l) && OBJECT_NAME_LABELS.indexOf(l.label) >= 0 && !U.isEmpty(l.value); })[0];
  var big = lines.filter(function (l) { return l.headline === true && l !== object; })[0];

  var notes = []; var flat = []; var band = '';
  lines.forEach(function (l) {
    if (l === object || l === big || l.kind === 'body') return;
    if (l.kind === 'note') {
      var text = U.fill(U.t(l.value), l.params); var plain = text.replace(/^\s*⚠️?\s*/u, '');
      var warn = plain !== text;
      notes.push({ text: plain, tone: l.tone || (warn ? (S.card_kind === 'delete' || S.card_kind === 'end' ? 'alert' : 'warn') : 'info') });
    } else if (l.kind === 'heading') {
      band = up(label(l) + (U.isEmpty(l.value) ? '' : ': ' + String(l.value)));
    } else if (l.kind === 'raw') {
      if (!U.isEmpty(l.value)) flat.push({ band: band, field: { label: '', value: typeof l.value === 'object' ? String(U.val(l.value)) : String(l.value) } });
    } else {
      var f = { label: label(l), value: value(l) };
      if (l.before !== null && l.before !== undefined) f.before = String(U.val(l.before));
      flat.push({ band: band, field: f });
    }
  });
  if (!flat.length && !object) return { text: 'empty' };

  var action = S.title ? U.fill(U.t(S.title), S.title_params) : '';
  var base = { requester: o.requester || '', action: object ? action : '', symbol: S.symbol ? String(S.symbol) : '', name: object ? value(object) : action,
               headline: big ? value(big) : '', headline_note: big ? label(big) : '' };
  var stamp = o.stamp ? U.fill(U.t('core.list.stamp'), { date: o.stamp }) : '';
  var texts = [base.requester, base.action, base.name, base.headline, base.headline_note]
    .concat(notes.map(function (n) { return n.text; }));
  flat.forEach(function (x) { texts.push(x.band, x.field.label, x.field.value, x.field.before || ''); });
  if (texts.some(function (t) { return t.length > OBJECT_FIELD_CHARS; })) return { text: 'long_value' };

  // Gleiche Baender hintereinander sind ein Abschnitt; ein geteilter Abschnitt traegt sein Band auf jedem Bild.
  var sections = function (part) {
    var out = [];
    part.forEach(function (x) {
      if (!out.length || out[out.length - 1].label !== x.band) out.push({ label: x.band, fields: [] });
      out[out.length - 1].fields.push(x.field);
    });
    return out;
  };
  var image = function (part, i, n, compact) {
    var d = Object.assign({}, base, { sections: sections(part), notes: i === n ? notes : [], stamp: stamp,
                                      more: n > 1 ? U.fill(U.t('core.list.picture_of'), { i: i, n: n }) : '' });
    if (compact) d.compact = true;
    return { template: 'object', data: d };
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
