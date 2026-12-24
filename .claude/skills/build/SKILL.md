---
name: build
description: Schritt 2 von 5 – plant kurz, schreibt zuerst den Test und baut dann. Nutzen, sobald der Owner Ja zum Verhalten gesagt hat, und bei jeder Änderung an Code, Datenbank, Workflows, Prompts oder Tests.
---

# 2. Bauen (`/build`)

Ergebnis: Die Änderung ist committet, die eigenen Tests sind grün.

## Plan

Eigener Zweig in eigenem Arbeitsordner. Ein Plan je Wunsch unter `.claude/plans/<zweig>.md`, höchstens eine Seite: „Fertig ist es, wenn …“, was es schon gibt, welche Dateien sich ändern, welcher Test den Fehler fängt, was zuerst wegfällt. Er ist die einzige Notiz, auch für den Zwischenstand; Wegwerf-Dateien in den Scratchpad. Er verschwindet nach dem Einspielen mit dem Arbeitsordner. Zweite Komprimierung: Der Wunsch war zu groß, den Rest als neuen vorschlagen.

**Riskant** ist: Rechnen (`fn_*`), Datenbank, Anmeldung und Zugang, Sperren und Prüfungen, neue Mechanik, neuer Agent, neues Werkzeug. Dann liest vorher der Agent `reviewer` den Plan, höchstens zwei Runden; bleibt ein grundsätzlicher Einwand, mit dem Owner sprechen.

## Test zuerst

- Der Test ist rot, bevor gebaut wird, und bleibt danach unverändert. Bei einem Fehler läuft er über den Eingang, auf dem der Fehler passiert ist.
- Die billigste Schicht, die den Fehler fängt: Daten und Rechnen → `tests/db/<pkg>/`; Routing, Prompt und neues Werkzeug → Golden-Case mit Mock-Szenario; Ablauf → gratis Mock-Lauf. Mehr: [agent-tests.md](agent-tests.md).
- Lokal nur die eigenen: `.\scripts\db_test.ps1 -Filter '*<thema>*'` mit eigenem Container (`DBTEST_CONTAINER`, `DBTEST_PG_PORT`).

## Bauen

- Workflows: nur `packages/<pkg>/build/**` ändern, dann `build.ps1`; danach die Sticky-Notes gegen den neuen Ablauf lesen.
- Eine neue Sperre nennt jeden Weg, den sie weiter durchlassen muss, und testet ihn.
- Ändert sich etwas für Nutzer, ändert sich auch die Doku-Seite.
- **Früh ausprobieren:** Ändert sich Verhalten, bedient der Agent `tester` die erste laufende Fassung. Gratis: Doku-Seite und `fn_*` hier, der Bot mit Mock-Modell nur bei GitHub (`free-gates`). Lokal läuft der Bot nur im Owner-Fenster (`.\scripts\grant_owner_window.ps1`); beim echten Sprachmodell vorher Fälle und Kosten nennen.
- Commit: `.\scripts\dev\commit_checked.ps1 -MessageFile <datei>`: englisch, Warum, ohne echte Werte.

Weiter mit `/check`.
