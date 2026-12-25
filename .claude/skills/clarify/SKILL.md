---
name: clarify
description: Schritt 1 von 5 – klärt und wägt ab, zeigt Sichtbares vorab und holt das Ja des Owners. Nutzen, sobald der Owner etwas ändern, bauen oder behoben haben will.
---

# 1. Klären (`/clarify`)

Ergebnis: Ja des Owners zu „Fertig ist es, wenn …“.

1. **Vorhandenes suchen** und nutzen: Code und `scripts/lib`, Vorbilder (`docs/package-contract.md` §8, meist `finance`), Backlog (`.\scripts\dev\backlog_show.ps1`). Beschlossenes nicht still kippen.
2. **Fehler?** Erst den echten Fall (`.\scripts\live_read.ps1`), dann die Ursache.
3. **Abwägen**, Pflicht in jedem Plan: (a) Vorbild: Welche Datei löst dieselbe Aufgabe schon? Gleiche Bauart reicht nicht. (b) Welche Vorgaben gelten (Karte, Knopf, Bestätigung, Texte, Kern oder Paket)? (c) Wie lösen es andere? Entfällt nur, wenn (a) so übernommen wird, oder bei Text (kein Prompt), Doku, Entfernen, Fix ohne neue Mechanik; sonst jetzt Agent `web-research` (nichts Privates, keine Wunschlösung). Je Fund mit Grund: passt, „bei uns anders“ (Bauteil aus §8: auch dort) oder vertagt (Backlog). (d) Weg und ein verworfener, mit Grund.
4. **Zustände durchgehen** bei Texten, Karten, Knöpfen: Owner, Erwachsener, Kind; Haushalt nicht eingerichtet; leere Daten; Paket nicht aktiv; alter Knopf spät getippt. Nur, was der Code kennt.
5. **Sichtbares zeigen** ([preview.md](preview.md)): links bisher, rechts neu, Abweichungen rosa, erfundene Werte. Nicht für Doku-Text.
6. **Dem Owner vorlegen:** was sich ändert, „Fertig ist es, wenn …“, Empfehlung, Kosten (bezahlte Tests), was bewusst fehlt, Denk-Stufe mit Grund: Medium, High bei Riskantem (`/build`), Extra High nur nach Fehlschlag mit High, Ultracode nur auf Wunsch. Modell: Opus, Such-Helfer Sonnet. Nach dem Ja setzen (`set_session_effort`, `set_session_model`).

Zu groß: teilen, ersten Teil vorschlagen. Weiter mit `/build`.
