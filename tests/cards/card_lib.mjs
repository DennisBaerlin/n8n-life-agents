// Gemeinsamer Anfang der Bild-Karten-Tests: die echten Bausteine (ui_render.js + packages/core/build/cards/*.js) und der
// echte deutsche Katalog, dazu der Renderer U mit diesen Texten.
import fs from 'node:fs';
import path from 'node:path';

export const ROOT = path.resolve(import.meta.dirname, '..', '..');
export const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
const text = (...parts) => fs.readFileSync(path.join(...parts), 'utf8');

/** @param {string[]} files Dateien unter build/cards @param {string[]} names was daraus gebraucht wird @param {{pkgs?: string[], more?: Record<string, string>}} [texts] */
export function cardLib(files, names, { pkgs = ['core', 'finance'], more = {} } = {}) {
  const lib = [text(CARDS, '..', 'app', 'ui_render.js'), ...files.map((f) => text(CARDS, f))].join('\n');
  const fns = new Function(`${lib}\nreturn { ${['uiRender', ...names].join(', ')} };`)();
  const T = Object.assign({}, ...pkgs.map((p) => JSON.parse(text(ROOT, 'packages', p, 'locales', 'de.json'))), more);
  return { ...fns, T, U: fns.uiRender({ lang: 'de', locale: 'de-DE', t: T }) };
}
