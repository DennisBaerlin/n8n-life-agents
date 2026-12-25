---
name: clarify
description: Schritt 1 von 5 – klärt und wägt ab, zeigt Sichtbares vorab und holt das Ja des Owners. Nutzen, sobald der Owner etwas ändern, bauen oder behoben haben will.
---

# 1. Klären (`/clarify`)

Ergebnis: Ja des Owners zu „Fertig ist es, wenn …“.

1. **Vorhandenes suchen**, nutzen, erweitern: Code und `scripts/lib`, Vorbilder (`docs/package-contract.md` §8, meist `finance`), Backlog (`.\scripts\dev\backlog_show.ps1`). Beschlossenes nicht still kippen.
2. **Fehler?** Erst den echten Fall ansehen (`.\scripts\live_read.ps1`), dann die Ursache.
3. **Abwägen**, Pflicht in jedem Plan: (a) Vorbild: Welche Datei tut dasselbe schon? (b) Vorgaben: Karte, Knopf, Bestätigung, Texte, Kern oder Paket. (c) Wie lösen es andere? Entfällt nur, wenn (a) dasselbe tut oder ein Fix altes Verhalten wiederherstellt; sonst jetzt Agent `web-research` (Problem, Ist-Stand; nichts Privates, keine Wunschlösung). Je Fund mit Grund: passt, „bei uns anders“ (Bauteil aus §8: auch dort) oder vertagt (Backlog). (d) Weg und eine verworfene Möglichkeit, mit Grund.
4. **Zustände durchgehen** bei Texten, Karten, Knöpfen: Owner, Erwachsener, Kind; Haushalt nicht eingerichtet; leere Daten; Paket nicht aktiv; alter Knopf spät getippt. Nur, was der Code kennt.
5. **Sichtbares zeigen** ([preview.md](preview.md)): links bisher, rechts neu, Abweichungen rosa, erfundene Werte. Reiner Doku-Text braucht keine Vorschau.
6. **Dem Owner vorlegen:** was sich ändert, „Fertig ist es, wenn …“, Empfehlung, Kosten (bezahlte Tests), was bewusst fehlt, Denk-Stufe (Effort) mit Grund: Medium als Start, High bei Riskantem (`/build`), Extra High nur nach Fehlschlag, Ultracode nur auf Wunsch. Modell: Opus, Such-Helfer Sonnet. Nach dem Ja setzen (`set_session_effort`, `set_session_model`).

Zu großer Wunsch: teilen, ersten Teil vorschlagen. Weiter mit `/build`.
