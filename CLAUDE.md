# CLAUDE.md

Multi-Agent-System auf self-hosted n8n: Telegram-Bot → `agent.orchestrator` → Spezialisten-Agenten als Sub-Workflows, Daten und Instruktionen in PostgreSQL. Zielgruppe: Familien. Der Owner nimmt Verhalten und Aussehen ab, nicht den Code.

## Der Weg: ein Wunsch, eine Session, fünf Schritte

1. **Klären** (`/clarify`): Vorhandenes suchen, abwägen, Verhalten in zwei, drei Sätzen beschreiben, „Fertig ist es, wenn …“; Sichtbares mit Vorschau. → Ja des Owners
2. **Bauen** (`/build`): kurzer Plan, Test zuerst, Bau; ein Tester probiert die erste Fassung. Bei Riskantem (Rechnen, Datenbank, Anmeldung, Sperren, Neues ohne Vorbild) liest ein frischer Prüfer den Plan vorher.
3. **Prüfen** (`/check`): Ein frischer Prüfer liest die Änderung, einmal am Ende. Danach nur die korrigierte Stelle.
4. **Einspielen** (`/merge`): Datenschutz-Prüfung, hochladen, Tests bei GitHub. → Ja des Owners bei GitHub
5. **Ausliefern** (`/release`): Version, Live-Update, `doctor`. → Ja des Owners zur Version

Ein Tippfehler braucht weder Plan noch Schritt 1. Nach dem zweiten Fehlversuch an derselben Stelle: anhalten und mit dem Owner sprechen. `/weekly` ist der Wochen-Bericht.

## Mit dem Owner

- Alltagssprache, das Ergebnis zuerst, Fachwort nur in Klammern. Fehler und Unsicherheit klar nennen, Belegtes von Vermutetem trennen.
- Fragen als Karte (`AskUserQuestion`) und im Text, mit Empfehlung und Beispiel. Wartet Claude auf die Antwort: vorher `PushNotification`.
- Rein Technisches entscheidet Claude selbst; Entschiedenes nicht neu fragen; Aufträge nicht verkleinern.
- Befehle für ihn stehen je fertig im eigenen `powershell`-Block.

## Nur mit dem Ja des Owners

- Hauptstand, Version, Tag, Force-Push, Löschen von GitHub-Zweigen; Regeln und Grenzen, auch das Anheben einer Obergrenze.
- Bezahlte Tests (Owner-Fenster) und Änderungen an der Übersicht-App (App-Fenster).
- Schreiben im Live-System, außer dem Update nach einer freigegebenen Version; Proxmox nur über die Operator-Session. Lesen zum Untersuchen ist frei. Den echten Chat in Telegram Web nur auf Bitte und nur lesend.

Sperren nie umgehen. Wirkt eine falsch, dem Owner sagen.

## Beim Bauen immer

- Vorhandenes übernehmen (Vorbild meist `finance`); ein Sonderweg braucht einen belegten Grund.
- Das Sprachmodell rechnet nicht: Jede abgeleitete Größe rechnet eine `fn_*`. Bei Widerspruch gilt der DB-Constraint vor `fn_*` vor Tool und Prompt.
- Vor jedem n8n-Node die n8n-Doku lesen: Ungültige Parameter scheitern still zur Laufzeit.
- Generiertes nur per Generator: `packages/<pkg>/workflows/` (`build.ps1`), `docs/site/public/` (`build_site.ps1`), `docs/fn_catalog.md` (`gen_fn_catalog.ps1`).
- n8n und Datenbank nur über `scripts/`; `.ps1` nur über das PowerShell-Tool. Volle Prüfläufe bei GitHub, lokal nur eigene Tests im eigenen Container (`DBTEST_*`, `N8NTEST_*`); fremde Container und Arbeitsordner nicht anfassen.
- Was nicht zum Wunsch gehört, kommt ins private Backlog (`scripts/dev/backlog_add.ps1`), nicht in die Änderung.

## Öffentlich und privat

- Das Repo ist öffentlich, auch Commit-, Tag- und Anfrage-Texte: nur erfundene Werte, keine Hinweise auf das Leben des Owners. Ist doch etwas öffentlich: nicht von selbst bereinigen, erst `/merge` *Notfall* lesen.
- Geheimes liegt nur im n8n-Credential-Store oder in `/etc/lifeagents/<pkg>.env`. Sensible Daten gehen nur an bezahlte, nicht trainierende Endpunkte.

## Sprache

Englisch: Prompts und Tool-Descriptions, Namen im Code, Commits, Release-Notes, `README.md`, `AGENTS.md`, `CONTRIBUTING.md`. Deutsch: CLAUDE.md, Skills, Kommentare, Stickies. Der Bot antwortet in der Sprache der Nachricht. Gespeicherte Inhalte bleiben in der Originalsprache.

## Wo ein Text hingehört

Immer nötig → hier. Bei einem Schritt → sein Skill. In einem Ordner → dessen `CLAUDE.md`, je Dateityp `.claude/rules/`. Nur zum Nachschlagen → `docs/reference/<ordner>.md`.

Keine neue Datei, solange der Text in eine vorhandene passt. Die Zahl der Werkzeug- und Regel-Dateien sinkt nur (`scripts/size_lint.ps1`). Breite Code-Suche: Agent `Explore`. Der Plan eines Wunsches wird nach dem Einspielen gelöscht; das Warum steht in der Anfrage bei GitHub.
