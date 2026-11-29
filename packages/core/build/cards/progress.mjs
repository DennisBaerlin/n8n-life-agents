// Vorlage progress: Fortschritt in Feldern (Kredit laeuft aus). Daten fertig formatiert: {symbol, title, detail, cells (<= 12; mehr kappt die Vorlage),
// filled, cell_labels?[] (Monat je Feld; fehlen sie, ohne Beschriftung), bar_note, extra?, result{label, value, note}, more?,
// stamp}. Der laufende Monat (letztes gefuelltes Feld) steht fett in Textfarbe; offene Felder gestrichelt.
import { h, txt, frame, foot } from './parts.mjs';

export const template = {
  key: 'progress',
  render(T, d, env) {
    const cells = [];
    const labels = [];
    const n = Math.min(12, Math.max(0, Number(d.cells) || 0));
    for (let i = 0; i < n; i++) {
      const last = i === n - 1;
      const done = i < d.filled;
      cells.push(h('div', { flexGrow: 1, flexBasis: 0, height: 14, borderRadius: 5, marginRight: last ? 0 : 5, backgroundColor: done ? T.accent : T['bg-soft'], border: done ? '1.5px solid ' + T.accent : '1.5px dashed ' + T['accent-mid'] }));
      if (d.cell_labels) {
        const now = i === d.filled - 1;
        labels.push(txt(d.cell_labels[i] || '', { flexGrow: 1, flexBasis: 0, justifyContent: 'center', marginRight: last ? 0 : 5, fontSize: 12, color: now ? T.ink : T.gray, fontWeight: now ? 600 : 400 }));
      }
    }
    return frame(T, env.lang,
      h('div', { alignItems: 'center', padding: '18px 20px 12px 20px' },
        h('div', { width: 44, height: 44, borderRadius: 12, backgroundColor: T['bg-soft'], alignItems: 'center', justifyContent: 'center', flexShrink: 0, fontSize: 24 }, txt(d.symbol, {})),
        h('div', { flexDirection: 'column', marginLeft: 12, flexShrink: 1, minWidth: 0 }, txt(d.title, { fontSize: 17, fontWeight: 600 }), txt(d.detail, { fontSize: 13, color: T.gray }))),
      h('div', { padding: '0 20px' }, cells),
      d.cell_labels ? h('div', { padding: '4px 20px 0 20px' }, labels) : null,
      h('div', { justifyContent: 'flex-end', padding: '6px 20px 0 20px' }, txt(d.bar_note, { fontSize: 12.5, color: T.ink, fontWeight: 600 })),
      d.extra ? txt(d.extra, { fontSize: 13.5, padding: '8px 20px 0 20px' }) : null,
      h('div', { flexDirection: 'column', margin: '14px 20px 16px 20px', padding: '12px 14px', borderRadius: 16, backgroundColor: T['accent-pale'] },
        txt(d.result.label, { fontSize: 13, color: T.ink }),
        h('div', { alignItems: 'baseline' }, txt(d.result.value, { fontSize: 26, fontWeight: 600 }), txt(d.result.note, { fontSize: 13, marginLeft: 7 }))),
      foot(T, d));
  },
};
