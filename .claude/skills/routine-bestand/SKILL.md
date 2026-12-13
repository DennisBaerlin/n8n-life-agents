---
name: routine-bestand
description: Routine am 1. Februar, Mai, August und November – erinnert an die Quartalsprüfung /audit-area und nennt den letzten Lauf und die Bereiche; startet sie nicht. Für den geplanten Lauf.
---

# Erinnerung an die Bestandsprüfung (`/routine-bestand`)

Rahmen (Grenzen, Bericht, letzter Schritt): `/routine-rahmen`. Die Prüfung selbst (`/audit-area`) kostet viel Kontingent und ist eine Owner-Session: Du startest sie nicht. Ihre Bereiche stehen in `.claude/skills/audit-area/SKILL.md`.

1. Letzten Audit-Bericht finden (Artefakt-Liste, Titel beginnt mit „Audit“ oder „Bestandsprüfung“) und sein Datum nennen.
2. Dem Owner in drei bis fünf Sätzen schreiben: dass die Quartalsprüfung fällig ist, welche Bereiche es gibt (DB-Funktionen, Workflows, Installer, Mini-App, Testfälle, Doku-Faktencheck), welche sich seit dem letzten Lauf am meisten geändert haben (`git log origin/main --since=<letzter Lauf> --stat`, nur lesen) und den Satz, mit dem er sie in einer neuen Leitungs-Session startet: „Starte /audit-area für <Bereiche>“.

## Befund

Immer: die fällige Quartalsprüfung. Kern: letzter Lauf und der Start-Satz.
