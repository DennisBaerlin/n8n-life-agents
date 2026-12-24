---
name: clarify
description: Schritt 1 von 5 – klärt einen Wunsch oder Fehler, bevor gebaut wird – sucht Vorhandenes, beschreibt das neue Verhalten in Alltagssprache, zeigt bei Sichtbarem eine Vorschau und holt das Ja des Owners. Nutzen, sobald der Owner etwas ändern, bauen oder behoben haben will.
---

# 1. Klären (`/clarify`)

Ergebnis: Der Owner hat Ja zu einem Satz „Fertig ist es, wenn …“ gesagt. Ein Tippfehler braucht diesen Schritt nicht.

## Ablauf

1. **Vorhandenes suchen,** bevor etwas Neues entsteht: Code und `scripts/lib`, Katalog der Analoge (`docs/package-contract.md` §8, meist `finance`), private Wunschliste (`.\scripts\dev\backlog_show.ps1`). Gibt es schon etwas, das man nutzen oder erweitern kann, wird es genutzt. Beschlossenes nicht still kippen.
2. **Fehler?** Zuerst den echten Fall ansehen (`.\scripts\live_read.ps1`, nur lesend) und die Ursache finden.
3. **Neue Mechanik oder Sonderweg?** Vorher nachsehen, wie etablierte Projekte es lösen: Agent `web-research` mit Problem und Ist-Stand, ohne private Angaben und ohne die gewünschte Lösung zu nennen.
4. **Zustände durchgehen,** wenn Texte, Karten oder Knöpfe betroffen sind: Owner, Erwachsener, Kind; Haushalt noch nicht eingerichtet; leere Daten; Paket nicht aktiv; alter Knopf später getippt. Nur Zustände, die der Code wirklich kennt.
5. **Sichtbares zeigen:** links bisher, rechts neu, Abweichungen rosa markiert, erfundene Werte. Weg: [preview.md](preview.md). Reiner Text der Doku-Seite braucht keine Vorschau.
6. **Dem Owner vorlegen:** in zwei, drei Sätzen, was sich für ihn ändert, dazu „Fertig ist es, wenn …“, eine Empfehlung, was es kostet (bezahlte Tests) und was bewusst nicht dazugehört. Auf sein Ja warten.

Wird der Wunsch größer als eine Änderung, die man in einem Zug prüfen kann, in kleinere teilen und den ersten vorschlagen. Weiter mit `/build`.
