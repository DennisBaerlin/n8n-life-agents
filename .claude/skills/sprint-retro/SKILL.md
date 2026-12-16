---
name: sprint-retro
description: Rückblick am Sprint-Ende – höchstens drei Vorschläge aus Tagebuch, Funden und Messzahlen des Sprints. Lädt die Sprint-Leitung.
---

# Rückblick (`/sprint-retro`)

Einziger Ort für Vorschläge zu Regeln und Ablauf; anderswo werden sie ein Fund im Backlog. An den Owner geht eine offene Frage nur, wenn die Ablauf-Datei sie als seinen Schritt führt, sonst als Fund an die nächste Leitung.

## Lesen

- Tagebuch des Sprints (`scripts/lib/journal.ps1`), vor allem `Gehakt`.
- Funde des Sprints im Backlog (`.\scripts\dev\backlog_show.ps1`).
- Zahlen aus `sprint_end_numbers.ps1` und `sprint_end_compare.ps1`.
- Abgelehnte Prüf-Funde und Recherche-Notizen („bei uns anders“).
- Stehende Entscheide (`config/standing-approvals.md`).

## Fragen

1. Was hat gehakt, und wo liegt die Ursache?
2. Was ist trotz Prüfung durchgerutscht? Ein Vorschlag daraus schärft die Prüfliste der betroffenen Prüfung.

## Ergebnis

Die Vorschläge nach `end.4`, je mit Anlass (Tagebuch-Zeile oder Fund), Ort (Datei der geschützten Zone, Ablauf-Datei oder Sperre) und dem Satz „heute → künftig“.
