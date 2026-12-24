# Agent-Tests aus echten Fehlern

Konventionen: `tests/CLAUDE.md`; Läufe, Dateien und Bewerter: `docs/reference/scripts.md`.

- **Falle:** Eine Sperre stoppt jeden Shell-Befehl, der den Dateinamen einer bezahlten Suite nennt, auch beim Suchen. Solche Dateien nur mit Read, Grep und Glob öffnen.
- **Befund in einem Satz:** was der Nutzer wollte, was kam, was hätte kommen sollen. Alles erfunden, nur die Eigenschaft bleibt (`tests/fixtures/README.md`).
- **Neuer Golden-Case:** nächste freie `id`, `task` so geschrieben, wie ein Laie schreibt, `expected_tool` (oder `null`), `expected_behavior` nach Inhalt statt Wortlaut, `notes` mit Datum. Dazu ein Mock-Szenario in `tests/mock_llm/scenarios.json`; `.\scripts\mock_lint.ps1` prüft es.
- **E2E mit `setup_sql`:** `precondition_sql` belegt den Zustand, den der Fall voraussetzt.
- **Fängt der Fall den Fehler?** Er muss rot werden, wenn die Regel fehlt. Zwei Fälle für dieselbe Eigenschaft: einer reicht. Streichen nur mit Begründung und Ja des Owners.
- **Rot zuerst einordnen,** dann wiederholen: Produktfehler, Prüf-Werkzeug, Fall oder Streuung. Eine geänderte Erwartung braucht einen Grund.
- **Bezahlte Läufe** nur im Owner-Fenster und gezielt. Vorher Fälle, Anzahl und Kosten nennen: Kaltstart je Agent grob 0,15–0,35 $ (Guide, Wächter, Verteiler bis 0,06 $), danach 0,01–0,08 $ je Fall; geeicht an `.local/llm_cost_log.jsonl`. Alle Fälle eines Agenten hintereinander, dann zahlt man den Kaltstart einmal.
