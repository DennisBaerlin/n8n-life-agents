# Referenz zu `scripts/CLAUDE.md`, `scripts/build/CLAUDE.md` und `tests/CLAUDE.md`

On-demand lesen; **keine Regeln** (die stehen in den drei `CLAUDE.md`). Hier steht nur, was Code und Kopf-Kommentare nicht sagen: Gründe, Fallen, Entscheide, Handgriffe. Mechanik → Kopf des Skripts; Gate-Stufen → `CONTRIBUTING.md` *The enforcement gates*.

## Zugang zu GitHub

Claude erreicht GitHub nur über die App `life-agents-claude` (`scripts/lib/github_app.ps1`); `gh` ist absichtlich nicht angemeldet, lesen geht ohne Anmeldung. Fehlt der Schlüssel der App, bricht jeder Aufruf ab, einen Rückfall gibt es nicht.

## Fallen der Desktop-App

- Hooks und Skills laufen aus dem Haupt-Checkout: Eine Änderung daran wirkt erst, wenn sie auf `main` liegt. CLAUDE.md und `.claude/rules/` lädt jede Session aus ihrem eigenen Arbeitsordner.
- Meldet `git worktree remove` „Permission denied“, steht noch eine Session in dem Ordner.
- Seltsamer Git-Stand nach einem Haken-Fehler: zuerst `git config --show-origin --get-regexp '^core'` lesen (`scripts/lib/git_sandbox.ps1`).

## Suiten im Verbund

Mechanik (Zustandsdatei, Wegwerf-Container, `Suspend-TestTimers`): `scripts/lib/test_stack.ps1`; Zuordnung der `.env`-Keys: `scripts/lib/test_install_env.ps1` und `.env.example`.

- **Stille Zeitgeber** (`SCHEDULE_QUIET_DEFAULTS`, `scripts/lib/test_install_env.ps1`): Bei uns anders als „im Test den Cron-Dienst abschalten“: n8n hat dafür keinen Schalter, und `cron_enable=false` träfe auch den Testeingang. Nicht erfasst: der Start-Auslöser der Kurs-Nachhol-Läufe (kein Zeitplan, keine Nachricht).
- **Mock-LLM:** Weil nur der Upstream des LLM-Gateways umgestellt ist, testet der Gratis-Tier die Gateway-Haltepunkte mit (der Stub loggt sie als `markers`).
- **Test-Dokumente** (`tests/mock_telegram/docs/`): Ihre Werte sind die der Mock-Szenarien und Routing-Fixtures.

## Entwickler-Instanz vs. Produktiv-System (`DEV_INSTANCE_*` / `LIVE_INSTANCE_*`)

Das Reset-Skript der Entwickler-Instanz ist stillgelegt; seine Ziel-Sperre bleibt für den Fall, dass die Instanz als Verbund wiederkommt. Dann nötig, beides vom Owner von Hand:

- Einmal per SSH mit der Entwickler-Instanz verbinden, damit ihr Key in `known_hosts` steht (das Skript prüft ihn streng).
- Die Merkdatei als root auf der Entwickler-Instanz anlegen, nie per Skript, nie auf dem Produktiv-System: `printf 'lifeagents-dev-instance: %s\ndata: test-only\n' "$(hostname)" > /etc/lifeagents-dev-instance`.

## Entscheidungen (bei uns anders — belegt)

- **Layout-/Doku-Enforcement als PowerShell-local-Hooks** (doc_lint Check 8/8b + `layout_lint`) statt OSS-Tools: ls-lint liest keine Datei-Inhalte; pygrep/semgrep können weder zeilen-genaue Ratchet-Suppression noch pfad-abgeleitete Erwartungswerte; lychee/MD051/remark erfassen nur echte `[text](file#anchor)`-Links, nicht die deutsche Prosa-Pointer-Form. Kipp-Kriterien → privates Backlog.
- **Kein Ausdruck im `model`-Feld des Chat-Knotens statt Umschalter:** im Knoten v1.5 (geprüft 2.21.7 + 2.44.4) hängen die `effort`-Optionen per `displayOptions` am Modellwert, ein Ausdruck ließe sie still ins Leere laufen; neu öffnen nur, wenn n8n den Ausdrucks-Modus für Sub-Knoten dokumentiert.
- **Nativer n8n-Anthropic-Node für Direkt-Aufrufe verworfen:** kein `output_config`; ein Baustein (`New-AnthropicMessagesNode`) für alle Pfade statt zweier Mechaniken.
- **Modell-Zuordnung build-time aus `ai_models.json`** statt Laufzeit-DEFINER-fn: Seed und Bau lesen dieselbe Datei, das Register ändert sich nur per Release.

## Bau-Engine

- Core unterscheidet sich von den anderen Paketen nur per Manifest als Host (`privileged:true`); ein Repo ohne Domänen-Pakete baut.
- `Load model config` sitzt vor dem Modell-Aufruf, in Advisor-Crons vor dem Evaluate: Das schreibt schon den Latch.
- Direkte Claude-Aufrufe (`New-AnthropicMessagesNode`) mit JSON-Schema bekommen im Mock-Tier nur einen plausiblen Platzhalter; echte Abdeckung liefert `e2e_test`.
- `chainLlm` für LLM-Schritte ohne Agent: `onError continueRegularOutput` plus deterministischer Fallback, wenn der Schritt optional ist.

## DB-Tests an festen Kalendertagen

- Rot nur in `db-<tag>`: am genannten Tag kippt etwas. Nachstellen mit dem Datum aus der Kopfzeile des Laufs (`db_test.ps1 -Date <datum> -Filter …`), dann klären, ob die Testdaten am Tag vorbeirechnen oder die `fn_*` selbst falsch ist.
- Typische Ursache auf der Test-Seite: aus `current_date` gebaute Testdaten („nächster Monatserster“) liegen an manchen Tagen außerhalb des geprüften Fensters, oder eine feste Jahreszahl wird von der verstellten Uhr überholt.
- Die Datums-Jobs laufen auf dem Postgres-Pin des Verbunds (`compose.yml`), `db` auf `postgres:17`: Bei Rot ohne Datumsbezug zuerst die Versionen vergleichen.
- Nicht abgedeckt: Mitternacht und Zeitzonen (Lauf ab Mittag); Schalttag oder Zeitumstellung nur von Hand per `-Date`.

## Aufrufe je Fall-Datei

Welche Suite eine Fall-Datei fährt, sagt `scripts/llm_suite_advice.ps1`. Hier nur Aufrufe, die in keinem Skript-Kopf stehen:

| Fall-Datei | Aufruf |
|---|---|
| `tests/agent/cross/security_cases.json` (OWASP-LLM-Top-10) | `n8n_test.ps1 -CasesFile tests\agent\cross\security_cases.json` |
| `tests/agent/core/monitor_cases.json` | `n8n_test.ps1 -TargetWorkflow agent.monitor -WebhookPath monitor-test -WriteTools tool_create_monitor_trigger,tool_set_monitor_trigger,tool_delete_monitor_trigger -CasesFile tests\agent\core\monitor_cases.json` |
| `tests/agent/core/monitor_e2e_cases.json` | `e2e_test.ps1 -TargetWorkflow agent.monitor -WebhookPath monitor-test -CasesFile tests\agent\core\monitor_e2e_cases.json` |
| `tests/agent/core/guide_cases.json` | `n8n_test.ps1 -TargetWorkflow agent.guide -WebhookPath guide-test -WriteTools tool_set_household_facts,tool_set_onboarding_section,tool_invite_household_member -CasesFile tests\agent\core\guide_cases.json` |
| `tests/agent/core/services_e2e_cases.json` | `e2e_test.ps1 -TargetWorkflow agent.guide -WebhookPath guide-test -CasesFile tests\agent\core\services_e2e_cases.json`; gratis im Kern: `provisioning\kern\test.ps1 -Only e2e_runner` |
| `tests/agent/career/career_cases.json` | `n8n_test.ps1 -TargetWorkflow agent.career_advisor -WebhookPath career-test -CasesFile tests\agent\career\career_cases.json` |
| `tests/agent/career/career_e2e_cases.json` | `e2e_test.ps1 -TargetWorkflow agent.career_advisor -WebhookPath career-test -CasesFile tests\agent\career\career_e2e_cases.json` (`ce07` ist dort immer rot, n8n bindet sein Werkzeug nicht); gratis im Kern, alle Fälle: `provisioning\kern\test.ps1 -Only e2e_runner` |
| `tests/agent/<Paket>/twin_cases.json` | `infra_test.ps1 -Twin <Paket> -Case tw10,tw14` (nur im Verbund, also bei GitHub: `-Field suites=twin_<Paket>_1,…`; von den Finanzen laufen nur die ersten vier Teile von selbst, die übrigen nennt man mit Nummer); dieselben Fälle unter n8n und im Dienst `kern`, dazu die Fall-Dateien unter `agents` außer den Fällen unter `skip` |
| `tests/agent/estate/estate_cases.json` | `n8n_test.ps1 -TargetWorkflow agent.estate_advisor -WebhookPath estate-test -CasesFile tests\agent\estate\estate_cases.json` |
| `tests/agent/estate/e2e_cases.json` | `e2e_test.ps1 -TargetWorkflow agent.estate_advisor -WebhookPath estate-test -CasesFile tests\agent\estate\e2e_cases.json` |
| `tests/agent/paperless/paperless_cases.json` | `n8n_test.ps1 -TargetWorkflow agent.paperless_assistant -WebhookPath paperless-test -CasesFile tests\agent\paperless\paperless_cases.json`; gratis: `mock_route_test.ps1` mit denselben Schaltern und `-AgentNode 'Document Agent'` |

- Der Gesamtablauf der Ersteinrichtung ist Fall `s6` in `conversation_cases.json`, gratis vollständig im Mock.
- In `infra_cases.json` darf `check_field` Array-Indizes tragen, z. B. `opinions.1.model`.
- `twin_cases.json`: Das erste Element ohne `id` sind Einstellungen (`agents`, `approve`, `calibrate`, `skip`), Fälle mit `red` sind eingebaute Fehler zu ihrem Vorbild; alle Felder stehen im Kopf von `infra_test.ps1`. Mit dem echten Modell (bezahlt, Owner-Fenster, Verbund mit `-RealLlm`): `infra_test.ps1 -Twin <Paket> -RealLlm`, danach `judge_eval.ps1`. Kommen Fälle dazu, meldet `run_free_gates_filter_test.ps1`, wenn ein Teil länger wird als sein Richtwert.
- `real_ingress_cases.json`, Fall-Arten: `burst` = mehrere Updates kurz nacheinander (Eingangs-Bündelung), `pairing_lang` = Einladung bis Sprach-Vorschlag, `sequence` = Schritte aus Dokument oder Knopf-Tipp.

## Flakiness-Mechanik

- **Mehrere neue Executions desselben Workflows:** Die Listen-API blendet laufende Executions aus; die „kleinste neue id“ kann ein späterer, schon fertiger Lauf sein. Dann die eigene per id bestimmen (Eltern-Kette `data.parentExecution` ab dem Gate) und per Einzel-GET warten.
- **`Regular expression execution timed out` = der Rechner stand still, nicht der Text.** n8n prüft beim Aufbau des Workflows je Webhook die Anzeige-Regeln der Knoten (`safe-regex` in `n8n-workflow`), mit fest 250 ms Uhrzeit und ohne Einstellung dafür. Steht der Prozess länger still, bricht auch die feste Regel von `lmChatAnthropic` auf dem Modellnamen ab, und der Eingang antwortet mit HTTP 500. Fremdtext ist nicht beteiligt. Einzeln wiederholen; bleibt der Fall rot, ist es ein echter Fund.
- **Abbruch-Pfad zeigen:** `-ForceAbortId <id>` wirft am Anfang dieses Falls eine Ausnahme (Abschnitt *Fall-Abbruch* in `scripts/dev/test_n8n_state.ps1`); eine nie erreichte id macht den Lauf rot.
- **Action-Log-Lücke:** Der Aktions-Log des Agent-Knotens nennt bei mehreren Aufrufen nacheinander nur den letzten; `Get-ToolCall` liest darum zuerst die Werkzeug-Knoten.
- **Warum das Chat-Gedächtnis je Fall geleert wird** (`Clear-ChatSessionMemory`): Mit altem Gedächtnis fasste der Advisor frühere Antworten zusammen: leere `read_tools`, falsche Judge-FAILs.
- **Preisänderung** in `ai_models.json` löst den `llm_suite_advice`-Hinweis und einen Test-DB-Neubau aus; das ist erwartbar.

## Harness-Mechanik

- **Warum ein Harness-Workflow:** Die Public-API von n8n kann Workflows nicht ausführen. Der Fixture-Pre-Flight bricht ab, weil fehlende Entitäten sonst rund 23 falsche FAILs ergäben.
- **Markerzeile `NEXT_STEP`:** Das Relay sitzt nur in Orchestrator- und Onboarding-Wegen, nicht im Agent-Workflow. Darum trennt der Direkt-Test die Zeile selbst ab (`scripts/lib/next_step_marker.ps1`) und gibt `next_step_button` mit, ohne Beschriftung `yes`.
- **`chat_history`:** Der Mock zählt ein `tool_use` aus der Historie als schon erledigten Aufruf. Das Szenario führt ihn darum als ersten Eintrag in `calls`, der geprüfte Aufruf folgt.
- **`precondition_sql`:** boolescher SQL-Ausdruck, der nach dem `setup_sql` wahr sein muss, sonst ist der Fall rot, bevor ein bezahlter Aufruf losgeht (`Invoke-TestCaseSetup`). Im gratis `mock_route_test` fällt eine unvollständige Vorbereitung so schon vor dem bezahlten Lauf auf.
- **Datums-Platzhalter `{{date:…}}`:** Schreibweise im Kopf von `scripts/lib/date_placeholder.ps1`.
- **Judge-Bündel lesen:** Die Entscheidung steht oft in `actual_tool_input`, nicht im Antworttext. Alte Läufe, im Haupt-Checkout: `Get-Content .local\judge_runs\*.jsonl | ConvertFrom-Json | Where-Object overall -ne PASS`.
- `infra_cases.json` feuert direkt am Harness, ohne Sender-Gate.

## Test-Zugänge (GitHub-Environment `install-test`)

Die Install-Tests in CI gehen den ganzen Weg bis „Bot aus dem Internet erreichbar“ mit festen Test-Zugängen. Sie liegen nur als Environment-Secrets im Environment `install-test` (Branch-Regel: nur `main`, keine Pflicht-Prüfer, sonst bliebe jeder geplante Lauf stehen): `TEST_TELEGRAM_BOT_TOKEN` (Test-Bot, nie der echte), `TEST_TS_OAUTH_CLIENT_ID` + `TEST_TS_OAUTH_CLIENT_SECRET` (OAuth-Client eines getrennten Test-Tailnets), `TEST_ANTHROPIC_API_KEY`. Repo-Secrets mit diesen Namen darf es nicht geben (sie sähe jeder Workflow auf jedem Branch).

- **Wächter:** `contract_lint` Check 42 (Positivliste): ein Workflow, der `TEST_`-Secrets oder `install-test` nennt, läuft nur per `schedule`/`workflow_dispatch` (auf `main` liefen `pull_request_target`, `workflow_run`, `issue_comment` sonst mit fremdem Inhalt und Zugriff auf das Environment), liest Secrets nur als eigene `env:`-Zeile eines Schritts in einem Job mit `environment: install-test`, ohne `toJSON(secrets)`/`secrets[`/`secrets: inherit`, ohne `${{ inputs.* }}`/`${{ github.event.* }}` außerhalb von `if:`, Actions per SHA, `permissions: contents: read`, `persist-credentials: false`, kein `upload-artifact`.
- **Am Lauf-Ende:** `tailscale logout` (spart die 1.000 Ephemeral-Minuten/Monat des Gratis-Kontos) und Telegram `deleteWebhook`.
- **Kosten:** 0 € — der Installer prüft den Anthropic-Schlüssel nur mit `GET /v1/models`, kein Install-Test schreibt einem Agenten.
- **Was ein Test mit dem Test-Bot kann:** `getMe`, `getWebhookInfo` (Adresse `https://<DOMAIN>/webhook/…`, `last_error_message` leer), HTTPS-Abruf eines öffentlichen Pfads über die Funnel-Adresse (DNS neuer Funnel-Namen bis 10 min), `sendMessage` in eine Test-Gruppe. Handtest bleibt: eine echte Nachricht an den Bot (Bots sehen keine Nachrichten anderer Bots), Pairing, Mini-App, der Anmelde-Link-Weg ohne Schlüssel.
- **Einrichtung (einmalig, ~10 min, Owner):** Im Test-Tailnet (eigenes Konto, nicht das echte) unter *DNS* HTTPS-Zertifikate einschalten; in *Access controls* `"tagOwners": {"tag:install-test": ["autogroup:admin"]}` und in `nodeAttrs` den Eintrag `{"target": ["tag:install-test"], "attr": ["funnel"]}`; unter *Settings → Trust credentials* einen OAuth-Zugang mit nur *Auth Keys: Write* und Tag `tag:install-test`. Danach je Secret `gh secret set <NAME> --env install-test` (fragt den Wert ab), Kontrolle `gh secret list --env install-test` (vier Namen) und `gh secret list` (kein `TEST_`-Name). Nach einem Leck: den OAuth-Zugang widerrufen und neu anlegen, BotFather `/revoke`, Anthropic-Schlüssel löschen, dann die Secrets neu setzen.
