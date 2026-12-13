---
name: routine-regelwerk
description: Monatliche Routine – prüft CLAUDE.md-Dateien, Regeln, Skills, Hook-Texte, Agenten und das Gedächtnis auf Veraltetes, Doppeltes, Widersprüche und Kürzbares und meldet sie als Fund. Auf Zuruf „Regelwerk prüfen“.
---

# Regelwerk-Check (`/routine-regelwerk`)

Rahmen (Grenzen, Bericht, letzter Schritt): `/routine-rahmen`. Das Regelwerk der Entwicklungs-Sessions wächst mit jedem Sprint: Root- und Sub-`CLAUDE.md`, `.claude/rules/`, Skills, Agenten, Texte in `.claude/hooks/`, `docs/reference/sessions.md`. Veraltete, doppelte oder widersprüchliche Sätze kosten jede Session Kontext und führen zu Fehlern. `/doctor` darf nur der Owner tippen; diese Routine nutzt die gleichwertige Prüfung des Skills `claude-api` (`prompt-audit`). Sie meldet, was sie findet, und schlägt keine Maßnahme vor.

## Harte Grenzen

- Nur lesen: keine Suite, kein Container, kein bezahlter Lauf. Änderungsvorschläge des Audits kommen nicht in den Bericht.
- Jede Aussage nennt Datei und Zeile. Was nicht geprüft wurde, steht unter „Nicht geprüft“.
- Der Bericht ist privat (Artefakt, nicht teilen), nie im Repo. Keine Werte, Namen, Session-IDs oder Stand-Datei-Inhalte wiederholen.

## Kosten-Politik

Ein Sonnet-Unteragent (`Explore`) erstellt die Bestandsliste (Schritt 2). Auswertung und Bericht machst du selbst.

## Ablauf

1. **Letzter Bericht:** Artefakt `Regelwerk-Check <Datum>` (`Artifact`-Liste) lesen, Funde und Zahlen sind die Vergleichsbasis. Keiner da: Dieser Lauf ist die Basis.
2. **Bestand:** je Datei Byte, ob sie immer lädt (Root- und Sub-`CLAUDE.md`, Regeln nach Pfad-Muster, Skill-Beschreibungen) oder bei Bedarf (Skill-Text, `docs/reference/`). Summe der immer geladenen Byte gegen den letzten Bericht. Dazu das Gedächtnis (`~/.claude/projects/<Projekt>/memory/`), nur lesend.
3. **Audit:** Skill `claude-api` mit Argument `prompt-audit` für den Umfang oben. Nicht-interaktiv: Annahmen stehen im Bericht.
4. **Eigene Prüfungen:** (a) Regeln, die ein Hook, Lint oder Skill schon erzwingt und trotzdem als Prosa in einer `CLAUDE.md` stehen; (b) Verweise auf Dateien, Skripte, Skills oder Abschnitte, die es nicht gibt (Glob/Grep); (c) Stellen, die sich widersprechen; (d) Skills, deren Beschreibung den Auslöser nicht nennt; (e) geplante Aufgaben, bei denen `.\scripts\dev\routine_check.ps1` eine Abweichung meldet; (f) Gedächtnis-Notizen, die eine Regel, eine Freigabe oder einen Sprint-Stand tragen oder überholt sind.
5. **Funde festhalten:** je Fund eine Art (veraltet, doppelt, widersprüchlich, kürzbar), Datei:Zeile und Beleg, keine Maßnahme und keine neue Regel. „Doppelt“ nennt die zweite Adresse, eine erzwungene Regel den Hook oder Lint. Liegt eine `CLAUDE.md` weniger als 5 % unter ihrer Grenze (`doc_lint` 9), ist das ein Fund der Art „kürzbar“.

## Bericht

Privates Artefakt `Regelwerk-Check <Datum ISO>`: Kurzfazit in zwei Sätzen · Funde, nummeriert · „offen seit <Datum>“ für Funde des letzten Berichts, die noch bestehen · Zahlen-Tabelle für den nächsten Vergleich (immer geladene Byte gesamt und je Datei-Art, Anzahl Skills, Regeln und Hooks, Audit-Funde nach Sicherheit) · tote Verweise · Nicht geprüft. Link und eine Drei-Satz-Kurzfassung gehen in die Antwort.

## Befund

Jeder Fund, auch ein toter Verweis und mehr als 10 % Wachstum der immer geladenen Byte. Jeder bekommt im letzten Schritt seine eigene Zeile. Vorher `.\scripts\dev\backlog_show.ps1` lesen: Steht der Fund dort schon offen, entsteht keine zweite Zeile. Gedächtnis-Funde nennen die Notiz, nie ihren Inhalt.
