// Vorlage list: eine Liste (Konten, Vertraege, Dauerauftraege, Sparziele, Kredite) als Bild. Daten fertig formatiert:
// {title, headline?, headline_note?, subline?, compact?, groups[{label?, sum?, rows[{symbol, name, detail?, value?, note?,
// flag?{text, tone}, kid?, progress?{pct}}]}], more?, stamp}. Wer die Listen-Karte v1 so zuordnet: list_picture.js.
// Form: bis 7 Zeilen mit Unterzeile, 8 bis 10 kompakt; compact: true erzwingt die kompakte Form (zweiter Versuch, wenn
// es mit Unterzeile zu hoch wird). Zeilen mit Balken nie kompakt (kompakt stuende der Zusatz
// „von 18.000,00 €“ vor dem Betrag). Ob es passt, entscheidet die Hoehe (too_tall im Maler), nicht die Vorlage.
import { frame, head, row, band, foot } from './parts.mjs';

export const template = {
  key: 'list',
  render(T, d, env) {
    const groups = d.groups;
    const total = groups.reduce((n, g) => n + g.rows.length, 0);
    const hasBar = groups.some((g) => g.rows.some((r) => r.progress));
    const compact = !hasBar && (d.compact === true || total > 7);
    const body = [];
    groups.forEach((g, gi) => {
      if (g.label) body.push(band(T, g, gi === 0));
      g.rows.forEach((r, i) => body.push(row(T, r, i === g.rows.length - 1, compact)));
    });
    return frame(T, env.lang, head(T, d), body, foot(T, d));
  },
};
