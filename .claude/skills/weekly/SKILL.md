---
name: weekly
description: Der Wochen-Bericht, nur lesend – Fehler im Betrieb, neue Versionen und Sicherheits-Updates, Persönliches im öffentlichen Repo; einmal im Monat dazu Kosten, Rückblick und Regeltexte. Für die geplante Aufgabe am Montag oder auf Zuruf „Wochenbericht“, „was ist aufgefallen“, „Audit“.
---

# Wochen-Bericht (`/weekly`)

Ein Bericht statt vieler. Er ändert nichts: kein Commit, kein Push, kein Neustart, kein Update, keine bezahlte Suite.

- **Privat:** nur als privates Artefakt „Wochenbericht KW <nn>“, nie im Repo. Zugangsdaten und Hostnamen stehen nirgends, Live-Werte nur im Artefakt, persönliche Funde nur als Datei, Zeile und Art.
- **Live-System nur lesend:** `.\scripts\live_read.ps1` (`-SqlFile <datei>`, `-Usage`), Zugang aus der `.env` des Haupt-Checkouts. Jede SQL-Datei beginnt mit `SET default_transaction_read_only = on;`. Wird ein Zugriff gesperrt: nicht umgehen, in den Bericht schreiben.
- **Lesearbeit** machen Unteragenten (`Explore`, je Teil einer); du prüfst die schwersten Funde selbst nach.

## Jede Woche

1. **Betrieb, letzte 7 Tage** (nach einer neuen Version getrennt davor und danach):
   - `lifeagents doctor` und laufende Container;
   - Fehlerläufe je Workflow aus `public.execution_entity`, immer mit `"deletedAt" IS NULL`; wartende Läufe älter als ein Tag;
   - Gespräche (`agent.%_chat_memory`): falscher Agent, abgebrochene Karte, unnötige Rückfrage, Nutzer korrigiert den Bot.
2. **Bausteine:** gepinnte Versionen aus `provisioning/provision.sh`, `provisioning/compose/compose.yml`, den `FROM`-Zeilen und `provisioning/desktop/*/Cargo.toml` gegen die offiziellen Versionsseiten. Sicherheits-Updates zuerst, mit der Frage: Trifft uns das? Bei n8n die Versionsnotizen gegen unsere Nutzung lesen. Jünger als 7 Tage nur nennen.
3. **Persönliches im Netz:** `git fetch origin --tags --prune`, `.\scripts\refresh_privacy_denylist.ps1`, `.\scripts\privacy_lint.ps1`, `.\scripts\owner_fact_lint.ps1`. Dann liest `privacy-reader` (Modus Bestand, mit Steckbrief) alles Neue auf `origin` seit dem Stand in `.local/privacy_deep_review_state.json`: Commits einzeln, Tags, Versionstexte, Anfragen und Kommentare (`.\scripts\dev\github_public.ps1`). Höchstens 300 KB je Lauf, erzeugte Dateien weglassen. Danach den Stand dort merken. Fund: `/merge`, Abschnitt Notfall.

## Im ersten Lauf des Monats dazu

1. **Persönliches, ganzer Stand:** `git archive origin/main` in den Scratchpad entpacken und nach Ordnern lesen lassen, auch Bilder, gebaute Seite und alle Texte des Verlaufs.
2. **Kosten des Vormonats:** Formel aus `R__fn_get_llm_cost_report.sql` für ganze Monate: Summe, je Agent, Trefferquote des Zwischenspeichers, Änderung zum Monat davor. Ist `max(ts)` in `core.llm_usage` älter als ein Tag, läuft der nächtliche Import nicht: selbst ein Fund.
3. **Rückblick,** aus den eingespielten Anfragen: Was ging trotz Prüfung schief, und welcher Schritt hätte es finden müssen? Wo musste der Owner nachbessern lassen? Wie lange dauerte es vom Wunsch bis zum Update? Dazu die Zahl der Werkzeug- und Regel-Dateien heute und vor einem Monat (`scripts/build/size_budget.json`). Höchstens ein Vorschlag.
4. **Regeltexte:** Skill `claude-api` mit `prompt-audit` über CLAUDE.md-Dateien, Regeln, Skills und Agenten: Veraltetes, Doppeltes, Widersprüche. Nennen, was weg kann.

Auf Zuruf „Audit“ prüft [audit.md](audit.md) einen Bereich gründlich; das kostet viel Kontingent, darum nie von selbst.

## Bericht

Oben drei Sätze: läuft es, was ist neu, was ist dringend. Dann höchstens fünf Punkte, die den Owner angehen, je mit Folge und Empfehlung; alles Weitere eingeklappt. Am Ende, was nicht geprüft wurde, und der Satz, mit dem er einen Punkt in einer neuen Session startet.

Je dringendem Punkt eine Zeile in die Wunschliste: `.\scripts\dev\backlog_add.ps1 -Quelle weekly -Text '<ein Satz>' -Bericht '<link>'`, eilig nur bei Schaden im Betrieb (`-Eilig schaden`) oder Persönlichem im Netz (`-Eilig oeffentlich`). Titel der Session: `🔔 Wochenbericht <TT.MM.>: <Kern>`. Scheitert der Lauf, ist das selbst die Zeile.
