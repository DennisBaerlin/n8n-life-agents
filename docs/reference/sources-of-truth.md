# Leit-Register — welcher Fakt wo seine eine Adresse hat

Wer einen Fakt ändert, sucht hier die **leitende Adresse** und zieht nur dort nach; was darunter steht, **folgt** und wird aus ihr erzeugt, gelesen oder von einem Wächter verglichen. Das Register enthält nur Verweise, keine Werte, Listen oder Zähler (Root-`CLAUDE.md` *Arbeitsweise*, `doc_lint`); die Regel selbst steht an der Adresse in der Spalte „Regel“. Fehlt für eine Fakten-Art die Zeile, gilt: zuerst die führende Stelle benennen, dann eine Zeile hier ergänzen.

Rangfolge bei Widerspruch zwischen Stellen derselben Art: leitend vor folgend. Bei Regeln für Claude-Sessions: Hook vor Root-`CLAUDE.md` vor Unter-`CLAUDE.md` vor `.claude/rules/` vor Skill vor `docs/reference/` (nur Mechanik).

| Fakten-Art | Leitend | Folgt (in dieser Reihenfolge) | Regel | Wächter |
|---|---|---|---|---|
| Daten-Gesetze (Wertebereich, erlaubte Werte, Pflichtfeld, Eindeutigkeit) | CHECK, Trigger, FK im Schema (`packages/<pkg>/db/`) | `fn_*` → Tool-Description → Prompt | `.claude/rules/sql.md` *Integritäts-Konventionen* | `scripts/db_test.ps1`, `scripts/prop_test_lint.ps1`, `scripts/role_test_lint.ps1` |
| Abgeleitete Größen (Rate, Lücke, Datum, Vorzeichen) | `fn_*` oder GENERATED-Spalte | Karte und Vorschau lesen dieselbe `fn`; der Prompt nennt nur das Ergebnis | Root *Arbeitsweise*, `packages/CLAUDE.md` *Post-State-Vertrag* | `scripts/derived_input_lint.ps1` |
| Funktions-Verträge der DB | Kopf der `R__fn_*.sql` | `docs/fn_catalog.md` (generiert) | `.claude/rules/comments.md` *Tragende Kommentare* | `scripts/gen_fn_catalog.ps1` (prek-Haken) |
| Schema-Stand | `*_init.sql` + Flyway `V__`/`R__` | Doku nennt keine Datei-Listen | `docs/reference/packages.md` *Migrations-Modell* | `scripts/db_test.ps1`, `scripts/dev/schema_upgrade_test.ps1` |
| Laufzeit-Einstellungen | `config`-Block im Paket-Manifest | `core.config` (Seed) → `fn_config_get` (Rückfall = derselbe Wert) → Prompt nennt den Schlüssel, keine Zahl | `packages/core/CLAUDE.md` *Zentral-Config*, `docs/package-contract.md` §3.6 | `scripts/config_test.ps1`, `docs/config_catalog.md` (generiert) |
| Zeitpläne | `schedule.*` im Manifest | Platzhalter `__CFG_SCHEDULE_*__` im Build; Stickies nennen keine Uhrzeit | `packages/core/CLAUDE.md` *Zentral-Config* | `scripts/config_test.ps1`, `scripts/cron_toggle_lint.ps1` |
| Sprachmodelle und Denktiefe | `packages/core/seed/ai_models.json` + `model.*` im Manifest | Build-Knoten → Stickies → Skripte | Root *Versionen & Deploy-Modell*, `packages/core/CLAUDE.md` *Zentral-Config* | `scripts/config_test.ps1` |
| Feste Nutzertexte | Textkatalog `packages/<pkg>/locales/<lang>.json` | `fn_ui_text` → Workflows, SQL, Mini-App, Installer | `docs/package-contract.md` §3.11, `docs/reference/ui.md` | `scripts/locale_lint.ps1`, `scripts/ui_literal_lint.ps1` |
| Antwortsprache | `packages/core/contexts/global_instructions.md` *Language* | Paket-Prompts nennen kein festes Sprach- oder Datumsformat | Root *Sprachpolitik* | — (Urteil beim Prompt-Review) |
| Routing | `provides.agents[].router_description` im Manifest | gebauter Orchestrator; der Core-Prompt nennt kein Paket | `docs/package-contract.md` §2 | `scripts/contract_lint.ps1`, `scripts/core_literal_lint.ps1` |
| Bestätigungs-Pflicht | `approval_matrix` im Manifest | fn-Rückhalt → Gate im Workflow → Prompt | `docs/package-contract.md` §3.10 | `scripts/approval_lint.ps1` |
| Workflows | Bau-Quelle `packages/<pkg>/build/**` | generiertes `packages/<pkg>/workflows/*.json` | Root *Arbeitsweise* (Generiertes nur per Generator) | `build.ps1 -VerifyWorkflows`, `scripts/dev/workflow_drift_test.ps1` |
| Generierte Doku und Site | Generatoren (`gen_fn_catalog.ps1`, `build_site.ps1`, `gen_config_catalog.ps1`) | `docs/fn_catalog.md`, `docs/config_catalog.md`, `docs/site/public/` | Root *Arbeitsweise* | die `-Verify`-Läufe der Generatoren |
| Paket-Vertrag | `docs/package-contract.md` | Manifeste → Build → Workflows | Root *Arbeitsweise* | `scripts/contract_lint.ps1`, `scripts/layout_lint.ps1` |
| Laufzeit-Versionen (n8n, PostgreSQL, Node) | Standardwerte in `provisioning/provision.sh` | Compose, Dockerfiles, Doku, CI | Root *Versionen & Deploy-Modell* | `scripts/doc_lint.ps1` (Check 11b) |
| Werkzeug-Versionen der Entwicklung | `$DevEnvPins` in `scripts/lib/devenv.ps1` | CI-Workflows, `CONTRIBUTING.md`, Skripte | `.claude/rules/powershell.md` | `scripts/doc_lint.ps1` (Check 11) |
| Release-Prüfsummen und Signatur | `SHA256SUMS` + Unterschrift (Job `sign` in `.github/workflows/release.yml`) | `lifeagents update` prüft nur sie; kein `.sha256` neben einzelnen Dateien | `docs/reference/provisioning.md` *Release-Signatur* | `scripts/dev/release_images_test.ps1`, `scripts/dev/release_fetch_test.ps1` |
| Tick-Pause für Tests | Merker `UPDATE_TICK_PAUSE_FILE` in `provisioning/lib/update_runner.sh` | `Get-TestStackTickScript` (`scripts/lib/test_stack.ps1`) und der Genericity-Lauf legen und löschen ihn | `docs/reference/scripts.md` *Suiten im Verbund* | `scripts/dev/test_stack_test.ps1` |
| Test-Fixtures | `tests/fixtures/fixtures.json` | Seed `util_seed_test_fixtures.sql`, Routing-Fälle | `tests/CLAUDE.md` | `scripts/doc_lint.ps1`, `scripts/mock_lint.ps1`, `scripts/standin_lint.ps1` |
| Ableitbare Repo-Fakten in Doku (Listen, Zähler, ID-Bereiche) | der Code | Doku verweist auf Stelle oder Befehl | Root *Arbeitsweise* (Ein Fakt, eine Adresse) | `scripts/doc_lint.ps1` |
| Messbare Owner-Regeln | Wächter in `scripts/lib/rule_guards.ps1`; Grenzen und Regel-Dateien zeigt rule-changes in der Anfrage bei GitHub (`scripts/lib/rule_changes.ps1`) | Root-Charta nennt die Regel in einem Satz | Root *Owner-Charta* (Satz 13) | `scripts/dev/rule_guards_test.ps1`, `scripts/dev/rule_changes_test.ps1` |
| Regeln für Claude-Sessions | siehe Rangfolge oben | `AGENTS.md` und `CONTRIBUTING.md` folgen der Root-`CLAUDE.md` | Root, Kopfzeile | `scripts/doc_lint.ps1` |
| Git-Commit aus einer Kette | `scripts/dev/commit_checked.ps1` | Hintergrund-Ketten rufen es statt `git commit` | `docs/reference/scripts.md` *Commit aus einer Kette* | `scripts/dev/commit_checked_test.ps1` |

## Wenn eine Art fehlt oder zwei Stellen sich widersprechen

1. Die führende Stelle nach den Spalten oben bestimmen; bei Zweifel gilt die Stelle, die das Gesetz durchsetzt (Constraint vor `fn_*` vor Prompt).
2. Die folgende Stelle aus der leitenden erzeugen oder lesen lassen, nie von Hand abschreiben; ist das nicht möglich, ein Gleichheits-Test oder Lint daneben (Charta 4: Wächter am Ort des Fehlers).
3. Eine neue Zeile hier nur mit leitender Adresse, Regel-Verweis und Wächter; eine Zeile ohne Wächter nennt die Lücke ausdrücklich (`—` mit Grund).
