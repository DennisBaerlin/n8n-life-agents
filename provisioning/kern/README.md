# provisioning/kern – Laufzeit ohne n8n (Paket career)

Eigener Dienst (Node 24, einziges Fremd-Paket ist der PostgreSQL-Treiber), der den Agenten eines Pakets ohne n8n ausführt. Der n8n-Verteiler `agent.sub_dispatch_agent` gibt einen Lauf an den Kern, wenn `runtime.kern_packages` in `core.config` das Paket nennt; der Rückweg ist, es aus der Liste zu nehmen. Router, Telegram-Eingang, Zeitpläne und alle anderen Pakete bleiben in n8n.

## Aufbau

- `src/gen/` ist erzeugt (`scripts/dev/build_kern.ps1`, Quelle sind die gebauten n8n-Abläufe): Karten-Renderer des Bestätigungs-Gates und je Agent Einstellungen, Lese-Abfragen, Prompt-Zusammenbau, Werkzeug-Beschreibungen und die Abläufe der Werkzeuge samt Unter-Abläufen als Graph. n8n und Kern arbeiten so aus derselben Quelle. Nach `build.ps1` neu erzeugen und mit-committen; `test/gen.test.mjs` und `build_kern.ps1 -Verify` melden Abweichungen.
- `src/flow.mjs` führt einen solchen Graphen aus (Postgres, Set, If, Switch, Code, Unter-Ablauf, HTTP, Telegram, LLM-Kette). Ein neues Werkzeug braucht im Kern damit in der Regel keinen eigenen Code.
- `src/n8n_shim.mjs` führt die erzeugten Ausdrücke aus (Knoten-Zugriff `$`, `$fromAI`, `$json`, `$now`).
- `src/agent.mjs` ist ein Lauf: Gate-Kette (Aufruf-Tiefe, Paket aktiv, Haushalts-Onboarding), Modell aus `core.config`, Prompt aus `agent.core_contexts`, Gedächtnis in derselben Tabelle wie der n8n-Agent, Werkzeug-Schleife (`src/llm.mjs`).
- `src/hitl.mjs` ist das Bestätigungs-Gate mit allen Stufen der `approval_matrix`. Zustand und Entscheidung liegen in `agent.hitl_cards`; der Kern schreibt nur nach `agent.fn_close_hitl_card` mit Ausgang `approved`.
- Werkzeuge anderer Pakete (Dokumenten-Suche des Pakets paperless) laufen über den erzeugten Werkzeug-Verteiler `agent.sub_dispatch_tool`: dieselbe Prüfung `core.fn_resolve_service`, das Ziel kommt als n8n-ID aus `core.services` und wird über `workflowIds` der Agent-Definition aufgelöst.
- `src/tools/index.mjs` hält Schritte von Hand für Knoten, die der Generator nicht übersetzt (`custom`). Was einem Agenten noch fehlt, nennt `missingParts` (`src/agent.mjs`).
- `src/main.mjs` startet den Dienst (Umgebung im Kopf der Datei) und lädt nur Agenten ohne offene Teile.
- `src/server.mjs` (Port 8095, nur 127.0.0.1): `POST /agent/run` (Eingang aus n8n), `POST /hitl/wake` (Weck-Adresse einer Karte), `GET /health`.
- `src/db.mjs`: je Datenbank-Rolle eine eigene Anmeldung (`<pkg>_ro`, `context_ro`), weil die Datenbank die Frei-SQL-Sitzung am Anmelde-Namen erkennt.

## Bei uns anders als der n8n-Agent

- Karte nur als Text-Fassung; das Bild malt weiter nur das n8n-Gate.
- Das Gedächtnis hält Frage und Antwort als Text, keine Werkzeug-Runden.
- Excel-Dateien liest der Kern nicht (`src/tools/index.mjs`); der Berater ruft das Datei-Werkzeug nie mit `accept=table`.
- Nach 25 Minuten Laufzeit startet kein Werkzeug mehr (die Naht wartet 30 Minuten auf die Antwort).
- Der Eingang hat keine Anmeldung: wie Vorschalt-Dienst und Bild-Maler vertraut der Kern allem, was im Verbund auf 127.0.0.1 ruft.
- Eine wartende Karte lebt im Arbeitsspeicher des Kerns. Startet der Kern während des Wartens neu, läuft die Karte ab und nichts wird geschrieben.

## Naht in n8n und Rückweg

`agent.sub_dispatch_agent` liest die Liste in einem eigenen Knoten (`Runtime switch`); scheitert das Lesen, bleibt der Lauf bei n8n. Nimmt der Kern die Verbindung nicht an oder hat er den Agenten nicht geladen (`unknown_agent`), läuft der Agent in n8n. Jede andere Störung endet ohne zweiten Lauf (`kern_failed`), damit eine bestätigte Karte nie doppelt schreibt. Umschalten: `lifeagents config set runtime kern_packages career`, zurück: `lifeagents config reset runtime kern_packages`. In die Liste gehören nur Pakete aus `$KernPackages` (`scripts/dev/build_kern.ps1`).

Noch nicht verdrahtet: Der Dienst steht in keinem Compose-Verbund. Bis dahin bleibt der Wert überall `none`.

## Test

```powershell
$env:DBTEST_CONTAINER='<name>'; $env:DBTEST_PG_PORT='<port>'; .\scripts\bootstrap_test_db.ps1; .\provisioning\kern\test.ps1
```

`test.ps1` startet einen Wegwerf-Container `node:24-alpine` im Netz der Test-Datenbank. Die Tests starten `tests/mock_llm/server.js` und `tests/mock_telegram/server.js` unverändert und räumen ihre Zeilen am Ende wieder ab. `test/parity.test.mjs` fährt die Fälle aus `tests/agent/career/career_cases.json` mit den Szenarien der KI-Attrappe durch den Kern und wertet sie wie der gratis n8n-Lauf.
