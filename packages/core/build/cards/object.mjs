// Vorlage object: eine Bestaetigungs-Karte des HITL-Gates (Anlegen, Aendern, Buchen, Loeschen, Beenden) als Bild. Daten fertig formatiert:
// {requester?, action?, symbol?, name, headline?, headline_note?, sections[{label?, fields[{label, value, before?}]}],
//  notes[{text, tone: info|warn|alert}], compact?, part?, more?, stamp}. part = Marke „Bild i von n“ (parts.mjs partTag). before = bisheriger Wert beim Aendern, graue Zeile unter dem neuen.
// Anders als in den Listen (parts.mjs row) wird hier nie gekuerzt: jeder Wert wird mitbestaetigt. Passt die Karte nicht (too_tall),
// malt der Aufrufer kompakt, teilt sie auf mehrere Bilder oder nimmt die Text-Fassung. Zuordnung: object_picture.js.
import { h, txt, frame, band, foot, topLine } from './parts.mjs';

function head(T, d) {
  return h('div', { flexDirection: 'column', padding: '16px 20px 14px 20px', backgroundColor: T['bg-soft'], borderBottom: '1px solid ' + T.hairline },
    // Marke part in der ersten Zeile: Antragsteller, sonst Aktion (ohne beide eine eigene Zeile)
    d.requester ? topLine(T, d.requester, { fontSize: 13, color: T.ink, fontWeight: 600, marginBottom: 4 }, d.part) : null,
    d.requester ? (d.action ? txt(d.action, { fontSize: 13, color: T.gray, fontWeight: 600 }) : null)
                : topLine(T, d.action, { fontSize: 13, color: T.gray, fontWeight: 600 }, d.part),
    h('div', { alignItems: 'center', marginTop: 8 },
      d.symbol ? h('div', { width: 42, height: 42, borderRadius: 12, backgroundColor: T.bg, border: '1px solid ' + T.hairline, alignItems: 'center', justifyContent: 'center', flexShrink: 0, fontSize: 22 }, txt(d.symbol, {})) : null,
      txt(d.name, { fontSize: 20, fontWeight: 600, letterSpacing: -0.2, marginLeft: d.symbol ? 12 : 0, flexShrink: 1, minWidth: 0 })),
    d.headline ? h('div', { alignItems: 'baseline', marginTop: 10 },
      txt(d.headline, { fontSize: 28, fontWeight: 600, letterSpacing: -0.5, flexShrink: 0, whiteSpace: 'nowrap' }),
      d.headline_note ? txt(d.headline_note, { fontSize: 13, color: T.gray, marginLeft: 8 }) : null) : null);
}

function field(T, f, last, compact) {
  const style = { padding: (compact ? 6 : 9) + 'px 20px', alignItems: 'flex-start' };
  if (!last) style.borderBottom = '1px solid ' + T.hairline;
  return h('div', style,
    txt(f.label, { width: 128, flexShrink: 0, fontSize: compact ? 12.5 : 13.5, color: T.gray, paddingTop: 1 }),
    h('div', { flexDirection: 'column', flexGrow: 1, flexShrink: 1, minWidth: 0 },
      txt(f.value, { fontSize: compact ? 14 : 15, fontWeight: 600 }),
      f.before ? txt(f.before, { fontSize: 12.5, color: T.gray, marginTop: 1 }) : null));
}

function note(T, n) {
  const tone = n.tone === 'alert' || n.tone === 'warn' ? n.tone : null;
  return h('div', { alignItems: 'flex-start', padding: '10px 20px', backgroundColor: tone ? T[tone + '-wash'] : T['bg-soft'], borderTop: '1px solid ' + T.hairline },
    h('div', { width: 7, height: 7, borderRadius: 4, marginTop: 6, marginRight: 8, flexShrink: 0, backgroundColor: tone ? T[tone] : T.accent }),
    txt(n.text, { fontSize: 13.5, color: T.ink, flexShrink: 1 }));
}

export const template = {
  key: 'object',
  render(T, d, env) {
    const body = [];
    d.sections.forEach((s, si) => {
      if (s.label) body.push(band(T, s, si === 0));
      s.fields.forEach((f, i) => body.push(field(T, f, i === s.fields.length - 1, d.compact)));
    });
    return frame(T, env.lang, head(T, d), body, (d.notes || []).map((n) => note(T, n)), foot(T, d));
  },
};
