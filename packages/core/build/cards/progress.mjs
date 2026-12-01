// Vorlage progress: Fortschritt in Feldern (Kredit bald abbezahlt). Aufbau wie die Listen-Bilder: Kopf-Band (head) mit der
// grossen Zahl, darunter die Feld-Reihe, darunter hoechstens ein paar Zeilen in der Listen-Zeilenform (row, z. B. Schlussrate).
// Daten fertig formatiert: {title, headline, headline_note?, cells (<= 12; mehr kappt die Vorlage; 0 = ohne Feld-Reihe), filled, cell_labels?[]
// (Monat je Feld aus der DB; fehlen sie, ohne Beschriftung), bar_note?, rows?[{symbol, name, detail?, value?, note?, flag?}], more?, stamp}.
// Der laufende Monat (letztes gefuelltes Feld) steht fett in Textfarbe; offene Felder gestrichelt.
import { h, txt, frame, head, row, pill, foot } from './parts.mjs';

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
    const rows = Array.isArray(d.rows) ? d.rows : [];
    return frame(T, env.lang,
      head(T, d),
      // ohne Felder und ohne Satz (Erinnerung mit nur einer Zeile, z. B. Preis gestiegen) entfaellt das Band ganz
      n || d.bar_note ? h('div', { flexDirection: 'column', padding: '14px 0 12px 0' },
        n ? h('div', { padding: '0 20px' }, cells) : null,
        n && d.cell_labels ? h('div', { padding: '4px 20px 0 20px' }, labels) : null,
        d.bar_note ? h('div', { justifyContent: 'flex-end', padding: (n ? '6px' : '0') + ' 20px 0 20px' }, txt(d.bar_note, { fontSize: 12.5, color: T.ink, fontWeight: 600 })) : null) : null,
      // Marke links unter der Zeile, eingerueckt wie der Name (nicht rechts wie in den Listen: freigegebene Kredit-Form)
      rows.map((r) => h('div', { flexDirection: 'column', borderTop: '1px solid ' + T.hairline },
        row(T, Object.assign({}, r, { flag: null }), true),
        r.flag ? h('div', { padding: '0 20px 10px 70px' }, pill(T, r.flag)) : null)),
      foot(T, d));
  },
};
