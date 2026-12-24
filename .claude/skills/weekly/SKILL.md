---
name: weekly
description: Der Wochen-Bericht, nur lesend – Fehler im Betrieb, neue Versionen und Sicherheits-Updates, Persönliches im öffentlichen Repo; monatlich dazu Kosten, Rückblick, Anthropic-Abgleich. Montags geplant oder auf Zuruf „Wochenbericht“, „was ist aufgefallen“, „Audit“.
---

# Wochen-Bericht (`/weekly`)

Er ändert nichts: kein Commit, Push, Neustart oder Update, keine bezahlte Suite.

- **Privat:** nur als privates Artefakt „Wochenbericht KW <nn>“, nie im Repo. Zugangsdaten und Hostnamen nirgends, Live-Werte nur im Artefakt, persönliche Funde nur als Datei, Zeile und Art.
- **Live-System nur lesend:** `.\scripts\live_read.ps1` (`-SqlFile <datei>`, `-Usage`), Zugang aus der `.env` des Haupt-Checkouts. Jede SQL-Datei beginnt mit `SET default_transaction_read_only = on;`. Gesperrtes: in den Bericht.
- **Lesearbeit** macht `Explore`; die schwersten Funde selbst nachprüfen.

## Jede Woche

1. **Betrieb, letzte 7 Tage** (bei neuer Version davor und danach getrennt):
   - `lifeagents doctor`, laufende Container;
   - Fehlerläufe je Workflow aus `public.execution_entity`, mit `"deletedAt" IS NULL`; wartende Läufe älter als ein Tag;
   - Gespräche (`agent.%_chat_memory`): falscher Agent, abgebrochene Karte, unnötige Rückfrage, Nutzer korrigiert den Bot.
2. **Bausteine:** gepinnte Versionen aus `provisioning/provision.sh`, `provisioning/compose/compose.yml`, `FROM`-Zeilen und `provisioning/desktop/*/Cargo.toml` gegen die offiziellen Versionsseiten. Sicherheits-Updates zuerst: Treffen sie uns? Bei n8n die Versionsnotizen gegen unsere Nutzung lesen. Unter 7 Tagen nur nennen.
3. **Persönliches im Netz:** `git fetch origin --tags --prune`, `.\scripts\refresh_privacy_denylist.ps1`, `.\scripts\privacy_lint.ps1`, `.\scripts\owner_fact_lint.ps1`. Dann liest `privacy-reader` (Modus Bestand, mit Steckbrief) alles Neue auf `origin` seit dem Stand in `.local/privacy_deep_review_state.json`: Commits einzeln, Tags, Versionstexte, Anfragen und Kommentare (`.\scripts\dev\github_public.ps1`). Je Lauf höchstens 300 KB, ohne erzeugte Dateien. Stand dort merken. Fund: `/merge`, Notfall.
4. **Unordnung im Haupt-Checkout** zählen: `.claude/plans/`, `.claude/sprint/` und `.local/`, Wunschliste, verwaiste Arbeitsordner, `max_files` in `size_budget.json`; gegen den letzten Bericht.

## Im ersten Lauf des Monats dazu

1. **Persönliches, ganzer Stand:** `git archive origin/main` in den Scratchpad entpacken und nach Ordnern lesen lassen, auch Bilder, gebaute Seite, Texte des Verlaufs.
2. **Kosten des Vormonats:** Formel aus `R__fn_get_llm_cost_report.sql` für ganze Monate: Summe, je Agent, Cache-Trefferquote, Änderung zum Monat davor. Fund: `max(ts)` in `core.llm_usage` älter als ein Tag.
3. **Rückblick,** aus eingespielten Anfragen: Was ging trotz Prüfung schief, welcher Schritt hätte es finden müssen? Wo ließ der Owner nachbessern? Passte die Denk-Stufe? Welche Prüfung (*What each check found*, GitHub-Läufe) fand echte Fehler, welche nur Doppeltes, welche zu spät? Fünf Anfragen ohne Fund: Streichen vorschlagen, nie bei Datenschutz und Sperren. Höchstens ein Vorschlag.

## Abgleich mit Anthropic (monatlich und bei neuem Claude-Modell)

`code.claude.com/docs` (best-practices, model-config, changelog) gegen alle CLAUDE.md, Regeln, Skills und Agenten lesen, dazu Skill `claude-api` mit `prompt-audit`. Ihre Empfehlung ist der Maßstab. Dem Owner vorschlagen: Neues, Abweichungen ohne belegten Grund, Doppeltes, Widersprüche. Datenschutz und Sperren bleiben.

Nur auf Zuruf „Audit“: [audit.md](audit.md).

## Bericht

Oben drei Sätze: läuft es, was ist neu, was eilt. Dann höchstens fünf Punkte für den Owner, je mit Folge und Empfehlung; Rest eingeklappt. Am Ende: Ungeprüftes und je Punkt der Startsatz für eine neue Session.

Je dringendem Punkt eine Zeile in die Wunschliste: `.\scripts\dev\backlog_add.ps1 -Quelle weekly -Text '<ein Satz>' -Bericht '<link>'`, eilig nur bei Betriebs-Schaden (`-Eilig schaden`) oder Persönlichem im Netz (`-Eilig oeffentlich`). Titel der Session: `🔔 Wochenbericht <TT.MM.>: <Kern>`. Auch ein gescheiterter Lauf ist eine Zeile.
