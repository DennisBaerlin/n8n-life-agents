// Waechter der Bild-Folgen (docs/reference/ui.md *Bild-Karten*): Eine Karte auf mehreren Bildern traegt auf jedem Bild die Marke
// „Bild i von n“ (data.part), eine Karte mit einem Bild keine; jedes Bild vor dem letzten hat eine Zeile darunter. Die Pruefung
// steckt in packages/core/build/cards/picture_sequence.js; der Maler sieht immer nur ein Bild und kann sie nicht machen. Dass der Dienst sie
// vor dem Senden ruft, prueft provisioning/kern/test/pictures.test.ts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cardLib } from './card_lib.mjs';

const { checkPictureSequence, U } = cardLib(['picture_sequence.js'], ['checkPictureSequence'], { pkgs: ['core'] });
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
