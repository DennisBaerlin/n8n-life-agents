// Gemeinsame Bausteine der Bild-Karten: Rahmen, Kopf-Band, Marke, Balken, Zeile, Abschnitts-Band, Fuss. Element-Baeume in
// der Form, die satori liest.
// Regeln: docs/reference/ui.md *Bild-Karten*. Keine Woerter, keine Farb-Literale: Texte kommen fertig formatiert in den
// Daten, Farben als T (eine Gruppe aus tokens.mjs). Masse in Punkten; der Maler malt mit Faktor 2 (800 Pixel breit).
import { MARK } from './tokens.mjs';

export const W = 400;
export const MAX_H = 640;   // 1.280 Pixel: groesster Kasten, den Telegram ohne Verkleinern zeigt (Bild-Karten in docs/reference/ui.md)

const clean = (kids) => kids.flat().filter((c) => c !== null && c !== undefined && c !== false && c !== '');
export const h = (type, style, ...children) => ({ type, props: { style: Object.assign({ display: 'flex' }, style), children: clean(children) } });
export const txt = (s, style) => ({ type: 'div', props: { style: Object.assign({ display: 'flex' }, style), children: String(s) } });
const TWO = { overflow: 'hidden', textOverflow: 'ellipsis', display: 'block', lineClamp: 2 };

export function frame(T, lang, ...children) {
  return { type: 'div', props: { lang, style: { display: 'flex', flexDirection: 'column', width: W, backgroundColor: T.bg, color: T.ink, fontFamily: 'Pretendard', fontSize: 15, lineHeight: 1.35 }, children: clean(children) } };
}

// Marke „Bild i von n“ einer Karte auf mehreren Bildern (docs/reference/ui.md *Bild-Karten*): dunkle Pille (ink-Flaeche,
// Schrift bg) rechts in der ersten Kopf-Zeile, damit ein Folge-Bild nicht wie die alte Karte noch einmal wirkt.
export function partTag(T, text) {
  return h('div', { flexShrink: 0, alignItems: 'center', borderRadius: 999, padding: '3px 11px', marginLeft: 10, backgroundColor: T.ink },
    txt(text, { fontSize: 13.5, fontWeight: 600, color: T.bg, whiteSpace: 'nowrap' }));
}

// Erste Kopf-Zeile: ohne part nur der Text, sonst Text links (schrumpft) und Marke rechts
export function topLine(T, line, style, part) {
  if (!part) return line ? txt(line, style) : null;
  return h('div', { justifyContent: 'space-between', alignItems: 'center' },
    txt(line || '', Object.assign({}, style, { flexShrink: 1, minWidth: 0 })), partTag(T, part));
}

// Kopf-Band: kleine Zeile (Zaehl-Satz, mit Marke part), grosse Zahl mit Notiz daneben, optional eine Zeile darunter (Teil-Angabe).
export function head(T, d) {
  return h('div', { flexDirection: 'column', padding: '18px 20px 16px 20px', backgroundColor: T['bg-soft'], borderBottom: '1px solid ' + T.hairline },
    topLine(T, d.title, { fontSize: 13, color: T.gray, fontWeight: 600 }, d.part),
    d.headline ? h('div', { alignItems: 'baseline', marginTop: 4 },
      // die Zahl bricht nie um, eine lange Notiz daneben schon
      txt(d.headline, { fontSize: 30, fontWeight: 600, letterSpacing: -0.5, flexShrink: 0, whiteSpace: 'nowrap' }),
      d.headline_note ? txt(d.headline_note, { fontSize: 13, color: T.gray, marginLeft: 8 }) : null) : null,
    d.subline ? txt(d.subline, { fontSize: 13, color: T.gray, marginTop: 2 }) : null);
}

// Marke: Flaeche *-wash mit Punkt, Wort in ink (Zustand nie nur als Farbe). Ton ok nur fuer "erledigt" in einer Liste zum
// Abarbeiten (docs/reference/ui.md Regel 5); list_picture.js reicht ihn nicht durch.
export function pill(T, p) {
  const tone = p.tone === 'alert' || p.tone === 'ok' ? p.tone : 'warn';
  return h('div', { alignItems: 'center', backgroundColor: T[tone + '-wash'], borderRadius: 999, padding: '2px 9px 2px 7px', marginTop: 3 },
    h('div', { width: 7, height: 7, borderRadius: 4, backgroundColor: T[tone], marginRight: 5 }),
    txt(p.text, { fontSize: 11.5, fontWeight: 600, color: T.ink }));
}

// Balken nur mit Ziel; Spur hairline statt bg-soft, damit auch 0 % als Balken erkennbar bleibt
export function bar(T, p) {
  const pct = Math.max(0, Math.min(100, Number(p.pct) || 0));
  return h('div', { height: 6, marginTop: 7, borderRadius: 999, backgroundColor: T.hairline, overflow: 'hidden' },
    h('div', { width: pct + '%', height: 6, borderRadius: 999, backgroundColor: T.accent }));
}

// Eine Zeile: Symbol-Feld, Name, Unterzeile, rechts Betrag mit Zusatz und Marke. Mit Balken steht der Zusatz („von 18.000,00 €“)
// links unter dem Namen und rechts nur der Betrag (wie der Reiter Ziele der Uebersicht).
// Platz: der Betrag wird nie gekuerzt; die rechte Spalte schrumpft nie unter ihren Inhalt und nimmt hoechstens knapp die
// Haelfte. Name, Zusatz und Unterzeile brechen auf zwei Zeilen um, statt mitten im Wort abgeschnitten zu werden (echte Zusaetze
// sind lang: „monatlich an den Tagen 4, 11, 18, 25“); erst was eine dritte Zeile braeuchte, endet mit …
// Eine Form fuer alle Listen (Owner: die Zeilen der festen Ausgaben sind der Standard, keine gestauchte Form).
export function row(T, r, last) {
  const sub = r.progress ? [r.note, r.detail].filter(Boolean).join(' · ') : r.detail;
  const note = r.progress ? null : r.note;
  const value = r.value ? txt(r.value, { fontSize: 15.5, fontWeight: 600, flexShrink: 0, whiteSpace: 'nowrap' }) : null;
  const flag = r.flag ? h('div', { flexShrink: 0 }, pill(T, r.flag)) : null;
  const valueBlock = h('div', { flexDirection: 'column', alignItems: 'flex-end', flexShrink: 0, maxWidth: '45%' },
    value,
    note ? txt(note, Object.assign({ fontSize: 12, color: T.gray, textAlign: 'right', maxWidth: '100%' }, TWO)) : null,
    flag);
  const style = { flexDirection: 'column', padding: '10px 20px 10px ' + (r.kid ? 16 : 20) + 'px' };
  if (!last) style.borderBottom = '1px solid ' + T.hairline;
  if (r.kid) style.borderLeft = '4px solid ' + T.kid;
  return h('div', style,
    h('div', { alignItems: 'center' },
      h('div', { width: 38, height: 38, borderRadius: 12, backgroundColor: T['bg-soft'], alignItems: 'center', justifyContent: 'center', flexShrink: 0, fontSize: 20 },
        r.symbol ? txt(r.symbol, {}) : null),
      h('div', { flexDirection: 'column', flexGrow: 1, flexShrink: 1, minWidth: 0, marginLeft: 12, marginRight: 10 },
        txt(r.name, Object.assign({ fontSize: 15.5, fontWeight: 600 }, TWO)),
        sub ? txt(sub, Object.assign({ fontSize: 12.5, color: T.gray }, TWO)) : null),
      valueBlock),
    r.progress ? bar(T, r.progress) : null);
}

// Abschnitts-Name als Band in der Toenung des Kopfs (gleiche Regel wie die Uebersicht). Direkt unter dem Kopf bleibt ein
// 6 Punkte schmaler Streifen Flaeche frei, sonst liest sich das erste Band wie die letzte Zeile des Kopfs.
export function band(T, g, first) {
  const style = { justifyContent: 'space-between', alignItems: 'baseline', padding: '8px 20px 6px 20px', backgroundColor: T['bg-soft'], borderTop: '1px solid ' + T.hairline, borderBottom: '1px solid ' + T.hairline };
  if (first) style.marginTop = 6;
  return h('div', style,
    txt(g.label, { fontSize: 12, fontWeight: 600, color: T.gray, letterSpacing: 0.6 }),
    g.sum ? txt(g.sum, { fontSize: 12, color: T.gray }) : null);
}

// Fuss: Hinweis links („und 3 weitere“), rechts Projekt-Zeichen und Stand-Datum (altes Bild im Verlauf erkennbar)
export function foot(T, d) {
  const mark = { type: 'svg', props: { width: 13, height: 13, viewBox: '0 0 26 26',
    children: MARK.map((p) => ({ type: 'path', props: Object.assign({}, p, { fill: T[p.fill] || p.fill, stroke: T[p.stroke] || p.stroke }) })) } };
  return h('div', { justifyContent: 'space-between', alignItems: 'center', padding: '9px 20px 11px 20px', borderTop: '1px solid ' + T.hairline },
    txt(d.more || '', { fontSize: 12.5, color: T.gray }),
    h('div', { alignItems: 'center' }, mark, txt(d.stamp || '', { fontSize: 11.5, color: T.gray, marginLeft: 5 })));
}
