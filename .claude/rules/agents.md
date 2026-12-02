---
paths:
  - "packages/**"
  - "tests/agent/**"
  - "tests/mock_llm/**"
---

# Agenten, Tools, Schreibzugriffe (lädt beim Arbeiten an Paketen und Agent-Tests)

## Workflow-Benennung

`<scope>.<role>_<action>` (scope `core`/`agent`/`agent.<domain>`, role `main`/`cron`/`sub`/`tool`, Datei `<id>-<name>.json`); `tool` = Einzweck-Fähigkeit mit `{ok,…}`-Ausgang, `sub` = breiterer Job mit Seiteneffekten, beide inline und als Agent-Tool aufrufbar.

## Schreibzugriffe: HITL & Atomarität

- Persistente Writes bestätigt ein Tipp: Karte über `agent.tool_human_approval` (Maker-Checker: Owner ein Tap, Mitglieder je `approval_matrix`; Decline → `{ok:false, cancelled:true}`; Text erreicht die wartende Karte nicht; Format → `packages/CLAUDE.md` *HITL-Bestätigungs-Format*) oder Knopf einer Vorschlags-Nachricht (Callback-Registry, z. B. `rsug`; Werte aus der DB → `docs/reference/packages.md` *Knopf statt Karte*).
- Alle Writes eines Tools in einer PL/pgSQL-Function `fn_<tool>(p jsonb)` (RAISE → Rollback), auch bei 1-INSERT-Tools.
- Nutzerkorrigierbare Fehler als Daten (`{ok:false, reason}` ohne RAISE → `Build-ToolError`), `Stop and Error` nur für echte Ausnahmen (`packages/CLAUDE.md` *Korrigierbare Ablehnung*). `maxIterations` an jedem Agent-Node cappen.

## Anti-Loop-Konvention

Strikter DAG `orchestrator → agent.<x> → tool_* → human_approval`; kein `tool_*` enthält einen Agenten (Depth-Gate → `packages/CLAUDE.md` *Workflow-Bau*).

## Modell-/Kosten-Politik

Alle Sprachmodelle sind Claude (Register `packages/core/seed/ai_models.json`); Denk-Tiefe (`effort`) je Verbraucher bewusst: Router low, Werkzeug-Agenten medium, Berater/Panel high (Opus). Direkte Aufrufe nur über `New-AnthropicMessagesNode`; keine Sampling-Parameter (5.5 lehnt `temperature` ab). `agent.finance` und die Vision-Auswertung bleiben auf Sonnet (Haiku verlor den Vergleich, nicht neu vorschlagen).

## Agenten & Prompt-Design

- Write nur über `agent.<pkg>.tool_*`, kein rohes `postgres_execute`; Read über `postgres_select` (`<pkg>_ro`) + `load_context`; kein Tool → „kein Tool für X“ (Katalog `docs/reference/packages.md` *Write-Tools-Katalog*).
- Orchestrator-Routing kennt kein Paket: WANN welcher Agent steht allein in `provides.agents[].router_description` (`docs/package-contract.md` §2).
- System-Prompt schlank: Tool-Spezifisches in die Tool-Description, Übergreifendes in den System-Prompt, nicht doppelt.
- Agenten schlagen vor, der Nutzer bestätigt: Sie weisen von sich aus hin, nehmen Denkarbeit ab und machen einen konkreten Vorschlag; ungefragte Nachrichten nur, wenn der Nutzer wirklich handeln muss, gebündelt und mit fertigem Vorschlag. Die DB rechnet, die Karte entscheidet.
