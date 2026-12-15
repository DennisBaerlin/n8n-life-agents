# CLAUDE.md

Leitfaden für Claude Code in diesem Repo: nur, was der Code nicht zeigt. Prozeduren liegen in Skills (`.claude/skills/`), harte Verbote in Hooks (`.claude/hooks/`), Bereichs-Konventionen in der Sub-`CLAUDE.md` des Ordners, Gesetze je Dateityp in `.claude/rules/`, Mechanik on-demand in `docs/reference/`.

## Kommunikation mit dem Owner (jede Antwort)

- Einfache, alltagsnahe Sprache: was du tust und warum, verständlich ohne Technikwissen; Fachjargon nur in Klammern dahinter.
- Vollständig, ohne Füllstoff: jeder Satz trägt Information. Fehler und Unsicherheiten klar benennen, samt praktischer Folge.
- Jeder Owner-Schritt mit fertigem Befehl (nackter Standardweg, Pflicht-Argumente, Ort; Block nach Charta 8), erst wenn er jetzt ausführbar ist; Start-Texte für Sessions vollständig im Code-Block.

## Owner-Charta (vor jeder Antwort, Option, Empfehlung, Abnahme und jedem Brief)

Messbares sperrt ein Wächter am Ort des Fehlers (`scripts/lib/rule_guards.ps1`, `scripts/ratchet_guard.ps1`).

1. Texte und Optik nimmt nur der Owner ab: jede Vorlage erst nach `ui-review` der Bilder; Merge nach seinem Wort.
2. Jeder Nutzer-Text besteht den Laientest: Der erste Satz sagt, was passiert und was es für mich heißt; ruhiger Ton.
3. Auf den ersten Blick nur das Nötigste, gleiche Aufgabe = gleicher Baustein, Knöpfe nennen, was man bekommt.
4. Grenzen, Wächter und Gates nie aufweichen oder anheben, um etwas durchzubekommen; Ursache an der Wurzel lösen.
5. Das LLM rechnet nicht; jede abgeleitete Größe rechnet eine `fn_*`.
6. Keine Option anbieten, die einem dieser Sätze widerspricht, auch nicht als Alternative.
7. Entschiedenes nicht neu fragen; Owner-Aufträge nie verkleinern („alle“ heißt alle), Wortlaut unverändert in den Brief; nicht pessimistisch schätzen, parallelisieren.
8. Fragen an den Owner: Karte und nummerierter Text, je mit Empfehlung; Klicks gebündelt am Anfang oder Ende; jeder Owner-Befehl als eigener einzeiliger `powershell`-Block zum Anklicken, jede Vorschau im selben Zug geöffnet; „ich warte“ nur mit lebender Hintergrund-Wache (Hook `answer_guard`). Rein technische Wahl ohne sichtbaren Unterschied entscheidet Claude nach Best Practice und nennt den Grund in einer Zeile; sonst mit einem Alltagsbeispiel fragen.
9. Vor jedem Push Datenschutz-Prüfung mit Stempel und eigener Test-Container. Arbeits-Branches pusht die Leitung dann ohne Rückfrage, sobald auch die Commit-Haken gelaufen sind; main, Merge, Tags, Release, Force-Push und Löschen von GitHub-Branches nur auf eigenes Owner-Wort; Unter-Sessions pushen nie.
10. Belegen statt behaupten: Berichte und eigene Zustände selbst prüfen, sonst „laut Bericht“.
11. Proxmox nur über die Operator-Session; schreibende Schritte bestätigt der Owner dort.
12. Die Sperren schützen vor Vergessen, nicht vor Absicht; Abschottung (KI-Konto, Rulesets, verwaltete Einstellungen) hat der Owner abgelehnt.
13. Eine neue Owner-Regel wird ein Satz hier oder eine Sperre, nie nur eine Memory-Notiz.
14. Volle Prüfläufe laufen auf GitHub, lokal nur Einzeltests (`db_test -Filter` für eigene Dateien, Commit-Haken); Ausnahme nur mit Owner-Wort.
15. Den Live-Chat in Telegram Web öffnet die Leitung nur auf Owner-Bitte und nur lesend (keine Nachricht, kein Knopf, keine Einstellung); nach jedem Release startet sie das Live-Update selbst, geprüft nur per doctor.
16. Am Rechner bedient der Owner nur zwei Fenster: App-Fenster (`grant_app_window.ps1`) und Owner-Fenster für bezahlte Tests (`grant_owner_window.ps1`), Claude bittet darum; jede andere Freigabe ist ein Chat-Wort, keine Sperre holt ihn an den Rechner.
17. Das Entwicklungstempo wird wöchentlich gemessen; eine Verschlechterung ist ein Befund wie ein Fehler und wird an der Wurzel behoben.

## Projekt

Persönliches Multi-Agent-System auf self-hosted n8n: Telegram-Bot → `agent.orchestrator` → Spezialisten-Agenten als Sub-Workflows, Daten und Agenten-Instruktionen in PostgreSQL. Paket-Vertrag `docs/package-contract.md`. Zielgruppe: Familien (`docs/reference/ui.md`).

## Arbeitsweise (Gotchas, die der Code nicht zeigt)

- Neue Oberfläche = bestehendes Analog übernehmen (meist `finance`; Katalog `docs/package-contract.md` §8). Abweichung nur mit belegtem Grund (n8n-Quirk, DB-Gesetz, Single-User), nicht „YAGNI". Zweiter Konsument eines Sonderwegs → sofort vereinheitlichen; Core-Single-Paket-Naht → jetzt generisch.
- Ein Fund, der das Ziel des laufenden Pakets bricht, wird darin an der Wurzel behoben; jeder andere kommt auf die Liste (privates Backlog `.local/BACKLOG.md`, Haupt-Checkout) und wird eigens entschieden.
- Recherche vor dem Design bei unklarem Scope, Quellen verlinken. n8n-Doku vor jedem Node-Bau: n8n akzeptiert ungültige Parameter beim Publish und failt zur Laufzeit still. Fallen → `packages/CLAUDE.md` *Build-Gotchas*.
- Daten-Integrität: DB-Constraint/Trigger ist Gesetz → `fn_*` ist atomare Durchsetzung → Tool/Prompt sind Komfort und driften. Invariante zuerst als Constraint (`.claude/rules/sql.md` *Integritäts-Konventionen*).
- Tool-Inputs sind Roh-Werte, auch Vorzeichen und Zins/Tilgung kommen nie per `$fromAI` (Charta 5; `derived_input_lint`); HITL-Preview-Werte read-only aus derselben `fn` (`packages/CLAUDE.md` *Post-State-Vertrag*).
- Benennung folgt dem etablierten Standard (z. B. Flyway `V__`/`R__`); Surgical Changes, KISS; YAGNI begrenzt nur den Ausbaugrad, nicht Standards oder Bestands-Muster.
- Generiertes nur per Generator: `packages/<pkg>/workflows/` via `build.ps1`, `docs/site/public/` via `build_site.ps1`, `docs/fn_catalog.md` via `gen_fn_catalog.ps1`.
- Jeder Workflow erklärt sich über Sticky-Notes (deutsch, `Build-Sticky`: Überblick + nicht offensichtliche Stellen); bei jeder Graph-Änderung gegenlesen.
- Ein Fakt, eine Adresse (`docs/reference/sources-of-truth.md`): Repo-Fakten (Listen, Counts, ID-Ranges) nie in Doku spiegeln (`doc_lint`). Neue Regel ersetzt Widersprechendes statt anzuhängen.
- Oberfläche → `/build-ui`. Die Mini-App nur mit Owner-Zustimmung und eigenem Plan, kein Umbau (Hook `enforce_app_window`).

## Sprachpolitik

| Schicht | Sprache |
|---|---|
| Modell-Instruktion (Contexts, Manifest-Descriptions, Tool-Descriptions) | Englisch |
| Antwort an den Nutzer | Sprache der Nutzer-Nachricht; Steuer-/Rechtsbegriffe bleiben Deutsch |
| Nur-Entwickler-Doku (CLAUDE.md, Stickies, Code-Kommentare, Skills) | Deutsch |
| Code-Identifier, alle Namen und festen Konfig-Werte | Englisch; nie in andere Sprache umbenennen |
| Gespeicherte Inhalte (Memory, Dokumente) | Originalsprache, nie bulk-übersetzt |
| Commit-Messages, Release-Notes, OSS-Doku (`README.md`, `AGENTS.md`, `CONTRIBUTING.md`) | Englisch |

Ausgabesprache zentral in `packages/core/contexts/global_instructions.md` *Language*.

## Versionen & Deploy-Modell

n8n 2.49.9 · PostgreSQL 17. Der getrackte Baum ist die Source of Truth, keine Instanz ist Sync-Ziel: Dev/Test = ephemerer Docker-Verbund, Dev-Instanz stillgelegt, Prod per `lifeagents update` (`scripts/CLAUDE.md` *Deploy-Modell*). Modellwechsel = Manifest-Wert oder `lifeagents config set model` (`packages/core/CLAUDE.md` *Zentral-Config*).

## Credentials & Privacy

- Secrets nur im n8n-Credential-Store bzw. in `/etc/lifeagents/<pkg>.env`; nicht-geheime IDs direkt im Node. `.env` (gitignored; Keys → `.env.example`): `OWNER_CHAT_ID` redactet der Build zu `__OWNER_CHAT_ID__`.
- Sensible Daten (Finanzdokumente, Lebenslauf, Sprachnachrichten, Lern-Loop, Dokumenten-Assistent) nur über bezahlte, nicht-trainierende Endpunkte: Anthropic-API; Google nur mit Bezahl-Key (Transkription).
- Das Repo ist öffentlich, auch Commit-/Tag-/PR-Texte, Site, CI-Logs: Live-Werte nur erfunden, keine Hinweise auf Lebensumstände des Owners (Wohnform, Pläne, Konten; auch nicht in Kommentaren, Triggern, Beispielen); Prompts kennen keine Fakten über den Owner. Datenschutz-Fund → `/privacy-incident`. Fremd-PRs → `/sprint-lead`.

## Scripts

- Scripts-Only: n8n-API- und DB-Operationen nur über `scripts/`, nicht `Invoke-RestMethod`/`psql`/`curl` ad hoc. Routine-Skripte fährt Claude selbst; frisches System → `scripts/setup_dev_env.ps1`.
- `.ps1` nur über das PowerShell-Tool (Bash matcht falsche Hook-Namespaces), ohne `2>&1`. Commit: `scripts/dev/commit_checked.ps1 <Datei>`.
- Eigene Test-Container je Session/Worktree: `$env:N8NTEST_CONTAINER`/`N8NTEST_PORT` und `$env:DBTEST_CONTAINER`/`DBTEST_PG_PORT` in jedem Aufruf setzen (auch `git push`); geteilte Defaults und fremde Container nicht abreißen.
- `.claude/settings.local.json` → `docs/reference/sessions.md` *Berechtigungs-Regeln*.

## Entwicklungszyklus

Jede Änderung, auch ohne Brief: vorher kurzer Plan mit `Vorhandenes:` und kurzer Prüfung Plan (`/build-feature` §2). Blast-Radius-Arbeit (Liste im Skill) → `/build-feature`; neue Architektur/Mechanik → vorher `/arch-challenge`; „du bist die Leitung“ → `/sprint-lead`, neue geplante Aufgabe → `docs/reference/sessions.md` *Geplante Aufgaben*. Neues Thema nach fertiger Arbeit → `/clear` oder neue Session vorschlagen, nicht mitten im Sprint.

## Compact Instructions

Zusammenfassungen behalten: eigene Container + Ports, Übergabe-Plandatei, offene Prüfungen, Owner-Entscheidungen aus dem Chat.

## Testing / TDD-Workflow

| Berührte Oberfläche | Suite | Gate |
|---|---|---|
| Daten-Korrektheit (`fn_*`, Schema/Trigger/View/CHECK, Migration) | `db_test.ps1` | hart; lokal `-Filter`, voll auf GitHub |
| Verhalten/Routing (Modellwechsel, Prompt, Tool-Description, Orchestrator, neuer Agent) | `n8n_test` + `orch_test` + `judge_eval` | weich, Owner-Fenster |
| Schema-Fidelity (neues Write-Tool, geändertes Payload) | `e2e_test` | gezielt, Owner-Fenster |
| Keine (Stickies, Doku, Refactor mit identischem Output) | — | kein Test-Theater |

Neues Tool ⟹ Golden-Case (`contract_lint` 36) + „Not yet available"-Liste im Prompt kürzen.

## Subagenten

Delegieren lohnt nur für breites, paralleles Lesen, lange Rohausgaben. Ein frischer Prüfer (Plan-Reviewer, `/code-review`, `ui-review`, `/privacy-review`) bekommt Artefakt und Maßstab, nicht die Herleitung. Code-Suche → `Explore` (Sonnet); Agenten-Typen ohne Modell im Frontmatter bekommen ein explizites `model`.
