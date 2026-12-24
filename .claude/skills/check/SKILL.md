---
name: check
description: Schritt 3 von 5 – ein frischer Prüfer liest die fertige Änderung und ein zweiter bedient den Bot wie ein Nutzer, einmal am Ende. Nutzen nach dem Bauen und vor dem Hochladen.
---

# 3. Prüfen (`/check`)

Ergebnis: Die Änderung tut, was „Fertig ist es, wenn …“ sagt, und nichts anderes ist kaputt. Die bauende Session prüft nicht sich selbst.

## Ablauf

1. **Code:** `/code-review high` über den Zweig, dazu der Agent `reviewer`, Auftrag „Code“, mit Diff-Datei (Scratchpad) und Plan. Bei neuem Paket oder Werkzeug zusätzlich Auftrag „Gleiches Vorbild“.
2. **Ausprobieren,** wenn sich am Verhalten etwas ändert: Agent `tester` mit „Fertig ist es, wenn …“ und dem Weg zum Bot. Gratis geht es über den Test-Verbund mit Mock-Modell; mit dem echten Sprachmodell nur im Owner-Fenster (`.\scripts\grant_owner_window.ps1`), vorher Fälle und Kosten nennen. Was nicht ausprobiert wurde, dem Owner sagen.
3. **Geänderte Nutzer-Texte:** Agent `reviewer`, Auftrag „Aussehen“, falls nicht schon bei der Vorschau. Danach der Laien-Stempel, ohne ihn geht nichts hoch: `.\scripts\ui_text_review_stamp.ps1 -Dir .local\ui_review\<name>\nachher` (Form des Berichts: Kopf des Skripts).
4. **Funde:** Richtige beheben, falsche in einem Satz begründen, Unwichtiges lassen. Danach sieht sich derselbe Prüfer nur die korrigierte Stelle an, keine neue Runde über alles.
5. Kommt beim zweiten Blick wieder ein echter Fehler, anhalten und mit dem Owner sprechen.

Prüfer bekommen die Änderung und den Maßstab, nicht die Herleitung. Ein Prüfer, der suchen soll, findet immer etwas: Es zählt nur, was falsch ist oder „Fertig ist es, wenn …“ verfehlt.

Das Ergebnis steht in der Anfrage bei GitHub (Abschnitte *Real behavior proof*, *Tests and validation*), nirgends sonst. Weiter mit `/merge`.
