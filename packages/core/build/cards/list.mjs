// Vorlage list: eine Liste (Konten, Vertraege, Dauerauftraege, Sparziele, Kredite) als Bild. Daten fertig formatiert:
// {title, headline?, headline_note?, subline?, groups[{label?, sum?, rows[{symbol, name, detail?, value?, note?,
// flag?{text, tone}, kid?, progress?{pct}}]}], part?, more?, stamp}; part = Marke „Bild i von n“ (parts.mjs partTag). Wer die Listen-Karte v1 so zuordnet: list_picture.js.
// Eine Zeilenform fuer alle Listen (parts.mjs row): Name und Betrag oben, Zusatz-Angaben darunter. Ob es passt, entscheidet
// die Hoehe (too_tall im Maler); zu lange Listen teilt list_picture.js auf mehrere Bilder.
import { frame, head, row, band, foot } from './parts.mjs';

export const template = {
  key: 'list',
  render(T, d, env) {
    const body = [];
    d.groups.forEach((g, gi) => {
      if (g.label) body.push(band(T, g, gi === 0));
      g.rows.forEach((r, i) => body.push(row(T, r, i === g.rows.length - 1)));
    });
    return frame(T, env.lang, head(T, d), body, foot(T, d));
  },
};
