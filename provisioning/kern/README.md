# provisioning/kern – Laufzeit ohne n8n (Etappe C0: Paket career)

Eigener Dienst (Node 24, einziges Fremd-Paket ist der PostgreSQL-Treiber), der den Agenten eines Pakets ohne n8n ausführt. Der n8n-Verteiler `agent.sub_dispatch_agent` gibt einen Lauf an den Kern, wenn der Schalter `runtime.<paket>` in `core.config` auf `kern` steht; der Rückweg ist der Schalter auf `n8n`. Router, Telegram-Eingang, Zeitpläne und alle anderen Pakete bleiben in n8n.

## Aufbau

- `src/gen/` ist erzeugt (`scripts/dev/build_kern.ps1`, Quelle sind die gebauten n8n-Abläufe): Karten-Renderer des Bestätigungs-Gates und je Agent Einstellungen, Lese-Abfragen, Prompt-Zusammenbau, Werkzeug-Beschreibungen und die Abläufe der Werkzeuge samt Unter-Abläufen als Graph. n8n und Kern arbeiten so aus derselben Quelle. Nach `build.ps1` neu erzeugen und mit-committen; `test/gen.test.mjs` und `build_kern.ps1 -Verify` melden Abweichungen.
- `src/flow.mjs` führt einen solchen Graphen aus (Postgres, Set, If, Switch, Code, Unter-Ablauf, HTTP, Telegram, LLM-Kette). Ein neues Werkzeug braucht im Kern damit in der Regel keinen eigenen Code.
- `src/n8n_shim.mjs` führt die erzeugten Ausdrücke aus (Knoten-Zugriff `$`, `$fromAI`, `$json`, `$now`).
- `src/agent.mjs` ist ein Lauf: Gate-Kette (Aufruf-Tiefe, Paket aktiv, Haushalts-Onboarding), Modell aus `core.config`, Prompt aus `agent.core_contexts`, Gedächtnis in derselben Tabelle wie der n8n-Agent, Werkzeug-Schleife (`src/llm.mjs`).
- `src/hitl.mjs` ist das Bestätigungs-Gate mit allen Stufen der `approval_matrix`. Zustand und Entscheidung liegen in `agent.hitl_cards`; der Kern schreibt nur nach `agent.fn_close_hitl_card` mit Ausgang `approved`.
- `src/tools/index.mjs` hält, was nicht aus einem Ablauf erzeugt wird: Werkzeuge anderer Pakete (`services`) und Schritte von Hand für einzelne Knoten (`custom`). Was einem Agenten noch fehlt, nennt `missingParts` (`src/agent.mjs`).
- `src/server.mjs`: `POST /agent/run` (Eingang aus n8n), `POST /hitl/wake` (Weck-Adresse einer Karte), `GET /health`.
- `src/db.mjs`: je Datenbank-Rolle eine eigene Anmeldung (`<pkg>_ro`, `context_ro`), weil die Datenbank die Frei-SQL-Sitzung am Anmelde-Namen erkennt.

## Bei uns anders als der n8n-Agent

- Karte nur als Text-Fassung; das Bild malt weiter nur das n8n-Gate.
- Das Gedächtnis hält Frage und Antwort als Text, keine Werkzeug-Runden.
- Eine wartende Karte lebt im Arbeitsspeicher des Kerns. Startet der Kern während des Wartens neu, läuft die Karte ab und nichts wird geschrieben.

## Test

```powershell
$env:DBTEST_CONTAINER='<name>'; $env:DBTEST_PG_PORT='<port>'; .\scripts\bootstrap_test_db.ps1; .\provisioning\kern\test.ps1
```

`test.ps1` startet einen Wegwerf-Container `node:24-alpine` im Netz der Test-Datenbank. Die Tests starten `tests/mock_llm/server.js` und `tests/mock_telegram/server.js` unverändert und räumen ihre Zeilen am Ende wieder ab. `test/parity.test.mjs` fährt die Fälle aus `tests/agent/career/career_cases.json` mit den Szenarien der KI-Attrappe durch den Kern und wertet sie wie der gratis n8n-Lauf.
