---
name: build
description: Schritt 2 von 5 – plant kurz, schreibt zuerst den Test, baut dann. Nutzen nach dem Ja des Owners und bei jeder Änderung an Code, Datenbank, Workflows, Prompts oder Tests.
---

# 2. Bauen (`/build`)

Ergebnis: committet, eigene Tests grün.

## Plan

Eigener Zweig und Arbeitsordner. Ein Plan je Wunsch unter `.claude/plans/<zweig>.md`, höchstens eine Seite: „Fertig ist es, wenn …“, die Abwägung (`/clarify` 3; fehlt sie, nachholen), welche Dateien, welcher Test den Fehler fängt (bei Berechnungen mit Fall von Hand), was zuerst wegfällt. Nur dort stehen auch Zwischenstand, Denk-Stufe, Komprimierungen, Prüf-Ergebnisse. Zweite Komprimierung: Rest als neuen Wunsch vorschlagen.

**Riskant** ist: Rechnen (`fn_*`), Datenbank, Anmeldung und Zugang, Sperren und Prüfungen, Neues ohne Vorbild, Sonderweg, neuer Agent, neues Werkzeug. Dann liest vorher der Agent `reviewer` den Plan, höchstens zweimal; einen dabei neu entstandenen Rechenweg auch ein drittes Mal. Bleibt ein grundsätzlicher Einwand, mit dem Owner sprechen.

## Test zuerst

- Der Test ist rot, bevor gebaut wird, und bleibt danach unverändert. Er nimmt den Eingang, auf dem der Fehler passierte.
- **Eigene Wahrheit:** Bei Berechnungen ist der Sollwert von Hand gerechnet, nie aus dem Code gelesen oder nachgebaut. Der Vergleich mit „frisch angelegt“ kommt dazu.
- Rät eine Meldung zu einem Weg oder Befehl, geht der Test ihn bis zum Ende.
- Die billigste Schicht, die den Fehler fängt: Daten und Rechnen → `tests/db/<pkg>/`; Routing, Prompt und neues Werkzeug → Golden-Case mit Mock-Szenario; Ablauf → Mock-Lauf. Mehr: [agent-tests.md](agent-tests.md).
- Lokal: `.\scripts\db_test.ps1 -Filter '*<thema>*'`.

## Bauen

- Workflows: nur `packages/<pkg>/build/**` ändern, dann `build.ps1`; dann die Sticky-Notes gegen den Ablauf lesen.
- Eine neue Sperre nennt und testet jeden Weg, den sie durchlassen muss.
- Ändert sich etwas für Nutzer: auch Doku-Seite.
- **Früh ausprobieren:** Ändert sich Verhalten, bedient `tester` die erste laufende Fassung. Doku-Seite und `fn_*` gratis, der Bot nur im Owner-Fenster (`.\scripts\grant_owner_window.ps1 -Minutes 240`; einmal bitten, Kosten nennen). Sonst offen für `/check`.
- Commit: `.\scripts\dev\commit_checked.ps1 -MessageFile <datei>`: Warum, ohne echte Werte.

Weiter mit `/check`.
