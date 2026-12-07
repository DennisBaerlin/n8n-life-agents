// Waechter einer Bild-Folge (docs/reference/ui.md *Bild-Karten*), vor dem Senden in jeder Stelle, die den Bild-Maler ruft
// (Pflicht: tests/cards/picture_sequence.test.mjs). Reines Skript ohne Import wie list_picture.js.
//   checkPictureSequence(specs, texts, U) -> '' (gut) | 'part_missing' | 'part_single' | 'caption_missing'
//     specs = die Bilder [{template, data}] in Sende-Reihenfolge, texts = die Zeile unter jedem Bild (gleich lang).
//     Mehrere Bilder: jedes traegt data.part = core.list.picture_of {i, n}; jedes vor dem letzten eine Zeile darunter
//     (sonst wirkt ein Folge-Bild wie die alte Karte noch einmal). Ein Bild: keine Marke.
//     Ohne U (Sende-Stelle ohne Textkatalog, core.sub_hitl_send) prueft er statt des Wortlauts, dass jede Marke da und
//     verschieden ist; den Wortlaut prueft dann der Test der Zuordnung (tests/cards/object_picture.test.mjs).
function checkPictureSequence(specs, texts, U) {
  var list = Array.isArray(specs) ? specs : [];
  var n = list.length;
  var part = function (s) { return String((s && s.data && s.data.part) || ''); };
  if (n === 1) return part(list[0]) ? 'part_single' : '';
  var seen = {};
  for (var k = 0; k < n; k++) {
    var p = part(list[k]);
    var want = U ? U.fill(U.t('core.list.picture_of'), { i: k + 1, n: n }) : null;
    if (!p || (want !== null && p !== want) || seen[p]) return 'part_missing';
    seen[p] = true;
  }
  if (!Array.isArray(texts) || texts.length !== n) return 'caption_missing';
  for (var j = 0; j < n - 1; j++) if (!String(texts[j] || '').trim()) return 'caption_missing';
  return '';
}
