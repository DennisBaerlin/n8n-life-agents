# Build-Engine — Regeln (lädt beim Arbeiten in `scripts/build/`)

Die Bau-Engine (`build.ps1` + `lib/`) generiert alle n8n-Workflow-JSONs aus den paket-uniformen Build-Defs. Hier nur Engine-Regeln; Autoren-Konventionen (Lifecycle, Neues Tool, Gate-Ketten, Build-Gotchas, Cron-Bau, Verb-Taxonomie, Post-State/HITL) → `packages/CLAUDE.md`. Gründe und Fallen → `docs/reference/scripts.md` *Bau-Engine*.

## Layout

- Die Engine kennt kein Paket beim Namen (`core_literal_lint` über `scripts/build/**/*.ps1`); alles Paket-Wissen kommt aus Manifesten und Paket-Build-Defs. Build-Defs liegen uniform unter `packages/<pkg>/build/workflows/`, Builder werden per AST entdeckt (keine Registry); eine `tools/`-Def hat genau eine `Build-*`-Funktion.
- Credentials nur über die `$CRED_*`-Deskriptoren (`build.ps1`).
- **Build ist deterministisch** (`Save-WorkflowFile`, IDs als UUID-v5 aus den Namen): ein unveränderter Workflow baut byte-identisch (Refactor-Beweis = `git status` leer); eine feste/zufällige GUID oder ein doppelter Knoten-Name bricht den Build. Knoten- oder Workflow-Umbenennung = neue IDs (beim Telegram-Trigger: neue Empfangsadresse, n8n meldet sie beim Deploy neu an).

## Modelle

- **Kein Config-Wert wird beim Bauen eingebacken** (`config_test` 4); Modell-Aufrufe gibt es nur im Dienst `kern`.
