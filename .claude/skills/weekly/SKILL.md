---
name: weekly
description: Der Wochen-Bericht, nur lesend – Fehler im Betrieb, neue Versionen und Sicherheits-Updates, Persönliches im öffentlichen Repo; monatlich dazu Kosten, Rückblick, Anthropic-Abgleich. Montags geplant oder auf Zuruf „Wochenbericht“, „was ist aufgefallen“, „Audit“.
---

# Wochen-Bericht (`/weekly`)

Nur lesen: kein Commit, Push, Neustart, Update, keine bezahlte Suite.

- **Privat:** nur als privates Artefakt „Wochenbericht KW <nn>“, nie im Repo. Zugangsdaten und Hostnamen nirgends, Live-Werte nur im Artefakt, persönliche Funde nur als Datei, Zeile und Art.
- **Live-System nur lesend:** `.\scripts\live_read.ps1` (`-SqlFile <datei>`, `-Usage`), Zugang aus der `.env` des Haupt-Checkouts. Jede SQL-Datei beginnt mit `SET default_transaction_read_only = on;`. Gesperrtes: in den Bericht.
- **Lesearbeit** macht `Explore`; schwerste Funde selbst prüfen.

## Jede Woche

1. **Betrieb, letzte 7 Tage** (neue Version: davor/danach getrennt):
   - `lifeagents doctor`, laufende Container;
   - Fehlerläufe je Workflow aus `public.execution_entity`, mit `"deletedAt" IS NULL`; wartende Läufe älter als ein Tag;
   - Gespräche (`agent.%_chat_memory`): falscher Agent, abgebrochene Karte, unnötige Rückfrage, Nutzer korrigiert.
2. **Bausteine:** gepinnte Versionen aus `provisioning/provision.sh`, `provisioning/compose/compose.yml`, `FROM`-Zeilen und `provisioning/desktop/*/Cargo.toml` gegen die Hersteller. Sicherheits-Updates zuerst: Treffen sie uns? Bei n8n die Versionsnotizen gegen unsere Nutzung lesen. Unter 7 Tagen nur nennen.
3. **Persönliches im Netz:** `git fetch origin --tags --prune`, `.\scripts\refresh_privacy_denylist.ps1`, `.\scripts\privacy_lint.ps1`, `.\scripts\owner_fact_lint.ps1`. Dann liest `privacy-reader` (Modus Bestand, mit Steckbrief) alles Neue auf `origin` seit dem Stand in `.local/privacy_deep_review_state.json`: Commits einzeln, Tags, Versionstexte, Anfragen, Kommentare (`.\scripts\dev\github_public.ps1`). Je Lauf höchstens 300 KB, ohne erzeugte Dateien. Stand dort merken. Fund: `/merge`, Notfall.
4. **Unordnung im Haupt-Checkout** zählen: `.claude/plans/`, `.claude/sprint/` und `.local/`, Backlog, verwaiste Arbeitsordner; gegen den letzten Bericht.

## Im ersten Lauf des Monats dazu

1. **Persönliches, ganzer Stand:** `git archive origin/main` im Scratchpad entpacken, nach Ordnern lesen lassen, auch Bilder, gebaute Seite, Verlaufstexte.
2. **Kosten des Vormonats:** Formel aus `R__fn_get_llm_cost_report.sql` für ganze Monate: Summe, je Agent, Cache-Trefferquote, gegen den vorigen. Fund: `max(ts)` in `core.llm_usage` älter als ein Tag.
3. **Rückblick:** Was ging trotz Prüfung schief, wo ließ der Owner nachbessern, welcher Schritt hätte es finden müssen? Ursachen nach den Fragen in `reviewer` zählen. Welche Prüfung (*What each check found*, GitHub-Läufe) fand Echtes, nur Doppeltes, zu spät? Fünf Anfragen ohne Fund: Streichen vorschlagen, nie bei Datenschutz und Sperren.
4. **Tempo:** Zeit bis zum Update; Median der Commits (`COMMIT OK … (<n> s)` in Session-Protokollen, je Hash einmal) gegen den Vormonat; Befunde von `gate_timing_report.ps1`. Aus 3 und 4 höchstens ein Vorschlag.
5. **Fehlersuche:** reihum ein Bereich nach `audit.md`, ~1 Stunde; im Bericht nennen.

## Abgleich mit Anthropic (monatlich + neues Modell)

`code.claude.com/docs` (best-practices, model-config, changelog) gegen alle CLAUDE.md, Regeln, Skills und Agenten lesen, dazu Skill `claude-api` mit `prompt-audit`. Maßstab: ihre Empfehlung. Vorschlagen: Neues, grundlose Abweichungen, Überflüssiges, Widersprüche. Datenschutz und Sperren bleiben.

Zuruf „Audit“: `audit.md`.

## Bericht

Oben: läuft es, was ist neu, was eilt. Dann höchstens fünf Punkte, je mit Folge und Empfehlung; Rest eingeklappt. Am Ende: Ungeprüftes, je Punkt Startsatz für eine Session.

Dringendes und ein gescheiterter Lauf je als Zeile ins Backlog: `.\scripts\dev\backlog_add.ps1 -Quelle weekly -Text '<ein Satz>' -Bericht '<link>'`, `-Eilig schaden` nur bei Betriebs-Schaden, `-Eilig oeffentlich` bei Persönlichem im Netz. Session-Titel: `🔔 Wochenbericht <TT.MM.>: <Kern>`.
