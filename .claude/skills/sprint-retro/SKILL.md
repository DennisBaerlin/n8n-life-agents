---
name: sprint-retro
description: Rückblick am Sprint-Ende – höchstens drei Vorschläge aus Tagebuch, Funden und Messzahlen des Sprints. Einziger Ort für Vorschläge zu Regeln und Ablauf. Lädt die Sprint-Leitung am Sprint-Ende.
---

# Rückblick (`/sprint-retro`)

Vorschläge zu Regeln und Ablauf entstehen nur hier; sonst werden sie ein Fund im Backlog.

## Lesen

- Tagebuch des Sprints, vor allem die Zeilen `Gehakt` (Datei laut `scripts/lib/journal.ps1`).
- Die Funde des Sprints im Backlog (`.\scripts\dev\backlog_show.ps1`).
- Die Zahlen aus `sprint_end_numbers.ps1` und `sprint_end_compare.ps1`.
- Abgelehnte Funde der Prüfungen und die Notizen der Prüfung Recherche („bei uns anders“).
- Die stehenden Entscheide in `config/standing-approvals.md`.

## Fragen

1. Was hat gehakt, und wo liegt die Ursache?
2. Was ist trotz Prüfung durchgerutscht? Ein Vorschlag daraus schärft die Prüfliste der betroffenen Prüfung.

## Ergebnis

Die Vorschläge nach `end.4` der Ablauf-Datei, je mit Anlass (Tagebuch-Zeile oder Fund), Ort (Datei der geschützten Zone, Ablauf-Datei oder Sperre) und dem Satz „heute → künftig“.
