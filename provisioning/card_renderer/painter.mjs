// Mal-Prozess des Bild-Malers: Vorlage + fertig formatierte Daten -> satori (SVG) -> resvg-wasm (PNG, 800 Pixel breit).
// Laeuft als Kind-Prozess der Huelle server.mjs (IPC), damit ein Prozess-Ende den WebAssembly-Speicher zurueckgibt: WASM-Speicher
// waechst nur, ein Thread gab nach dem Beenden nur einen Teil frei. Tests binden createPainter direkt ein.
// Laedt nichts aus dem Netz: Schrift, Emoji und Buendel liegen in vendor/ (scripts/dev/build_card_renderer.ps1).
// Fehler als Grund statt Bild: missing_glyph (Zeichen ohne Schrift, nie Kaestchen), too_tall (> 1.280 Pixel), bad_template, bad_data.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const VENDOR = path.join(HERE, 'vendor');
const SCALE = 2;

export class PaintError extends Error {
  constructor(reason, detail) { super(reason + (detail ? ': ' + detail : '')); this.reason = reason; }
}

// Twemoji-Dateiname: Code-Punkte in hex ohne VS16 (wie scripts/dev/build_card_renderer.ps1)
const emojiFile = (seg) => Array.from(seg).map((c) => c.codePointAt(0)).filter((cp) => cp !== 0xfe0f).map((cp) => cp.toString(16)).join('-') + '.svg';
const EMPTY_SVG = 'data:image/svg+xml;base64,' + Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"/>').toString('base64');

export async function createPainter({ templatesDir }) {
  const { satori, initWasm, Resvg } = await import(pathToFileURL(path.join(VENDOR, 'libs.mjs')).href);
  await initWasm(fs.readFileSync(path.join(VENDOR, 'resvg.wasm')));
  const fonts = [
    { name: 'Pretendard', data: fs.readFileSync(path.join(VENDOR, 'fonts', 'Pretendard-Regular.otf')), weight: 400, style: 'normal' },
    { name: 'Pretendard', data: fs.readFileSync(path.join(VENDOR, 'fonts', 'Pretendard-SemiBold.otf')), weight: 600, style: 'normal' },
  ];
  const { TOKENS } = await import(pathToFileURL(path.join(templatesDir, 'tokens.mjs')).href);
  const { MAX_H, W } = await import(pathToFileURL(path.join(templatesDir, 'parts.mjs')).href);
  const templates = new Map();
  for (const f of fs.readdirSync(templatesDir).filter((x) => x.endsWith('.mjs')).sort()) {
    const mod = await import(pathToFileURL(path.join(templatesDir, f)).href);
    if (mod.template && typeof mod.template.render === 'function') templates.set(mod.template.key, mod.template);
  }

  const emojiCache = new Map();
  function emojiUri(seg) {
    if (!emojiCache.has(seg)) {
      const f = path.join(VENDOR, 'emoji', emojiFile(seg));
      // Ein Emoji ohne mitgeliefertes Bild (frei gewaehlter Name) faellt weg, der Name bleibt lesbar.
      emojiCache.set(seg, fs.existsSync(f) ? 'data:image/svg+xml;base64,' + fs.readFileSync(f).toString('base64') : EMPTY_SVG);
    }
    return emojiCache.get(seg);
  }

  async function render({ template, theme, lang, data }) {
    const tpl = templates.get(template);
    if (!tpl) throw new PaintError('bad_template', String(template));
    const T = TOKENS[theme === 'dark' ? 'dark' : 'light'];
    let tree;
    try { tree = tpl.render(T, data, { lang }); } catch (e) { throw new PaintError('bad_data', e.message); }
    const missing = [];
    const svg = await satori(tree, {
      width: W, fonts,
      // satori fragt hier nach jedem Abschnitt, den die Schrift nicht kann: Emoji -> Bild, alles andere = fehlende Schrift
      loadAdditionalAsset: async (code, segment) => {
        if (code === 'emoji') return emojiUri(segment);
        missing.push(code);
        return [];
      },
    });
    if (missing.length) throw new PaintError('missing_glyph', missing.join(','));
    const m = /^<svg[^>]*\sheight="([\d.]+)"/.exec(svg);
    const height = m ? Number(m[1]) : NaN;
    if (!(height > 0)) throw new PaintError('bad_data', 'no height');
    if (height > MAX_H) throw new PaintError('too_tall', String(Math.round(height * SCALE)));
    const r = new Resvg(svg, { fitTo: { mode: 'width', value: W * SCALE }, font: { loadSystemFonts: false } });
    try {
      const img = r.render();
      try { return { svg, png: Buffer.from(img.asPng()), width: img.width, height: img.height }; } finally { img.free(); }
    } finally { r.free(); }
  }

  return { render, templates: [...templates.keys()] };
}

// Als Kind-Prozess der Huelle: eine Anfrage nach der anderen ueber IPC; die Huelle sorgt fuer Reihenfolge und Zeitgrenze.
if (process.send && process.argv.includes('--child')) {
  const painter = await createPainter({ templatesDir: process.env.CARDS_TEMPLATES });
  process.on('message', async (req) => {
    try {
      const out = await painter.render(req);
      process.send({ id: req.id, ok: true, png: out.png.toString('base64'), height: out.height });
    } catch (e) {
      process.send({ id: req.id, ok: false, reason: e instanceof PaintError ? e.reason : 'bad_data' });
    }
  });
  process.send({ ready: true, templates: painter.templates });
}
