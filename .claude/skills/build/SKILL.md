---
name: build
description: Schritt 2 von 5 – plant kurz, schreibt zuerst den Test und baut dann. Nutzen, sobald der Owner Ja zum Verhalten gesagt hat, und bei jeder Änderung an Code, Datenbank, Workflows, Prompts oder Tests.
---

# 2. Bauen (`/build`)

Ergebnis: Die Änderung ist committet, die eigenen Tests sind grün.

## Plan

Eigener Zweig in eigenem Arbeitsordner. Ein Plan je Wunsch unter `.claude/plans/<zweig>.md`, höchstens eine Seite: „Fertig ist es, wenn …“, was es schon gibt, welche Dateien sich ändern, welcher Test den Fehler fängt, was zuerst wegfällt. Er verschwindet nach dem Einspielen mit dem Arbeitsordner.

**Riskant** ist: Rechnen (`fn_*`), Datenbank, Anmeldung und Zugang, Sperren und Prüfungen, neue Mechanik, ein neuer Agent oder ein neues Werkzeug. Dann liest vor dem Bauen der Agent `reviewer` den Plan, Auftrag „Plan“, höchstens zwei Runden. Bleibt danach ein grundsätzlicher Einwand, stimmt der Ansatz nicht: mit dem Owner sprechen.

## Test zuerst

- Der Test ist rot, bevor gebaut wird, und bleibt danach unverändert. Bei einem Fehler läuft er über den Eingang, auf dem der Fehler passiert ist.
- Die billigste Schicht, die den Fehler fängt: Daten und Rechnen → `tests/db/<pkg>/`; Routing und Prompt → Golden-Case mit Mock-Szenario; Ablauf → gratis Mock-Lauf. Neues Werkzeug → Golden-Case. Einzelheiten zu Agent-Tests: [agent-tests.md](agent-tests.md).
- Lokal nur die eigenen: `.\scripts\db_test.ps1 -Filter '*<thema>*'` mit eigenem Container (`DBTEST_CONTAINER`, `DBTEST_PG_PORT`, `N8NTEST_CONTAINER`, `N8NTEST_PORT`). Alles andere bei GitHub.

## Bauen

- Vor dem ersten Edit die `CLAUDE.md` des Ordners lesen; die Regeln je Dateityp laden von selbst.
- Workflows: nur `packages/<pkg>/build/**` ändern, dann `build.ps1`; danach die Sticky-Notes gegen den neuen Ablauf lesen.
- Eine neue Sperre nennt jeden Weg, den sie weiter durchlassen muss, und testet ihn.
- Ändert sich etwas für Nutzer, ändert sich auch die Doku-Seite.
- Was nicht zum Wunsch gehört, wird nicht mitgebaut: eine Zeile in die Wunschliste (`.\scripts\dev\backlog_add.ps1`).
- Commit: `.\scripts\dev\commit_checked.ps1 -MessageFile <datei>`: englisch, Warum, ohne echte Werte. Rot: Ursache beheben.

Scheitert dieselbe Stelle zum zweiten Mal, anhalten und dem Owner sagen, woran es hängt. Weiter mit `/check`.
