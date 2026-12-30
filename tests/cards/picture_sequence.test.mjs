// Waechter der Bild-Folgen (docs/reference/ui.md *Bild-Karten*): Eine Karte auf mehreren Bildern traegt auf jedem Bild die Marke
// „Bild i von n“ (data.part), eine Karte mit einem Bild keine; jedes Bild vor dem letzten hat eine Zeile darunter. Die Pruefung
// steckt in packages/core/build/cards/picture_sequence.js; jede Sende-Stelle ruft sie vor dem Verschicken (Fehler -> Text-Fassung).
// Der Maler sieht immer nur ein Bild, darum prueft hier zusaetzlich jeder gebaute Code-Knoten, der den Maler ruft, dass er sie aufruft.
// Im Dienst ruft nur provisioning/kern/src/pictures.ts den Maler (test/pictures.test.ts).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const CARDS = path.join(ROOT, 'packages', 'core', 'build', 'cards');
assert.ok(process.env.UI_RENDER_JS, 'UI_RENDER_JS fehlt (scripts/dev/card_render_test.ps1 legt die Datei an)');
const lib = [fs.readFileSync(process.env.UI_RENDER_JS, 'utf8'), fs.readFileSync(path.join(CARDS, 'picture_sequence.js'), 'utf8')].join('\n');
const { uiRender, checkPictureSequence } = new Function(lib + '\nreturn { uiRender, checkPictureSequence };')();
const T = JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', 'core', 'locales', 'de.json'), 'utf8'));
const U = uiRender({ lang: 'de', locale: 'de-DE', t: T });
const spec = (part) => ({ template: 'object', data: { part } });

test('eine Folge mit Marke auf jedem Bild und Zeile vor dem letzten besteht', () => {
  assert.equal(checkPictureSequence([spec('Bild 1 von 2'), spec('Bild 2 von 2')], ['Die Karte geht im nächsten Bild weiter.', ''], U), '');
  assert.equal(checkPictureSequence([spec('')], [''], U), '', 'ein Bild ohne Marke und ohne Pflicht-Zeile');
  assert.equal(checkPictureSequence([{ template: 'progress', data: {} }], ['x'], U), '', 'ein Bild ohne Feld part');
});

test('rot: Marke fehlt, falsch gezaehlt, Marke auf einem einzelnen Bild, Zeile vor dem letzten fehlt', () => {
  assert.equal(checkPictureSequence([spec('Bild 1 von 2'), spec('')], ['a', ''], U), 'part_missing');
  assert.equal(checkPictureSequence([{ template: 'list', data: {} }, spec('Bild 2 von 2')], ['a', ''], U), 'part_missing');
  assert.equal(checkPictureSequence([spec('Bild 1 von 3'), spec('Bild 2 von 3')], ['a', ''], U), 'part_missing');
  assert.equal(checkPictureSequence([spec('Bild 1 von 1')], [''], U), 'part_single');
  assert.equal(checkPictureSequence([spec('Bild 1 von 2'), spec('Bild 2 von 2')], ['', 'b'], U), 'caption_missing');
  assert.equal(checkPictureSequence([spec('Bild 1 von 2'), spec('Bild 2 von 2')], ['a'], U), 'caption_missing');
});

test('jeder gebaute Code-Knoten, der den Bild-Maler ruft, prueft die Folge vor dem Senden', () => {
  const calls = (s) => (s.match(/checkPictureSequence\(/g) || []).length;
  const own = fs.readFileSync(path.join(CARDS, 'picture_sequence.js'), 'utf8');
  const found = [];
  for (const pkg of fs.readdirSync(path.join(ROOT, 'packages'))) {
    const dir = path.join(ROOT, 'packages', pkg, 'workflows');
    if (!fs.existsSync(dir)) continue;
    for (const f of fs.readdirSync(dir).filter((x) => x.endsWith('.json'))) {
      for (const n of JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')).nodes || []) {
        const js = n.parameters && n.parameters.jsCode;
        if (typeof js !== 'string' || !js.includes('127.0.0.1:8085/render')) continue;
        found.push(f + ' / ' + n.name);
        // picture_sequence.js steht unveraendert im Knoten; jeder Treffer darueber hinaus ist ein Aufruf
        assert.ok(js.includes(own), f + ' / ' + n.name + ': bindet picture_sequence.js nicht ein');
        assert.ok(calls(js) > calls(own), f + ' / ' + n.name + ': ruft checkPictureSequence nicht');
      }
    }
  }
  assert.deepEqual(found.map((x) => x.slice(17)), ['core.sub_send_messages.json / Paint picture', 'core.sub_send_chat_prompt.json / Paint picture']);
});
