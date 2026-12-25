---
name: clarify
description: Schritt 1 von 5 – klärt einen Wunsch oder Fehler vor dem Bauen, zeigt Sichtbares vorab und holt das Ja des Owners. Nutzen, sobald der Owner etwas ändern, bauen oder behoben haben will.
---

# 1. Klären (`/clarify`)

Ergebnis: Der Owner hat Ja zu einem Satz „Fertig ist es, wenn …“ gesagt.

## Ablauf

1. **Vorhandenes suchen:** Code und `scripts/lib`, Katalog der Analoge (`docs/package-contract.md` §8, meist `finance`), privates Backlog (`.\scripts\dev\backlog_show.ps1`). Es wird genutzt oder erweitert. Beschlossenes nicht still kippen.
2. **Fehler?** Erst den echten Fall ansehen (`.\scripts\live_read.ps1`, nur lesend), dann die Ursache finden.
3. **Neue Mechanik oder Sonderweg?** Vorher sucht der Agent `web-research`, wie etablierte Projekte es lösen: Problem und Ist-Stand nennen, nichts Privates, keine Wunschlösung. Je Einwand mit Grund in den Plan: übernehmen, „bei uns anders“ (Bauteil aus §8: auch dort) oder vertagen (Backlog).
4. **Zustände durchgehen** bei Texten, Karten, Knöpfen: Owner, Erwachsener, Kind; Haushalt nicht eingerichtet; leere Daten; Paket nicht aktiv; alter Knopf später getippt. Nur, was der Code kennt.
5. **Sichtbares zeigen:** links bisher, rechts neu, Abweichungen rosa, erfundene Werte. Weg: [preview.md](preview.md). Reiner Text der Doku-Seite braucht keine Vorschau.
6. **Dem Owner vorlegen:** kurz, was sich ändert, „Fertig ist es, wenn …“, eine Empfehlung, was es kostet (bezahlte Tests), was bewusst nicht dazugehört, und die Denk-Stufe (Effort) mit Grund: Medium als Start, High bei Riskantem (`/build`), Extra High nur nach Fehlschlag mit High, Ultracode nur auf Wunsch. Modell: Opus für die Session, Sonnet für Such-Helfer. Nach seinem Ja beides setzen (`set_session_effort`, `set_session_model`).

Zu großer Wunsch: teilen, ersten Teil vorschlagen. Weiter mit `/build`.
