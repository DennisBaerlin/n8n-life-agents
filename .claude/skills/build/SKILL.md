---
name: build
description: Schritt 2 von 5 – plant kurz, schreibt zuerst den Test und baut dann. Nutzen, sobald der Owner Ja zum Verhalten gesagt hat, und bei jeder Änderung an Code, Datenbank, Workflows, Prompts oder Tests.
---

# 2. Bauen (`/build`)

Ergebnis: Die Änderung ist committet, die eigenen Tests sind grün.

## Plan

Eigener Zweig und Arbeitsordner. Ein Plan je Wunsch unter `.claude/plans/<zweig>.md`, höchstens eine Seite: „Fertig ist es, wenn …“, was es schon gibt, das Vorbild, bei neuer Mechanik oder Sonderweg Entscheid je Einwand, welche Dateien, welcher Test den Fehler fängt, was zuerst wegfällt. Er ist die einzige Notiz, auch für Zwischenstand, Denk-Stufe, Komprimierungen und Prüf-Ergebnisse; Wegwerfbares in den Scratchpad. Zweite Komprimierung: Rest als neuen Wunsch vorschlagen.

**Riskant** ist: Rechnen (`fn_*`), Datenbank, Anmeldung und Zugang, Sperren und Prüfungen, neue Mechanik, Sonderweg, neuer Agent, neues Werkzeug. Dann liest vorher der Agent `reviewer` den Plan samt Recherche, höchstens zweimal; bleibt ein grundsätzlicher Einwand, mit dem Owner sprechen.

## Test zuerst

- Der Test ist rot, bevor gebaut wird, und bleibt danach unverändert. Bei einem Fehler läuft er über den Eingang, auf dem der Fehler passiert ist.
- Die billigste Schicht, die den Fehler fängt: Daten und Rechnen → `tests/db/<pkg>/`; Routing, Prompt und neues Werkzeug → Golden-Case mit Mock-Szenario; Ablauf → gratis Mock-Lauf. Mehr: [agent-tests.md](agent-tests.md).
- Lokal nur die eigenen: `.\scripts\db_test.ps1 -Filter '*<thema>*'` mit eigenem Container (`DBTEST_CONTAINER`, `DBTEST_PG_PORT`).

## Bauen

- Workflows: nur `packages/<pkg>/build/**` ändern, dann `build.ps1`; danach die Sticky-Notes gegen den Ablauf lesen.
- Eine neue Sperre nennt jeden Weg, den sie weiter durchlassen muss, und testet ihn.
- Ändert sich etwas für Nutzer, dann auch die Doku-Seite.
- **Früh ausprobieren:** Ändert sich Verhalten, bedient der Agent `tester` die erste laufende Fassung. Doku-Seite und `fn_*` gehen gratis, der Bot nur im Owner-Fenster (`.\scripts\grant_owner_window.ps1`; darum bitten, Kosten nennen). Ohne Fenster bleibt es offen für `/check`; GitHub fährt nur feste Fälle.
- Commit: `.\scripts\dev\commit_checked.ps1 -MessageFile <datei>`: englisch, Warum, ohne echte Werte.

Weiter mit `/check`.
