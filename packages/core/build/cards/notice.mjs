// Vorlage notice: eine Karte nach docs/reference/ui.md *Karten-Regeln*: oben getoent Titel, Konto und Summe, darunter weiss eine
// Angabe je Zeile, unten der Stand. Daten fertig formatiert, auch jede Beschriftung:
// {title, accounts?[{symbol, name, detail?}], total?{value, note?}, body[], more?, stamp}; detail = Bank. Ein Eintrag in body ist genau eines:
//   row{symbol, name, detail?, value?, note?, flag?{text, tone}} | fact{name, value, flag?} | single{label, value} | section{label, note?} |
//   change{before, after}, je {label, value} oder {label, account{symbol, name, detail?}}.
// Fehlt ein Pflicht-Text oder ist ein Eintrag unbekannt, wirft sie (bad_data im Maler, der Aufrufer schickt den Text): Ein Bild mit Luecke
// laese sich wie eine vollstaendige Auskunft.
import { h, txt, frame, row, band, foot, pill } from './parts.mjs';

const line = (T) => '1px solid ' + T.hairline;
// Ein Wort, das breiter ist als sein Feld, liefe sonst ueber die Nachbar-Haelfte
const WRAP = { wordBreak: 'break-word' };

function need(s) {
  if (typeof s !== 'string' || s === '') throw new Error('text missing');
  return s;
}

function account(T, a, top) {
  return h('div', { alignItems: 'center', marginTop: top },
    h('div', { width: 36, height: 36, borderRadius: 12, backgroundColor: T.bg, border: line(T), alignItems: 'center', justifyContent: 'center', flexShrink: 0, fontSize: 20 },
      a.symbol ? txt(a.symbol, {}) : null),
    h('div', { flexDirection: 'column', marginLeft: 12, flexGrow: 1, flexShrink: 1, minWidth: 0 },
      txt(need(a.name), { fontSize: 15.5, fontWeight: 600, ...WRAP }),
      a.detail ? txt(a.detail, { fontSize: 12.5, color: T.gray, ...WRAP }) : null));
}

function half(T, v, on) {
  return h('div', { flexDirection: 'column', flexGrow: 1, flexBasis: 0, minWidth: 0, padding: '12px 12px 13px 20px', backgroundColor: on ? T['accent-pale'] : T.bg },
    txt(need(v.label), { fontSize: 12.5, color: on ? T.ink : T.gray }),
    v.account ? account(T, v.account, 6) : txt(need(v.value), { fontSize: 24, fontWeight: 600, letterSpacing: -0.4, ...WRAP }));
}

const BLOCKS = {
  row: (T, b) => { need(b.name); return row(T, b, true); },
  fact: (T, b) => h('div', { alignItems: 'center', justifyContent: 'space-between', padding: '10px 20px' },
    txt(need(b.name), { fontSize: 15.5, fontWeight: 600, flexShrink: 1, minWidth: 0, ...WRAP }),
    // der Wert behaelt seinen Platz, der Name daneben bricht um; erst ab 70 % der Breite bricht auch ein langer Wert
    h('div', { flexDirection: 'column', alignItems: 'flex-end', flexShrink: 0, maxWidth: '70%', marginLeft: 12 },
      txt(need(b.value), { fontSize: 15.5, fontWeight: 600, flexShrink: 0, maxWidth: '100%', textAlign: 'right' }),
      b.flag ? pill(T, b.flag) : null)),
  single: (T, b) => h('div', {}, half(T, b, true)),
  change: (T, b) => h('div', {}, half(T, b.before, false), half(T, b.after, true)),
  // das Band bringt eigene Linien mit: -1 legt sie auf die der Nachbarn
  section: (T, b) => h('div', { marginTop: -1, marginBottom: -1, flexDirection: 'column' }, band(T, { label: need(b.label), sum: b.note }, false)),
};

function block(T, entry) {
  const keys = Object.keys(entry);
  if (keys.length !== 1 || !Object.hasOwn(BLOCKS, keys[0])) throw new Error('unknown entry: ' + keys.join(','));
  return BLOCKS[keys[0]](T, entry[keys[0]]);
}

export const template = {
  key: 'notice',
  render(T, d, env) {
    if (!d.body.length) throw new Error('empty body');
    return frame(T, env.lang,
      h('div', { flexDirection: 'column', padding: '15px 20px 14px 20px', backgroundColor: T['bg-soft'] },
        txt(need(d.title), { fontSize: 20, fontWeight: 600, letterSpacing: -0.2 }),
        (d.accounts || []).map((a) => account(T, a, 11)),
        d.total ? h('div', { alignItems: 'baseline', marginTop: 9 },
          txt(need(d.total.value), { fontSize: 26, fontWeight: 600, letterSpacing: -0.5, flexShrink: 0, whiteSpace: 'nowrap' }),
          d.total.note ? txt(d.total.note, { fontSize: 12.5, color: T.gray, marginLeft: 8 }) : null) : null),
      d.body.map((b) => h('div', { flexDirection: 'column', borderTop: line(T) }, block(T, b))),
      h('div', { flexDirection: 'column', borderTop: line(T) }, foot(T, d)));
  },
};
