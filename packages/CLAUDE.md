# Pakete — paket-übergreifende Konventionen (lädt beim Arbeiten in `packages/`)

Geteilte Gesetze für alle Pakete; Domänen-Deltas → `packages/<pkg>/CLAUDE.md`. Vertrag `docs/package-contract.md`, fn-Kontrakte `docs/fn_catalog.md`, Gründe und Fallen → `docs/reference/packages.md`.

- **Schema-SoT** = die idempotenten `packages/<pkg>/db/*.sql` + `R__fn_*.sql` (ein Thema je Datei, Hilfs-fns dürfen mit); Init und R__ synchron halten, per-fn-Verhalten steht im Katalog. DB-Gesetze → `.claude/rules/sql.md`.
- **Struktur-Invariante** (`layout_lint.ps1`): Allow-Sets nur per begründetem Edit der In-Skript-Arrays bzw. `scripts/build/retired_paths_allowlist.json`; das rote Gate ist der Kontrollpunkt, kein Fehler.

## Bauen im Dienst kern

Agenten, Werkzeuge und Zeitpläne sind Dateien des Dienstes kern (`packages/<pkg>/kern/{agents,tools,crons,services}`) → `provisioning/kern/README.md`.

- **Dienste nie über den physischen Namen:** gebunden wird `core:<alias>` (SSOT `packages/core/manifest.json` `provides.services`) bzw. `<pkg>:<alias>` (Vertrag `docs/package-contract.md` §5.1; `contract_lint` 6).
- **Neues Teil** gehört ins Paket, dessen Manifest es in `provides.{agents,tools,crons,routes}` führt.
- **Agent-Eingang:** Ein Fach-Agent ruft keinen weiteren Agenten (`agent.fn_run_start` lehnt ab Tiefe 2 mit `max_call_depth` ab). Paket-Agenten über `gates`: Package-Active (`core.fn_package_status`, fail-open) → Core-first (`core.fn_onboarding_status('core')`). Geteilt sind nur diese Gates; Onboarding-Pflicht-Gates sind paket-lokal (`refuse`). Core-Agenten (monitor/guide) brauchen beides nicht. Paket-Crons gaten fail-closed (`fn_package_active AND cron_enable`).
- **Write-Tool** nur via `defineWriteTool` (→ `docs/reference/packages.md` *Tool-Bau*); ohne Karte (`defineActionTool`, `defineSendNowTool`) nur mit Grund in `noCard`.
- **Hilfe-Seite des Bots:** Kategorien im `catalog`-Block des Manifests, Texte + Beispiele im Katalog (`<pkg>.help.<id>.*`, deutsche Beispiele = Routing-Case-`task`s). Dann `scripts/build/gen_help_catalog.ps1` (`-Verify` prüft).
- **Feste Nutzertexte nie als Literal:** Katalog-Key, gerendert mit `ctx.texts` bzw. `core.fn_ui_text` in der Empfänger-Sprache; `ui_literal_lint` (Ratchet, §3.11).
- **Command-Registry:** Slash-Befehle leben im `commands`-Block des Manifests; `dispatch:{agent,task}` = der Dienst startet den Agenten, reiner Text-/Callback-Prefix = Laufzeit-`core.callback_handlers`.

### Build-Gotchas

Gründe → `docs/reference/packages.md` *Build-Gotchas*.

- **Free-SQL `postgres_select`:** Description „`SELECT *`, `information_schema`", keine Spaltenliste im Prompt außer `view_hints.ts` (`contract_lint` 31).
- **Bestätigen im Chat:** Karten über das Gate, Fragen des Bots als gespeicherte Frage (`prompt_kinds`, `core.fn_queue_package_prompt`), nie als wartender Lauf.
- **HITL-Gate:** `approval_tier` kommt aus dem `approval_matrix`-Block des besitzenden Pakets (der Lader liest sie, `approval_lint` prüft, auch Stufe `self`); `owner_only` ist doppelt gesichert (Gate + DB-Backstop).
- **Prompt-Caching:** wechselnde Prompt-Teile (Absender, Onboarding, Haushalt) nur ans ENDE des System-Prompts (`promptTail`), nie `$now`/Datum; die Haltepunkte setzt `model.ts`.
- Parametrisierte Query = nur ein Statement.

## Scheduled Workflows (`cron`)

- Eine Datei `packages/<pkg>/kern/crons/*.ts` je Zeitplan, Zuordnung = Manifest-`provides.crons`.
- **Schedule immer aus `core.config`:** `scheduleKey` nennt den Schlüssel `config.schedule.<job>` im Manifest (Cron-Expression, zur Laufzeit gelesen). Schwellen und Modelle ebenso zur Laufzeit per `core.fn_config_require` (ohne Ersatzwert im Code), nie einbacken (`config_test` 4, `config_fallback_lint`).
- **Ableiten statt materialisieren:** Pattern speichern, Vorkommen per testbarer `fn_*(p_date)` berechnen (DB-Test zuerst, Vorlage `test_fn_recurring_due_open.sql`); nur nicht-ableitbaren State (Skips) materialisieren.
- Deterministische Crons brauchen keine Agent-Test-Tier (Beispiel → `docs/reference/packages.md` *Scheduled Workflows*).

## Tool-Bau: paket-übergreifende Verträge

- **KI-Tool-Namen:** gebundene Write-Tools tragen `tool_`, bare nur `web_search`/`postgres_select`/`load_context`/`expert_panel`; geteilte Tools behalten ihren KI-Namen (LLM-Vertrag). Modell-Texte Englisch, gespeicherte `description` Deutsch.

### Verb-Taxonomie

- **`create_*`** neue Stammdaten-Entität (Pflicht-Dublettenprüfung; darf verknüpfte Zeilen erzeugen). Ausnahme `create_case_task` (disposable Child, keine Dublettenprüfung, kein HITL).
- **`book_*`** verbucht Transaktionen auf bestehende Entitäten. **`set_*`** partielles UPDATE (`COALESCE(NULLIF(p->>'feld',''), spalte)`), legt nichts an; entitäts-besessene Recurring in-place ändern und beim Deaktivieren mit-pausieren; Validity-Split nur im standalone `set_recurring_payment`.
- **`record_*`** idempotenter UPSERT auf externen Schlüssel · **`cancel_*`** Abbruch auf terminalen Nicht-Erfolgs-Status mit Historie · **`export_*`** Datei-Egress (erster gegateter READ-Egress). Verben mit Mindest-Stufe: `$ApprovalVerbFloor` (`scripts/build/lib/approval_matrix.ps1`). **`reset_*`** nie Agent-Tool (`contract_lint` 48; Owner-Ops), nicht `purge` (Deinstallation) und `clear_*` (Test-Sentinel).
- Read/Helper: `resolve_*` (Name→ID, 0/>1 → `{ok:false}`), `get_*`, `fetch_*`, `verify_*`/`validate_*`, `<entity>_context()`. Begründungen → `docs/reference/packages.md` *Entscheidungen*.

### Post-State-Vertrag (Erfolgs-Rückgabe)

Jede Write-`fn` gibt im `ok:true` genau drei Kategorien zurück: (1) Handles (`id`s erzeugter/berührter Entitäten), (2) berührten Post-State (Saldo jedes berührten Kontos, `shares`/`avg`, `remaining_debt`, `status`; in der fn nach dem Trigger in derselben Transaktion gelesen, kein zweiter Lese-Aufruf, kein breiter Snapshot), (3) DB-berechnete Größen, die der Aufrufer nicht geliefert hat. Kein Echo von Eingaben, keine nackten Counts. Test-Seite → `.claude/rules/sql.md` *DB-Tests*.

### Korrigierbare Ablehnung

Nutzer-korrigierbare Fehler (Oversell, Über-/Unterzahlung, nicht-positive Beträge, Typ-Mismatch …) gibt die fn vor dem Write als Daten zurück: `{ok:false, reason:'<EN mit Beträgen>', <zahlfelder>}`, kein RAISE (der löste je Fehlgriff einen Owner-Alert aus). Der Dienst reicht `reason` ans Modell weiter. Echte Ausnahmen (not-found, already-closed, DB-CHECK/Trigger) bleiben RAISE; wo möglich ein spiegelnder `CHECK` als Backstop.

### HITL-Bestätigungs-Format

- **Die Karte ist eine Struktur, kein Text:** `card` liefert Titel-Key und Zeilen mit typisierten Rohwerten (`CardSummary` in `provisioning/kern/src/types.ts`); das Gate rendert sie je Empfänger in dessen Sprache. Texte als Keys im Textkatalog des Pakets (`docs/package-contract.md` §3.11).
- Titel `Verb + Objekt` ohne Zusatz; ein Feld pro Zeile `• <Label>: <Wert>`, Labels nutzerfreundlich (nie DB-Spaltennamen; Laien-Prüfstempel vor dem Push); ENUMs als `kind: 'enum'` (Wert-Key `<pkg>.enum.<typ>.<wert>`).
- **Beträge und Daten nur als `kind: 'money'`/`'date'`** — nie hart „€"/„EUR"; `currency` aus der Zeile, festes `'EUR'` nur, wo das Datenmodell nur Euro kennt.
- **Je Art dieselben Zeilen**, leer = `—`; optionale Info ohne Wert `omit_empty` (entfällt); Vorgabe `is_default`. Plain text, kein Markdown (auch nicht im Katalog: `_ * [` Backtick). Knöpfe, Bild, Bildzeile und Teile langer Karten macht das Gate; Laien-Gerüst → `docs/reference/packages.md` *HITL-Karten*.
- **Ganzer Text zum Prüfen:** Zeilenart `body` (nie gekürzt); formuliert das Modell ihn je Aufruf neu → `repeat_key` (`docs/reference/core.md` *Wiederhol-Sperre*).
