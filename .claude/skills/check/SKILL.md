---
name: check
description: Schritt 3 von 5 – frische Prüfer lesen die fertige Änderung, einmal am Ende. Nutzen nach dem Bauen und vor dem Hochladen.
---

# 3. Prüfen (`/check`)

Ergebnis: Die Änderung tut, was „Fertig ist es, wenn …“ sagt, und nichts anderes ist kaputt. Die bauende Session prüft nicht selbst.

## Ablauf

1. **Code:** `/code-review high` über den Zweig, dazu der Agent `reviewer`, Auftrag „Code“, mit Diff-Datei (Scratchpad) und Plan. Bei neuem Paket, Werkzeug, `fn_*` oder Naht Kern–Paket dazu Auftrag „Gleiches Vorbild“.
   **Doku:** Ein `Explore` vergleicht, was `docs/reference/` dazu sagt, mit dem Code: Falsches berichtigen, Doppeltes weg.
2. **Ausprobieren:** Der Agent `tester` holt nach, was beim Bauen offen blieb (`/build`, *Früh ausprobieren*) oder sich seitdem geändert hat. Offenes dem Owner sagen.
3. **Geänderte Nutzer-Texte:** Agent `reviewer`, Auftrag „Aussehen“, falls nicht schon zur Vorschau. Danach der Laien-Stempel (Pflicht): `.\scripts\ui_text_review_stamp.ps1 -Dir .local\ui_review\<name>\nachher` (Form: Skript-Kopf).
4. **Funde:** Richtige beheben, falsche in einem Satz begründen, Unwichtiges lassen. Danach sieht sich derselbe Prüfer nur die korrigierte Stelle an; findet er wieder einen echten Fehler, mit dem Owner sprechen.

Prüfer bekommen Änderung, Plan und Maßstab, nicht das Gespräch. Es zählt nur, was falsch oder doppelt gebaut ist, grundlos vom Vorbild abweicht, unvollständig abgewogen ist oder „Fertig ist es, wenn …“ verfehlt.

Jedes Prüf-Ergebnis kommt in den Plan und mit `/merge` in die Anfrage bei GitHub, nirgends sonst: je eine Zeile in *What each check found* (echter Fehler, nichts oder doppelt), Ausprobiertes unter *Real behavior proof*. Daraus schlägt `/weekly` vor, was wegfällt oder früher kommt. Weiter mit `/merge`.
