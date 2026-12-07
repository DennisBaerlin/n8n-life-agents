// GENERIERT von scripts/dev/build_kern.ps1 aus dem Knoten Compose messages des Ablaufs agent.tool_human_approval.
// Nie von Hand ändern: Quelle ist Get-HitlComposeJs (scripts/build/lib/hitl.ps1).
// $ ist der Knoten-Zugriff von n8n; der Kern reicht einen Ersatz herein (src/hitl.mjs).
export function composeMessages($) {
function uiRender(B, LANGS) {
  B = B || {};
  LANGS = LANGS || {};
  const T = B.t || {};
  const loc = B.locale || 'en-GB';
  // fn_ui_texts liefert fuer einen fehlenden Key den Key selbst -> das zaehlt hier als "nicht vorhanden".
  const has = (k) => Object.prototype.hasOwnProperty.call(T, k) && T[k] !== k;
  const t = (k) => (has(k) ? T[k] : String(k));
  const empty = has('core.fmt.empty') ? T['core.fmt.empty'] : '—';
  const isEmpty = (v) => v === null || v === undefined || v === '';
  // Platzhalter in EINEM Durchlauf: einfache Werte unveraendert (auch '' fuer optionale Zusaetze wie die Einheit),
  // nur typisierte Werte ({kind: money|date|enum|...}) laufen durch val(); null/undefined -> ''. Ein FEHLENDER
  // Parameter zaehlt wie undefined: n8n verwirft undefined-Felder beim Speichern des Summary-Objekts, sonst stuende
  // Rohtext wie "{isin}" auf der Karte (Owner 2026-10-22). Vertippte Parameter-Namen faengt der Build
  // (Assert-HitlTplParams in New-HitlLine/New-HitlNote/New-HitlSummary).
  function fill(txt, params) {
    return String(txt).replace(/\{(\w+)\}/g, (m, n) => {
      if (!params || !Object.prototype.hasOwnProperty.call(params, n)) return '';
      const p = params[n];
      if (p === null || p === undefined) return '';
      return (typeof p === 'object') ? val(p) : String(p);
    });
  }
  // sign = true (core.fn_ui_money p_sign): '+' vor positive Betraege (Gewinn seit Kauf); negative tragen ihr Minus ohnehin.
  // digits = 0 (core.fn_ui_money p_whole): ganze Einheiten fuer Schaetzwerte; der Wert selbst bleibt genau (gerundet nur hier).
  function money(v, c, sign, digits) {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!isFinite(n)) return String(v);
    const plus = (sign === true && n > 0) ? '+' : '';
    // Ohne gueltigen Waehrungscode KEIN stilles EUR (ein USD-Betrag sahe sonst wie Euro aus): Zahl + Rohcode.
    const whole = (digits === 0);
    if (!(typeof c === 'string' && /^[A-Za-z]{3}$/.test(c))) return plus + num(v, whole ? 0 : 2) + (isEmpty(c) ? '' : ' ' + String(c));
    const cur = c.toUpperCase();
    try { return plus + (whole ? Number(n).toLocaleString(loc,{style:'currency',currency:(/^[A-Za-z]{3}$/.test(cur)?cur:'EUR'),currencyDisplay:'narrowSymbol',minimumFractionDigits:0,maximumFractionDigits:0}) : Number(n).toLocaleString(loc,{style:'currency',currency:(/^[A-Za-z]{3}$/.test(cur)?cur:'EUR'),currencyDisplay:'narrowSymbol'})); } catch (e) { return plus + String(v) + ' ' + cur; }
  }
  // B.date_short = {from, to} (nur die Mini-App, core.fn_app_screen): ein ISO-Datum im Fenster [from, to) ohne Jahr
  // (String-Vergleich, die App rechnet kein Datum); Chat/HITL/Cron setzen es nie -> dort immer mit Jahr.
  const DS = (B.date_short && typeof B.date_short.from === 'string' && typeof B.date_short.to === 'string') ? B.date_short : null;
  function date(v) {
    if (isEmpty(v)) return empty;
    const m = DS ? /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(v)) : null;
    if (m && String(v) >= DS.from && String(v) < DS.to) {
      try { return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).toLocaleDateString(loc, { timeZone: 'UTC', month: '2-digit', day: '2-digit' }); }
      catch (e) { /* weiter mit Jahr */ }
    }
    try { return ((m) => m ? new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])).toLocaleDateString(loc, {timeZone:'UTC', year:'numeric', month:'2-digit', day:'2-digit'}) : String(v))(/^(\d{4})-(\d{2})-(\d{2})/.exec(String(v))); } catch (e) { return String(v); }
  }
  // {kind:'month', value:'YYYY-MM'} (core.fn_ui_month): 2-stelliger Monat + Jahr im Locale (de „04.2027“), immer mit Jahr.
  // Aus dem vollen Datum des Locales ohne den Tag gebaut: Intl liefert fuer {month, year} allein in de „04/2027“
  // (Abnahme 2026-10-31); so folgt der Trenner dem gewohnten Datum (de „04.2027“, en-GB „04/2027“, ko „2027. 04.“).
  // style 'long' (core.fn_ui_month(d, true)): Monatsname, das Jahr nur ausserhalb des Kurz-Fensters wie bei date()
  // („Gehen ab im November“ / „… im November 2027“).
  function month(v, style) {
    if (isEmpty(v)) return empty;
    const m = /^(\d{4})-(\d{2})$/.exec(String(v));
    if (!m) return String(v);
    if (style === 'long') {
      const short = DS && String(v) >= DS.from.slice(0, 7) && String(v) < DS.to.slice(0, 7);
      try { return new Date(Date.UTC(+m[1], +m[2] - 1, 1)).toLocaleDateString(loc, short ? { timeZone: 'UTC', month: 'long' } : { timeZone: 'UTC', month: 'long', year: 'numeric' }); }
      catch (e) { return String(v); }
    }
    try {
      const parts = new Intl.DateTimeFormat(loc, { timeZone: 'UTC', day: '2-digit', month: '2-digit', year: 'numeric' })
        .formatToParts(new Date(Date.UTC(+m[1], +m[2] - 1, 1)));
      const d = parts.findIndex((p) => p.type === 'day');
      if (d < 0) return String(v);
      if (d === 0) parts.splice(0, 2); else parts.splice(d - 1, 2);
      return parts.map((p) => p.value).join('');
    } catch (e) { return String(v); }
  }
  // Nachkommastellen, die der Wert selbst traegt (ohne Null-Schwanz der DB, z. B. numeric(18,8) "10.00000000" -> 0).
  function decimals(v) {
    const s = String(v).trim();
    const e = s.match(/^-?\d+(?:\.(\d+))?e-(\d+)$/i);
    if (e) return Math.min(20, (e[1] || '').length + Number(e[2]));
    const m = s.match(/\.(\d+)$/);
    return m ? Math.min(20, m[1].replace(/0+$/, '').length) : 0;
  }
  // digits < 0 = so viele Stellen wie der Wert hat (Stueckzahlen: Krypto bis 8 Stellen, nie gerundet).
  function num(v, digits, sign) {
    if (isEmpty(v)) return empty;
    const n = Number(v);
    if (!isFinite(n)) return String(v);
    const d = (Number(digits) < 0) ? decimals(v) : Math.max(0, Math.min(6, Number(digits) || 0));
    try { return n.toLocaleString(loc, { minimumFractionDigits: d, maximumFractionDigits: d, signDisplay: sign ? 'exceptZero' : 'auto' }); }
    catch (e) { return String(v); }
  }
  function val(x) {
    if (isEmpty(x)) return empty;
    if (typeof x !== 'object') return String(x);
    if (Array.isArray(x)) return x.length ? x.map(val).join(', ') : empty;
    const v = x.value;
    switch (x.kind) {
      case 'money': return money(v, x.currency, x.sign, x.digits);
      case 'date': return date(v);
      case 'month': return month(v, x.style);
      case 'number': return num(v, x.digits, x.sign);
      case 'enum': {
        if (isEmpty(v)) return empty;
        const k = String(x.enum) + '.' + String(v).toLowerCase().replace(/[^a-z0-9_]+/g, '_');
        return has(k) ? T[k] : String(v);
      }
      case 'bool': return (v === true || v === 'true') ? t('core.fmt.yes') : ((v === false || v === 'false') ? t('core.fmt.no') : empty);
      case 'language': return isEmpty(v) ? empty : (LANGS[v] || String(v));
      case 'key': return isEmpty(v) ? empty : (has(v) ? T[v] : (x.fallback || String(v)));
      case 'tpl': return isEmpty(v) ? empty : fill(t(v), x.params);
      case 'removed': return t('core.fmt.removed');
      case 'list': return (Array.isArray(v) && v.length) ? v.map(val).join(', ') : empty;
      case 'account': return isEmpty(x.name) ? empty : (isEmpty(x.symbol) ? String(x.name) : String(x.symbol) + ' ' + String(x.name));
      default: return isEmpty(v) ? empty : (Array.isArray(v) ? v.join(', ') : String(v));
    }
  }
  function msg(parts) {
    return (Array.isArray(parts) ? parts : [parts]).filter((p) => !isEmpty(p)).map(val).join(' ');
  }
  function lines(ls) {
    return (Array.isArray(ls) ? ls : []).map((l) => (l === null || l === undefined) ? ''
      : (Array.isArray(l) ? msg(l) : val(l))).join('\n');
  }
  return { T, loc, has, t, empty, isEmpty, fill, money, date, num, val, msg, lines };
}// Zuordnung Bestaetigungs-Karte (Summary aus New-HitlSummary, scripts/build/lib/hitl.ps1) -> Daten der Vorlage object (object.mjs).
// Reines Skript ohne Import wie list_picture.js: laeuft im Gate hinter uiRender (Get-UiRenderLibJs); pickPictures kommt von dort.
//   objectPicture(S, U, opts) -> { text: reason } | { candidates: [ [ {template, data}, ... ], ... ] }
//     S = Summary, U = uiRender des Empfaengers, opts = { maxImages, stamp (fertiges Datum), requester (fertiger Text, nur Antrag),
//     emoji (gezeichnete Auswahl emoji.txt; ohne Angabe ungeprueft) }.
//   Kopf: kleine Zeile = Aktion (Titel), gross = Wert der Zeile mit object:true, sonst der ersten Namens-Zeile; ohne Namen die Aktion.
//   Unter einer Ueberschrift zaehlt kein Name: Sammel-Karten haben je Block einen, keiner davon steht fuer die ganze Karte.
//   headline:true macht eine Zeile zur grossen Zahl, before (typisierter Wert) zur grauen Zeile darunter. Jede andere Zeile wird Feld.
//   Stufen fuer zu hohe Karten: ein Bild, kompakt, 2 bis maxImages Bilder; passt keine, sendet das Gate die Text-Fassung.
//   Nie kuerzen: was der Maler nicht annimmt (Fliesstext, Wert ueber 200 Zeichen = LIMITS.fieldChars in server.mjs) oder als
//   leere Stelle malt (Emoji ausserhalb der Auswahl), wird Text.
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
// Compose messages (Get-HitlComposeJs): Summary + Gate-Texte je Empfaenger in dessen Sprache.
const R = $('Render texts').first().json.r || {};
const S = $('Start').first().json.summary;
const LANGS = R.languages || {};
// Telegram-Limit 4096 Zeichen je Nachricht: ist eine Karte laenger, wird sie in Teile <= PART_MAX gepackt (inkl.
// "Teil n/N"-Zeile, Reserve PART_TAG). Kopf (Stufe-2-/Info-Praefix + Titel) steht in Teil 1, der Schwanz (Hinweise +
// Knopf-Hinweis) komplett im LETZTEN Teil (der mit den Knoepfen); getrennt wird an Block-Grenzen (heading = neuer
// Block), notfalls an Zeilen; eine Einzelzeile ueber dem Limit wird hart gekuerzt. Nur die Zeilenart body verliert nie
// etwas: sie wird an Zeilen geteilt, zu lange Zeilen an Wortgrenzen, ein Text ohne Leerzeichen hart. Ergebnis parts = alle
// Teile in Reihenfolge; core.sub_hitl_send sendet sie, Knoepfe nur am letzten.
const PART_MAX = 4000;
const PART_TAG = 40;
function pieces(line, max) {
  const out = [];
  let rest = line;
  while (rest.length > max) {
    let at = rest.lastIndexOf(' ', max);
    if (at > 0) { out.push(rest.slice(0, at)); rest = rest.slice(at + 1); continue; }
    at = max;
    const c = rest.charCodeAt(at - 1);
    if (c >= 0xD800 && c <= 0xDBFF) at -= 1;   // ein Emoji (Surrogat-Paar) nicht zerreissen
    out.push(rest.slice(0, at));
    rest = rest.slice(at);
  }
  out.push(rest);
  return out;
}
function make(B) {
  if (!B) return null;
  const U = uiRender(B, LANGS);
  const { T, has, t, isEmpty, fill, val } = U;
  function summary() {
    if (typeof S === 'string') return { head: '', blocks: [S.split('\n')], notes: [] };
    if (!S || typeof S !== 'object') return { head: '', blocks: [], notes: [] };
    const blocks = [];
    const notes = [];
    const push = (line) => {
      if (!blocks.length || blocks[blocks.length - 1].body) blocks.push([]);
      blocks[blocks.length - 1].push(line);
    };
    for (const l of (Array.isArray(S.lines) ? S.lines : []).filter(Boolean)) {
      if (l.kind === 'note') { notes.push(fill(t(l.value), l.params)); continue; }
      // body: fertiger Fliesstext (New-HitlBody), eigener Block, nie durch fill(), nie gekuerzt
      if (l.kind === 'body') {
        if (!isEmpty(l.value)) { const b = String(l.value).split(/\r?\n/); b.body = true; blocks.push(b); }
        continue;
      }
      // raw: fertige Zeile ohne Label (z. B. die Bestaetigungszeile einer Paket-validate_fn) — ein String oder ein
      // typisierter Wert (tpl der validate_fn), dann in der Sprache des Empfaengers gerendert
      if (l.kind === 'raw') {
        if (!isEmpty(l.value)) push('• ' + (typeof l.value === 'object' ? val(l.value) : String(l.value)));
        continue;
      }
      // label_fallback: lesbarer Ersatz fuer offene Felder ohne Katalog-Key (z. B. neue Roh-Fakten-Keys)
      const lab = has(l.label) ? T[l.label] : (l.label_fallback || String(l.label));
      if (l.kind === 'heading') {
        blocks.push([lab + (isEmpty(l.value) ? ':' : ': ' + String(l.value))]);
        continue;
      }
      push('• ' + lab + ': ' + val(l) + (l.is_default ? ' ' + t('core.fmt.default_suffix') : ''));
    }
    // Titel wie im Bild-Kopf, ohne Zusatz.
    const action = S.title ? fill(t(S.title), S.title_params) : '';
    return { head: action, blocks, notes };
  }
  const SM = summary();
  // Aufbau: Kopf, Leerzeile, Zeilen (vor jeder Ueberschrift eine Leerzeile), Leerzeile, Hinweise.
  function joinBlocks(bs) { return bs.map((b) => b.join('\n')).join('\n\n'); }
  function parts(prefix) {
    const head = [prefix, SM.head].filter((x) => !isEmpty(x)).join('\n\n');
    const tail = SM.notes.join('\n\n');
    const whole = [head, joinBlocks(SM.blocks), tail].filter((x) => !isEmpty(x)).join('\n\n');
    if (whole.length <= PART_MAX) return Array.of(whole);
    const max = PART_MAX - PART_TAG;
    const cut = (s) => (s.length > max ? s.slice(0, max - 1) + '…' : s);
    const out = [];
    let cur = cut(head);
    const add = (piece, sep) => {
      if (isEmpty(piece)) return;
      const cand = isEmpty(cur) ? piece : cur + sep + piece;
      if (cand.length <= max) { cur = cand; return; }
      if (!isEmpty(cur)) out.push(cur);
      cur = piece;
    };
    for (const b of SM.blocks) {
      const txt = b.join('\n');
      if (txt.length <= max) { add(txt, '\n\n'); continue; }
      if (b.body) {
        let sep = '\n\n';
        for (const line of b) {
          if (isEmpty(line)) { sep = '\n\n'; continue; }
          for (const piece of pieces(line, max)) { add(piece, sep); sep = '\n'; }
        }
        continue;
      }
      add(cut(b[0]), '\n\n');
      for (const line of b.slice(1)) add(cut(line), '\n');
    }
    const tl = cut(tail);
    if (!isEmpty(tl)) {
      if (!isEmpty(cur) && (cur + '\n\n' + tl).length > max) { out.push(cur); cur = tl; }
      else cur = isEmpty(cur) ? tl : cur + '\n\n' + tl;
    }
    if (!isEmpty(cur)) out.push(cur);
    return out.map((p, i) => fill(t('core.hitl.part'), { n: i + 1, total: out.length }) + '\n' + p);
  }
  return { lang: B.lang, parts, t, fill, U };
}
const O = make(R.owner) || make({ lang: 'en', locale: 'en-GB', t: {} });
const M = make(R.member) || O;
const mname = (R.member && R.member.name) || '';
// Die Art bestimmt Knoepfe und Ausgang. Ein Summary ohne gueltige Art stoppt das Gate (kein Write), nie ein geratener Standard; der
// String-Summary der Test-Eingaenge gilt als create.
const KIND = typeof S === 'string' ? 'create' : String((S || {}).card_kind);
if (!['create', 'change', 'book', 'delete', 'end'].includes(KIND)) throw new Error('summary without valid card_kind: ' + KIND);
const GONE = KIND === 'delete' || KIND === 'end';
const OWN = (S && typeof S === 'object' && S.approve_key) || '';
const KEEP = (S && typeof S === 'object' && S.keep_key) || '';
// stage: own = wer gefragt hat, ask = ebenso, aber danach entscheidet der Owner (nach dem Tipp ist noch nichts gespeichert), co = Zweitfreigabe
// durch den Owner (kein Anpassen, der Owner kennt nur fremde Werte), info = ohne Entscheidung
function card(X, stage) {
  const yes = X.t(OWN || 'core.hitl.btn_' + KIND);
  const no = X.t(stage === 'co' ? 'core.hitl.btn_reject' : KEEP || (GONE ? 'core.hitl.btn_keep' : 'core.hitl.cancel'));
  // Satz unter dem Bild zum eigenen Knopf: <pkg>.hitl.btn_x -> <pkg>.hitl.caption_x, sonst der Satz der Art.
  const capKey = OWN.replace('.btn_', '.caption_');
  const ownLine = capKey !== OWN && X.U.has(capKey) && X.t(capKey) !== capKey ? capKey : '';
  const b = (choice, text) => ({ choice, text });
  const t = b('t', X.t('core.list.show_text'));
  const adjust = (stage === 'own' || stage === 'ask') && !GONE;
  const buttons = stage === 'info' ? [[t]] : adjust ? [[b('a', yes), b('e', X.t('core.hitl.btn_adjust'))], [b('d', no), t]] : [[b('a', yes), b('d', no)], [t]];
  const requester = stage === 'co' ? X.fill(X.t('core.hitl.member_requests'), { name: mname }) : '';
  const prefix = stage === 'info' ? X.fill(X.t('core.hitl.member_confirmed'), { name: mname }) : requester;
  const line = X.fill(X.t(stage === 'ask' ? 'core.hitl.caption_member' : ownLine || 'core.hitl.caption_' + KIND), { verb: yes.replace(/^[^\p{L}\p{N}]+/u, '') });
  // Worum es geht, steht auch in der Zeile (kein Fakt nur im Bild); der Titel ist teils eine Frage, darum der Punkt nur bei Bedarf.
  const title = S && typeof S === 'object' ? (S.title ? X.U.fill(X.U.t(S.title), S.title_params) : '') : String(S || '').slice(0, 80);
  const action = /[.?!]$/.test(title) ? title : title + '.';
  const caption = stage === 'info' ? X.fill(X.t('core.hitl.caption_info'), { name: mname, action }) : stage === 'co' ? X.fill(X.t('core.hitl.caption_request'), { name: mname, action, line }) : line;
  const done = (key) => X.fill(X.t(key), { name: mname });
  // maxImages 4 = technische Obergrenze der Kandidaten; core.sub_hitl_send laesst nur so viele zu, wie cards.max_images erlaubt.
  const pic = objectPicture(S, X.U, { maxImages: 4, stamp: R.today ? X.U.date(R.today) : '', requester, emoji: ["⚖️","❤️","🌟","🌱","🌴","🍀","🎁","🎓","🎯","🏛️","🏠","🏡","🏢","🏦","🐷","🐾","👛","👶","💎","💰","💳","💶","💸","💼","📈","📊","📜","🔒","🔧","🔹","🚗","🛋️","🛒","🛟","🛡️","🤝","🤲","🧾","🩹","🩺"] });
  return { lang: X.lang, parts: X.parts(prefix), buttons, choices: ['a', 'e', 'd', 't'].filter((c) => buttons.flat().some((x) => x.choice === c)),
    caption, picture: pic.candidates || null,
    outcome: { a: stage === 'ask' ? X.t('core.hitl.out_member_sent') : done(OWN ? OWN + '_done' : 'core.hitl.btn_' + KIND + '_done'), e: adjust ? X.t('core.hitl.out_adjust_' + KIND) : '',
               d: stage === 'co' ? done('core.hitl.btn_reject_done') : X.t(KEEP ? KEEP + '_done' : 'core.hitl.out_decline_' + KIND) } };
}
return { json: { owner: card(O, 'own'), co: card(O, 'co'), info: card(O, 'info'), member: card(M, 'own'), member_co: card(M, 'ask') } };
}
