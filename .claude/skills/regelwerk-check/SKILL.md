---
name: regelwerk-check
description: Monatliche Routine – prüft CLAUDE.md-Dateien, Regeln, Skills, Hook-Texte und Agenten auf Veraltetes, Doppeltes und Widersprüche, schlägt höchstens drei Änderungen und eine Verdichtung mit Byte-Bilanz vor. Ändert nichts, Bericht als privates Artefakt. Auf Zuruf „Regelwerk prüfen“.
---

# Regelwerk-Check (`/regelwerk-check`)

Das Regelwerk der Entwicklungs-Sessions wächst mit jedem Sprint: Root- und Sub-`CLAUDE.md`, `.claude/rules/`, Skills, Agenten, Texte in `.claude/hooks/`, `docs/reference/sessions.md`. Veraltete, doppelte oder widersprüchliche Sätze kosten jede Session Kontext und führen zu Fehlern. `/doctor` darf nur der Owner tippen; diese Routine nutzt die gleichwertige Prüfung des Skills `claude-api` (`prompt-audit`).

## Harte Grenzen

- Nur lesen: keine Repo-Datei ändern, kein Commit, keine Suite, kein Container, kein bezahlter Lauf. Der Vorschlags-Diff des Audits bleibt im Bericht.
- Jede Aussage nennt Datei und Zeile. Was nicht geprüft wurde, steht unter „Nicht geprüft“.
- Der Bericht ist privat (Artefakt, nicht teilen), nie im Repo. Keine Werte, Namen, Session-IDs oder Stand-Datei-Inhalte wiederholen.

## Kosten-Politik

Ein Sonnet-Unteragent (`Explore`) erstellt die Bestandsliste (Schritt 2). Auswertung, Auswahl und Bericht machst du selbst.

## Ablauf

1. **Letzter Bericht:** Artefakt `Regelwerk-Check <Datum>` (`Artifact`-Liste) lesen, Karten und Zahlen sind die Vergleichsbasis. Keiner da: Dieser Lauf ist die Basis.
2. **Bestand:** je Datei Byte, ob sie immer lädt (Root- und Sub-`CLAUDE.md`, Regeln nach Pfad-Muster, Skill-Beschreibungen) oder bei Bedarf (Skill-Text, `docs/reference/`). Summe der immer geladenen Byte gegen den letzten Bericht.
3. **Audit:** Skill `claude-api` mit Argument `prompt-audit` für den Umfang oben. Nicht-interaktiv: Annahmen stehen im Bericht.
4. **Eigene Prüfungen:** (a) Regeln, die ein Hook, Lint oder Skill schon erzwingt und trotzdem als Prosa in einer `CLAUDE.md` stehen; (b) Verweise auf Dateien, Skripte, Skills oder Abschnitte, die es nicht gibt (Glob/Grep); (c) Stellen, die sich widersprechen; (d) Skills, deren Beschreibung den Auslöser nicht nennt; (e) geplante Aufgaben, deren Wrapper dem Skill widerspricht.
5. **Verdichtung vorschlagen:** Liegt eine `CLAUDE.md` weniger als 5 % unter ihrer Grenze (`doc_lint` 9), eine Tabelle: Satz, Grund (doppelt: zweite Adresse; erzwungen: Hook oder Lint mit Beleg; veraltet), Byte vorher und nachher, gemessen statt geschätzt. Eine Grenze anzuheben ist nie ein Vorschlag. Streichen aus der Root-`CLAUDE.md` braucht nach dem Owner-Wort den Vermerk `decke` für genau diese Zeilen (`scripts/ratchet_guard.ps1` nennt den Aufruf). Byte, die ein Skill spart, sind Kontext nur beim Aufruf; kein Text wandert deshalb in ein Dokument, das dann jeder Lauf mitlesen müsste.
6. **Auswählen:** höchstens drei Karten, nach Wirkung sortiert. Je Karte Befund mit Datei:Zeile, Maßnahme in einem Satz, Ziel-Adresse, Aufwand klein/mittel/groß. Offene Karten des letzten Berichts einmal als „offen seit <Datum>“.

## Bericht

Privates Artefakt `Regelwerk-Check <Datum ISO>`, einfache deutsche Sprache: Kurzfazit in zwei Sätzen · Karten · Verdichtung · „offen seit“ · Zahlen-Tabelle für den nächsten Vergleich (immer geladene Byte gesamt und je Datei-Art, Anzahl Skills/Regeln/Hooks, Audit-Funde nach Sicherheit) · tote Verweise · Nicht geprüft · Tipp, `/doctor` einmal selbst zu tippen. Kein Knopf: Schreibe den Satz, den der Owner sagt, z. B. „Setze Karte 1 aus dem Regelwerk-Check vom <Datum> um“. Link, Karten als nummerierter Klartext und eine Drei-Satz-Kurzfassung gehen in die Antwort.

Ein Befund ist: mindestens eine Karte, ein toter Verweis oder mehr als 10 % Wachstum der immer geladenen Byte. Danach der gemeinsame Schlussschritt (`docs/reference/sessions.md` *Geplante Aufgaben*).
