# Tests — Konventionen (lädt beim Arbeiten in `tests/`)

*Wann* getestet wird, steht in der Root-`CLAUDE.md` (*Testing / TDD-Workflow*); hier die Regeln beim Schreiben/Laufen. Dateien-Tabelle mit den exakten Suite-Kommandos, Harness-Mechanik, Judge und E2E-Details → `docs/reference/tests.md` (on-demand).

- **Layout** (`layout_lint` L3): `tests/db/<pkg>/test_*.sql`, `tests/agent/<pkg>/*_cases.json` (`<pkg>` auch `cross`), `util/`, `fixtures/`, `wizard/`, `backup/`, `install/`, `mock_*/`. `tests/agent/judge_bundle.json` ist transient (gitignored); `tests/fixtures/fixtures.json` ist die eine Namensliste der Routing-Fixtures (`doc_lint` erzwingt Manifest ⊆ Seed).
- **Testdaten nur erfunden** (Repo ist öffentlich): Vorrat und Regeln in `tests/fixtures/README.md`, nie Werte aus einem Befund — keine echten Namen, Geburtsdaten, Bestände, Beträge, Kontonummern. Eine Session, die einen Befund nachbaut, bekommt nur die Eigenschaft (z. B. Rundungsfall), nie den Originaltext; Notizen und Kommentare nennen nur sie, nie den Betrieb („live“), den Anlass oder dessen Datum. `privacy_lint` prüft gegen die lokalen Listen, `owner_fact_lint` typische Formulierungen. Erfundene Schlüssel und Tokens nie in der Form echter Anbieter (GitHub Secret Scanning meldet sie als Leck): neutral wie `test-fake-…`; Wächter `standin_lint` Teil E.

- **Live-Fehler ⟹ zuerst ein roter Test zur Eigenschaft, Fix erst danach; ohne Test nicht fertig.**
- **Unterbau ist der Docker-Verbund** (`bootstrap_test_stack.ps1`): Ein Fall-Runner (`cases.sh`) ruft Datenbank und Dienste über `provisioning/lib/runtime.sh` (`pg_su_psql`, `svc_*`), nie `docker` direkt; die Tick-Schleife legt der Treiber still (`Suspend-TestTimers`), nie der Runner (Mechanik → `docs/reference/scripts.md` *Suiten im Verbund*). Die Attrappen hängen bewusst im Netz-Namensraum des anchor statt unter eigenem Netz-Namen: Die Test-Weiche des KI-Gateways erlaubt als Ziel nur 127.0.0.1 (Inhalte gehen sonst nur an die echte API).
- **Ersatz beweist den echten Weg nicht:** Ein Test gegen eine Attrappe (`fake_*`) oder mit einem von Hand mitgegebenen Wert (`docker exec -e`, `NAME=… bash provision.sh`) prüft nur den Ersatz. Die Attrappe nennt im Kopf den Test, der dieselben Eingaben durch das echte Gegenstück schickt (`# real-path-test:`), der Hand-Wert seine Begründung (`# hand-injected:`); `none (<Grund>)` macht eine Lücke sichtbar, statt sie zu verstecken. Wächter `scripts/standin_lint.ps1`.

## LLM-Test-Kosten: OWNER-ONLY

- `n8n_test`, `orch_test`, `e2e_test`, `judge_eval`, `multiturn_test`, `monitor_probe`, `llm_pause_probe`, `conversation_test -Real` kosten API-Credits (Owner-Fenster, Root-`CLAUDE.md` *Scripts*); Claude empfiehlt die Suite mit dem exakten Kommando (Tabelle in der Referenz).
- Empfehlung bei: Modellwechsel, Prompt-Refactor, geänderter Tool-Description, neuem Tool (Golden), Orchestrator-Routing. Keine bei DB-Fixes, Stickies, Skript-Refactoring, Doku, Migrationen. `db_test.ps1` und `infra_test.ps1` sind gratis: lokal `db_test -Filter` für die eigenen Dateien, voll samt `infra_test` auf GitHub (Charta 14).
- **Gezielt statt alles:** nur die Fälle, die der Diff berührt (mehrere Fälle in einem Lauf: `n8n_test -Id a,b` bzw. `orch_test`/`e2e_test`, ein Lauf = ein Judge-Bundle, `judge_eval` direkt danach; Fälle aus mehreren Läufen bewertet der Judge nicht zusammen, der nächste Lauf überschreibt das Bundle; unbekannte Id bricht vor dem ersten Fall ab; eine gefilterte Fall-Datei per `-CasesFile` nur für Fälle aus anderen Dateien); eine Suite, deren Oberfläche der Diff nicht ändert, läuft nicht. Vorher dem Owner Anzahl, Grund, grobe Kosten und das Ungeprüfte nennen. Volllauf nur mit begründetem Anlass und nach Rückfrage.

## Flakiness + Quarantäne

- Routing-Tests sind ein weiches Gate; ein einzelner Fail beweist keine Regression. `"quarantined": true` am Case: wird ausgeführt und berichtet, aber nicht gewertet und nicht ins Judge-Bundle geschrieben — Pflicht: `notes` mit Grund + Re-Evaluierungs-Trigger.
- **Treiber mit Fall-Liste** (freie Suiten, die `Write-CaseAbort` aufrufen; `cron_text` hat eine eigene, gleichwertige Absicherung) setzen jeden Fall in `try`/`catch` im selben Bereich wie den Zähler und rufen im `catch` `Write-CaseAbort` (`scripts/dev/test_n8n_state.ps1`, Abschnitt *Fall-Abbruch*): Der Zähler wird nie in einem Scriptblock hochgezählt (eine Kopie ginge verloren, der Lauf bliebe grün), die Fälle laufen mit dem `foreach`-Statement, nie mit `ForEach-Object` (dort beendet `continue` mehr als den Fall). Kein automatisches Wiederholen: Ein roter Fall wird einzeln wiederholt. Eigenbau statt Pester, weil die Fälle linear Substrat-Zustand teilen und `exit $failed` der Vertrag mit `run_free_gates.ps1` ist. Mechanik → `docs/reference/tests.md` *Flakiness-Mechanik*.
- Rubrics auf Output-Substanz schreiben, nicht auf die `read_tools`-Liste (der n8n-Action-Log ist unvollständig). Write-Fälle im Routing-Tier enden mit abgelehnter Karte (Mock-Telegram): Die Rubric bewertet die Antwort danach und verlangt nichts, was nur auf der Karte steht oder erst nach einer Bestätigung möglich wäre (Nachtrag, Ausführungs-Zusage); sonst bleibt der Fall rot ohne Modellfehler. Massenhaft `status=error` ⟹ zuerst Modell-Quota prüfen, nicht die Korrelation debuggen.

## DB-Tests: Pattern

DB-Gesetze und Rollen-Perspektiv-Pflicht → `.claude/rules/sql.md`.

- Inner Loop: `db_test.ps1 -Filter '*<subject>*'` (Naming `fn_X → test_fn_X` ist die Change→Test-Map); die Voll-Suite läuft auf GitHub (Charta 14), auch bei Schema-/Trigger-Querschnitt.
- Jede Datei self-contained (`BEGIN … DO $$ … RAISE EXCEPTION 'FAIL: …' … $$; ROLLBACK;`).
- Datum in DB-Tests nur über die Server-Uhr verstellen (`db_test -Date`), nie `now()` überschreiben oder eine Zeit-Funktion in den Produktcode bauen.

## Agent-/Orchestrator-Tiers (Harness)

- **`enable_mock_telegram.ps1` muss aktiv sein** für jeden Lauf, der ein Write-Tool triggern kann: das HITL-Gate hat keinen Test-Bypass, die Tiers lösen es über das abgefangene Mock-Telegram auf (decline im Routing-Tier, approve im E2E).
- `expected_tool_args`-Feldnamen = die `Build-Trigger`/`$fromAI`-Namen des Tools (aus `packages/<pkg>/build/workflows/tools/<tool>.ps1` übernehmen, nie raten); dynamische Werte (aufgelöste IDs) nicht asserten.
- Langläufer: `"timeout_s"` am Case. Harnesses bei Nichtbenutzung deaktivieren (Webhook-Pfad sonst registriert).

## E2E-Tier

- Voraussetzungen (Konten, Sparziel, Kauf …) per `setup_sql` über die `<pkg>.fn_*` anlegen, der Agent macht nur den geprüften Schritt: 4–5 Writes in einer Nachricht sprengen `maxIterations`. Jeder Fall muss `status=success` enden (C3/C4), sonst bekäme der Nutzer eine Fehlermeldung.
- Jede E2E-Entität trägt `__E2E__` im Namen; Cleanup nur über `agent.fn_clear_e2e_data()` (kein unqualifizierter DELETE). Neue löschbare Entität im E2E ⟹ den Sentinel-Scope des Paket-Hooks `<pkg>.fn_clear_e2e_data` erweitern (sonst Leak).
- Nur sequentielle Läufe (fester Marker); Advisor/Monitor-E2E nutzen den `test_e2e`-chat_id nur für den Sentinel-Domain-Switch.

## Golden-Cases

- Self-contained, reale Entitätsnamen; `create_*` mit neuen Namen (Dedup-Treffer → Agent fragt nach → FAIL).
- `set_*`/`close_*`/`delete_*`: Routing-Golden nur mit dauerhafter Fixture-Entität, sonst DB-Test + E2E statt eines erzwungenen Goldens (der FAIL wäre ein Fixture-Defekt). Eine neue Fixture-Entität braucht beides: den Payload in `tests/fixtures/util_seed_test_fixtures.sql` und den Namen in `tests/fixtures/fixtures.json`.
- Bewusst ohne Routing-Golden: `tool_update_staging_row` (braucht die `batch_id` eines früheren Turns, ein Ein-Nachricht-Fall kann sie nicht nennen; Korrektur-Logik deckt `test_fn_import_stage`); gehört in ein Mehrrunden-Szenario (`multiturn_cases.json`), nicht in einen erzwungenen Golden.
- Onboarding-Vorzustand per `"onboarding": "unknown"` (Haushalt) bzw. `"package_onboarding": {"<pkg>.<section_key>": "unknown"}` (offener Paket-Bereich; vor jedem Case wird alles auf completed zurückgesetzt), Default nach Seed: completed. Eine Voraussetzung, die nicht in die Fixtures darf (Einnahme: `real_ingress` braucht den Haushalt ohne), per `setup_sql` wie im E2E-Tier (`__E2E__`-Entitäten, aufgeräumt vor dem nächsten Case). Mock-Tier: jeder Golden braucht ein Szenario in `tests/mock_llm/scenarios.json` (`mock_lint`).
