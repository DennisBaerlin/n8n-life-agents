---
name: clarify
description: Schritt 1 von 5 – klärt einen Wunsch oder Fehler, bevor gebaut wird – sucht Vorhandenes, beschreibt das neue Verhalten in Alltagssprache, zeigt bei Sichtbarem eine Vorschau und holt das Ja des Owners. Nutzen, sobald der Owner etwas ändern, bauen oder behoben haben will.
---

# 1. Klären (`/clarify`)

Ergebnis: Der Owner hat Ja zu einem Satz „Fertig ist es, wenn …“ gesagt.

## Ablauf

1. **Vorhandenes suchen:** Code und `scripts/lib`, Katalog der Analoge (`docs/package-contract.md` §8, meist `finance`), private Wunschliste (`.\scripts\dev\backlog_show.ps1`). Was es gibt, wird genutzt oder erweitert. Beschlossenes nicht still kippen.
2. **Fehler?** Zuerst den echten Fall ansehen (`.\scripts\live_read.ps1`, nur lesend) und die Ursache finden.
3. **Neue Mechanik oder Sonderweg?** Vorher sucht der Agent `web-research`, wie etablierte Projekte es lösen: Problem und Ist-Stand nennen, nichts Privates, nicht die gewünschte Lösung.
4. **Zustände durchgehen,** wenn Texte, Karten oder Knöpfe betroffen sind: Owner, Erwachsener, Kind; Haushalt noch nicht eingerichtet; leere Daten; Paket nicht aktiv; alter Knopf später getippt. Nur, was der Code kennt.
5. **Sichtbares zeigen:** links bisher, rechts neu, Abweichungen rosa markiert, erfundene Werte. Weg: [preview.md](preview.md). Reiner Text der Doku-Seite braucht keine Vorschau.
6. **Dem Owner vorlegen:** kurz, was sich für ihn ändert, „Fertig ist es, wenn …“, eine Empfehlung, was es kostet (bezahlte Tests), was bewusst nicht dazugehört, und die Denk-Stufe (Effort) mit Grund: Medium als Start (rät Anthropic), High bei Riskantem (`/build`), Extra High nur nach einem Fehlschlag mit High, Ultracode nur auf seinen Wunsch. Auf sein Ja warten, dann die Stufe setzen (`set_session_effort`).

Zu großer Wunsch: teilen und den ersten Teil vorschlagen. Weiter mit `/build`.
