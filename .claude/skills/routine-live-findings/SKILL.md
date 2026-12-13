---
name: routine-live-findings
description: Wöchentliche Routine – liest nur lesend auf dem Live-System Gespräche, Fehler-Alerts und n8n-Fehler der letzten 7 Tage, listet Fehlrouten, Abbrüche und Rückfragen, schlägt Backlog-Punkte vor. Bericht als privates Artefakt. Nutzen für den Wochenlauf oder auf Zuruf „was ist live aufgefallen“.
---

# Befunde der Woche (`/routine-live-findings`)

Rahmen (Grenzen, Bericht, letzter Schritt): `/routine-common`. Grundsatz „Agenten schlagen vor, der Nutzer bestätigt“: Du liest und berichtest, du änderst nichts. Der Owner verbessert diesen Skill, wenn der Bericht nicht passt.

## Harte Grenzen

- **Nur lesend** auf dem Live-System: kein `INSERT/UPDATE/DELETE`, kein n8n-Stop, kein Neustart, kein `lifeagents update`. Jede SQL-Sitzung beginnt mit `SET default_transaction_read_only = on;`, API-Aufrufe sind nur GET. Eine nötige Änderung ist ein Vorschlag im Bericht, nie eine Aktion.
- **Der Bericht enthält private Daten** (Gesprächsinhalte, Beträge, Namen) und kommt deshalb nie ins Repo: keine Datei im Repo, kein Commit. Ablage nur als privates Artefakt (`Artifact`-Tool, Standard = privat, nicht teilen) oder als privates Dokument im Konto des Owners. Das Repo ist öffentlich.
- **Zugang** (Host, Nutzer, Schlüssel) steht in der `.env` des Haupt-Checkouts (`LIVE_INSTANCE_HOST`, `LIVE_INSTANCE_USER`, `LIVE_INSTANCE_SSH_KEY`; Worktrees haben keine `.env`; `DEV_INSTANCE_*` ist die stillgelegte Entwickler-Instanz und hier tabu, fehlt `LIVE_INSTANCE_*`, den Owner bitten, nicht auf `DEV_*` ausweichen). Nie in den Bericht oder in eine Nachricht schreiben. Rezept: SQL in eine Datei im Scratchpad (LF, ohne BOM), dann `.\scripts\live_read.ps1 -SqlFile <datei>`; es prüft vorher, dass der Verbund läuft (*Befehle im Docker-Verbund*). Lesende Zugriffe zum Untersuchen erlaubt der Owner dauerhaft (`docs/reference/sessions.md` *Stehende Owner-Freigaben*). Blockt der Berechtigungs-Klassifizierer trotzdem, nicht umgehen: den Owner um Freigabe bitten.
- Ausführung nur über das PowerShell-Tool (Root-`CLAUDE.md` *Scripts*), Remote-Skripte ASCII.

## Befehle im Docker-Verbund

`.\scripts\live_read.ps1 -Runtime` gibt `compose` aus, wenn der Container `lifeagents-master` auf dem Ziel läuft, sonst Exit 1 mit Grund. SQL und Mitschrift gehen immer über das Skript (`-SqlFile`, `-Usage`), nie über ein eigenes ssh-Rezept. Für die übrigen lesenden Befehle der Schritte gilt (Ziel per `ssh`, Zugang wie oben):

| Schritt | Befehl |
|---|---|
| Gesundheit | `docker exec lifeagents-master lifeagents doctor`, `docker ps --filter label=io.lifeagents.install=lifeagents --format '{{.Names}} {{.Status}}'` |
| Fehler-Alerts (Container-Log) | `docker logs --since 168h lifeagents-n8n` und `lifeagents-gateway`, nach `error` filtern |
| flatted-Parser (Ausführungsdaten) | im Container `lifeagents-n8n` (`node -e` per `docker exec`); Pfad dort per `require.resolve('flatted')` finden (Ort je Image-Stand; stimmt er nicht, die Zeile hier korrigieren) |

Zustand mit `docker exec` bleibt lesend (`docker logs`, `docker ps`, `doctor`); `docker restart`, `compose`, `stack` und `lifeagents update` bleiben tabu.

## Kosten-Politik

Die Fleißarbeit machen Sonnet-Unteragenten (`Explore`): Server-Abfragen, Log- und Gesprächs-Lesen, Zählen. Sie liefern dir verdichtete Tabellen und Fundlisten mit Beleg; du bewertest nur, gewichtest und schreibst den Bericht. Ein Unteragent je Themenblock (Schritte 1–3 = Server-Zustand, 4–5 = Gespräche) reicht.

## Ablauf

Zeitraum = letzte 7 Tage bis jetzt. Fakten sammeln, dann auswerten.

1. **Gesundheit:** `lifeagents doctor` (lesend) und die Dienste (Befehle: Tabelle oben); Auffälliges in einem Satz.
2. **Ausführungsfehler:** n8n-Tabellen mit Präfix `public.` (`public.execution_entity`, `public.workflow_entity`). **Immer `"deletedAt" IS NULL`** (n8n löscht nicht gespeicherte Läufe weich; sonst falscher Alarm). Je Workflow: Anzahl `status = 'error'` und `crashed`, erster/letzter Zeitpunkt, Fehlermeldung (Ausführungsdaten sind flatted-JSON: parsen mit node + `flatted`, Ort in der Tabelle oben). Dazu `status = 'waiting'` älter als 1 Tag (liegengebliebene Bestätigungskarten) — nur zählen, nicht stoppen.
3. **Fehler-Alerts:** Jeder Fehlerlauf löst `core.sub_error_notify` aus (Telegram-Alarm an den Owner); es gibt keine eigene Alarm-Tabelle. Ersatz: die Fehlerläufe aus Schritt 2 gelten als Alarme; zusätzlich die Fehlerzeilen der Dienst-Protokolle (Tabelle oben; zusammenfassen, nicht roh einfügen).
4. **Gespräche:** Chat-Gedächtnis-Tabellen entdecken (`information_schema.tables`, Muster `agent.%_chat_memory`; Spalten nicht raten, erst ansehen). Je Agent: Anzahl Gespräche/Nachrichten, Verteilung über die Woche. Die Gesprächsinhalte nur so weit lesen, wie Schritt 5 es braucht.
5. **Auffälligkeiten in den Gesprächen** (Liste je Fund: Agent, Tag, ein Satz, keine Beträge/Namen, die der Sache nicht dienen):
   - **Fehlrouten:** der Router (Orchestrator) schickt an den falschen Spezialisten, oder ein Spezialist antwortet „dafür gibt es kein Tool“ / „not yet available“, obwohl ein anderer Agent es kann.
   - **Abbrüche:** Bestätigungskarte nie getippt oder abgelehnt (`cancelled`), Antwort fehlt, `max_call_depth`, Timeout, Wiederholung derselben Frage.
   - **Rückfragen:** der Bot fragt nach etwas, das er selbst hätte nachschlagen oder vorschlagen können (Grundsatz „Agenten denken mit“); der Nutzer korrigiert den Bot.
6. **Kosten-Ausreißer** nur erwähnen, wenn sie zu einem Fund passen (Details macht `/routine-costs`).
7. **Privacy-Liste auffrischen:** `.\scripts\refresh_privacy_denylist.ps1` (nur lesend, schreibt nur nach `.local/`, nennt nie Werte). Eine Treffer-Meldung des Skripts gehört als Fund in den Bericht, nur mit Datei und Zeile.

## Nach einer neuen Version

Erschien im Zeitraum eine Version (`.\scripts\dev\github_public.ps1 -Path releases`), nennt das Kurzfazit sie, und Fehlerläufe und Alarme seit dem Update stehen getrennt von den älteren. Ein Fehler, der seitdem Schaden macht, ist eilig.

## Bericht

Privates Artefakt, Titel `Befunde KW <nn>`, einfache deutsche Sprache (Fachbegriffe in Klammern), Aufbau:

1. **Kurzfazit** (3 Sätze: läuft es, was ist neu, was ist dringend).
2. **Zahlen:** Gespräche, Fehlerläufe je Workflow, liegengebliebene Karten.
3. **Funde** als Tabelle: Art (Fehlroute/Abbruch/Rückfrage/Fehler), wo, was, Folge für den Nutzer. Ein Fund, der ein neuer Testfall werden sollte, trägt die Markierung Testfall und nennt in einem Satz die zu prüfende Eigenschaft. Live-Werte bleiben im privaten Bericht; der Owner gibt markierte Funde für `/build-tests` frei, und weiter geht nur dieser eine Satz zur Eigenschaft.
4. **Backlog-Vorschläge:** je Vorschlag Problem, Beleg (Anzahl/Tage, ohne private Werte), grobe Lösungsrichtung, Dringlichkeit. Die einzelnen Vorschläge nimmt eine Session erst auf das Wort des Owners ins private Backlog; die eine Zeile aus dem letzten Schritt verweist nur auf den Bericht. Das Artefakt ist eine statische Seite ohne Knopf: Schreibe am Ende den Satz, den der Owner in einer neuen Sitzung im Repo sagt (z. B. „Nimm die Vorschläge 1 und 3 aus dem Bericht Befunde KW <nn> ins Backlog auf“), und nummeriere die Vorschläge, damit er einzelne auswählen kann. Nie „mit deinem OK passiert X“ als Knopf-Ersatz schreiben.
5. **Nicht geprüft** (was fehlte oder nicht erreichbar war), ehrlich.

Link zum Artefakt als Ergebnis ausgeben; keine Zahlen oder Gesprächsinhalte in die Chat-Antwort kopieren, die Kurzfassung genügt.

## Befund

Mindestens ein Fehler oder eine fehlgeschlagene Ausführung, oder mindestens ein Backlog-Vorschlag. Der Kern nennt die Zahl der Fehlerläufe, die Zahl der Vorschläge und das Dringlichste.
