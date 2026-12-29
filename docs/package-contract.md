# Core ↔ Package Contract

**Status:** Phases 1–5 of the Core/Package architecture (plan `tender-stargazing-shannon`) are **built**:
the DB framework + role model, the package tree (`packages/*`), the package-aware
toolchain, the finance extraction, and the **full lifecycle** — install/uninstall/activate/deactivate +
`backup` restore-before-install + bare-core-from-tarball (`provision.sh` = core bare + per-package loop). This
document is the **authoritative specification** of the contract surface — manifest, standardized package
files, DB isolation, and the CLI lifecycle. The implementing tooling (build/apply/deploy/seed,
`pkg_lifecycle.sh`) is built against this spec; the per-package install state-flow is in §6.

The contract is intentionally **0.x** (pre-1.0 SemVer: a minor bump may break) until the second
package confirms it (D8, §7). `CORE_API_VERSION` lives in `core.config (category='api',
key='core_version')`, seeded from the `.config` block of `packages/core/manifest.json` (§3.6).

---

## 1. CORE_API_VERSION & compatibility

- A package manifest declares the **minimum** `core_api` it needs (e.g. `"0.1.0"`).
- `core.fn_pkg_check_deps(p jsonb)` gates install/update with **SemVer-caret** semantics:
  compatible ⟺ *same major* **AND** *current ≥ required* (element-wise int compare). In 0.x the
  major is `0`, so any `0.y.z` package is checked against the current `0.Y.Z` core.
- Package roles never read `core.config` directly (§4). They obtain the value through the
  published `SECURITY DEFINER` read-fn `core.fn_core_api_version()`.
- **Breaking the contract** (removing/renaming a published read-fn or service alias, changing a
  `fn_*` return shape, an incompatible manifest-field change) ⟹ bump the **major** once ≥ 1.0;
  in 0.x ⟹ bump the **minor** and re-check every installed package on `update` (R9).
- **History:** `0.2.0` (paperless Phase 2) — additive: cross-package tool services (§5.1: object-form
  `provides.services`, qualified `core.services` rows + `permission`, `core.fn_resolve_service`); packages consuming `<pkg>:<alias>` services declare `core_api` `0.2.0`.
  `0.3.0` (Textkatalog Phase B) — packages read `core.fn_ui_text` for DB toasts, manifest text fields retired into
  the catalog (§3.11). `0.4.0` (Textkatalog Phase C) — additive: the recipient-text window `core.fn_ui_texts_for`
  (granted to every package role), `fn_advisor_review` alerts/digest as typed `tpl` structure, `validate_fn.display`
  may be a typed value (§3.9), `core.fn_staleness_alert` key overload.

---

## 2. `manifest.json` (one per package, fail-fast on a missing required field)

| Field | Req | Meaning |
|---|---|---|
| `name` | ✓ | Package id = schema name = role prefix. Must match `^[a-z][a-z0-9_]*$` (validated by `core.fn_provision_package_roles`). |
| `version` | ✓ | SemVer of the package. |
| `description` | ✓ | Long English technical description (developer/model layer; non-empty). Not shown to the owner. The owner-facing name + one-liner (AppStream `name`/`summary`/`description` triad) live in the text catalog as `<pkg>.package.name` / `<pkg>.package.summary` (§3.11; the former manifest fields `display_name`/`summary` are retired, `contract_lint` 15). |
| `core_api` | ✓ | Minimum `CORE_API_VERSION` required (SemVer). |
| `runtime` | – | Where the package's agents, tools and crons run: absent = as n8n workflows, `"kern"` = as files under `packages/<name>/kern/` in the agent service `kern` (`provisioning/kern`); any other value fails the build. Never both forms: with `"kern"` the package ships no workflow of its own; only core keeps some: its `provides.services` and the workflows listed in `$KernStaysInN8n` (`scripts/build/lib/agent_routing.ps1`, checked by `contract_lint`), and the dispatchers hand its agents to the service. `install_kern.sh` starts such a cron only once its n8n form is gone: it needs a `retired_workflows.list[]` entry with `kern_cron: "<pkg>.<cron>"`, or its key in `retired_workflows.kern_new` when n8n never had it. |
| `requires` | – | `[]` of package names that must be installed **and** `active` first (dep graph, checked **before** any mutation). |
| `schema` | ✓ | The package's primary Postgres schema name (= `name`; **Core exception** — multi-schema `core`+`agent`, see the privileged fields below). |
| `provides` | ✓ | `{ agents[], tools[], crons[], routes[], config[], models[], services{}, reads[]? }` — what the package adds (drives catalog/onboarding/routing materialization in later phases). `services` is the host's public service surface (§5): a `{ alias → workflow-name }` map (bare alias keys); consumers reference it as `core:<alias>`. A non-core package with `runtime: "kern"` declares cross-package **tool services** in object form `{ alias → {workflow, description, permission, inputs} }` (§5.1), referenced as `<pkg>:<alias>`. `reads[]` = provider-owned read-fns this package publishes for OTHER packages to consume cross-package (mirror of `consumes.reads`, §4.2; e.g. `["finance.fn_liquidity_snapshot()"]`). `agents[]` = objects `{name, router_description, order, fallback_for?}`: `router_description` (EN, layer 1, **required** for every agent except `orchestrator`) is the agent's **whole routing knowledge** — what it handles, its boundaries (`NOT for … -> agent.<x>`, every `agent.<x>` must be a declared agent — a reference to an agent of a package ABSENT from the repo is only a warning, Phase D; a near-miss of a declared/present name stays an error), which attachment document kinds it accepts; the build bakes it into the router's call-tool description, the core router prompt names no package (Phase C). `fallback_for` (optional list, allowed kinds: `attachment`) = this agent receives an attachment whose kind stays unclear; each kind is claimed by at most one agent across all packages (the build throws otherwise). Enforced by `scripts/build/lib/agent_routing.ps1` (build + `contract_lint` Check 19). |
| `consumes` | – | `{ services[], reads[] }` — namespaced core service aliases `core:<name>` (§5) + opt-in tool services of other packages `<pkg>:<alias>` (§5.1, never the own package) and published read-fns the package may call: `core.fn_*(…)` (host read windows) **and** cross-package `<pkg>.fn_*(…)` declared in that provider's `provides.reads` (§4.2, optional dependency). **The lint source** for D9/D10: a package may only reference what it declares here; `contract_lint` reconciles non-`core.*` entries against the provider's `provides.reads` (fail-closed). |
| `context_validators` | – | `{ "<context_name>": "<schema>.<fn>" }` — declares a structural validator for a package-owned `core_contexts` facts-sidecar (§3.3). The host seeds it into `core.context_validators`; the core trigger dispatches generically. `<schema>` **must** equal `name` (own-schema-scoped). |
| `context_renderers` | – | `{ "<context_name>": "<schema>.<fn>" }` — declares the header renderer (`fn(text)→text`) for a facts-carrying `core_contexts` row (§3.3). Host seeds it into `core.context_renderers`; `core.fn_fetch_context` (SECURITY DEFINER) dispatches + wraps banner/stamp/prose generically. Own-schema-scoped; **core** may bind `agent.*` (only the host `family` renderer; package contexts register their own renderer, e.g. `finance.fn_render_finance_profile`). |
| `advisors` | – | **Nested** `{ "<domain>": { "plan_context": "<context>", "review_fn": "<schema>.<fn>", "advisor_agent", "learn_notes"? } }` — declares an advisor domain (Soll-Ist drift/staleness/digest, §3.3). Host (`_seed_advisors`) seeds it into `core.advisors`; the generic wrapper `core.fn_advisor_review_evaluate` dispatches + latches. `review_fn` (`fn(text,text,jsonb)→jsonb` = domain, person_id, observations — P2a uniform person-fanning) own-schema-scoped. Tuning lives in `core.config`. Optional `learn_notes` (bool, default false, Phase A) = the plan document may carry owner-confirmed learned notes (`## Gelernt`, `core.fn_note_context_allowed`); household plan contexts only (`contract_lint` 16c). Optional `own_review_cron` (bool, default false, Roter Faden) = the domain reports under its own switch, so the plan alerts (`drift_check`) and the plan review (`plan_review`) skip it (estate: `review_register`, `estate.fn_morning_due`). Optional `plan_step` (bool, default false) = the domain offers the recommended onboarding plan step (button `plan:<domain>` → `advisor_agent`; §3.2); the package then carries `<pkg>.plan.name` in every language (reminder, menu and plan card name the plan); with it, optional `gaps_fn` (`fn(text,text)→int`, open points of the active plan) and `readiness_fn` (`fn(text,text)→jsonb {ready, missing:[{key, section}]}`, hard minimum data for a meaningful plan; missing-item texts `<pkg>.plan_ready.<key>`, short button text `<pkg>.plan_ready.<key>_short`), both own-schema-scoped and read only by `core.fn_advisor_plan_status` (`contract_lint` 16c). Optional `handoff_agent` (`agent.<name>` from this package's `provides.agents`, only with `plan_step`; build-time only, not seeded) = the agent that enters what the user agreed in the plan conversation: it switches on `handoff_tasks` at the plan tool and the orchestrator arm behind the [Enter now] button (`handoff:<domain>:<max_task_id>`, `core.fn_handle_handoff_cb`; `contract_lint` 16c). Optional `plan_validate_fn` (`<pkg>.fn_*`, `fn(jsonb)→text`, error text or NULL; own-schema-scoped, no `plan_step` needed) = the structural check of the plan document's facts: the third lookup of `agent.fn_validate_context_facts` after `context_validators`, so the plan does not become a facts-context (reset, learn pre-filter and staleness guards read only `context_validators`); a context carries only one of the two bindings (`contract_lint` 16c/41). Optional `rollout_fn` (`<pkg>.fn_*`, Signatur `(text,text)`, returns `{wait?, messages:[{msg, buttons, latch}]}`): the package step of the guided sequence after publishing (`core.fn_plan_rollout_next`). A message without a button is dropped; errors are neutral. Optional `ask_data_fn` (`<pkg>.fn_*`, `fn(text topic, text ref, text chat_id)→jsonb`, only with `plan_step`): the data behind the advisor button of a proactive package message (`plan:ask:<domain>:<topic>:<ref>`, `core.fn_handle_plan_cb`, no active plan needed); typed fields only, NULL = nothing left to do (hint instead of an advisor run); errors are neutral. Optional `handoff_check_fn` (`<pkg>.fn_*`, `fn(jsonb)→jsonb`) = the entry check of an agreed entry: `{mode: agree or recheck, domain, chat_id, kind, payload, text, option?, task_id?, status?, wanted?}` → `{ok:true, call}` or `{ok:true, calls}` (the finished write-tool call, stored as `wanted`), `{ok:true, unsupported:true, blocked_code, call?}` (entry starts `deferred`, a buildable call is still stored as `wanted`; codes = catalog keys `<pkg>.handoff.blocked.<code>`) or a correctable `{ok:false, code, reason}` with `candidates`, `missing` or `options` (`handoff_choice_needed` with exactly one `recommended` option); called by `agent.fn_advisor_save_section` (agree) and `core.fn_handoff_register` (recheck). Optional `handoff_diff_fn` (`<pkg>.fn_*`, `fn(int task_id)→jsonb [{field, wanted, current}]`, empty = as agreed) = the derived difference between `wanted` and today's state of the entered thing, never stored; an agreed call with nothing entered yet is an element with `call:{tool, input}`. Optional `entry_effects_fn` (`<pkg>.fn_*`, `fn(text domain)→jsonb {accounts:int}`) = how many accounts carry a warning that only comes from agreed entries not yet entered; with `accounts > 0` the list after publishing gets the line `core.handoff.effect`. All three errors are neutral. Optional `alert_prompt_fn` (`<pkg>.fn_*`, `fn(jsonb alert, text chat_id)→jsonb {kind, card, options, payload, open_key}` or NULL, no `plan_step` needed): turns one new plan alert (`core.fn_advisor_hint_due`) into its own matter of the morning message (`core.fn_advisor_alert_prompts`: the question is stored ready and goes out on the tap or as the only matter of the day; `open_key` = key prefix of its entry in `<pkg>.fn_open_items`; at most one per run, not on the first run; NULL, an error or a refusal keep it a line of the alert); signature checked by `contract_lint` (ALERT-PROMPT). |
| `context_scopes` | – | **Nested** `{ "<context_name>": { "scope", "write_permission" } }` — declares the scope (`household`/`per_user`) + write_permission (`owner_only`/`adults_only`/`own_user_only`) of a facts-context (§3.3, P0a). Host (`_seed_context_scopes`) seeds it into `core.context_scopes`; `agent.fn_check_write_permission` enforces it (identity from `fn_resolve_sender`). Data enums, **no** own-schema check. Every `context_validators` key needs a row (`contract_lint` Check 10). |
| `context_skeletons` | – | **Nested** `{ "<context_name>": { agent_name, description, content, facts } }` — package-owned facts-contexts whose EMPTY skeleton the package itself creates (Install-UX-Phase 6; Debian-postinst pattern). Host (`seed_data.sh _seed_context_skeletons`) inserts the row **insert-only** (`ON CONFLICT DO NOTHING`, lazy, `managed_by='agent'`, `package=<pkg>`) on every install/update, also with `--no-seed` — existing (PII) facts are never touched; `fn_pkg_purge_data` removes it with the package. Every key must be a `context_validators` key and must not be `per_user`; conversely every household-scoped `context_validators` key needs a skeleton (`contract_lint` 15b/16a; details §3.3). |
| `monitor_acquisition_methods` | – | **Nested** `{ "<method>": { acquire_fn, validate_fn, params_description } }` — package value-acquisition methods of the core trigger monitoring (§3.9, Phase B). Host (`_seed_monitor_acquisition_methods`) upserts them into `core.monitor_acquisition_methods` (fns own-schema-scoped, `(jsonb)` arity); `params_description` (EN) is build-time data baked into the monitor tools; the owner-visible name lives in the text catalog (`<pkg>.monitor_method.<method>`, §3.11). **Core** declares none (its builtins are init rows). `contract_lint` Check 18. |
| `languages` | – | **Core only.** `{ "_comment", "list": [ { code, name, locale, date_pattern, ord, aliases[] } ] }` — THE list of supported languages for fixed user texts (§3.11). Host (`_seed_ui_languages`) upserts it into `core.ui_languages` (never deletes a code in use); `locale_lint` keeps every `locales/` complete against it. |
| `personas` | – | **Core only.** `{ "_comment", "list": [ { code, ord } ] }` — THE list of bot personas per person (`family.persons[].persona`; `neutral` = key omitted). Host (`_seed_ui_personas`) upserts it into `core.ui_personas` (never deletes); every code needs `core.persona.name.<code>` (`locale_lint`) and, except `neutral`, a `### <code>` section in `packages/core/contexts/persona_styles.md` (`contract_lint`). |
| `retired_workflows` | – | `{ "_comment", "list": [ { "id", "name", "since", "kern_cron"? } ], "kern_new"?: ["<pkg>.<cron>"] }` — explicit tombstones of workflows this package once shipped (Phase A; dpkg `rm_conffile` analogue). `deploy_workflows.sh retire_workflows` deletes them on existing instances after the import (GET name check, 404 = already gone, an active trigger ⟹ one n8n restart). A retired id must not be in the tree nor referenced (`contract_lint` 16e). `kern_cron`/`kern_new`: see `runtime`. **Bei uns anders:** no set-based prune (ApplySet/Flux) — n8n workflows carry no ownership label, a name-prefix prune would be heuristic. |
| `retired_credentials` | – | `{ "_comment", "list": [ { "name", "type", "env_keys": [], "since" } ] }` — explicit tombstones of n8n credentials this package once created (paperless v0.3.0; sibling of `retired_workflows`, dpkg `rm_conffile` analogue). `deploy_workflows.sh retire_credentials` runs right AFTER `retire_workflows` (the retired workflows referenced them): deletes only on matching name AND type (mismatch = warn), 404/absent = already gone, never fatal; then strips exactly the listed `env_keys` from `/etc/lifeagents/<pkg>.env` (no secret left behind). `contract_lint` 16f: a retired name/env key belongs to no current `credentials` entry. **Bei uns anders:** tombstones, not a reconcile — same reason as `retired_workflows` (external credential names do not even carry a package prefix). |
| `catalog` | – | Capabilities-catalog **block** owning the STRUCTURE of this package's `/help` categories + tail sections (§3.5): `{ ord, categories[{id,ord}], tail[{id,ord}] }`; the texts are catalog keys `<pkg>.help.<id>.*` (§3.11). `build.ps1` renders one fragment per catalog language from it + the co-located tool `_manifest`s; the host composes all fragments by package `ord`. |
| `commands` | – | Slash-command registry **block** (WS-5): `{ list:[{cmd, visibility:owner\|member\|all, dispatch?:{agent,task}}] }` — the single SoT for the package's deterministic Telegram commands; the menu text is the catalog key `<pkg>.cmd.<name>` (§3.11, ≤ 48 chars per language). Feeds `scripts/command_lint.ps1` (coverage vs the orchestrator `Command router` + the `/help` tail in every language, fail-closed) and `setMyCommands` (owner menu = visibility IN (owner,all); default menu = visibility IN (member,all); one menu per catalog language + a fallback in the owner's language, §3.11). Hidden deterministic commands (the `$hidden` allowlist in `scripts/command_lint.ps1`) are allowlisted in the lint, not registered. **`dispatch:{agent,task}` (optional, WS-5 estate `/notfall`) = a CODE-PATH command:** `build.ps1 $CommandDispatchList` (mirror of `$OnboardingDispatchList`) generates a `/xxx` switch case in the orchestrator `Command router` + a Run/Relay dispatch arm → `agent.<agent>` INLINE (message.text path, synthetic `task`, `call_depth=1`; fallback stays LAST). Core commands (`/help`/`/onboarding`/`/start`) have NO `dispatch` = host-bespoke handlers. **Discriminant (§8):** a code-path command → the build-time `Command router` switch; a pure text-/button-callback prefix → the runtime `core.callback_handlers` registry. |
| `backup` | – | Declarative backup surface (§3.7) — which of the package's user-data tables the CLI (`lifeagents backup`) dumps/restores: `{ schema_dump?, exclude_tables[]?, full_tables[]?, filtered_tables{qual→WHERE}?, system_tables[]?, removed_tables{}?, removed_columns{}?, renamed_columns{}? }`. Read by `backup_cli.sh` (jq), not by SQL. |
| `credentials` | – | Declarative package secrets (§3.8) — the n8n credentials a package needs from external API keys: `{ "<name>": { placeholder, name, type, required?, env{ KEY: {field, validator?, secret?, prompt} } } }`. Read by `inject_credentials.sh` + the stage-4 wizard (jq), never by SQL. |
| `approval_matrix` | – | Maker-checker tier per HITL-gate caller of this package (§3.10): `{ "<workflow-name>": { tier, reason[, break_glass] } }`. Build data (`build.ps1` injects the tier, `approval_lint` verifies), read at start by the service with `runtime: "kern"` — never by the installer or SQL. |
| `app_screens` | – | Screens this package contributes to the Telegram Mini App (reads, plus one-tap actions from the callback registry; §3.12): `{ "<screen>": { handler_fn, ord, icon } }`. Host (`_seed_app_screens`) seeds them into `core.app_screens`; `core.fn_app_screen` dispatches generically. Own-schema-scoped, `(jsonb)` arity. |
| `prompt_kinds` | – | Package kinds of the open question (`agent.chat_prompts`, button data `q:<id>:<key>`): `{ "<kind>": { answer_fn, on_reply } }`. Host (`_seed_prompt_kinds`) upserts them into `core.prompt_kinds` (core kinds are init rows, the core manifest declares none); `core.fn_answer_chat_prompt` runs `answer_fn(jsonb)` generically. `on_reply` = `resend` (the question stays where it is with working buttons and is never repeated below a reply; it is sent again only when the user goes on: [Weiter], the plan button, or "weiter", which the advisor answers with an empty reply; after a reply of any other agent all waiting cards of that advisor pause (`core.fn_chat_prompt_pause`): what is shown stays where it is, its buttons keep working, it pins no routing and lets package notices pass; advisor cards; a hint card is re-read from `hints_fn` first and withdrawn once it no longer applies) or `supersede` (unprompted package notices: a bot reply to something else makes the notice step back, its buttons keep working for 30 days, it is never sent again). Own-schema-scoped, `(jsonb)` arity; uninstall removes the kinds and their open questions (`core.fn_pkg_purge_data`). A package creates a notice only through `core.fn_queue_package_prompt` (refuses `busy` while another question is queued or freshly open or a turn is running; a paused question does not count) and sends it through `core:send_chat_prompt` with `send_next: 'notice'` from its own cron, or `'morning'` when the shared morning message sends it as the only matter of the day; nothing else sends a notice: it never appears below a reply or after a tap. `resume: true` creates nothing and returns the question whose delivery Telegram never confirmed, so the next cron run sends it again; `drop_lost: true` withdraws such questions instead and returns their payloads as `dropped`, for a notice whose figures age and must be rebuilt. A queued question whose turn ended without sending it steps back on the next call. `payload.subject` names the matter: a new notice replaces an older one of the same kind and subject. The card may carry `picture {template, data, caption:{key, params}}` with typed values: the question then goes out as a protected photo with one caption line, the answer buttons and `q:<id>:text` (show as text, a reserved option key); the text lines stay the fallback. A switch-off button goes into `extra_buttons` (`cron_off:<key>`), so photo and text carry it alike. The card may also carry `extra_buttons [{label_key, data}]` (only `plan:ask:<domain>:<topic>:<ref>` and `cron_off:<key>`, the latter only for the owner): after the answer buttons (`extra_first: true`: the `plan:ask` buttons before them), on the photo and in the text version. A `hints_fn` hint may carry `picture` (same shape); the hint card shows it with the warning line as caption. A tool inside a running turn may queue a question with `in_run: true` (its own chat only; an open or waiting question is `busy`, a paused one is not); the orchestrator sends it at the end of the turn. Options may carry `label_params`; an `answer_fn` may return `reply` (one `{text, buttons}` or a list) for new messages to the tapping person and `rollout: true` to start the guided steps; a follow-up question is a queued row with `payload.asked_from` = the tapped id. |
| `config` | – | Per-package central config block `config.<category>.<key> = { value, description, summary, … }`, seeded into `core.config` (§3.6). |
| `cron_labels` | – | `{ list[], person?, mandatory[]? }` — the package's reminders: the household ones (`list`) are switched by the owner, the personal ones (`person`) by each person for themselves in `/reminders` or at the card, `mandatory` = legally required reminders shown as info only (§8); the texts are catalog keys `<pkg>.cron.<key>.*` (§3.11, §8). |
| `messages` | – | `{ "<key>": "now" \| "today" \| "standard" \| "silent" }` — the class of every message nobody asked for (rule 23 in `docs/reference/ui.md`). Every send helper takes `-Message '<key>'`, or `'reply'` for an answer in the chat that triggered it; the build stops without it. Anything but `reply` arrives without sound outside the reminder window (`general.reminders_from`/`_until`, filled in by the installer); `silent` never makes a sound. `now` and `today` are the urgent classes and need an entry with a reason in `scripts/build/cron_toggle_lint_allowlist.json` (`urgentMessages`). Every `prompt_kinds` key is listed too. Enforced by `cron_toggle_lint` (l). |
| `messages_open` | – | `{ "<key>": "open:<kind>" \| "app:<screen>" \| "none: <reason>" }` (several with a comma) — where each key of `messages` stands while it waits for the user (rule 24 in `docs/reference/ui.md`): an entry of the package's `fn_open_items` (§6 hook), a notice of an app screen, or a reason why it waits for nothing. Enforced by `cron_toggle_lint` (l). |
| `callback_handlers` | – | **Nested** `{ "<prefix>": { handler_fn, member_permeable, app_allowed? } }` — package button prefixes dispatched by `core.fn_dispatch_callback` (§8). The handler returns `{ok, toast?, edit?, reply?, then?, choice_card?, owner_notice?, route?, run?, rollout?}` and never RAISEs; `toast` only for a refusal or a hint the line does not carry (a wait, whose setting changed), never a repeat of the line. Every tap ends in the one button exit `core.sub_mark_tapped` (`docs/reference/packages.md` *Knopf-Ausgang*): on `ok:true` the tapped message keeps its text and formatting, loses its buttons and shows one line below in the past tense, `edit.append` (rendered by the handler in the tapper's language) or else the button's past form `<key>_done` from the catalog (`core.fn_tap_line`; `Gewählt: <label>` for a label without a catalog key); on `ok:false` with `edit.append` the same happens with that line (e.g. why nothing was created), with an `edit` without `append` (a stale button) only the buttons go; a refusal without `edit` leaves the message as it is (the button may still count later). A list with buttons per number returns `edit.mode: 'rows'` and `edit.buttons` = all rows that remain, computed from the database: only the tapped row goes, the text stays. A `parts` entry is `{t, b?, u?}` (`b` bold, `u` an http(s) link). Everything beyond that line is a new message: `reply` = `{text, buttons, parts?}` (or an array of them) to the tapper, `then: 'next'` = send the waiting question now (`core.fn_next_chat_prompt`), `choice_card` = a new picker card, `owner_notice` = text the orchestrator sends to the owner (e.g. a member created something by button), `run` = start a sub-workflow whose result follows as its own message (`core.sub_run_tapped`), `rollout` = `{domain, agent}`, send the next plan step now (`core.sub_plan_rollout_next`), `route` = an orchestrator path (`onboarding`, `plan`, `handoff`, `reminders`, `llm_probe`, `replay`, `hitl`). Route `hitl` (confirmation cards, core only) is not marked by the generic exit, the gate marks its card itself; its result also carries `action` (`decide` or `text`), `stage` and `resume_url`, or `token`, for `core.sub_hitl_tap`. No handler replaces the text of the tapped message (`edit.text`; `contract_lint` (44)). |
| `protected_contexts` | – | List of the package's instruction contexts that cannot be deleted (§3.4). |
| `read_surface` | – | Declares the package's read window for the core agents (`preferred_views` feed the SELECT-node descriptions at build time; §4.1). |
| `migrations` | ✓ | Path to the package's `db/` migration set (own schema only; **no core/agent DDL** — DB4/R11). |

The **core is itself a package** (`name: "core"`, always `active`) for homogeneous handling (D1/PM4) — but
as the **privileged host** it is the one documented exception to the single-schema / isolated-role model:

- **`privileged: true`** — the core package is **exempt from the per-package role isolation** of §4. It is
  **not** provisioned `core_rw`/`core_ro` (`core.fn_provision_package_roles` is **not** called for it); the
  core workflows use the host n8n credentials (`n8n write` + the RO leases). A normal domain package never
  sets `privileged`.
- **`schemas` (array)** — the core owns **two** Postgres schemas (`core` + `agent`, the shared framework,
  both *never dropped*). `schema` (singular, = `name`) stays for homogeneity; `schemas` lists the full set
  it owns. A normal package owns exactly one schema (`schemas` = `[name]`, may be omitted).

`privileged` is **only** valid on the core package (`schemas` may appear on any package, see above); the registry/catalog/lifecycle treat core like any
other package (it has a manifest with `description`, a registry row, a catalog fragment).

---

## 3. Standardized package declaration files

### 3.1 `contexts/*.md` (D4)

Each file becomes one row in `agent.core_contexts` on install, stamped with the **typed columns**
`package='<name>'` (ownership / uninstall-purge key) and `managed_by='seed'` (sync provenance — both
are real columns since D14/WS-B2, not `metadata` keys; `--purge` drops `WHERE package='<name>'`),
removed on uninstall/purge. YAML frontmatter, then the body — the three-field seed-context schema:

| Frontmatter | Meaning |
|---|---|
| `description` | Required, non-empty (manifest index for lazy contexts). |
| `agent_name` | Empty ⟹ `NULL` (visible to all); else the owning agent, or an audience that agents load by name (`advisor` = every advisor, passed as `audience` to `agent.tool_load_context`; placed right after `global_instructions`). |
| `load_strategy` | `static` \| `lazy`. |

Filename (sans `.md`) = the DB `name`, must match `^[a-z0-9_]+$`. **Deletion protection is NOT a
frontmatter field** — it is declared per package in the manifest `protected_contexts` list (§3.4), which
also covers runtime-created contexts that have no `.md` (e.g. `family`, `finance_profile`).

### 3.2 `onboarding/sections.json` (WS-B3, O3 — DRY onboarding, replaces the D3/K5 delegation model)

`[ { "key", "ord", "gates_advisor"? } ]` — the package's own onboarding sections (no `handler`/`content_ref`:
there is **no cross-agent delegation**). The label of each section is the catalog key `<pkg>.onboarding.<key>`
(§3.11; the `/onboarding` menu shows it in the viewer's language, the state-table column `label` is the German
model-facing projection seeded from `locales/de.json`; a `label` in `sections.json` is retired, `contract_lint` 15).
The host seeds them into the package's own state table via `seed_data.sh` (`_seed_onboarding_sections`). Model
(owner decision O3):

- **Core owns the generic onboarding *feature*, not per-package copies.** The tri-state machine lives once
  in two **package-keyed** core functions — `core.fn_onboarding_status(p_package)` (SECURITY DEFINER, the
  published read window — combined: it returns the core leg **and** the named package's leg in one call) and
  `core.fn_set_onboarding_section(p jsonb {package,section_key,status})` (SECURITY INVOKER — the write stays
  bounded by the caller's own grants). Both are EXECUTE-granted to the package roles in
  `core.fn_provision_package_roles`. Status is `text + CHECK ('unknown'|'completed'|'skipped')` — **not** a
  shared cross-schema ENUM (avoids the restricted-role type-USAGE trap; Crunchy "Enums vs CHECK").
- **Each package owns only data:** a state table of the **homogeneous shape** `<schema>.onboarding_state`
  (`section_key`/`ord`/`label`/`status`/`updated_at`/`status_changed_at`) in its own schema, seeded from its
  `sections.json`. The host maps the package key → `<pkg>.onboarding_state` by **convention** (derivable →
  no registry, "one fact one address"); the package key is a build-time constant, never `$fromAI`. Core's
  own onboarding table is the host-exception `agent.guide_onboarding_state` (key `'core'`, holds `household`).
- **Agent-driven on first invocation:** the owning agent requests its onboarding itself — the finance agent
  reads `core.fn_onboarding_status('finance')` at its entry (under its read role) and, when incomplete,
  proactively guides capture with its own tools + marks sections via its `set_onboarding_section` tool. There
  is **no** guide→package delegation: the guide onboards only `household`; each package onboards its own
  sections. The mandatory-onboarding gate (finance advisor pre-req, finance-owned key `feature.onboarding_gate`) reads the same combined
  fn (`core.complete AND package.complete`), except that open sections marked `"gates_advisor": false` in `sections.json` do not block it (finance: the emergency reserve and the monthly statement check). The flag only matters for a package whose advisor has such a hard entry gate and is not itself the onboarding agent (finance); career's advisor onboards its own sections, estate has no package gate.
- **Next-step card + follow-up (Roter Faden):** after every `set_onboarding_section` that closed an area
  `core.sub_onboarding_progress` runs: the guide's tool calls it (`New-OnboardingProgressCallNode`, fire-and-forget), for a
  run in the service `kern` `agent.sub_dispatch_agent` does, before the answer. `core.fn_set_onboarding_section` returns `area_completed_now` (this call closed the area — advisory-locked per
  (package, person), exactly once per transition) and `area_all_skipped`; the sub then sends the `/onboarding` overview
  with a header ("<area> set up") and its "Weiter" button, once the learn-loop offer (owner, after the LAST area) and once
  "you can start" to the paired members (household done) — latched in `core.fn_onboarding_progress_event`. The agent
  therefore never points to the next area itself (`packages/core/contexts/global_instructions.md` *Onboarding hand-off*). Stalled onboarding is
  followed up in the morning message (`core.cron_morning` → `core.fn_onboarding_nudges_due`: 3 / 10 idle days on
  `status_changed_at`, then silence until new open sections appear) — so `status_changed_at` is part of the convention
  and is stamped only by `fn_set_onboarding_section` / `fn_reset_onboarding_state` (status changes, not label resyncs).
- **Plan step:** an advisor domain with `advisors.<domain>.plan_step` (§1 table) gets a *recommended* step
  behind its package's sections — never a section: it counts neither in the progress nor in the "all set up" latch
  (`fn_onboarding_progress_event` and the setup nudges read only `sections`), it never blocks the path to other areas.
  A started plan (draft) has its own reminder, also in the morning message (`core.fn_advisor_resume_due`: 4 / 14
  idle days on the draft, then silence; never about agreed items still open after publishing — that list comes once,
  then stays visible in the menu; texts name the plan with `<pkg>.plan.name`). Both nudges share `core.fn_nudge_stage`:
  at most one follow-up per person and day across them, and the setup nudge stays silent for the owner while a started plan is the next step. The menu reads it from `core.fn_advisor_plan_status` (own DEFINER window, main credential;
  `fn_onboarding_overview` stays sections-only, its card/cron callers never pay for or fail on package fns; a failing
  package fn degrades to neutral) — the one address for state `none|draft|gaps|complete`, `open` = `gaps_fn`, `ready`/`missing` = `readiness_fn`, `can_write`
  = owner, as the plan tools are `owner_only`. Available once no *gating* section of the package is open (same
  `gates_advisor` rule as the advisor gate). "Next" points to it on that package's done card, when no section is
  open anywhere, or (owner only, started advice comes first) while a ready draft is younger than
  `advisor.resume_last_days` or its last reminder is still due (`core.fn_get_next_step` rule 3a); missing minimum data turn the button into "First: <section>" (`onboarding:<pkg>:<section>`).
  The button `plan:<domain>` is a `callback_handlers` prefix (`core.fn_handle_plan_cb`, member_permeable) → the
  orchestrator's build-time arm per domain starts the `advisor_agent` with a fixed English task + the tapper's reply
  language.
- **Plan cards:** a package that binds `core:propose_plan_topics` carries `<pkg>.plan.name` and
  `<pkg>.plan_section.<section_key>` in every language (the cards show them; `contract_lint` 28b checks them against the
  key list in the advisor prompt). A small change to a complete active plan never walks through the other parts:
  `tool_propose_plan_topics` keeps the topics in the draft and asks one question right away (prompt kind `plan_change`,
  `agent.fn_advisor_propose_change`), and only the tap publishes. The tool takes the results of the
  final check and the plan sync along (`check_findings`, `reminders`, …), so the question carries both.
- **Plan sharing:** after publishing a **household** plan, `tool_publish_plan` offers the owner
  "Inform adults" (`core.fn_plan_share_preview`; button `plan:share:<domain>:<version>`). `core.sub_share_plan`
  (`core.fn_plan_share_note`) notes the plan for each adult member (role `partner`, connected, person reminder `plan_news`
  on; one rule `core.fn_plan_adult_recipients`) once per plan version (latch `plan_news` `<pid>:<domain>:p<plan_id>`); they
  read it in their next morning message, as long as that version is still active. The owner gets the result as a message,
  the member's text is in the member's language; the stored `change_summary` shows only for the language it was written in
  (`change_summary_lang`), never translated. Buttons `plan:explain:<domain>` / `plan:wish:<domain>` (partner only) start
  the advisor in explain mode (read-only) or wish mode (`tool_record_plan_wish`, `owner_info`: the owner gets the wish
  verbatim; `agent.advisor_plan_wishes`), `rem:off:plan_news` unsubscribes.
- **Agreed plan entries (handoff):** entries the user agreed to in a section (`handoff_tasks` at a topic of `tool_propose_plan_topics`,
  `agent.handoff_tasks`) come after the publish, or on request via `tool_send_handoff_overview`, as a list with the button
  `handoff:<domain>:<max_task_id>` (`core.fn_handle_handoff_cb`, member_permeable: private chat, tapper = person of the
  entries, `can_write`; claims open entries up to `max_task_id`). The orchestrator's build-time arm per domain with
  `advisors.<domain>.handoff_agent` starts that agent with a fixed English task and the entries as data (no agent-to-agent
  call); each entry is booked behind its normal card with `handoff_task_id`, which closes it in the same write.
  `advisors.<domain>.handoff_tools` (`{ "<kind>": ["<tool>", …] }`, one key per value of `handoff_tasks.kind`) names the
  write tools that can fulfil an entry of that kind; `contract_lint` checks that each has `handoff_task_id` in its
  fields, its write payload and the handoff agent's binding, and that its write fn hands it to the package's `fn_with_handoff`.
  An entry may need several writes in the same round: each carries the same `handoff_task_id`.
  Advisors and their `handoff_agent` may end a reply with answer buttons (last line `CHOICES a | b`, build list
  `Get-ChoiceAgentList`); the line of any other agent is removed.
  An entry that cannot be entered as agreed yet is `deferred` (`core.fn_defer_handoff_task`, or directly at agreement when the
  entry check says `unsupported`); it never counts as open. `core.fn_handoff_register` lists deferred, deviating and legacy
  entries; the guided sequence offers what can be entered now (step `fix`, button `handoff:<domain>:<max>:fix`): deferred
  entries, cancelled legacy entries and a completed entry whose whole difference consists of agreed calls that were never
  entered (elements with `call`); its recheck gets exactly those calls as `wanted`. An entry with a changed field or a
  deleted thing stays listed with its difference and is never offered.
  Legacy entries closed before the agreed call was kept go once to the advisor (step `check`, button `plan:check:<domain>`,
  task "Entry check"); one that no longer matches the plan gets a new entry via `tool_record_handoff_correction`
  (`follows_task_id`, the old one stays), one that matches is recorded via `tool_record_handoff_check`, and a cancelled
  correction card records that the old one stays (`agent.fn_record_handoff_check`); the final rollout step waits until each
  entry handed over has one of these results or its time limit passed.
  The handoff agent defers such an entry with `tool_defer_handoff_task` instead of a workaround; skipping leaves an entry open,
  `dropped` ends it for good.
- **Button follow-up:** every button arm that starts an agent records it after the relay
  (`agent.fn_set_dispatch_followup`); the next routed message reads it once (`agent.fn_take_dispatch_followup`, 30 min) →
  router flag `followup_agent` (router rule 2a). One row per chat, last write wins; commands do not consume it. The same
  node writes the run into the router memory (`agent.fn_set_router_button_turn`), which is what the router actually follows.
- **Registry upgrade trigger:** switch the convention to a `core.onboarding_packages` registry only once a
  package's state table stops matching `<pkg>.onboarding_state` (first non-conforming package).
- **Generic discovery (WS-3, no registry):** `core.fn_onboarding_pending_packages()` (SECURITY DEFINER) walks
  `core.package_registry` (active, non-`core`) + `to_regclass('<pkg>.onboarding_state')` and returns the packages
  with still-open sections — the guide offers them generically after household onboarding (no `finance` hardcode).
  Same convention-over-registry stance as above (derivable → no table until it breaks).
- **Generic `/onboarding` menu + routing (P1):** a package that wants its own onboarding declares **one** manifest
  block `"provides": { "onboarding": { "agent": "<agent>" } }` — the agent that *captures* its sections (not derivable:
  finance has two agents, the bookkeeper captures; career has `career_advisor`). That is the ONLY new declarative fact;
  the sections still come from the convention `packages/<pkg>/onboarding/sections.json` (no `sections_file` field —
  arch-challenge D3, "one fact one address"). The menu reads the no-arg window `core.fn_onboarding_overview()` →
  `{ok, sections:[{package,key,label,status,ord}]}` (core household first, then active packages); buttons encode
  `onboarding:<package>:<key>` and the orchestrator's onboarding-callback arm is **build-time generated** per package
  (parity with `$AgentRoutingList` — a new onboarding package docks without an orchestrator edit; convention over a
  runtime registry, arch-challenge D1). `contract_lint` check 11 enforces `provides.onboarding.agent` ⟺ a non-empty
  `sections.json` (bidirectional, fail-closed) + that the agent is one of the package's `provides.agents`. Core stays
  the hardcoded special case (household → `agent.guide`, no `provides.onboarding`). The hard per-package onboarding
  gate (advisor pre-req) for a per-person package (career) is **implemented in P2b-1**: career-local
  `feature.career_onboarding_gate` (default ON) at the career_advisor entry (while the prompt is built) reads
  `core.fn_onboarding_status('career', chat_id)` person-scoped; if the asking person's own career onboarding is
  incomplete, a `## Career onboarding required` section is appended to the system prompt and the advisor captures the
  profile first instead of advising (no redirect: an advisor that is its package's own `provides.onboarding.agent`
  must not redirect, or it locks out its own onboarding task); `career.onboarding_state` is per-person (`career:V004`). Details in §8.
- **Core-first invariant (WS-3):** no package may be used before **core** onboarding (household) is complete. The
  authoritative gate is a deterministic, always-on stage at **each package agent's entry** (after the package-active
  gate, before Load Config) reading `core.fn_onboarding_status('core')` — not the router (LLM-routed, package-neutral).
  It is generic (core leg, no package literal); a package-local flag-gated advisor gate (finance `feature.onboarding_gate`
  = core+finance, declared in the finance manifest since Phase C; career `feature.career_onboarding_gate`) remains the
  stricter stage on top.

### 3.3 `context_validators` manifest block (WS-B1 / D12)

A package-owned `core_contexts` facts-sidecar (e.g. `finance_profile`) gets its structural rules
enforced by a **package** function; the core must **not** name the package. The manifest declares the
binding (`{ "<context_name>": "<schema>.<fn>" }`); the host (`seed_data.sh`, jq) **upserts** it into the
host table **`core.context_validators(context_name PK, validate_fn)`** — the package never writes that
table itself (declaration vs. execution; package roles are D10-isolated from schema `core` anyway). The
core trigger `agent.trg_core_contexts_validate_facts_fn` then dispatches **generically**: `NEW.name →
registry lookup → dynamic EXECUTE` of `validate_fn(jsonb)` (a per_user row `<base>__<pid>` resolves via its
longest per_user base name in `core.context_scopes`; its error message carries no values), with `search_path` pinned to `pg_catalog`
(CVE-2018-1058) and a `to_regprocedure` guard (missing row ⟹ silent skip = graceful degradation when the
package is absent). Constraints: `validate_fn` must be schema-qualified lowercase (CHECK) and point into the
**own** schema (`<name>.*`, host-enforced at seed); the PRIMARY KEY means **one validator per context**
(first package wins, a second binding collides visibly at seed). A plan document (`advisors.<d>.plan_context`) is checked
through the advisor entry instead (`plan_validate_fn`, same dispatch, lower precedence). This is the established **plugin/hook
registry** shape (DIP/OCP) for pure-SQL packages, replacing the earlier hardcoded `to_regprocedure('finance…')`
dispatch (owner override, arch-challenge ADOPT).

**`context_renderers` manifest block (WS1b — render registry).** The sibling registry for the *rendering*
half: a package binds a facts-carrying `core_contexts` name to the function that builds its **authoritative
facts header** (`{ "<context_name>": "<schema>.<fn>" }` → host upserts into **`core.context_renderers(context_name
PK, render_fn, package)`**). The generic engine `core.fn_fetch_context` dispatches over it (`p_name → render_fn`,
dynamic EXECUTE, `search_path=pg_catalog`, `to_regprocedure(…(text))` guard) and **wraps** the result uniformly:
`Banner + Header + _meta stamp + '---' + prose content`. The renderer returns **only the header** (derivations —
calendar years, ages, nominal projections — computed at render time, never stored), or NULL ⟹ the engine returns
the raw prose. Key differences from `context_validators`: the signature is **`fn(text)→text`** (context name as
arg, not `fn(jsonb)`); and the **core** package may bind `agent.*` (not just `core.*`) because the shared
household renderers (`family`, `finance_profile`) live in the host `agent` schema (`finance_profile_context`
joins `family` cross-context — a host concern). This replaces the earlier WS1a name-bound whitelist branch in
`fn_fetch_context` **and** the mutable `metadata.render_fn` flag (an attacker with context-write could set it;
the registry is installer-only) — one render path for every context, financial_planning incl. (arch-challenge ADOPT).

**`advisors` manifest block (WS2 — Core-Advisor-Engine).** A third sibling registry: a package declares an
**advisor domain** — a binding of a domain to its Soll-plan context + the package function that computes
Soll-Ist drift / staleness / the periodic digest. **Nested** shape (two values per domain, unlike the flat-map
siblings): `{ "<domain>": { "plan_context": "<context>", "review_fn": "<schema>.<fn>" } }` → host
(`seed_data.sh _seed_advisors`, jq) upserts into **`core.advisors(domain PK, plan_context, review_fn, package)`**,
own-schema-scoped (`review_fn` must be `<pkg>.*`; core may bind `core.*`/`agent.*`). The generic wrapper
`core.fn_advisor_review_evaluate(domain[, person_id])` dispatches over the registry (`domain → review_fn`, dynamic EXECUTE,
`search_path=pg_catalog`, `to_regprocedure` guard) and applies the generic latch (the shared
`core.notification_state` via `core.fn_morning_reserve`, `source='advisor:'||domain||COALESCE(':'||person_id,'')` — P2a person-suffix, NULL=household byte-equal) plus reconcile-GC; `core.fn_advisor_hint_due` (part `hint` of the morning message) and `agent.advisor.cron_review` iterate the registry through `core.fn_advisor_scopes`. The
`review_fn` signature is **`fn(text,text,jsonb)→jsonb`** (domain, person_id, observations; P2a uniform 3-arg — finance ignores person_id=household, career uses it) returning `{alerts, digest}` (`digest` optional: a domain with `own_review_cron` is not fanned out by the quarterly cron and returns none) where each alert and the digest
carry a package-rendered `text` field (the generic crons know no package fields — they only join `text`).
An alert may carry `acceptable: true` (a recommendation the household may keep deliberately: stored with a reason via
`core.fn_plan_sync` `accepted` in `agent.advisor_accepted_alerts`, then left out by evaluate and read while its
`latch_keys` match) or `accept_via: '<agent>'` (decided elsewhere, shown as such); without either it is a state
warning and can never be kept. `own_message: true`: another schedule reports it, the drift check stays silent, the overview still shows it.
Every unsolicited message goes through `core.fn_proactive_claim` or a justified exception in `cron_toggle_lint` rule (k).
`package` scopes the uninstall purge (`fn_pkg_purge_data` removes the advisor row, else an orphan `review_fn`
dangles after the package's `DROP SCHEMA`). Optional per-domain flags/fns beyond the two required values: `learn_notes`,
`own_review_cron`, `plan_step` + `gaps_fn`/`readiness_fn` (onboarding plan step, read only by
`core.fn_advisor_plan_status`; §1 table, §3.2), `rollout_fn`, `ask_data_fn` (advisor button `plan:ask`, §2 table). Tuning scalars (cadence, model, thresholds) live in `core.config`
(`schedule.*`/`model.advisor_review`/`cron_enable.*`/`advisor.*`), **not** in the registry (owner directive: no
model coupling). Established **plugin/hook registry** shape, like its two siblings (arch-challenge via precedent).

**`context_scopes` manifest block (P0a — declarative scope/permission registry).** A further sibling: a package
declares per facts-context **two orthogonal axes** — `scope` (`household` = one shared row | `per_user` = one row
per person) and `write_permission` (`owner_only` | `adults_only` = role ∈ {owner,partner} | `own_user_only` =
resolved person == target person_id). **Nested** shape `{ "<context>": { "scope", "write_permission" } }` → host
(`seed_data.sh _seed_context_scopes`, jq) upserts into **`core.context_scopes(context_name PK, scope,
write_permission, package)`**. **No own-schema boundary check** (unlike validators/renderers/advisors — like
`cron_labels`): the values are data enums, **not** fn identifiers; the enforcement is the table CHECKs (`scope`,
`write_permission`, and the cross-CHECK `own_user_only ⟹ per_user`). The permission is enforced by the generic
predicate `agent.fn_check_write_permission(write_permission, chat_id, target_person_id)` (NULL=ok / reason-token,
identity always from `agent.fn_resolve_sender` — never LLM); the `owner_only` branch **delegates to**
`agent.fn_sender_is_member` (no duplicated logic). Orthogonal to the `approval_matrix` (two axes: HOW it's
confirmed = HITL flow per gate-caller; WHO may write = identity per context). `contract_lint` Check 10 enforces
**validator ⟺ scope** parity bidirectionally (every `context_validators` key has a `context_scopes` row and vice
versa, fail-closed; a plan context with `advisors.*.plan_validate_fn` needs its scope row without a validator). P0a is behavior-neutral (all contexts `household`/`owner_only` = byte-identical to the prior
hardcode); **P0b wires `per_user`/`own_user_only` live for `career_profile` + `career_preferences`**; **P0c adds
`career_planning`** (its writer is the shared `advisor_plans` machinery — now `(domain, person_id)`-keyed; see the `advisors` registry above + `packages/core/CLAUDE.md`).
All three career contexts are now `per_user`/`own_user_only`; `financial_planning` stays `household` (registry-driven).
**Per-user storage = name suffix** `<base>__<person_id>` in `agent.core_contexts` (arbiter decision: `name` stays
UNIQUE, no schema migration, no FK). `core.fn_fetch_context(p_name, p_chat_id)` (read) + `agent.fn_set_context_facts` (write) resolve the
`person_id` from the chat_id via `fn_resolve_sender` (never `$fromAI`), suffix for content I/O, and **strip back to the
base name for every registry lookup** (registries stay exact-match). Unresolved sender ⟹ fail-closed (read = empty base
row, write = `{ok:false}`). `trg_core_contexts_protect` is suffix-aware (a living member's per_user PII stays
delete-protected); `fn_remove_household_person` purges the removed person's per_user rows generically over
`context_scopes WHERE scope='per_user'`. Migration `career:V001` renames existing base rows to the owner suffix
(idempotent). **"Bei uns anders" (name suffix vs. discriminator column):** these contexts are fn-lifecycle-managed
(`managed_by='agent'`, never seeded, purged explicitly), person deletion is project-wide RESTRICT+explicit purge (FK
benefit moot), and the column variant would force a `DROP UNIQUE(name)` breaking ~3 prod + ~50 test paths on
**uninvolved** household contexts (Surgical Changes).

**Facts write path (Phase A — ONE write path for every facts-sidecar).** A package-owned PII facts-sidecar must be
written at runtime, yet D10 forbids any package role from writing the shared host table `agent.core_contexts`. The
single core service `agent.fn_set_context_facts(p jsonb)` (HITL tool `agent.tool_set_context_facts`, approval tier
`owner_only`; one workflow, several bindings — the guide binds it as `tool_set_household_facts` with `scope='household'`
fixed, never `$fromAI`; career binds the sibling `agent.tool_set_own_context_facts` (tier `self`, scope `per_user` set by `agent.fn_set_own_context_facts`) as `tool_set_profile_facts`/`tool_set_career_preferences`)
mediates it — gated **not** by a hardcoded context allowlist but by the registries: a package opts in by declaring a
`context_validators` entry (+ `context_scopes`). It replaced `fn_set_household_facts` + `fn_set_profile_facts`.
- **household branch** (`family` = host context, hard `owner_only` checked first; plus registered household contexts of
  ACTIVE packages, gate `core.fn_facts_context_allowed`): the row **must already exist** (installer skeleton, see
  `context_skeletons` below) — a missing row is `{ok:false}`, never an insert, because the visibility (`agent_name`) is
  package-declared and an insert-on-first-write would make it silently global.
- **per_user branch**: person from `fn_resolve_sender(chat_id)` (fail-closed), storage `<base>__<person_id>`,
  **INSERT on first write** (`managed_by='agent'`, `load_strategy='lazy'`, `agent_name=NULL`, `package` from the
  registry row), package must be active.
- **Reserved core shape keys** (every sidecar; validated by the core trigger): `persons` = array of objects keyed by a
  regex-valid unique `person_id` (household contexts only; every `person_id` of a non-family context must exist in
  `family`), `household` = object. Merge = strategic-merge-patch analogue: `persons` merged per `person_id` (as_of
  stamp), `household` shallow, other top-level keys replaced; `null` deletes exactly that patch key; `persons:null`,
  `household:null`, `person_id:null` and any `_meta` input are `{ok:false}` (removing a person is
  `fn_remove_household_person`, which also cascades the person's entries out of every `persons[]` context).
- Registry-driven write-permission DB backstop (`agent.fn_check_write_permission` over `context_scopes`; missing row ⟹
  `owner_only`), friendly pre-validation (core validator + registered package validator ⟹ `{ok:false}` without write),
  the derived-value denylist trigger is the structural backstop.

**`context_skeletons` (Install-UX-Phase 6) — pre-seeded empty skeleton of a HOUSEHOLD facts-context.** Every
household-scoped facts-context of a package declares `{ "<context>": { agent_name, description, content, facts } }`
(`contract_lint` 16a enforces it — the write path never creates household rows); the host
(`seed_data.sh _seed_context_skeletons`) inserts it **insert-only** (`ON CONFLICT DO NOTHING`, only if the package
is registered, also with `--no-seed`; incomplete entries are warned + skipped) — the Debian-postinst pattern that
replaced the core owner-bootstrap creating a package row. `fn_pkg_purge_data` removes it with the package
(`core_contexts WHERE package`). Writable only while the package is active (`core.fn_facts_context_allowed`).
`contract_lint`: every key must be a `context_validators` key and must **not** be `per_user` (per_user contexts are
created on first write as `<base>__<person_id>` by `fn_set_context_facts`; an unsuffixed base skeleton would never be
written).

**HITL labels of a facts-context** live in the package's text catalog (§3.11), not in the manifest: the title
`<pkg>.facts.<context>.title` (required per `context_validators` key, `locale_lint`) and one key per field
`<pkg>.facts.<context>.<field>` (one flat namespace for top-level, `persons[]` and `household` keys; an open field
without a key shows its readable field name). `build.ps1` derives `{context: package}` from the `context_validators`
blocks and bakes it into `agent.tool_set_context_facts`; the gate renders the labels in the recipient's language. The
former `facts_display` block is retired (`contract_lint` 16b rejects it).

### 3.4 `protected_contexts` manifest block (WS-B2b — deletion protection)

A package declares which `core_contexts` rows must not be deleted by listing their names in the manifest
(`"protected_contexts": ["<name>", …]`). The host (`seed_data.sh`, jq) **upserts** them into the host table
**`core.protected_contexts(context_name PK, package)`** — the package never writes that table (declaration vs.
execution; package roles are D10-isolated from schema `core`). The core trigger `agent.trg_core_contexts_protect`
(BEFORE DELETE, `search_path` pinned, **no** SECURITY DEFINER) raises if `OLD.name` is registered. This is the
**Kubernetes finalizer / ownerReference** pattern: a registered row is undeletable until its registry entry is
removed — which only the host does, at **uninstall** (§6). Core is never uninstalled ⟹ core's protected contexts
are permanent. The list covers **runtime-created** contexts too (`family`, `finance_profile`, `financial_planning`),
which have no `.md` to carry frontmatter — the decisive reason this is a manifest list, not a per-file flag.
Replaces the retired name-hardcode + mutable `metadata.protected` flag + name-pattern auto-protect trigger
(owner directive, arch-challenge ADOPT). PK = one declaration per context; `package` scopes the
uninstall purge.

### 3.5 `catalog` manifest block (WS-B7 — per-fragment capabilities catalog)

Each package **owns** its `/help` capability surface in its manifest `catalog` block — the STRUCTURE only:
`categories[{id,ord}]` (the `id` must equal the `Category` of the package's co-located tool `_manifest`s — a tool
whose `Category` is undeclared here is a hard `build.ps1 -VerifyCatalog` FAIL, the cross-package leak guard; the
**reverse** is allowed — a category declared with **no** matching tool `_manifest` is silently **skipped** at
render time, the forward-declaration pattern for planned tools) + package-owned `tail[{id,ord}]` (capabilities
without a tool: advice, commands). With `runtime: "kern"` there is no `_manifest`: every declared category renders. The TEXTS live in the package's text catalog (§3.11, Textkatalog Phase B):
`<pkg>.help.<id>.title|description` + up to three examples `<pkg>.help.<id>.ex1..ex3` per category,
`<pkg>.help.<id>.title|body` per tail section, the header `core.help.*`. Examples are curated in the catalog (no
longer pulled from the tools); the **German** value of every example must be a verbatim routing-case utterance
(`Find-CatalogExamplesWithoutCase`, the golden cases are German) — the translations carry the same statement.
`build.ps1` **renders** one GENERATED fragment per package AND catalog language
(`packages/<pkg>/seed/capabilities_catalog/<lang>.fragment.md`, path by convention) from this block + the tool
`_manifest`s + the catalog, then **composes** the fragments of each language by package `ord` (low first;
core/host chrome uses a high `ord` so it trails) + the header into `packages/core/seed/capabilities_catalog/<lang>.md`.
All are **tracked** GENERATED artifacts — `-VerifyCatalog` compares each against a fresh render (per fragment and
language) + compose-integrity, and fails on a missing catalog text. The host engine (`scripts/build/lib/catalog.ps1`)
holds **only** the generic renderer + compose — **no** package-specific categories. This is the **Helm umbrella**
layering: structured SSOT (manifest + catalog) → build-time renderer (`build.ps1`) → pre-rendered artifact
(fragment) → dumb host concat.

**Installed-set composition (Install-UX-Phase 4) per language.** `seed_data.sh::_capabilities_catalog_md <lang>`
composes at install time from the header of the composed file (up to the first `##` heading) + the fragments of
core + every **active** registry package (same rule as the command menu; + the package being seeded),
ordered by `catalog.ord`, + the section „more functions" (`core.help.more_*`, `<pkg>.package.*`) — one row per
catalog language in **`core.help_catalog(lang, content)`**, which the orchestrator reads for `/help` in the sender's
language (missing → en). The lazy context `capabilities_catalog` (guide agent, model knowledge) is the German
rendering of the same composition (one source, no prompt change). `pkg_lifecycle.sh::_pkg_refresh_surfaces`
re-composes it (and the Telegram command menu, §6) after every install/activate/deactivate/uninstall.

**/help-Chunking (WS-5):** the seeded catalog body is split at `##` category boundaries into multiple Telegram messages at runtime (the `Split help` Code node in the orchestrator, with an index card first + `(n/N)` prefixes); `Build-ComposedCatalog` asserts each category block **and** the projected index message ≤ `PACK_BUDGET` (4000) — so every runtime chunk stays < 4096 by construction without duplicating the packer. The per-block cap replaced the old whole-body 3900 throw.

### 3.6 `config` manifest block (WS4a — per-package central config)

Every package — **including the privileged core host** — declares its configuration in its manifest
`config` block; the retired flat `config.json` is gone (core is just an extended privileged package,
homogeneous). Shape: `config.<category>.<key> = { value, description, summary, type?, minimum?, maximum?,
managed_by? }`, grouped by category (`model`,
`schedule`, `feature`, `cron_enable`, package-specific tuning, `api`, …). The `description` preserves the
per-row documentation of the `core.config.description` column (e.g. "vision_extract = paid-tier mandatory").
`summary` is **required**: a German one-liner (≤ 100 chars, no control characters) saying what the entry does
for the owner — shown by `lifeagents config list` and in the `config set` explanation box, copied into
`core.config.summary` (CHECK `config_summary_single_line`; `contract_lint` check 12f). `summary` is German owner
display text, `description` English developer/model text — the split follows the language policy (layer 2 vs. 1),
not the same-language summary/description pair of AppStream/GSettings. `help` (askable entries, below) is the
installer wizard's explanation; `summary` is the one-liner for `config list`/`config set` — different jobs, no
duplication. **Rule: every row `config list` shows takes effect** — a value is read at runtime, or (schedules) filled
in at deploy time and re-deployed by `config set`. No config value is baked in at build time (`config_test` (4)
proves every `model.*` row is read by a workflow).

**Value types (JSON Schema `type`/`minimum`/`maximum`, stored like `pg_settings.vartype`/`min_val`/`max_val`).**
`type` ∈ `string` (default) | `integer` | `number` | `boolean` (exactly `true`/`false`) | `cron` (5 fields, or 6 with
a fixed second; no names) — `minimum`/`maximum` (JSON numbers) only for `integer`/`number`. Required by category:
`schedule` → `cron`, `cron_enable` → `boolean`. The DB checks every **new** value (`trg_config_check_value_type`,
German error text naming what is expected — `lifeagents config set` shows it); `scripts/config_test.ps1` checks the
shipped defaults with the same rules (shared cron case list `tests/util/util_cron_cases.sql`). Seed rule: an
existing value that does not fit the (new) type falls back to the default (NOTICE) — the trigger itself skips
unchanged values, so an old owner value never aborts an update.

**`managed_by`** ∈ `owner` (default) | `system`: a `system` row (e.g. `api.core_version`) is overwritten by every
seed and hidden from `config list`/`set`/`reset` (not an owner setting).

**Schedules.** A workflow's `scheduleTrigger` carries the placeholder `__CFG_SCHEDULE_<KEY>__`
(`Build-ScheduleTrigger -ScheduleKey`); `deploy_workflows.sh` fills it from `core.config` at deploy time (exact
string match via `jq`, a leftover placeholder aborts the deploy) and **deactivates every live workflow with its own
trigger before the import** — `n8n import:workflow` runs in a separate process and would leave the old in-memory
schedule running next to the new one. `lifeagents config set|reset schedule <key>` re-deploys the owning package's
workflows, so the new schedule applies at once, no n8n restart. The `schedule.<key>` row lives in the manifest of the
package that owns the workflow (`config_test` (3), both directions). With `runtime: "kern"` there is no placeholder and no
re-deploy: the service reads `schedule.<key>` at runtime, a change applies at once.

**Seeding (host-mediated, package-scoped).** The installer seeder `seed_data.sh _seed_package_config` loops
**all** manifests and upserts each entry into `core.config(package, category, key, value, description, summary,
value_type, minimum, maximum, managed_by)` with
`package = manifest.name`, via **`core.fn_config_seed(p jsonb)`** with **dpkg-conffile semantics**
(Install-UX-Phase 4): `core.config.default_value` remembers the shipped default; an update overwrites `value`
only while it still equals the old default (the owner never changed it) — a value set with `lifeagents config
set` survives every update. `managed_by='system'` is always overwritten; a value that no longer fits its type falls
back to the default; `category='cron_enable'` keeps the existing row (runtime toggles survive); a `model` value whose
model kind (`agent.ai_models.mode` chat|embedding) no longer matches the new default falls back to it (`core.fn_model_value_eligible`;
a vanished `model_key` is impossible since core:V024 — `value` and `default_value` carry a foreign key to `agent.ai_models`). `lifeagents config list` marks owner-changed values with `*`, `lifeagents config reset <cat>
<key>` (`core.fn_config_reset`) restores the default. Seeded **after** `ai_models` (the `category='model'` enum
trigger references `agent.ai_models`).

**Askable entries (Install-UX-Phase 4).** An entry may carry `prompt` (+ optional `help`, `validator`,
`choices[{value,label}]`) — then `lifeagents package install` asks it in its question phase (debconf-template
pattern, same vocabulary as §3.8 `credentials.env`; `choices` = a pick list instead of free text, debconf
`Choices`). Interactively Enter/„Später festlegen" keeps the default; without a terminal (`--unattended`, the Docker
wizard) the answer comes from the env key `CONFIG_<CAT>_<KEY>` (same name as the seen line; empty = skipped, a value
outside `choices` or failing the validator = warning + skipped). An already non-empty value is never
re-asked, and a skipped question leaves a seen line `CONFIG_<CAT>_<KEY>=` in `<pkg>.env` (same debconf seen model
as §3.8) so updates never re-ask it. Answers are buffered and written **after** stage 5 (the row exists only after the seed) as a plain
`UPDATE` (= owner-set, survives updates). `contract_lint` check 12e types the fields (prompt/help non-empty
text, validator ∈ the closed enum, `choices` entries with non-empty value+label, not both `choices` and `validator`,
no `choices` value `__later__` — reserved for the wizard's own „Später festlegen" option).
Like §3.8 the `prompt`/`help`/`label` texts are German (owner-facing terminal UX).

**Reads — runtime only.** Agents pivot `core.config` via `core.sub_load_config` (Owner-cred, package-agnostic) for
`model.*`; every other model consumer (crons, tools, direct Claude calls) reads its key each run through the
build helper `New-ModelConfigNode` (Pg node `Load model config` → `core.fn_config_get`); the published read-window
`core.fn_config_get(package, category, key)` (SECURITY DEFINER, **read-all**, NULL when absent) lets a package
role read **any** package's value. The service `kern` reads `model.*`, `cron_enable.*` and every other key at runtime too.

**Window access model (Owner directive, applies to every window-mediated table).** **Read = all** (any role
may read any package's config via the window). **Write = own only**, host-mediated and package-scoped:
package DB-roles never write `core.config` directly (D10 schema isolation blocks it); the only writers are the
host seeder (`WHERE package`, per manifest) and the CLI `lifeagents config set` (UPDATE-only on an existing
`(category,key)` row — no INSERT, and the `package` ownership column is **never** changed by the CLI). A new
key is therefore always a manifest declaration + seed, never CLI drift. Same model already established by
`fn_core_api_version` / `fn_advisor_read_plan` / `fn_onboarding_status` / `fn_package_active` (read-published,
host-mediated writes).

**Cron gating (F9).** A package cron's entry gate is `core.fn_package_active('<pkg>') AND
COALESCE(core.fn_config_get('<pkg>','cron_enable','<cron>')='true', false)` — **fail-closed** (inactive
package OR missing row OR `'false'` → off; the DB decides the comparison). The `cron_enable` default row
guarantees the flag exists (always-on crons `'true'`, opt-in `'false'`); `contract_lint` check (7) enforces
that every gated cron's `cron_enable` literal is declared (and flags an orphan flag). Only core crons without a `cron_enable` key (e.g. `llm_usage_import`) are ungated; the core advisor/learn crons are opt-in gated like package crons (see §8, cron toggle model). `lifeagents config set cron_enable <cron> false` toggles a cron at runtime, no rebuild.

### 3.7 `backup` manifest block (Phase 4b — declarative backup surface)

A package declares **which of its user-data tables** the CLI (`lifeagents backup export|restore`) saves —
purely declarative data, no code. Read by `backup_cli.sh` (jq), **never by SQL** (the CLI has filesystem
access and assembles the `pg_dump`/`pg_restore`/`\copy` invocations; that's why no host registry is needed —
unlike `core.services`/`core.context_validators`, which exist for runtime SQL with no filesystem access):

```jsonc
// domain package (owns its own schema fully → no row filter needed)
"backup": { "schema_dump": true, "exclude_tables": ["import_staging"] }
// core (host; user data lives mixed with code in the shared `agent` schema)
"backup": {
  "full_tables":     ["agent.advisor_plans", "agent.advisor_plan_wishes", "agent.handoff_tasks"],   // wipe+restore whole (illustrative, shortened: the real lists live in packages/core/manifest.json)
  "filtered_tables": { "agent.core_contexts": "managed_by = 'agent'",           // \copy (SELECT … WHERE …) + fn
                       "agent.monitor_triggers": "origin = 'user'" }
}
```

- **`schema_dump:true`** (+ `exclude_tables[]`) → the whole package schema via `pg_dump -a --disable-triggers
  -Fc` (materialized tables 1:1, no trigger recompute). Domain packages use this — they own their schema fully.
- **`system_tables[]`** (bare name = own schema, or qualified) → dumped tables the system fills itself (code seed,
  fetched rates/prices, derived balances, onboarding rows of the setup). They do not count as "own data" when a
  restore decides whether to write a safety backup first and how strongly to ask (`_bkp_has_data`; the row-filtered tables are
  checked by `core.fn_backup_has_own_rows`, so a `context_skeletons` entry keeps the standard placeholder content).
- **`full_tables[]`** (qualified) → wiped + restored whole. **`filtered_tables{qual→WHERE}`** → row-filtered:
  `pg_dump` cannot filter rows, so the CLI exports them as jsonb and `core.fn_backup_restore_filtered` replays
  them rule-aware (protected contexts UPDATE-only, `family` before `finance_profile`, monitor de-dup). This is
  **structurally core-only** — the shared `agent` schema is host space; domain packages never need it.
- **Older backups after a schema change:** a bundle is a data-only dump in the layout of its version. `exclude_tables` and
  **`removed_tables{table→migration}`** are skipped from older bundles (the target keeps its state; pure code catalogs belong in
  `exclude_tables`), **`removed_columns{table→{column→migration}}`** are cut from the dump, **`renamed_columns{table→{old→new}}`**
  carry their value into the new column (bare table = own schema). Anything else that differs aborts before any change.
  `scripts/backup_migration_lint.ps1` makes every drop or rename on a backed-up table declare one of these; moving data rule →
  `.claude/rules/sql.md` *Schema-Änderungs-Regeln*.
- **Data newer than the backup:** contexts (`managed_by='agent'`) of a package the backup contains but whose row it lacks are deleted,
  a household skeleton is emptied. A package the backup does not contain keeps its tables and contexts, only its plan document goes
  (`agent.advisor_plans` is replaced); persons still referenced there (blocking foreign key on `agent.persons`, `persons[]`, name
  suffix) stay in the household. A package therefore needs no list of its person references.
- **Restore is atomic** (one transaction, `COMMIT` is the last line of the script, so a cut-off stream rolls back): `pg_restore -f -` emits SQL text (no own DB connect) → TRUNCATE + restore
  SQL + the filtered fn + a count-verify (vs. `manifest.verify_counts`) run in one transaction. `--disable-
  triggers` (superuser) also disables the RI/FK triggers → no topo-sort needed. Mechanik → `provisioning/CLAUDE.md`.
- **Further bundle parts** (not tables of a block, written by `backup_cli.sh`, listed in the header field `parts[]`; a part this
  version does not know aborts the restore as `version_newer`, a missing part leaves the target as it is): changed owner settings
  (`config.json`, rule in `core.fn_config_export`/`fn_config_import`; `managed_by` `system`/`instance` never travel), chat memory
  (`memory.dump`, all `agent.*_chat_memory` replaced), user-entered service access (`access.json`: the env keys of the manifest
  `credentials` blocks plus `GOOGLE_API_KEY`; restored into the env files, then the n8n credentials via the installer's id-stable
  upsert). Instance secrets (`N8N_ENCRYPTION_KEY`, DB passwords, `N8N_API_KEY`, `INGRESS_ID_KEY`, `core.app_secret`) and the keys
  every new installation asks for (Telegram bot token, Anthropic key) never travel; n8n credentials themselves are never in a bundle.
- **Not backed up** (code/ephemeral; the complete list is the comment in the `backup` block of `packages/core/manifest.json`, e.g.): `*_instructions`/`capabilities_catalog` (`managed_by≠'agent'` = repo code),
  `ai_models`, `pairing_state`, `dispatch_followup` (button follow-up, 30 min), `monitor_observations`. The installer
  rebuilds code/workflows/instance secrets.
- **Schema `core` is NEVER in a backup block, except named user-data tables (arch-challenge round-3 Obj 3 — two mandatory notes).** The
  backup encryption key lives in `core.backup_key`; a bundle must not contain the very key that decrypts it.
  `_bkp_bulk_tables` only dumps `schema_dump` schemas + `full_tables`; core lists `agent.*` tables plus, as `filtered_tables`, the
  allow-listed `core.llm_usage` (merged on restore) and `core.notification_state` (without this installation's markers,
  `core.fn_notify_installation_source`). **Enforced** by `contract_lint.ps1` check (8):
  no other `core.<table>` in `full_tables`/`filtered_tables`, and no `schema_dump:true` on a package that owns schema
  `core` (M4 also bans code-seed tables `agent.ai_models`/`core.config` from a dump). **(Note a)** the DB copy
  of the key is only the *operative* one — an **offline copy of `core.backup_key` is a DR requirement** (a wiped
  host loses the key; the bundle is then undecryptable). **(Note b)** restore is data-only into a **living** DB
  that already holds the key (it is never restored from the bundle).

### 3.8 `credentials` manifest block (Install-UX — declarative package secrets)

A package declares the **n8n credentials it needs from external API keys** (e.g. career's Adzuna/JSearch
job sources) — purely declarative data, no code. Like the `backup` block (§3.7) it is read by **bash tools
via jq, never by SQL** (secrets go into n8n credentials, never into the DB — root `CLAUDE.md`
*Credentials-Policy*): the **stage-4 wizard** in `pkg_install_one`/`pkg_cmd_reconfigure` (asked up front by `collect_package_inputs`) prompts the
declared env keys (env-override-first → seen-line in `/etc/lifeagents/<pkg>.env` → interactive TTY only,
never on `--unattended`), and `inject_credentials.sh::_inject_manifest_credentials` assembles + upserts
the credential id-stably. `deploy_workflows`/`pkg_teardown` resolve/delete the declared names generically
via `_cred_pkg_placeholder_names`. **Host code carries no package secret literals** (the pre-phase
Adzuna/JSearch hardcode in `inject_credentials` stages 8/9 + `_INSTALL_ENV_KEYS` was exactly the
core-single-package seam this block removes; `contract_lint` seam-guard fails any recurrence at commit).

With `runtime: "kern"` the service gets the declared env keys through `kern.env` (`install_kern.sh`, `_kern_env_write`).
The n8n credential is still created, but no workflow uses it.

```jsonc
"credentials": {
  "adzuna": {                                    // block key = logical name (like provides.services)
    "placeholder": "__CRED_ADZUNA__",            // __CRED_*__ token in the built workflow JSONs (none with runtime "kern")
    "name": "Adzuna Jobs API",                   // n8n credential NAME (deploy resolves by name+type)
    "type": "httpCustomAuth",                    // n8n credential TYPE (keys the bash data assembler)
    "required": false,                           // credential-level (all-or-fail); default false
    "env": {                                     // one entry per env key (prompt granularity = debconf)
      "ADZUNA_APP_ID":  { "field": "app_id",  "validator": "none", "secret": false, "prompt": "…" },
      "ADZUNA_APP_KEY": { "field": "app_key", "validator": "none", "secret": true,  "prompt": "…" }
    }
  }
}
```

- **No data template in the manifest** (arch-challenge E3: a stringify marker or raw jq string would be
  embedded code — the manifest declares, the host executes, exactly like `context_validators` binding fn
  *names*). The per-TYPE data assembly (n8n API quirks like the mandatory `allowedDomains:""`, the
  `httpCustomAuth` single stringified `json` field) lives ONCE in
  `inject_credentials.sh::_cred_assemble_data <type>`: `httpCustomAuth` → `{json: ({qs:{<field>:<val>,…}}
  | tojson), allowedDomains:""}` (qs form — the only real one; headers/body forms are deferred to a future
  `custom_auth_in` field); `httpHeaderAuth` → `{name:<field>, value:<val>, allowedDomains:""}` (exactly one
  env key; `field` = header name); unknown type → `die` (and `contract_lint` fails it at commit already).
- **`requires_setting`** (optional, only on a `required:false` credential): a `<category>.<key>` of an askable
  `.config` entry. When the owner skips that setting (empty answer), neither the setup wizard nor the terminal
  installer asks for this credential in the first round of questions; both ask a package's settings before its
  credentials. `lifeagents reconfigure <pkg>` still asks it (consumer: paperless token without a Paperless address).
  Checked by `contract_lint` 12a.
- **`field`** is the type-dependent binding slot: `httpCustomAuth` = query-string parameter name,
  `httpHeaderAuth` = header name. (The former `googleApi` service-account type and the `generate:true` env field
  — installer-minted secrets — left with the retired paperless pipeline, v0.3.0: no other consumer.)
- **`value_prefix`** (optional per env entry, arch-challenge D4 REJECT-mit-Notiz): a
  FLAT literal the host prepends to the entered value at assembly time (consumer from paperless phase 2:
  `Authorization: Token <raw>` — the owner enters the raw token). Deliberately NOT a template string (`"Token {token}"`
  was rejected: parsing a marker is the embedded-code side of the E3 line); a second consumer needing
  suffix/concatenation graduates this to a second flat field (rule of three), never to a template engine.
- **`validator`** is a CLOSED enum, name-bound like `context_validators` — never executable code:
  `none | url | email | live_check:<name>` (`live_check` names an existing bash validator:
  `telegram|google|anthropic`). Unknown value → wizard warns + accepts unvalidated (the `_cred_test`
  after import is the second barrier).
- **`secret: true`** masks the prompt input (`read -rs` / `gum input --password`).
- **`help`** (optional, Install-UX-Phase 4): German explanation shown as a box **only when the question is
  actually asked** (what it is for, where to get it, what skipping means). Three invalid entries are never
  accepted silently: optional → skipped (visible), required → abort; a live check that cannot reach the
  service (no network) accepts with a note (`_cred_test` re-checks at inject).
- **`required`** sits on the CREDENTIAL level: the coupling "both-or-neither" (Adzuna needs BOTH keys) is
  credential **atomicity** — ALL env keys non-empty → staged; any missing → optional = graceful skip with
  a `lifeagents package reconfigure <pkg>` hint, required = `die` (fail-fast, debconf-critical/Helm
  precedent; today every real credential is optional, the die branch is dormant). The **question phase**
  applies the same rule to an optional credential with several keys: if its FIRST key (manifest
  order) stays empty, the remaining keys are not asked (seen lines, one hint); if it ends half-filled after a
  question in this run, the wizard offers „Nochmal eingeben / Zugang auslassen" (re-ask: „Nichts ändern") so a
  partial credential is never stored silently. Order the env keys so the first one is the natural "do you have
  this?" question.
- **Seen model (debconf):** a `KEY=` line in `<pkg>.env` (even empty) marks the question as asked — a
  re-run never re-nags; `lifeagents reconfigure <pkg>` (= `lifeagents package reconfigure <pkg>`) re-asks
  deliberately (Enter = keep; a `secret: true` value is never shown, a `secret: false` value is shown as
  the default — debconf convention, Install-UX-Phase 7). The answers are written only after the last one,
  so a multi-key credential changes as a whole (Ctrl-C = nothing changed). A `required` credential cannot
  be re-asked to empty. Legacy keys that predate this block are migrated once from `core.env` to
  `<pkg>.env` at install (generic over the declared keys, `_pkg_migrate_legacy_env`).
- **Review before installing (Install-UX-Phase 7):** after the questions of `lifeagents package install`
  (and of the first install) a summary box lists every credential (`gesetzt` / `übersprungen` /
  `unvollständig`, never the value) and every `prompt` setting; one item can be re-asked, Esc/abort installs
  nothing. No manifest change is needed — the summary reads this block and §3.6.
- **Uninstall symmetry (§6):** the package teardown deletes the declared credentials along with the two
  role credentials (`_pkgt_pkg_cred_names` reads this block).
- **"Bei uns anders" (two deliberate deltas):** (a) the `prompt` texts are **German** — owner-facing
  terminal UX is user-language (layer 2/5, precedent `cron_labels`), deviating from the English manifest
  description rule (layer 1); (b) the n8n-facing `name`/`type` stay verbatim n8n domain language
  (`credentials`, not "secrets" — the target object is an n8n credential).

### 3.9 `monitor_acquisition_methods` manifest block (Phase B — package value sources for the trigger monitor)

A package can offer its own **value acquisition method** to the core trigger monitor (e.g. finance `fx_rate` =
its daily FX table). The core keeps only its builtins `web_search | sql | none`; every other method is a row in
the host registry **`core.monitor_acquisition_methods(method, acquire_fn, validate_fn, package)`** (pattern
`core.callback_handlers`: builtins hard-wired, package entries via a generic dispatch fallback).

```jsonc
"monitor_acquisition_methods": {
  "fx_rate": {
    "acquire_fn":  "finance.fn_monitor_acquire_fx_rate",   // fn(p jsonb {spec, as_of}) -> {ok, value, unit?, as_of?, source_url?} | {ok:false, reason}
    "validate_fn": "finance.fn_monitor_validate_fx_rate",  // fn(p jsonb {params})      -> {ok:true, spec, display} | {ok:false, reason}
    "params_description": "…"                             // English, LLM-facing (monitor tool description)
  }
}
```

- **Seeding** `seed_data.sh _seed_monitor_acquisition_methods`: own-schema boundary (both fns in `<pkg>.*`), arity
  warning `(jsonb)`, fills a V020 placeholder, never steals another package's method. `params_description` is
  **build data** (`build.ps1 $MonitorAcquisitionMethodList` → monitor tool descriptions), not DB; the owner-visible
  method name is the catalog key `<pkg>.monitor_method.<method>` (§3.11, required by `locale_lint`).
- **DB law.** `agent.monitor_triggers.acquisition_method` → FK on the registry (NO ACTION, core:V020); the spec of a
  package method is checked by its `validate_fn` in a `BEFORE INSERT OR UPDATE OF acquisition_method,
  acquisition_spec` trigger (pattern `context_validators`; heartbeat updates never fire it). `validate_fn` returns
  jsonb (not the validators' text) because it also **normalises** the spec and supplies the confirmation line.
  `display` is a typed text reference `{kind:'tpl', value:'<pkg>.monitor_display.<name>', params}` (`core.fn_ui_tpl`,
  §3.11) — the HITL gate renders it in the confirmer's language; a plain string `display` (older packages) still works.
  **Idempotence contract:** `validate_fn` must accept its own normalised `spec` as `params` and return it unchanged
  (the trigger re-validates the stored spec; `fn_set_monitor_trigger` validates `stored spec || new params`) —
  params and spec therefore share one shape.
- **Availability** (`agent.fn_monitor_method_status`): unknown / placeholder / fn missing / package not active →
  not available. The heartbeat **parks** such triggers (no fail streak, no alert, resumes when the package is
  active again); probe/create return `{ok:false}`; disabling a trigger always works.
- **Tool input:** the monitor tools take package-method parameters as ONE field `acquisition_params` (JSON string,
  parsed via the shared `Get-GuardedJsonExpr`). Config a method needs is package-owned (finance `monitor.fx_stale_days`;
  the former core row needs no V-migration — `core.fn_config_seed` re-owns an existing `(category,key)` to the
  declaring package on conflict and keeps an owner-changed `value`).
- **Uninstall:** `fn_pkg_purge_data` step 3c (§6). **Restore:** a bundle trigger whose method is not registered on
  the target aborts the restore with a readable message (install the providing package first).
- Lint: `contract_lint` Check 18 (name form/uniqueness, fns in own schema and defined, label/description hygiene).

### 3.10 `approval_matrix` manifest block (WS-5b maker-checker; Phase D — owned per package)

Every workflow that calls the shared gate `agent.tool_human_approval` needs a deliberate **tier** — declared by the
package that owns the workflow (the build engine knows no package; before Phase D this was one central file):

```jsonc
"approval_matrix": {
  "_comment": "…",
  "agent.<pkg>.tool_<verb>_<noun>": { "tier": "owner_approval", "reason": "one sentence why" }
}
```

- **Tiers** (strictest last): `owner_info` (member confirms + owner is informed) < `owner_approval` (member confirms,
  THEN the owner releases — four eyes) < `owner_only` (a non-owner is hard-blocked; plus a DB backstop in the fn).
- **`self`** (outside the scale and the verb floor): the asking person confirms their OWN data; the owner is neither
  asked nor informed (an info message would carry private per_user data to the owner). Allowed only for a workflow whose
  sole write is `agent.fn_set_own_context_facts` (scope fixed to `per_user` inside the fn) and that has no `scope`
  input — enforced by `approval_lint` (e) on the built JSON. First consumer: `set_own_context_facts`.
- **Verb floor** (the tier must be at least as strict as the verb implies; stricter is allowed, weaker = build error):
  `save`/`publish`/`invite` → `owner_only`; `set`/`close`/`delete`/`void`/`settle`/`sell`/`reconcile`/`commit`/`import`/`replace` →
  `owner_approval`; `create`/`book`/`record`/`cancel`/`export` → `owner_info`. `record_` = idempotent tracking entry
  (UPSERT, deliberately not `create_`). A new verb must be classified on purpose in the ONE verb→rank map
  (`scripts/build/lib/approval_matrix.ps1`). **Break-glass:** an entry with `"break_glass": true` may carry
  `owner_info` below its verb floor — only for a write a survivor must be able to do without the owner
  (`owner_approval` would deadlock when the owner is the affected person); the `reason` states why. First consumer:
  `set_case_task` of the package estate.
- **Ownership:** the declaring package must be the package of the workflow name (`Get-WorkflowPackage`) AND of the
  build def that produces it (build), resp. of the `workflows/` directory the built file lives in (lint).
- **Fail-closed:** a gate caller without an entry = build error (deny by default); an entry without a built gate caller
  or, in the service `kern`, a tool file = lint error (orphan). Harnesses (`*.test_harness`) pass `approval_tier` via their webhook and are exempt.
- Consumers: `build.ps1` `Set-ApprovalTier` (injects the tier into every gate-call node) + `scripts/approval_lint.ps1`
  (verifies the built JSONs) — both through the shared `scripts/build/lib/approval_matrix.ps1`. With `runtime: "kern"` the
  service reads the tier at start (`provisioning/kern/src/loader.ts`); a write tool without an entry does not load.

### 3.11 `locales/<lang>.json` — text catalog of fixed user texts

Fixed (non-LLM) user-facing texts — HITL confirmation cards and buttons, the language picker, welcome, pairing and
invitation texts, button toasts, `/help`, the onboarding menu, cron switches, the command menu (Phase B); every
reminder, dialog and report the bot sends on its own (crons), offer cards, agent entry-gate redirects, the error alert
and the emergency binder (Phase C) — come from a per-language catalog, so every person gets them in their own
language (de/en/ko today). Owner-only messages (most crons, the error alert) use the owner's language; the binder
uses the language of the person who requests it. Pattern Rails `config/locales` / gettext: the tracked files are the truth, one file per
language. Conversation replies stay LLM-written in the language of the message; the person's language only steers
fixed texts.

- **Files:** `packages/<pkg>/locales/<code>.json`, a flat object `"<pkg>.<area>.<name>": "text"` (`_comment` allowed),
  exactly one file per code in the core manifest `languages.list`. One key = one whole sentence; named `{placeholders}`.
  Two placeholders are filled centrally when a text is read (`core.fn_ui_texts`; the host-side readers `pkg_text` and the /help catalog fill `{docs_url}` the same way): `{owner}` = the owner's first name (`core.fn_owner_first_name`; without a name the text's sister key `<key>.fallback` is used, `locale_lint` (13) demands it), `{docs_url}` = the base address of the docs site (`core.config general.docs_base_url`, the one place for it).
  The areas in use are the second key segment of `packages/<pkg>/locales/de.json` (the one list; `locale_lint` checks
  the language files against each other). Areas with a rule of their own: `enum.<type>.<value>`, `package.name|summary`
  (owner-facing name + one-liner, every package), `help.<id>.*` (§3.5), `cmd.<name>` (command menu, ≤ 48 chars),
  `cron.<key>.on_message|off_message` (per `cron_labels` key), `onboarding.<section>` (§3.2),
  `monitor_display.*` (validate_fn confirmation lines, §3.9). German with real
  umlauts; Korean puts names as `{name} 님` (fixed particle); German legal/tax terms stay German in every language
  (with a short explanation in brackets).
- **Seed:** `seed_data.sh _seed_ui_texts` replaces the package's rows in `core.ui_texts` on every install/update (code
  seed, also `--no-seed`; build-managed, no owner edit). The core run seeds **every bundled** package, installed or
  not (the onboarding menu and the dispatcher name absent packages too), and drops packages that left the release;
  `fn_pkg_purge_data` leaves the texts alone.
- **Runtime — one lookup path:** `core.fn_ui_text` / `core.fn_ui_texts` (fallback language → `en` → key) and, for the
  gate, `core.fn_hitl_texts`; the recipient's language comes from `agent.fn_person_lang` (person → owner → `en`).
  - **Workflows** load the keys they need ONCE per recipient as a `t`-map (`core.fn_ui_texts`; build helpers
    `Get-UiKeysSql` + `Get-UiTextJs`/`Get-UiTextExpr` check every key at build time). The orchestrator's sender
    resolution returns `lang` + `t` (sender/tapper) + `t_owner`; pairing nodes add `t_person` (the invited person).
  - **DB callback handlers** return their toast via `core.fn_ui_text(key, agent.fn_person_lang(<tapper>)->>'lang')`
    (unresolved tapper → owner language), pattern `agent.fn_set_person_language`.
  - **Package roles** (crons/gates under `<pkg>_rw/_ro`, D10) use the published window `core.fn_ui_texts_for({chat_id?,
    keys[], doc?})` → `{lang, locale, language, language_label, t}` (recipient = the person behind `chat_id`, else the owner; keys =
    `keys` + every key-shaped string in `doc`; never raises, never returns a person). INVOKER core is
    `agent.fn_ui_texts_for`, which `core.fn_hitl_texts` also uses (one lookup path). A cron that latches (advisor,
    monitor, case tasks) loads its texts **in the same statement** as the latch — a failed text read must never mark
    an alert as sent.
  - **Structure instead of text from SQL:** a fn that reports to a user returns typed text references in the HITL form
    `{kind:'tpl', value:<key>, params}` with raw values (`core.fn_ui_tpl` + `fn_ui_money`/`fn_ui_num`/`fn_ui_date`/
    `fn_ui_month` (month + year, „04.2027“); keys
    only as complete literals, `locale_lint` checks them). `fn_advisor_review` alerts carry `msg` (sentences), the digest
    `lines` (null = blank line). The workflow renders them with the ONE renderer `Get-UiRenderLibJs` (also inside the
    HITL gate): amounts/dates/numbers via Intl in the recipient's locale (`Fmt-MoneyJs`/`Fmt-DateJs` require a locale);
    an LLM only rephrases in the recipient's language and keeps every number. Messages to the LLM (tool results such as
    "cancelled", finance fold hints) are model layer → English.
  - **SQL-rendered documents** (emergency binder, register body) call `core.fn_ui_text(s)` directly; the one date uses
    `core.fn_fmt_date(date, lang)` with the language's `date_pattern` (core manifest `languages.list`, same output as
    Intl). **Bei uns anders:** PostgreSQL has no Intl.
  - **Welcome:** `core.fn_render_welcome(p_lang text DEFAULT NULL)` (NULL → owner language) — orchestrator `/start`
    and the installer (`owner_connect._oc_send_welcome`) share it, incl. the button texts.
  - **`/help`:** one composed text per language in `core.help_catalog` (§3.5).
- **Own language:** `/language` (hidden alias `/sprache`) sends `core.sub_send_language_picker` in mode `self` (the
  question in all catalog languages, nothing stored until the tap; the `lang:` callback lets a member set only
  themselves). At pairing, Telegram's `from.language_code` is normalised (`agent.fn_normalize_language`) and kept only
  as `agent.pairing_state.language_hint`; after the owner's confirm a member without an own language gets the picker
  with that language marked 👉 — never set silently.
- **Command menu:** `deploy_workflows.sh _set_bot_command_menus` sets per catalog language `Default+language_code`
  and `Chat(owner)+language_code`, plus both without `language_code` in the owner's language (texts read from the
  tracked `locales/*.json`). **Bei uns anders:** the menu follows the language of the person's Telegram app, not the
  person's language — n8n has no `setMyCommands` operation and its Telegram credential cannot be used by the HTTP
  node (no `authenticate`), so a per-person chat menu would need the bot token inside a workflow
  ([Bot API order](https://core.telegram.org/bots/api#determining-list-of-commands): Chat+lc beats Chat, no shadowing).
- **Lint:** `locale_lint` — languages = manifest list, key and placeholder parity, no empty values, no umlaut
  substitutes in German, required keys (`facts.<context>.title`, `monitor_method.<method>`), every catalog key literal in
  an `R__` fn exists; `contract_lint` 15 (`package.*`, `onboarding.*`, retired manifest text fields), `command_lint`
  (`cmd.*` per language), `cron_toggle_lint` (`cron.<key>.*`), `build.ps1 -VerifyCatalog` (`help.*`). **Ratchet**
  `ui_literal_lint`: no fixed German text in a Telegram/Code/Set node or an `R__` fn; the remaining spots are only
  model/admin/data texts (no user text: model input, console RAISE, stored content), listed with a reason in
  `scripts/build/ui_literal_allowlist.json`, which may only shrink. Baseline SQL (`packages/*/db/*.sql`, `V*.sql`) is
  scanned too, including every word in a user-text column of a seed `INSERT`; texts that still live there carry
  `debt:`. Installer scripts (`provisioning/*.sh`,
  `provisioning/lib/**/*.sh`): a Telegram text (`text=`/`caption=`, or an argument of a helper that sends it such as
  `notify_owner_telegram`) holds no fixed word in any language, only variables and lookups like
  `$(pkg_text <pkg> <key>)` / `$(backup_text <suffix>)`; remaining spots carry `debt:`. Behaviour tests `provisioning/kern/test/*_crons.test.ts`
  (every cron send in the recipient's language, cases `cron_text_cases.json`).
- **Bei uns anders:** plain `{name}` placeholders, no ICU MessageFormat/Fluent (no plural/gender cases in the
  catalog; CLDR: ko has only `other`).

### 3.12 `app_screens` manifest block — screens of the Telegram Mini App (reads + one-tap actions)

The Mini App (menu button „📊 Übersicht“, workflow `core.main_app_serve`) is a generic shell: it knows no
package. Each screen is a package read-fn that returns a **view model** (structure + typed values, never text);
the page renders it with the ONE renderer `Get-UiRenderLibJs` (§3.11), in the viewer's language and locale. The
page computes nothing — states, progress and sums come from the DB.

```jsonc
"app_screens": {
  "_comment": "…",
  "overview": { "handler_fn": "finance.fn_app_screen_overview", "ord": 10, "icon": "💶" }
}
```

- **Registry** (host-seeded like `callback_handlers`, §3.3 — not a §4.2 cross-package read): `seed_data.sh
  _seed_app_screens` replaces the package's rows in `core.app_screens(screen, package, handler_fn, ord, icon)` (DELETE + INSERT, so a removed screen disappears); own-schema boundary,
  `(jsonb)` arity warning; screen keys are unique across packages (`contract_lint`); `fn_pkg_purge_data` deletes
  the package's rows. The tab title is the catalog key `<pkg>.app.screen.<screen>`.
- **Dispatcher** `core.fn_app_screen(p text)` (INVOKER under the host credential, pattern
  `core.fn_dispatch_callback`; never RAISEs): verifies Telegram `initData` (`core.fn_app_verify_init_data`,
  HMAC with `core.app_secret`, `auth_date` ≤ `app.init_data_max_age_s`), checks `app.enabled`/`app.audience`,
  re-resolves the person (`agent.fn_resolve_sender`), then calls `handler_fn(jsonb)` of an active package.
- **Handler contract** `<pkg>.fn_app_screen_<screen>(p jsonb {person_id, params}) RETURNS jsonb`:
  - SECURITY DEFINER read window (pattern `career.fn_read_job_matches`): pinned `search_path … pg_temp`,
    `REVOKE ALL FROM PUBLIC`, first statement `core.fn_is_free_sql_session()` → `{ok:false, code:'forbidden'}`.
  - **Zero-trust visibility:** the handler asks the ONE role helper `core.fn_app_sees_household(person_id)` (allow-list —
    only `owner`/`partner` see the household, every other or unknown role sees only own rows); what "own" means per
    object stays in the handler. A row the viewer may not see never appears, not even as a name inside a banner or as
    a counter-account (use a neutral key).
  - `params.probe = true` → `{ok:true, empty:<bool>, banners?:[…]}` only (navigation shows non-empty screens).
    **Screen banners exist only here:** `alert|warn` built from the same filtered set as the screen, `target.screen` = the
    handler's own screen. The dispatcher (`core.fn_app_nav`) collects them from every non-empty screen (`empty:true`
    drops them), checks each element on its own (bad element → dropped, never the screen), sorts alert before warn,
    then `ord`, and puts them on the home screen (first in navigation, also when it is reloaded on its own); every other
    screen gets `banners: []` — banners in a full handler view are ignored. When nothing is left and no screen failed
    (handler raised, answer not an object, `ok` false other than `forbidden`/`unavailable`, `banners` not an array, or an
    alert/warn element dropped by the check, or a source of `core.fn_open_items`), the dispatcher adds exactly one `ok` banner `core.app.all_good` („Alles in
    Ordnung“) — the one green signal of the app; a handler never sends `ok` banners itself.
    The dispatcher puts the entries of `core.fn_open_items` (§6) before the screen banners of the same colour, with
    `target: {chat: <key>}`; a screen banner whose optional `subject` is named in an entry's `subjects` is dropped.
  - Tests: every `test_fn_app_screen_*` builds on the shared fixture household `tests/util/util_app_household.sql`
    (`\ir`, keys in `pg_temp.app_fx`) and asserts `core.fn_app_view_lint(view, <neutral keys>, <undated keys>)` = 0 rows
    for owner, partner, child and guest; the neutral/undated keys the test passes are the handler's only exceptions to
    L3/L7 below.
  - Every text is a typed reference (`core.fn_ui_tpl`, keys `<pkg>.app.*` as complete literals); amounts
    `core.fn_ui_money`, dates `core.fn_ui_date`, months `core.fn_ui_month`, numbers `core.fn_ui_num`; raw names from data
    are plain strings, except an account, loan or depot name, which is `<account>` = `{kind:'account', symbol, badge,
    name}` from `finance.fn_app_account_value` (symbol as in the chat, `badge` = bank initials or null). It may stand as
    `item.label`, `details[].label` or a title tpl parameter; the renderer shows it as a tile with the badge on its
    corner. Sentences, banners and `ask` texts keep the raw name. `tap` = `"acem:<account id>"` only when
    `core.fn_app_can_act(person, 'acem')`; the view then carries `symbol_choices` (`finance.fn_account_emoji_choices`).
- **One-tap action** (the only write from the app): the page posts `{init_data, action: "<tap>:<choice>"}` to the same
  entry. `core.fn_app_screen` checks initData against the stricter `app.action_max_age_s` (missing → `unavailable`; the
  signature does not bind the action), resolves the person itself (body `chat_id`/`person_id` never count), and hands
  over to `core.fn_app_action`: prefix in `core.callback_handlers` with `app_allowed` and the role from
  `core.fn_app_can_act` (`app_allowed` ∧ (owner ∨ `member_permeable`)), then `core.fn_dispatch_callback` → the same
  registry handler a chat button calls. Answer `{ok, toast}` or a refusal. `app_allowed` (manifest, strict boolean,
  default false) is only for prefixes that need no HITL card and whose whole effect lies in the DB, or that only bring
  a waiting item into the tapping person's own chat (`open`); `contract_lint` pins the set. No idempotency key (setting a value is idempotent, the last tap wins; a question fetched with `open` is not sent twice within 30 seconds) and no rate limit (HMAC check before
  every write, one household).
- **Tap that continues in the chat** (`open:<key>`, `core.fn_handle_open_cb`): `core.fn_app_action` adds
  `send:{kind:'prompt', chat_id} | {kind:'message', messages}` and `failed_toast`. `core.main_app_serve` sends first and
  answers afterwards: sent → `{ok:true, toast, close:true}`, the page closes itself; not sent → `{ok:false, toast}`, the
  page stays open. `send` never reaches the page.
- **View model v1** (handler output; fixture `tests/fixtures/app_view_model_v1.json`):

```jsonc
{ "ok": true,
  "title": <tpl>,
  "hero": { "label": <tpl>, "value": <money>, "gap": false, "note": <tpl>|null } | null,
  "banners": [ { "state": "alert|warn|ok", "icon": "alert|calendar|clock|check|pause|info", "text": <tpl>,
                 "target": { "screen": "<screen>", "params": {} } | { "chat": "<open item key>" } | null } ],
  "sections": [ { "title": <tpl>, "value"?: <money>|<tpl>|null, "note"?: <tpl>|null, "empty": <tpl>, "items": [ {
      "label": "<raw name>" | <account> | <tpl>, "sub": <tpl>|null, "value": <money>|<number>|<tpl>|null, "gap": false,
      "pill": { "state": "ok|warn|alert|neutral", "icon": "…", "text": <tpl> } | null,
      "trend"?: { "direction": "up|down|flat", "text": <tpl> } | null,
      "progress": { "pct": 0-100, "state": "ok|warn|alert|neutral" } | null,
      "target": { "screen": "<screen>", "params": {} } | null,
      "details"?: [ { "label": "<raw>" | <typed>, "value": "<raw>" | <typed> | null } ] | null,
      "chart"?: { "points": [ { "x": 0-100, "y": 0-100 } ], "from": { "label": <typed>, "value": <money> },
                  "to": { "label": <typed>, "value": <money> } } | null,
      "calendar"?: { "open": <tpl>, "back": <tpl>, "note": <tpl>, "hint": <tpl>, "empty_day": <tpl>, "prev": <tpl>,
                     "next": <tpl>, "mark_text": <tpl>|null, "months": [ { "month": <month>, "offset": 0-6, "length": 28-31,
                     "today": <day>|null, "mark": { "day": <day>, "state": "warn|alert" } | null,
                     "days": [ { "day": <day>, "date": <date>, "in": <number>|null, "out": <number>|null,
                                 "rows": [ { "label": "<raw>" | <tpl>, "value": <money> } ] } ] } ] } | null } ] } ],
  "footer"?: { "text": <tpl>, "link": { "text": <tpl>, "url": "https://…" } } | null }
```

  `state` always comes with an `icon` (`check|alert|calendar|clock|pause|info|up|down`; colour is never the only
  signal). `gap: true` = an FX rate or price is missing in that sum (`has_fx_gap`), the page marks the value as
  incomplete. Optional fields (additive, still v1; a handler without them stays valid): `section.value` = the sum
  shown next to the section title; `item.details` = key/value lines the row expands to on tap (progressive
  disclosure, no navigation, so no IDs leave the DB — the one exception is an account value's `tap`, sent only to a person who may tap it; a `target` wins over `details`); `section.note` = one grey
  sentence about the whole section (not a list row); `item.trend` = a change shown under the value as arrow + text in
  text colour (gain/return is information, not a verdict, so no pill colour); `footer` = one small grey line after all sections for a source credit a licence requires on the page (text + one link; the renderer opens only `https:` URLs via `Telegram.WebApp.openLink`; no free HTML). A handler sets it only when the screen needs it (finance: the screen uses an exchange rate, `finance.fn_app_fx_footer`); probe answers never carry it. `item.chart` = a line
  shown when the row expands (above its `details`): points in percent of the period (`x`) and of the range between
  lowest and highest value (`y`), both computed in the DB, the page only scales them; `from`/`to` label both ends.
  `item.calendar` = a month grid behind a button on the right of the expanded row („Show in calendar“, back „Back to
  list“): `offset` = empty cells before day 1 (week starts Monday), `days` lists only days with payments,
  `in`/`out` = the day's sums without cents (null = none or not computable), `rows` = the payments with cents shown
  after a tap on the day; `mark` = a bar under one day in the colour of `state`, explained by `mark_text` (shown only in the month that carries the bar). Both are
  additive v1 fields; `core.fn_app_view_lint` reports a broken form as `shape` at `….chart` / `….calendar`. Money may carry `sign: true`
  (`core.fn_ui_money(v, cur, true)`): the renderer puts `+` before a positive amount (gain since purchase, inflows).
- **Structure rules** (UX-Gesamtkonzept, `.claude/plans/mini-app-ux-gesamtkonzept-ergebnis.md`):
  - One question per section, written as a sentence in the handler header (`-- Abschnitt <title key>: Frage: …?`); a
    row belongs to a section only if it answers that question. contract_lint (30) checks the header lines against the
    section title literals.
  - One home per fact across ALL screens: balance → accounts screen, saved amount → goals, remaining debt → loans,
    market value → depot, asset-class sums → overview. Another screen refers by name, never by number.
  - Children appear on a screen only in one section titled „… der Kinder“; heroes count the household without them;
    no footnote. Exception `goals`: child rows stay in their category, last, with name in `sub` and `marked: true`,
    count in no sum, and `hero.hint` says so.
  - Section order inside a screen and row order inside a section: alert → warn → everyday before savings → parents
    before children → name.
  - A screen shows ≤ ~12 rows without expanding; a list longer than 3 becomes one row (sum + count) with the items
    in `details`.
- **Design rules** (one meaning per element):

  | Element | Carries | Rule |
  |---|---|---|
  | `item.value` | the actual amount of the row | always there, never replaced by a pill |
  | `section.value` | the sum of the row values | rendered as „zusammen {sum}“ (renderer, key `core.app.sum`); null with ≤ 1 row, when it equals the hero value or a part has no FX rate; a net sum of in- and outflows is never a section value |
  | `pill` | **a short highlight** | at most two words; `warn`/`alert` name an amount or date only when that is the statement, otherwise `details[0]` with `kind: 'info'` explains it (the renderer adds ⓘ, `core.fn_app_view_lint` L7); `neutral` only when the text names what is missing and who can fix it (the handler test passes these keys to `core.fn_app_view_lint`); **never `ok`** — the normal state has no pill |
  | home banner `ok` | the one green signal of the app | exactly one „Alles in Ordnung“ banner on the home screen when no alert/warn banner and no open item was collected and every source could be read (`core.fn_app_nav`) |
  | `progress` | progress towards an amount target | neutral/accent colour on track, warn/alert = the row's pill, never `ok`; shares neutral; no bar when reached or without amount target |
  | `sub` | one line of „from/whom · when“ or the target („von 40.000 € · bis 03.2040“) | never an explanation, never a second amount of the same kind |
  | `details` | derivation, single items | ≤ 8 lines, not counting lines with `kind` (`info` explanation, `todo` what you can do, `result` end of a calculation); optional `more` = explanation behind the line's own ⓘ; a `todo` line may carry `ask` (template, the prepared chat message; the page shows "Ask in chat", opens `t.me/<bot>?text=…` and closes, the user sends it); any other line may carry `ask` together with `ask_label` (template, the button text instead of "Ask in chat", e.g. "Change buffer" on the buffer line); no fact that is a row elsewhere in the app (a name as cross-reference is fine) |
  | words | layperson test | `locale_lint` (9) denies the jargon list `$AppDeniedWords` in `*.app.*` texts |

  `core.fn_app_view_lint(view, neutral_keys, undated_keys) RETURNS TABLE(rule, path)` checks one view model against
  these rules (rule list in its header / `docs/fn_catalog.md`); it is the mandatory assertion of every
  `test_fn_app_screen_*` and the acceptance tool for live view models. Duplicates across screens are checked on the
  rendered pages before a release.

  Dates: inside the Mini App the renderer drops the year for a date in `ui.date_short = {from, to}` = [today − 3
  months, today + 9 months) (DB today in the household time zone, so no "15.11." can mean two years); chat, HITL and
  cron bundles never carry it.
- **Page responses** of `core.fn_app_screen` (POST body `{init_data, screen?, params?}`):
  navigation `{ok:true, ui, screens:[{screen, title:<tpl>, icon}], first?:{screen, view}, banners?}` (the first screen rides along,
  one request on open; `banners` only for a person without a screen for whom something is open), screen `{ok:true, ui, view}`, refusal
  `{ok:false, code, ui, text:<tpl>}` — `ui` = `agent.fn_ui_texts_for` (`{lang, locale, t}`) for the viewer, with
  every key of the response plus the shell keys (`core.app.*`, `core.fmt.*`), plus `date_short` on navigation and
  screen responses.

### 3.13 `chat_lists` manifest block — lists in the chat

A question for a whole list (all insurances, all accounts …) is answered by the system, not typed by the model: the
package's read-fn builds the list (rows, groups, sums, symbols, gaps), the one core tool `agent.tool_show_list` renders
and sends it, the model only picks the key and writes at most one sentence afterwards.

```jsonc
"chat_lists": {
  "_comment": "…",
  "accounts": { "handler_fn": "finance.fn_list_card_accounts", "ord": 20, "picture": "",
                "description": "all bank accounts with their balance (Konten, Kontostände); not depots, not loan accounts" }
}
```

- **Registry** (host-seeded like `app_screens`, §3.12): `seed_data.sh _seed_chat_lists` replaces the package's rows in
  `core.chat_lists(list_key, package, handler_fn, ord, picture)`; own-schema boundary, `(jsonb)` arity warning; keys are
  unique across packages (unlike §3.12 there is no core exception: core has no list, a core handler would need the `core.*`/`agent.*` boundary first); `fn_pkg_purge_data` deletes the package's rows. `description` (English, no apostrophe) is
  build data: the binding agent puts its own package's keys and descriptions into the tool description
  (`Get-ChatListCatalog`). `picture` = key of an image template (`provides.pictures` of the package or of core; core
  ships the generic templates `list` and `progress`, `provides.pictures: [{key, file}]`), empty = text only.
  `list:<package>:<list_key>` must fit Telegram's 64-byte `callback_data` (CHECK `chat_lists_button_fits`). `contract_lint` (43).
- **Picture cards:** with a `picture` key the tool paints the list on the local card renderer (`127.0.0.1:8085`,
  `provisioning/card_renderer`) and sends one protected photo (`protect_content`) per image: caption = one line (the
  head line, or the gaps question instead of it), button "show as text" (`list:<package>:<list>`, registry handler
  `core.fn_handle_list_cb`, orchestrator `List route?` → `agent.tool_show_list` with `mode = 'text'`, no model run).
  More than one image: an announcement with the button "whole list as text" first. Any failure (no renderer, budget
  `cards.paint_budget_ms` used up, `missing_glyph`, Telegram refuses) sends the text list. The model sees the same
  tool result either way.
- **Binding:** an agent binds `core:show_list` with the fixed input `package = '<own package>'` (never `$fromAI`); the
  dispatcher only serves lists of that package.
- **Dispatcher** `core.fn_list_card(p {list, package, chat_id})` (INVOKER under the host credential, never RAISEs):
  registry + package → `unknown_list`; package inactive → `package_inactive`; handler missing → `list_unavailable`;
  re-resolves the sender, only `owner`/`partner` (`core.fn_app_sees_household`) → else `forbidden`; handler raises →
  `list_failed`, NULL → `handler_returned_null`, `ok:false` passes through, shape not v1 → `list_failed`. Caps at 40 rows
  over all groups (one Telegram message: 4096 characters, ~100 formatting entities) and sets `card.more`; adds `ui`
  (`agent.fn_ui_texts_for` for the sender).
- **Handler contract** `<pkg>.fn_list_card_<key>(p jsonb {person_id}) RETURNS jsonb`: SECURITY DEFINER read window like
  §3.12 (`core.fn_is_free_sql_session()` → `forbidden`, own role check), every text a typed reference, amounts
  `core.fn_ui_money` in the row's currency, dates `core.fn_ui_date`, raw names plain. Helpers `core.fn_list_parts`,
  `core.fn_list_group`, `core.fn_list_count` (`_one`/`_other` keys), `core.fn_list_card_result` (envelope, single group
  without heading, „(ohne Kinder)“ note).
- **List card v1** (fixture `tests/fixtures/list_card_v1.json`; field names shared with the image template `list`):

```jsonc
{ "ok": true, "v": 1, "count": <all entries>, "gaps": { "<code>": n, "total": n },
  "card": { "title": <tpl>, "headline": <tpl>, "headline_note": <tpl>|null, "sum": <money>|null, "sum_note": <tpl>|null,
            "groups": [ { "key": "…", "label": <tpl>|null, "sum": <money>|null, "sum_note": <tpl>|null,
                          "count": n, "kid": false,
                          "rows": [ { "symbol": "🚗", "name": "<raw>", "value": <money>|<tpl>|null, "note": <tpl>|null,
                                      "detail": [ <typed>|"<raw>", … ]|null, "flag": { "text": <tpl>, "tone": "warn|alert" }|null,
                                      "progress": { "pct": 0..100 }|null, "kid": false } ] } ],
            "more": <tpl>|null, "stamp": <date> } }
```

  Rules: children's entries form their own group `kid: true` and count in no sum; paused entries form their own group
  without a sum; a sum is omitted when a part has no FX rate; a flag names what is missing in at most two words;
  symbols only from stored data (`finance.fn_list_symbol`, `fn_account_emoji`). Renderers ignore unknown fields.
  `sum` + `sum_note` repeat the head sum of `headline_note` as money plus a catalog note starting with „zusammen“ (the
  image template takes the big number from them; both null without a sum); `progress.pct` is the bar of a savings goal
  with a target (`finance.fn_goal_progress_pct`, same value as the overview).
- **Rendering** (`agent.tool_show_list`, node `Render list`): `Get-UiRenderLibJs` formats typed values in the
  recipient's locale, `Get-CardRenderJs` sets the HTML (line kind `item`: symbol, bold name, value, note, ⚠️ flag); one
  expandable „Einzelheiten“ box per group, details directly below for a single entry. `const mode = 'text'` is the one
  place where images or the Telegram table can be chosen later. The tool returns `{sent, count, gaps}` (no copy of the rows: with one the model repeated entries) and a
  note: one short sentence, or one sentence about the gaps plus one question.

### 3.14 `rate_providers` manifest block — exchange rates for a second currency

A package that holds exchange rates (today `finance`) offers them to Core without Core knowing its name. Core uses them to
show a second currency next to US dollars (the `/costs` message adds one line in `core.config cost.display_currency`, e.g. EUR).

```jsonc
"rate_providers": {
  "_comment": "…",
  "rate_fn": "finance.fn_fx_rate"
}
```

- **Registry** (host-seeded like `chat_lists`, §3.13): `seed_chat_registries.sh _seed_rate_providers` replaces the package's row in
  `core.rate_providers(package PK, rate_fn)`; `rate_fn` is `<schema>.<fn>` in the package's own schema (CHECK + seeder);
  `fn_pkg_purge_data` deletes the row. A package without rates leaves the block out. `contract_lint` (46).
- **Provider signature** `<pkg>.fn_*(p_base text, p_quote text, p_as_of date) RETURNS TABLE(rate numeric, as_of date)`:
  units of `p_quote` per 1 `p_base`, no row without a rate (reference: `finance.fn_fx_rate`).
- **Dispatcher** `core.fn_currency_rate(p_base, p_quote)` → `{rate, as_of}` or NULL (INVOKER, never RAISEs): asks the providers
  by package name, skips inactive packages and missing fns (`to_regprocedure`), treats an error like "no rate", same currency → rate 1.
- **Consumer:** `core.fn_get_llm_cost_report` adds the block `converted` (`{currency, rate, as_of, d7_total, d7_avg, d30_total,
  projected_month}`, multiplied and rounded in the DB) only with a valid `display_currency`, a provider and a rate; without
  one the message stays in dollars. Only a `fn_*` converts amounts: texts and the model never calculate.
---

## 4. DB isolation — structural, not lint (D10)

**Exception — the privileged core package** (§2, `privileged: true`) is **not** isolated: it gets **no**
`core_rw`/`core_ro`, `core.fn_provision_package_roles` is **not** called for it, and it owns both the `core`
and `agent` schemas via the host n8n credentials. Everything below applies to **domain** packages only.

Per **domain** package, **two login roles** provisioned by `core.fn_provision_package_roles(p jsonb)` after
the schema/table migration, dropped by `core.fn_drop_package_roles(p jsonb)` on `--purge`:

- **`<pkg>_rw`** — `SELECT/INSERT/UPDATE/DELETE` + sequences + `EXECUTE` **only** in schema
  `<pkg>`. **No `CREATE`/DDL** (R11: a package may not run schema/core DDL; tables are created by
  the installer as superuser).
- **`<pkg>_ro`** — **only `SELECT`** in schema `<pkg>` + `default_transaction_read_only`.
- **Both** — `USAGE` on schema `core` *solely* to call the published `SECURITY DEFINER` read-fns,
  plus `EXECUTE` on exactly those fns. **No** `SELECT`/`USAGE` on `core` tables, `agent.*`, or any
  neighbour package schema.

The boundary is **physical**: `JOIN <pkg>.x agent.y` → `permission denied for schema agent`;
`SELECT core.config` → `permission denied for table config`. Core data is reachable **only**
through the published read-fns. Each package gets its own n8n credentials (`<pkg> write` /
`<pkg> read-only`, injected by the installer; the service `kern` logs in with the same two roles). Verified by `tests/db/core/test_fn_pkg_roles.sql` (VF3).

**Published SECURITY DEFINER read-fn pattern** (the one Core↔Package read window): search_path
hardened (`SET search_path = pg_catalog`, all objects schema-qualified), `REVOKE ALL FROM PUBLIC`,
`EXECUTE` granted only to the package roles. Phase 1 reference fn: `core.fn_core_api_version()`.
Phase 3a adds `core.fn_advisor_read_plan(text)` (O1 — the engine finance_ro reads `agent.advisor_plans`
only through it). Later phases copy it 1:1 for further sensitive reads.

### 4.1 Package read-contract — the Core-host read window (Owner-lock)

The privileged Core host runs **core-owned agents** (`agent.monitor`, `agent.guide`) whose free-SQL read
path (`postgres_select`) needs to browse **both** their own `agent`/`core` tables **and** a package's data
(e.g. the guide dedups against finance overviews during onboarding; the monitor dry-runs a finance SELECT
before saving it as a trigger). The narrow package role `<pkg>_ro` cannot serve this (it is scoped to
`<pkg>` only). Therefore:

- **`core_ro`** — a Core-host read-only login role (**not** a package isolation role, distinct from the
  "Core gets no core_rw/_ro" rule in §2 which is about isolation roles). In `agent` + `core` it reads **only an
  allowlist** (Owner decision): the list and the reason per entry are in
  `packages/core/db/util/util_create_core_ro.sql`; a new table stays invisible until it is listed there
  (`tests/db/core/test_core_ro_allowlist.sql`); `core.backup_key` is REVOKEd from it (backup key). The core-agent n8n
  read credentials (`__CRED_POSTGRES_CORE_RO__`) connect as `core_ro`. Write-safety for LLM-authored SQL is
  preserved (read-only role) — the reason a read role exists at all.
- **Package opens a read window (declaration vs. execution):** when a domain package is provisioned,
  `core.fn_provision_package_roles('<pkg>')` **unconditionally** grants `core_ro` `SELECT` on schema `<pkg>`
  (tables + views; own-schema-scoped via the validated package name → a package can never grant a foreign
  target). **Unconditional = system invariant:** the privileged Core host may read every package read-only;
  a package must not be able to hide from host oversight (no opt-in flag). The window falls away with the
  schema on uninstall. Views remain the **recommended first stop** (tool-description steering); raw tables
  are readable as fallback (max host context — Owner decision).
- **Person privacy beats host oversight (Owner decision, "strictly private"):** the free-SQL roles
  (`core_ro`, `<pkg>_ro`) never see another person's private data. The **host derives** it — still no package
  flag: in a package with `per_user` scopes (`core.fn_package_is_per_user`) every table with `person_id NOT NULL`
  plus every view depending on it loses `SELECT` for `<pkg>_ro` and `core_ro` (`core.fn_provision_package_roles`;
  the install passes `per_user` read from the manifest, because the registry is only seeded afterwards). Row-level: RLS hides per_user context rows (`<base>__<person_id>`) and person plans
  (`agent.advisor_plans.person_id NOT NULL`) from `core_ro`; `util_create_core_ro.sql` denies chat memories,
  pairing codes, raw ingress and open card texts. A person reads their own data only through a **bound DEFINER
  window** called with the build-fixed `chat_id` under a non-free-SQL credential; such a window returns nothing
  for per_user data when `core.fn_is_free_sql_session()` (login role `*_ro` — the `chat_id` would be LLM-chosen).
  The menu windows (`core.fn_onboarding_overview`, `core.fn_advisor_plan_status`, `core.fn_get_next_step`,
  `core.fn_reminders_overview`) are revoked from `core_ro`: menus, router and guide read them with the main credential.
  **Accepted residual (status metadata, no content):** `core.fn_onboarding_status` takes a `chat_id` and stays
  executable by `core_ro`/`<pkg>_ro`, because the deterministic gate nodes share those login roles; it reveals only
  which onboarding sections a person finished.
- **The package only DECLARES, the host EXECUTES.** Package SQL contains **no** `GRANT`/`CREATE|ALTER ROLE`
  and references no foreign schema (only `EXECUTE` on published core read-fns). The sole privilege authority
  is `core.fn_provision_package_roles` (always own-schema-scoped). The manifest `read_surface` field declares
  the package's preferred views as **data**; the host role is always `core_ro` (granted unconditionally). Enforcement: structural (the host fn
  cannot target a foreign schema) + a boundary lint (package SQL has no role-DDL / foreign grant) as
  defense-in-depth.
- **Read-surface descriptions are package-contributed (built, Phase B):** the SELECT-node descriptions of the
  core agents are **assembled build-time** from a core base + every package's `read_surface.preferred_views`
  (`build.ps1 $ReadSurfaceList`; `agent.monitor` lists the views per package, `agent.guide` names "the schema of
  every ACTIVE package"). Build set = repo tree, not the installed set: a view of an uninstalled package simply
  fails the dry-run (graceful) — no per-install rebuild.

Verified: `tests/db/finance/test_finance_isolation.sql` (finance_ro VF3 + `core_ro` reads finance read-only +
`core.backup_key` denied + `finance_rw` write-roundtrip).

### 4.2 Cross-package reads (optional-provider convention, WS-5 — LOCKED)

A package's agent may read **another** package's data only through this convention. The cross-package
dependency is **optional** — never a hard `requires` entry (the consumer must work whether the provider is
installed or not). Adjudicated by two arch-challenges (window placement + the general mechanism, Red/Blue +
Opus arbiter) — do not re-open without new evidence.

- **Provider side.** The provider publishes exactly one named, provider-owned read function per capability and
  declares it in its manifest under **`provides.reads`** (e.g. finance → `finance.fn_liquidity_snapshot()`).
  The physical entry point depends on the consuming **surface**:
  - **Surface A — render-at-fetch (a standing line in a plan header):** the read fn is **PLAIN STABLE, no
    grant**. It is invoked by the consumer's `*.fn_render_*` inside `core.fn_fetch_context`, which already runs
    `SECURITY DEFINER` (owner = superuser) and therefore reads the provider schema **with no new grant**.
  - **Surface C — interactive tool (runs under the consumer's `<pkg>_ro` role):** the read fn is
    `SECURITY DEFINER`, `EXECUTE` granted to the consumer role in the **provider's** `fn_provision_package_roles`.
  `provides.reads` is declared in **both** cases; the grant model is the only per-surface difference.
- **Consumer side.** The consumer declares the dependency under **`consumes.reads`** (the first non-`core.*`
  entry allowed) and **always double-guards** before reading: `core.fn_package_active('<provider>')` (lifecycle
  presence) **and** `to_regprocedure('<provider>.fn_x()')` (object presence — covers build skew). On either miss
  it **degrades gracefully** (NULL / line omitted), never raises. The double-guard is non-negotiable.
- **Enforcement.** `contract_lint` reconciles every non-`core.*` `consumes.reads` entry against a matching
  `provides.reads` in the named provider's manifest (fail-closed); a `db_test` proves graceful degradation when
  the provider is absent/inactive (`test_fn_runway`, `test_fn_render_career_planning`).
- **No generic dispatcher yet (for READS).** With a single consumer the call is a direct call behind the existence guard;
  core knows nothing about the specific read (avoids the god-module anti-pattern). **Graduation trigger:** at
  **2+ provider packages × 2+ consumer packages** fan-out, promote to a host-seeded `core.cross_package_reads`
  registry with generic core dispatch (the §3.3 host-seeded-registry + `to_regprocedure`-skip pattern), seeded
  from the existing `provides.reads` declarations. Until then, do not build it. **Rejected: a `core.fn_*` that
  hardcodes a domain package's tables** (violates §3.3 "Core kennt kein Paket", no OSS precedent, larger
  attack surface). **WS-5 instantiation:** finance `fn_liquidity_snapshot()` (surface A, plain, no grant);
  the runway line renders in `career.fn_render_career_planning` under the double-guard. (Cross-package **tools**
  — code, not DB reads — do have a generic check: §5.1.)

---

## 5. Service alias (D9, build-time)

The host declares its public service surface in `core/manifest.json` → `provides.services`: a
`{ alias → workflow-name }` map (bare keys, e.g. `human_approval → agent.tool_human_approval`,
`load_config → core.sub_load_config`). Packages reference a service as **`core:<name>`** (the provider
namespace lives in the value, not the field name). At build time `build.ps1`'s `Resolve-CoreServiceAlias`
dereferences `core:<name>` → the physical workflow **name** (from `provides.services`), and the existing
`Get-WorkflowIdByName` resolves the name → id from the **tracked file state** — `build.ps1` has **no DB
access**, so resolution is manifest + filename, never the DB. Deploy stays id-preserving.

The DB table **`core.services`** (formerly `core.core_services`) holds the same alias→id map as **declared
state** plus the owning `package` column: `seed_data` materializes it generically from `provides.services`
across **all** package manifests (`_seed_services`, WS-B6), resolving the workflow id from the tracked
workflow JSONs (artifact-declared, no REST read-back; a package with `runtime: "kern"` gets the marker `kern`); the actual deployed existence is confirmed by the
post-deploy verification (workflow_entity join). Per-package reconcile (ownership-scoped) prunes only a
package's own removed aliases. It is **not** a build input. (Runtime route materialization on top of this
map is WS-B8, not the seeding here.)

The lint (SC1, `contract_lint.ps1`) allows only the aliases a package declares in `consumes.services`
(entries are `core:<name>`, identical to the build-def reference token → direct set check), checks every
`provides.services` value resolves to **exactly one** real core workflow (ambiguous `.name` → `_seed_services`
id-collision), and that every `consumes.services` entry names a real provided service.

### 5.1 Cross-package tool services

A **non-core** package may offer tools to **other** packages' agents, and a button may start one of its services. Only
inside the service `kern`: the provider's manifest carries `runtime: "kern"`. Providers: `paperless` →
`search_documents` / `get_document` / `ask_documents` for finance_advisor, career_advisor and estate_advisor (finance
binds only the first two); `finance` → `search_price` behind a button.

- **Provider (object form).** `provides.services.<alias> = { workflow, description, permission, inputs }` —
  `workflow` is only a name: `agent.<pkg>.tool_<name>` = `packages/<pkg>/kern/tools/<name>.ts`, `agent.<pkg>.sub_<name>` =
  `packages/<pkg>/kern/services/<name>.ts` (for buttons, no agent can bind it). `description` (EN) becomes the tool
  description in every consuming agent verbatim; `permission` ∈ `all_members | adults_only | owner_only`;
  `inputs.<name> = { type: string|number, required?, default?, description }` is what the model reads of the fields and has
  to match the fields of the tool file. Core keeps the string form.
- **Consumer (opt-in).** `consumes.services: ["<pkg>:<alias>", …]`; the provider never names a consumer. Each agent binds
  the tools it needs with `{ use: '<pkg>:<alias>' }` in `packages/<pkg>/kern/agents/`.
- **Runtime.** `_seed_services` stores non-core rows **qualified** as `name = '<pkg>:<alias>'` (+ `permission`,
  `description`, and the marker `kern` instead of a workflow id); a CHECK ties the prefix to `package` and the permission to
  the three levels. Before every call of a foreign tool `provisioning/kern/src/services.ts` asks
  **`core.fn_resolve_service`** (service known? package active — `fn_package_status`? sender allowed — identity re-resolved
  from `chat_id`, unresolved = denied?). A refusal reaches the model as data `{ok:false, error, hint}` (`unknown_service` /
  `package_unavailable` / `not_permitted`; `dispatch_unavailable` when the check itself fails). A consumer therefore starts
  and runs without the provider package.
- **Button.** A handler returns `run {service, args, tap}`; `core.sub_run_tapped` posts it to `POST /services`
  (`provisioning/kern/src/tapped.ts`: same check, then the service file) and sends what `core.fn_tap_result` makes of the
  result.
- **Fail-closed** on a check error, unlike the package gate of an agent (a tool does not re-check itself). Decision point
  in the DB = the PEP/PDP pattern of `core.fn_dispatch_callback`.
- **Enforcement.** `contract_lint` (6): object form, runtime `kern`, existing file, permission enum, input types, `*_id`
  never number, no identity inputs, consumer entries against the provider manifest, no self-consumption. Loader
  (`provisioning/kern/src/loader.ts`): binding declared in `consumes.services`, `inputs` match the tool's fields.
  `workflow_lint`: no workflow references a workflow of a **foreign** package literally. Tests: `test_fn_resolve_service`,
  `test_core_services`, `services.test.ts`, `tapped.test.ts`.

---

## 6. Registry & lifecycle

`core.package_registry` is the install/status truth; `core.fn_pkg_register / _set_status /
_check_deps / _remove` are the DB steps. Status lifecycle is **two-stage** `installing → active ⇄ inactive`
(`active` is always set **last** = atomic convergence deploy, R7; the `installed` value stays in the CHECK
but is unused — KISS, the pre-router only reads `active`, M1). The CLI verbs (`pkg_lifecycle.sh`):
`catalog · list · install [<pkg>…] [--no-seed] · reconfigure · activate · deactivate · uninstall [--keep-data|--purge] · doctor`.

**Installed set (Install-UX-Phase 4, apt/dnf model).** A fresh install brings **core only**; packages are added
one by one with `lifeagents package install` (or `provision.sh --packages all|a,b`; `--core-only` = alias for
`--packages none`). Every later `provision.sh` run / `lifeagents update` processes core + the **installed** set
(every registry row): an uninstalled package stays gone, a deactivated one is updated but **stays** `inactive`
(`pkg_install_one` keeps a prior `inactive` status), a newly bundled package is only offered in the recap.

**Install front door (`pkg_cmd_install`).** Interactive: pick list (multi-select) → **all questions first**
(declared credentials §3.8 + askable config §3.6, for every selected package) → quiet run with one ✓/✗ line per
package (log `/var/log/lifeagents/package-*.log`) → summary box. Non-interactive, `--no-seed` (restore) or
already inside a quiet `provision.sh` run → straight to `pkg_install_one`, no question phase.

**Install (per-package state-flow, dpkg-analog — `pkg_install_one`).** **`install core` is rejected** (the
privileged host is installed with the system, not via CLI). This is the **one code path** that `provision.sh`
calls per package (bundle = metapackage: core bare, then a per-package loop — `register_packages` is gone),
that the CLI front door calls, **and** that restore-before-install uses (§3.7 backup). Stages (each idempotent → a partial failure leaves `status='installing'`; a re-run converges,
no auto-rollback): **(0) gate** (`_pkg_gate_install`: core `active` + dep/`core_api`) **(0b) n8n-resolve**
(`N8N_API_KEY`/`N8N_URL` from `/etc/lifeagents/core.env` + `n8n.env`; absent → `die`) **(1) register**
(`status='installing'`) **(2) migrate** (`apply_schema <pkg>`: inits→V→R in one psql-TX + owner-grant on the
`<pkg>` schema) **(3) roles** (`core.fn_provision_package_roles`: `<pkg>_rw/_ro` LOGIN, no password) **(4)
credentials** (generic `provision_role_password` from `/etc/lifeagents/<pkg>.env`, override-first, **always**
`ALTER ROLE … PASSWORD` so role ↔ credential stay in sync after a `--purge`/re-install; then the **secrets
wizard** over the declared `credentials` block (§3.8, interactive-gated, seen-persisted) and the n8n creds —
the 2 role creds + the declared external-API creds — id-stably upserted). A later
**`lifeagents package reconfigure <pkg>`** re-asks the declared secrets (Enter = keep) + re-injects (§3.8)
**(5) seed** (`SEED_PKG=<pkg>`: config/contexts/validators/protected/onboarding/services for `<pkg>` only;
`--no-seed` skips **only** `<pkg>.onboarding_state` — restore brings it — code-seeds always run; **(5b)** the
buffered answers to askable config entries, §3.6) **(6) deploy**
(only the package's workflows by `provides.agents` name-prefix; credential remap by **name resolution** against
live n8n, no remap-file) **(7) active** (`fn_pkg_set_status active`, last → pre-router routes immediately).
`deactivate`/`activate` are **pure runtime** (status flip, no redeploy) — enforced by the **routing
status gate (R4, WS-B8)**: before a package agent runs, **before the LLM**, the service `kern` reads
`core.fn_package_status` (`gates.packageActive` in the agent file) and declines with `{ok:false,error:'package_inactive'}` when the package is not `active`. A DB-read error fails **open** (lifecycle gate, not a security quarantine), an explicit non-`active`
status fails **closed**. Package **crons** are gated too (F9): the scheduler of the service starts one only when
`core.fn_package_active('<pkg>') AND core.fn_config_get('<pkg>','cron_enable','<cron>')='true'` (fail-closed; `enableKey: null` = no switch of its own, only the package check).

**Reaching package agents from core — the dispatcher (Install-UX-Phase 4).** n8n (verified at 2.21.7 and 2.44.4, pin → `provisioning/provision.sh`) refuses to
**activate** a workflow whose *literal* `executeWorkflow` target does not exist (`workflow-validation.service.ts`;
expression ids `=…` are skipped). A core workflow with a literal reference to a package workflow therefore makes
core unusable without that package (a deaf bot after a core-only install or an uninstall). Rule: **no core
workflow references a package workflow literally** (`workflow_lint` seam check). The orchestrator's router tools,
onboarding arms and command arms call **`agent.sub_dispatch_agent`** with build-time fixed inputs
(`workflow_id`, `package` + `task`/`chat_id`/`call_depth`; the package's display name + the hints come from the
text catalog in the sender's language at runtime, §3.11); the dispatcher asks
`core.fn_package_status` (`{ok, status, reason: not_installed|incomplete|inactive, is_owner}`) and only then calls
the agent by **expression id** (`waitForSubWorkflow`, HITL waits propagate). Not usable → a friendly
`{ok:false, output}` (the owner gets the CLI hint `lifeagents package install|activate <pkg>`). `call_depth` is
passed through unchanged (the dispatcher is a `sub`, not an agent hop). `contract_lint` re-checks the lost static
edge (each dispatcher target's trigger declares `task`/`chat_id`/`call_depth`). The onboarding menu labels
sections of non-active packages „nicht installiert" (`fn_onboarding_overview.active_packages`) and then adds a footer with
the server command (Install-UX-Phase 6; hiding them is impossible — n8n keyboards are build-time, n8n#19955); the Telegram
command menu (`setMyCommands`) is built from core + **active** packages and re-set on every status change.

**Uninstall (per-package, WS-2/Phase-4a — built consumer).** `lifeagents package uninstall <pkg>
[--keep-data|--purge] [--yes]` (`pkg_cmd_uninstall` + the REST teardown in `pkg_teardown.sh`). Order:
**(1) core-reject** (the privileged host is never uninstallable — also a backstop in `fn_pkg_purge_data`);
**(2) reverse-dependency guard** `core.fn_pkg_reverse_deps('<pkg>')` — refuses if any **active** package lists
`<pkg>` in `requires` (apt/dpkg rdepends); **(3) confirm** (TTY `ja` / `--yes`); **(4) n8n teardown** — delete
the package's workflows (live `GET /workflows`, word-boundary name-prefix from `provides.agents`: name `agent.<a>`
or `agent.<a>.*`) **and** the package credentials — the two role creds from the convention `Postgres <pkg>_rw
(read-write)` / `Postgres <pkg>_ro (read-only)` **plus** the names declared in the `credentials` block
(§3.8, uninstall symmetry; shared host creds match neither),
with a gated n8n restart if a package workflow was active (#21770 — teardown DELETEs workflows → real
in-memory orphan; distinct from the removed deploy-side restart, which id-stable credential injection retired); **(5) DB teardown**.
- **`--keep-data` (= `apt remove`):** only steps 1–4 + registry de-reg (`fn_pkg_remove`). Schema/roles/data/
  contexts/config stay → `fn_package_active` returns false (agents + crons dark) → re-install/re-provision
  restores operation.
- **`--purge` (= `apt purge`):** additionally, in **one psql transaction** (PG DDL is transactional →
  all-or-nothing; single-app-DB assumption makes the cluster-global `DROP ROLE` check safe):
  `core.fn_pkg_purge_data('<pkg>')` → `DROP SCHEMA <pkg> CASCADE` → `core.fn_drop_package_roles('<pkg>')` →
  `fn_pkg_remove`.

**`core.fn_pkg_purge_data(p jsonb)`** also removes the package's notification latches, declined plan reminders and all `agent.advisor_plans` rows of its advisor domains (the plan document goes with the contexts; `--keep-data` keeps all of them). It deletes the package-owned rows that live
**outside** the package schema (so `DROP SCHEMA … CASCADE` would not reach them), in **finalizer order**
(WS-B2b, Kubernetes-ownerReference): **(1)** `core.protected_contexts WHERE package` — lifts the finalizer so
**(2)** `agent.core_contexts WHERE package` deletes (the BEFORE-DELETE trigger blocks it otherwise; the
uncommitted DELETE is visible to its own transaction); **(3)** `core.context_validators` + `core.context_scopes` + `core.context_renderers` + `core.advisors WHERE package` (before
`DROP SCHEMA`, else `validate_fn`/`render_fn`/`review_fn` orphan; renderers + advisors joined the order in
WS1/WS2, `context_scopes` in P0a — a finance uninstall otherwise leaked an orphan `render_fn`/`review_fn`/scope row); **(3b)** `agent.monitor_triggers WHERE package AND origin='user'`
(advisor-created plan triggers in the host table, unreached by `DROP SCHEMA <pkg>`; the `origin='user'` guard is
mandatory — an `origin='core'` row would trip the protect trigger and abort the whole purge); **(3c)** (Phase B)
user triggers that use one of the package's **monitor acquisition methods** (also the ones the core monitor agent
created with `package='core'`, which 3b misses), then the package's `core.monitor_acquisition_methods` rows (the FK
is NO ACTION → order matters; both counted in the result); **(4)** `core.services` +
`core.config WHERE package` (+ `core.schema_version WHERE package`, Flyway-clean). Returns the per-table counts;
`package='core'` → `{ok:false}`. The package's own tables (e.g. `finance.onboarding_state`)
fall with `DROP SCHEMA <pkg> CASCADE`.

**Factory reset + test cleanup (Phase B — core knows no package).** Package set for both = `core.package_registry` ∪
`core.schema_version` (so a `--keep-data`-uninstalled package is covered), schema must exist.

- **`core.fn_reset_user_data('RESET')`** (owner ops, destructive, wrapper `util_reset_user_data.sql`; owner decision
  "Werkszustand"): afterwards the database is what a fresh installation leaves behind. **Everything is emptied except
  what the installation itself writes**, in `agent`, `core` and every package schema; a new table needs no
  classification. Exceptions are comments on the object (PG `pg_extension_config_dump` precedent), each with its reason:
  `COMMENT ON TABLE … IS 'lifecycle:reference - <reason>'` keeps a table (catalogs, registries, keys);
  `'lifecycle:own-rule - <reason>'` (host tables only, ignored in a package) marks mixed content whose row rule is in
  the function; `COMMENT ON SCHEMA … IS 'lifecycle:reset-skip - <reason>'` leaves a package alone entirely (its schema
  only caches an external system; no package uses it since paperless v0.3.0). A package's markers count only while it is
  registered: after `uninstall --keep-data` its init never runs again, so a stale marker could not be taken away; the
  next install writes its catalogs anew. By convention `<pkg>.onboarding_state`
  keeps its sections and loses their progress. **`<pkg>.fn_seed_reference_data() RETURNS void`** (optional, in the init
  file, idempotent) writes the rows the installation puts into a table that daily use fills too: the init calls it on
  every update, the reset calls it after emptying (`finance.currencies`: EUR and the metals). ONE multi-table
  `TRUNCATE … CONTINUE IDENTITY`, never `CASCADE`.
  - From the installation, so it stays: the owner (name, birth date, language, persona, Telegram connection), keys, the
    backup key, instruction contexts, the package fact skeletons (emptied) and a setting without a default (the
    installer asked for it). Every other setting returns to its default. A running update order stays, the runner has
    to finish it.
  - Not covered by the function: n8n reads a schedule only on deploy (the service `kern` at runtime), so run `lifeagents update` afterwards if one was
    changed; the usage log also lives in the gateway file (62 days) and the next import brings it back.
  - **A package adds a table that only the installation fills ⟹ mark it in the init file**, which runs on every update
    and so reaches existing databases (`IS NULL` takes a marker away again). Never mark a table that carries persons or
    chats, or that a cron or a tool fills from household data: prices, rates and other caches come back with the next
    run. `test_fn_reset_user_data` remembers the installed state, puts a user row into every table, resets and compares
    table by table.
- **`core.fn_reset_onboarding_state()`**: generic loop over the `<pkg>.onboarding_state` convention + core.
- **Open items = convention hook `<pkg>.fn_open_items(p jsonb) RETURNS jsonb`** (optional, package-keyed, no registry
  because one function per package is enough, like `fn_clear_e2e_data`; a package in which nothing can wait has none):
  what in this package waits for one person right now. `core.fn_open_items(person_id, key?)` calls it for every active
  package and checks the entries; input and entry form are in its header. The same entries are the notices on the home screen of the app (`core.fn_app_nav`) and the answer to
  „Was ist offen?“ (`core.fn_open_items_message`); a tap is `open:<key>` (`core.fn_handle_open_cb`). STABLE, read only,
  asks `core.fn_reminder_allowed` itself; an entry is there only while the matter itself is undone, not merely while a
  question about it is unanswered. A throwing hook hides only its own entries and suppresses "all good".
- **E2E cleanup = convention hook `<pkg>.fn_clear_e2e_data(p_runid text) RETURNS jsonb`** (1:1 package-keyed like
  `onboarding_state`, no registry): the package deletes its own `__E2E__` sentinel rows incl. its own guards and
  returns flat counts; `agent.fn_clear_e2e_data(text)` (core) cleans the host rows, calls every hook and merges the
  counts (counter keys must be unique across packages — a collision RAISEs). A package with a schema but no hook →
  RAISE (contract_lint Check 17 catches it at commit). A package without E2E tier ships an explicit no-op
  (paperless: no tables at all). **Bei uns anders:** hooks stay `SECURITY INVOKER` without `REVOKE … FROM public` (package-fn
  convention) — `<pkg>_rw` already holds DELETE on its own tables, so the hook grants nothing new; a hook that ever
  becomes `SECURITY DEFINER` must revoke.

---

## 7. Second-consumer paper validation (D8 — finance-leakage check)

The finance extraction is the *build method*; to prove the contract is **generic** (not finance
shaped), it is validated on paper against a hypothetical second package **before** 1.0. Two
candidates: **`monitor`** (already core-resident as the shared heartbeat per D11 — so the relevant
second domain consumer is a *new* vertical) and **`jobscout`** (a job/career-watch agent:
read-only research + watch triggers, structurally an advisor-like package).

| Contract element | Generic? | Finding |
|---|---|---|
| `manifest.json` fields | ✓ | `jobscout` populates `provides.agents=[jobscout]`, `provides.tools=[…]`, `consumes.services=[core:web_search, core:human_approval, core:monitor]`. No finance field. The `provides`/`consumes` shape is domain-neutral. |
| Own schema `<pkg>` + `<pkg>_rw/_ro` | ✓ | `jobscout` schema holds its own tables; roles isolate it from `finance.*` and `agent.*` exactly as for finance. The role model has **no finance assumption**. |
| `contexts/*.md` + `protected_contexts` | ✓ | a hypothetical `jobscout` would ship `jobscout_agent_instructions` (declared protected via its manifest `protected_contexts`, §3.4) + lazy `career_planning`; same three frontmatter fields. (Illustrative — no such file exists in core.) |
| `onboarding/sections.json` | ✓ | `jobscout` may add a `career_goals` section with its own `handler`; the core driver iterates it without knowing its semantics. The section schema is generic. |
| Published core read-fns | ⚠ | `jobscout` needs household facts too — confirms such a read-fn belongs in **core**, not finance. `core.fn_core_api_version()` is already neutral. A dedicated `core.fn_household_member()` is **deferred** (P9): no Phase-3 consumer exists — household reads run in the core trigger or via `load_context` (owner cred), never under a package read role; build it only when a package-role-scoped family read actually appears. **Action:** keep household reads in `core`, never in `finance` (already the D12 split). |
| Service alias `core:*` | ✓ | `jobscout` consumes `core:web_search`/`core:human_approval`/`core:monitor` — the same host services finance uses. No finance-specific alias exists. |
| `consumes.services` lint (SC1) | ✓ | Generic allow-list mechanism; nothing finance-specific baked in. |

**Verdict:** the contract surface is domain-neutral. The single coupling risk is **household
facts** — they must live in `core` (read-fn), not in the finance package, so a second household-
aware package can read them without depending on finance. That is already the plan's D12/R1 split
(`fn_validate_household_facts` → core family part + registrable package validators; a
`core.fn_household_member()` `SECURITY DEFINER` read window is **deferred until a package-role-scoped
family read actually exists**, P9). No contract change needed; `core_api` stays 0.x until a real second
package exercises this in code.

**Update (WS-0 `career`, the real second consumer):** the career-coach advisor domain now exists
as a **scaffold**. WS-0 confirms the **structural** half of this validation **in code** — own schema `career` +
isolated roles `career_rw`/`career_ro` + a near-empty manifest + the install/uninstall lifecycle all generalize
unchanged (`tests/db/career/test_career_isolation.sql`). Building it surfaced two finance-shaped tooling assumptions the
paper exercise could not: `deploy_workflows.sh` raised `die` for a package with empty `provides.agents` (now a
graceful no-op), and the db-test substrate `bootstrap_test_db.ps1` hard-coded finance schema/role provisioning
(now package-generic). The published-read-fn half (`consumes.reads`) stays paper-only until the career advisor
binds it in WS-1+; `core_api` remains 0.x accordingly.

## 8. Pattern-Parität — der Finance-Bauplan als Referenz-Analog (Phase 0, M5)

**Zweck:** die *eine* Adresse für Vorbilder der Bauart (`/clarify` 1). Sie ersetzt die Abwägung in Schritt 3 nicht. Beim Bau des N-ten
Exemplars eines bestehenden Bauteils ist der **Default die exakte Übernahme** des hier genannten Referenz-Analogs;
eine Abweichung braucht einen belegten Grund (n8n-Quirk / DB-Gesetz / Single-User / genuin 1-Instanz-mit-Trigger) und
wird unten als „bei uns anders"-Notiz festgehalten (damit sie nicht je Paket re-litigiert wird).

| Artefakt-Typ | Kanonisches Muster (Kurz) | Referenz-Analog | Wächter (Lint/Test) |
|---|---|---|---|
| **Paket** | homogenes `manifest.json` (provides/consumes/config/validators/renderers/advisors/protected_contexts/read_surface/catalog/backup/credentials) + eigenes Schema + `<pkg>_rw/_ro` + Lifecycle | `packages/finance/manifest.json` + `finance.tables_init.sql` | `contract_lint`, `test_<pkg>_isolation` |
| **Paket-Secret / Fremd-API-Credential** | manifest-`credentials`-Block (§3.8: placeholder/name/type/required + env{field,validator,secret,prompt}) → Stage-4-Wizard (seen-persistiert `<pkg>.env`) + `_inject_manifest_credentials` (data-Assembly per Typ ZENTRAL in bash) + Teardown-Symmetrie; NIE Host-Code-Literale | `packages/career/manifest.json` `credentials` (Adzuna/JSearch) | `contract_lint` (Parität/Naht-Guard/type-Enum), doctor |
| **Fakten-Kontext** (deterministisch) | `metadata.facts` jsonb in `agent.core_contexts` (`managed_by='agent'`), validate-on-write + render-at-fetch, registriert in `core.context_validators`+`core.context_renderers`+`core.context_scopes` (scope/write_permission, P0a); geschrieben ueber den EINEN Schreibweg `agent.fn_set_context_facts` (Phase A); ein household-Kontext deklariert sein leeres Skelett per Manifest-`context_skeletons` + seine HITL-Labels im Textkatalog (`<pkg>.facts.<context>.*`, §3.3) | `finance_profile` / `career_profile` (`fn_validate_*`/`fn_render_*`) | `db_test` je fn; `contract_lint` |
| **Plan-/Prosa-Kontext** | `agent.advisor_plans` (`(domain, person_id)`-keyed seit P0c, draft/active, versioniert) + `core_contexts`-Prosa; Sektionen via `tool_propose_plan_topics` (Themen-Karte, gespeichert beim Tipp; kleine Änderung am gültigen Plan: gleich im Entwurf, eine Frage `plan_change`)/`tool_publish_plan`; Fakten-Header via Renderer. scope/Person aus der `core.context_scopes`-Registry (household → `person_id` NULL; per_user → Sender via `fn_resolve_sender`, Prosa-Doc suffigiert). Domain→Context-Map aus `core.advisors.plan_context`. | `financial_planning` (household) / `career_planning` (per_user) | `db_test fn_advisor_save_section`/`_publish_plan`/`advisor_plans_person_keying` |
| **Instruktions-Kontext** | seedbare `.md` (Frontmatter `description`/`agent_name`/`load_strategy`), `managed_by='seed'`, in `protected_contexts` | `finance_advisor_instructions` (`packages/<pkg>/contexts/*.md`) | `doc_lint`, Seed |
| **Write-fn** | `fn_<tool>(p jsonb)` atomar → `{ok:true, …post_state}` \| `{ok:false, reason}` (korrigierbar, kein RAISE) \| RAISE (unrecoverable → errorWorkflow); abgeleitete Werte **DB-seitig** | `finance.fn_book_transaction` | `db_test test_fn_<name>` (Happy + {ok:false}) |
| **Write-Tool** | Dienst kern: eine Datei je Werkzeug mit `defineWriteTool` (`fields` → `params` löst Namen auf und lehnt ab → Probelauf der `write.fn` → `card` → Freigabe, Stufe aus dem `approval_matrix`-Block des Paket-Manifests, §3.10 → Write-fn → `result`); Ablauf in `provisioning/kern/src/write_tool.ts`. Core-Werkzeuge in n8n: Sub-Workflow Trigger→Resolve→Check→HITL-Gate (`agent.tool_human_approval`)→Write-fn→Return; `Build-Trigger`+`$fromAI` an ZWEI Stellen; `_manifest` (Category/Examples) ODER `@{ Internal = $true }` (genau eins); genau EINE Top-Level-`Build-*` je `tools/`-Def (Builder-Discovery `scripts/build/lib/builder_discovery.ps1`, keine Registry) | `packages/finance/kern/tools/book_transaction.ts` | `approval_lint`, Lader (`loader.ts`), `write_tool.test.ts` und die Karten-Tests des Pakets in `provisioning/kern/test/`; n8n: `mock_route`, `-VerifyCatalog` |
| **Read-Pfad** | `postgres_select` (`<pkg>_ro`, `onError continue`) · `load_context` · publizierte Views; Manifest `read_surface` | finance `account_overview` + `read_surface`-Block | `contract_lint` |
| **Cross-Paket-Read** (optional-provider, §4.2) | Provider veröffentlicht provider-eigene Lese-fn + `provides.reads`; Consumer `consumes.reads` + **Doppel-Guard** (`fn_package_active`+`to_regprocedure`)+graceful NULL; Oberfläche A=plain fn render-at-fetch (kein Grant), C=DEFINER+Grant unter `<pkg>_ro`; KEIN generischer Core-Dispatcher (1 Konsument) | finance `fn_liquidity_snapshot()`→career `fn_runway`/Runway-Zeile (WS-5) | `contract_lint` (consumes.reads↔provides.reads), `role_test_lint` (Oberfläche-C DEFINER+`_ro`-Grant ⟹ `SET LOCAL ROLE`-Perspektiv-Test-Pflicht), `db_test test_fn_runway`/`_render_career_planning` |
| **Paket-Tool-Service** (Cross-Paket-Werkzeug, §5.1) | Nur im Dienst kern. Provider: Objekt-Form in `provides.services` ({workflow, description, permission, inputs}) + Datei `kern/tools/<name>.ts` (für einen Knopf `kern/services/<name>.ts`); Konsument: `consumes.services` `<pkg>:<alias>` + `use: '<pkg>:<alias>'` im Agenten; Laufzeit: `services.ts` fragt vor jedem Aufruf aus einem fremden Paket `core.fn_resolve_service` (Service/Paket/Absender, fail-closed) | paperless `search_documents`/`get_document`/`ask_documents` → finance (ohne `ask_documents`)/finance_advisor/career_advisor/estate_advisor; Knopf: finance `search_price` | `contract_lint` (6 Objekt-Form), Lader (Bindung ↔ Manifest), `workflow_lint` (Fremd-Paket-Naht), `db_test test_fn_resolve_service`, `services.test.ts`, `tapped.test.ts` |
| **Cron** | Dienst kern: eine Datei je Zeitplan mit `defineCron` (`scheduleKey`, `enableKey`), den Zeitplan `config.schedule.<job>` liest der Dienst zur Laufzeit; Core in n8n: dedizierter `cron.*.ps1`, Schedule als Deploy-Platzhalter (`Build-ScheduleTrigger -ScheduleKey`, nie eingebacken); Schwellen zur Laufzeit via `fn_config_require` (kein Ersatzwert im Code); F9-Gate `fn_package_active AND fn_config_get(cron_enable)`; **zwei Toggle-Muster nach `cron_enable`-Default** (Opt-in `value=false`: `cron_on:<key>` Setup + `cron_off:<key>` Laufzeit, Re-Aktivieren per `/reminders`; always-on `value=true`: Plumbing nur Konsole, registrierte Erinnerungen an der Karte + `/reminders`) — s. Cron-Toggle-Modell unten; errorWorkflow auto; jede Sendestelle mit Klasse im Manifest-Block `messages` | `cron.advisor_review.ps1` (opt-in, `cron_off`-Knopf) / `tools/publish_plan.ps1` (opt-in `cron_on`-Emitter, **kein** Cron) / `packages/finance/kern/crons/remind_account_short.ts` (always-on) | `config_test`, `cron_toggle_lint`, `db_test` |
| **Config-Eintrag** (§3.6) | Manifest `config.<cat>.<key> = {value, description, summary, type?, minimum?, maximum?, managed_by?}` → `_seed_package_config` → `core.fn_config_seed` (conffile); Wert-Typ = DB-Gesetz (`trg_config_check_value_type`, nur bei Wertänderung; Seed setzt typ-ungültige Altwerte zurück); `managed_by system` = ausgeblendet; Verbraucher lesen zur Laufzeit (`core.fn_config_get`/`core.sub_load_config`). **Bei uns anders:** die Form-/Typ-Prüfung der Manifest-Felder lebt in `config_test` (nicht in `contract_lint` 12e/12f), weil sie denselben Wert-Prüfer braucht, der `core.fn_config_value_valid` spiegelt (Standardwerte + gemeinsame Cron-Fallliste) — ein Split doppelte ihn | `finance.reconcile_overdue_days` (integer ≥ 1), `core` `schedule.*` (cron), `api.core_version` (system) | `config_test` (2–4), `test_config_value_checks.sql`, `contract_lint` 12f (`summary`) |
| **Agent** | Dienst kern: eine Datei mit `defineAgent`: `gates` (Paket aktiv, Haushalt zuerst), `refuse` = eigenes Tor des Pakets, Werkzeuge per `use: '<pkg>:<name>'`, Memory `agent.<agent>_chat_memory`, `maxIterations`-Deckel; Ablauf in `provisioning/kern/src/agent.ts`. Core-Agenten in n8n: Load-Config → `New-ModelSelectorBundle` → Tool-Bindings (`New-AdvisorToolNode`) → LM-Chat → Memory | `packages/finance/kern/agents/finance_advisor.ts` | Lader (`loader.ts`), `agent.test.ts`, `conversation_test` |
| **Registry** | im Manifest deklarieren → `seed_data.sh _seed_*` upsertet generisch (`package=$pkg`, **kein** Core-Paket-Literal) → Core-Dispatcher via dynamic `EXECUTE format(...)` (`to_regprocedure`-Guard, INVOKER, pinned `search_path`) | `core.context_validators`/`advisors` + `core.fn_advisor_review_evaluate`; **Callback:** `core.callback_handlers`+`core.fn_dispatch_callback` | `db_test`, `contract_lint`, `core_literal_lint` |
| **Callback-Handler** | NEUER Paket-Prefix = **nested Daten-Zeile** in `core.callback_handlers` (`prefix→{handler_fn, member_permeable}`), dispatch via die generische `extra`-Fallback-Verzweigung; die direkt-verdrahteten Core-Prefixes stehen nicht in der Registry (Multi-Node-Ketten). **`member_permeable`** (bool, **fail-closed** DEFAULT false) = darf ein aufgelöstes Nicht-Owner-Mitglied den Prefix auslösen? Der Dispatcher `core.fn_dispatch_callback` enforced es (re-resolvt den Sender selbst: owner/member/unresolved), die FEINE Auth (adults_only/Per-Item-Eigentum) macht der Handler; Owner-Admin-Prefixes (nicht in der Registry) sind für Mitglieder strukturell unerreichbar (`unknown_callback_prefix`) | `learn:` (direkt) · z. B. `job:`/`est:`/`lang:`/`rem:`/`plan:`/`handoff:` (Registry, vollständig: `callback_handlers` in `packages/core/manifest.json`; `member_permeable=true`; `lang:` = Sprach-Picker, Owner jede Person, Mitglied nur sich; `plan:` = Plan-Schritt, Mitglied bekommt den Handler-Toast; `handoff:` = Durchgehen vereinbarter Plan-Eintraege) | `real_ingress` (ri19–21, ri23–24), `contract_lint` (9b), `db_test test_fn_set_person_language` |
| **Fester Nutzertext** (Textkatalog, §3.11) | Text nie als Literal im Build-Def/SQL, sondern Key in `packages/<pkg>/locales/<code>.json` (alle Sprachen der Core-Liste, ganze Sätze, `{platzhalter}`); Laufzeit-Lookup über `core.fn_ui_text(s)` in der Sprache des Empfängers (`agent.fn_person_lang`); HITL-Karte = `card` des Werkzeugs, in n8n `New-HitlSummary` (Keys + typisierte Rohwerte, das Gate rendert je Empfänger); Workflow-Text = `t`-Map + `Get-UiTextExpr`; DB-Toast = `core.fn_ui_text` mit der Sprache des Tippenden | `packages/finance/kern/tools/book_transaction.ts`; Orchestrator-Toasts (`Resolve callback sender` → `t`); `estate.fn_handle_case_task_callback` | `locale_lint`, `ui_literal_lint` (Ratchet), `workflow_lint` (HITL-Summary strukturiert, echte Umlaute), `card_text.test.ts`, `ingress_cases.test.ts` (ri30–ri37) |
| **App-Bildschirm** (Mini-App, §3.12) | Manifest-Block `app_screens` → `_seed_app_screens` **ersetzt** die Zeilen des Pakets (DELETE+INSERT; bei uns anders als upsert-only: ein entfernter Bildschirm bleibt nicht als tote Navigation stehen) → `core.app_screens` → Dispatcher `core.fn_app_screen` (initData, Person, Schalter, `fn_package_active`+`to_regprocedure`) → `<pkg>.fn_app_screen_<screen>(jsonb)` = DEFINER-Fenster, löst die Rolle selbst auf (nur owner/partner = Haushalt), liefert das View-Modell mit typisierten Text-Verweisen | `finance.fn_app_screen_overview` | `contract_lint` (29/29b), `db_test test_fn_app_screen`/`test_fn_app_screen_overview`/`test_fn_pkg_purge_data`/`test_role_permissions`, `app_endpoint_test` |
| **Wartende Sache („Was ist offen?“)** (§6) | Konventions-Hook `<pkg>.fn_open_items(jsonb)` (STABLE, liest nur, fragt `core.fn_reminder_allowed` selbst; gültig ist die Sache, nicht die Frage dazu) → `core.fn_open_items` → App oben (`core.fn_app_nav`), Chat (`core.fn_open_items_message`), Tipp `open:<key>` (`core.fn_handle_open_cb`); jede ungefragte Nachricht nennt im Manifest `messages_open` ihren Eintrag oder den Grund | `finance.fn_open_items` | `cron_toggle_lint` (l), `tests/db/core/test_fn_open_items.sql`, `tests/db/finance/test_fn_open_items.sql` |
| **Sache in der Morgen-Nachricht** | Konventions-Hook `<pkg>.fn_morning_due(jsonb)` (Eingabe `{person_id, chat_id, role}`; prüft Fälligkeit und `core.fn_reminder_allowed` selbst, reserviert über `core.fn_morning_reserve`) → `[{key, latches}]`, für eine Quelle, die wirft, `{source, error}` statt eines Abbruchs; `key` = Schlüssel aus `fn_open_items`, dessen Eintrag dazu `news` trägt (ein Satz und `reply` = `{text, buttons, parts?, picture?, note?}`, die ganze Nachricht nach dem Tipp) → `core.fn_morning_claim` → `core.cron_morning` (eine Sache: direkt ihre Nachricht; mehrere: Sammel-Nachricht mit einem Knopf `open:m:<key>` je Sache) → `core.fn_morning_done` hält den Merker nach dem Senden fest; scheitert das Senden, kommt alles am nächsten Tag wieder. Was nur einmal gesagt werden muss und an keinem Bestand hängt (Störung, Neues zu Mitgliedern), liegt als Notiz in `agent.morning_notes` (`core.fn_morning_note`), weil es sonst nirgends abzuleiten ist; nach 30 Tagen weg, nicht gesichert, beim Entfernen der Person mitgelöscht. Der Bot schickt Standard-Nachrichten nie über einen eigenen Zeitplan (→ `docs/reference/ui.md` Regel 23) | `finance.fn_morning_due` | `cron_toggle_lint` (Budget-Weg `morning`; l: kein anderer Zeitplan schickt eine Standard-Nachricht), `tests/db/core/test_fn_morning_claim.sql`, `core_crons.test.ts` |
| **Liste im Chat** (§3.13) | Manifest-Block `chat_lists` → `_seed_chat_lists` ersetzt die Zeilen des Pakets (DELETE+INSERT) → `core.chat_lists` → Verteiler `core.fn_list_card` (INVOKER, nur Host-Credential, Chat-Tor `core.fn_sender_sees_household`, Paket fest gebunden, Deckel 40) → Handler `<pkg>.fn_list_card_<key>` (DEFINER-Lesefenster, Listen-Karte v1, typisierte Werte) → Kern-Werkzeug `agent.tool_show_list` (Renderer `Get-CardRenderJs`, Zeilenart `item`) | `finance.fn_list_card_accounts` + `finance` Manifest `chat_lists` | `contract_lint` 43, `db_test test_fn_list_card*` + `test_fn_pkg_purge_data` + `test_role_permissions`, `workflow_lint` (Listen-Renderer), `app_endpoint_test` (5c) |
| **Wechselkurs-Anbieter** (§3.14) | Manifest-Block `rate_providers {rate_fn}` → `_seed_rate_providers` ersetzt die Zeile des Pakets → `core.rate_providers` → `core.fn_currency_rate` (INVOKER, `to_regprocedure` + `fn_package_active`, Fehler = kein Kurs) → Verbraucher `core.fn_get_llm_cost_report` (Block `converted`, Anzeige-Währung aus `core.config cost.display_currency`) | `finance.fn_fx_rate` | `db_test test_fn_currency_rate`/`test_fn_pkg_purge_data`/`test_role_permissions`, `app_endpoint_test` (5d), `contract_lint` (46), `core_literal_lint` |
| **Prompt-Art der offenen Frage** (§2 `prompt_kinds`) | Manifest-Block `prompt_kinds` → `_seed_prompt_kinds` upsertet die Arten des Pakets → `core.prompt_kinds` (`answer_fn`, `on_reply`) → Tipp `q:<id>:<key>` über `core.fn_answer_chat_prompt` (Dispatch per `EXECUTE`, schließt die Frage nur bei `ok:true`; eine endgültige Ablehnung schließt die answer_fn selbst) → `<pkg>.fn_prompt_answer_<kind>(jsonb)`; angelegt wird die Frage nur über `core.fn_queue_package_prompt`, gesendet über `core:send_chat_prompt`: Standard aus der Morgen-Nachricht (`finance.fn_price_up_morning`), Dringendes aus einem eigenen Cron (`ctx.duePrompt`). **Bei uns anders:** „Konto wird knapp“ läuft stündlich statt täglich (ein beschäftigter Chat verschiebt die Warnung sonst um einen Tag), geht nur an den Owner, belegt den Slot als `deadline` (weder Tagesgrenze noch Pause halten sie auf), merkt sich die Lage in `core.notification_state` statt in einer eigenen Tabelle (es gibt keine Antwort zu speichern) und baut eine nie bestätigte Meldung neu (ihre Zahlen altern) | `core.fn_prompt_answer_hint` (Init-Art) / `finance.fn_prompt_answer_price_up` | `contract_lint` (35, 44, 45), `db_test test_chat_prompts` |
| **Monitor-Beschaffungs-Methode** (Phase B, §3.9) | Manifest-Block `monitor_acquisition_methods` → `core.monitor_acquisition_methods` (Core-Builtins web_search/sql/none fest, Paket-Methoden per Registry-Dispatch, `to_regprocedure`-Guard) + FK von `monitor_triggers.acquisition_method` + `validate_fn` im BEFORE-Trigger; nicht verfuegbar → Trigger geparkt | finance `fx_rate` | `contract_lint` (18), `db_test test_monitor_acquisition_methods`/`test_core_only` |
| **Daten-Lebenszyklus** (Phase B, §6) | Werkszustand-Reset deny-by-default ueber Tabellen-Marker `lifecycle:reference` / Schema-Marker `lifecycle:reset-skip` (kein Paket-Code); E2E-Cleanup = Konventions-Hook `<pkg>.fn_clear_e2e_data(text)` (Muster `<pkg>.onboarding_state`) | finance/career/estate (paperless No-op, leeres Schema) | `contract_lint` (17), `db_test test_fn_reset_user_data`/`test_fn_clear_e2e_data`/`test_core_only` |
| **Command-Handler** (WS-5) | NEUER Paket-Slash-Command = Eintrag im Manifest-`commands`-Block mit `dispatch:{agent,task}` (= **CODE-PFAD-Command**, startet einen Agenten) → `build.ps1 $CommandDispatchList` (Union aller Manifeste, Muster `$OnboardingDispatchList`) generiert build-time einen `/xxx`-Switch-Case im Orchestrator-`Command router` + einen Run/Relay-Dispatch-Arm → `agent.<agent>` INLINE (message.text, synthetischer Task, call_depth=1); Fallback ZULETZT. **DISCRIMINANT:** Code-Pfad-Command → Build-Zeit-`Command router`-Switch; reiner Text-/Button-Callback-Prefix → Laufzeit-`core.callback_handlers` (Zeile oben). Core-Commands (`/help`/`/onboarding`/`/start`) haben KEIN `dispatch` = host-bespoke | estate `/notfall`→`agent.estate_advisor` | `command_lint`, `real_ingress` (ri17/ri18) |
| **Agenten-Routing** | Orchestrator-Call-Nodes + Switch + ai_tool-Bindings **build-time generiert** aus `provides.agents[{name,router_description,order,fallback_for?,audience?}]` (`audience`: Default `adults`, `all` = jeder Absender; geprüft zentral in `agent.sub_dispatch_agent` über `core.fn_sender_sees_household`, Rollenfrage nur dort) (Union aller Manifeste, `orchestrator` ausgeschlossen, `agent.`-Prefix); das Routing-Wissen eines Pakets = seine `router_description`s, der Core-Prompt bleibt paket-neutral (Phase C) | `agent.orchestrator.ps1` (Build-Gen) + `lib/agent_routing.ps1`; Analog finance/career/estate-Manifest | `contract_lint` 19, `core_literal_lint` (Agent-Namen-Klasse), `ingress_cases.test.ts` (Routen-Verhaltensgleichheit), `conversation_test` |
| **Test-Tiers** | welche Suite zu welcher berührten Oberfläche gehört: `tests/CLAUDE.md` | `scripts/llm_suite_advice.ps1` | Pre-Push-Hook |

### „Bei uns anders" / justified-different (nicht re-litigieren)

- **Typisierte Registries statt einer generischen `package_extensions`-Tabelle (Phase B, arch-challenge Q2 REJECT-mit-Notiz):**
  `context_validators`/`callback_handlers`/`advisors`/`monitor_acquisition_methods`/`app_screens` tragen je eigene Constraints
  (fn-Arity, `member_permeable` fail-closed, Cross-CHECKs) — eine kind/key/fn-Sammeltabelle verloere sie ("DB ist
  Gesetz"). fn-Spalten bleiben `text` + `to_regprocedure` (ein `regprocedure`-Wert in einer Zeile erzeugt kein
  `pg_depend` und blockt `pg_upgrade`, Q5).
- **Bank-To-do klassifiziert selbst (finance `fn_standing_orders`, arch-challenge):** Summen lesen sonst
  `recurring_cashflow_classified`; diese View kennt aber nur regulär Laufendes (Start innerhalb eines Rhythmus), die
  Bank-To-do und die Spar-Deckung brauchen auch später Kommendes. Kredit-Ausschluss über den Ketten-Kopf wie in der View.
- **Reset-Marker am Tabellen-Objekt statt Manifest-Keep-Liste (Phase B, Q1 ADOPT):** SQL liest keine Manifeste; ein
  Manifest-Block braeuchte eine geseedete Registry nur fuer eine Liste. Der Marker sitzt neben der DDL und faellt
  mit `DROP SCHEMA` (PG `pg_extension_config_dump`). E2E-Cleanup bleibt dagegen Paket-Code (Sentinel-Logik).

- **`config`-Kategorie `advisor` ist GETEILT** (Core-Advisor-Engine-Tuning), gelesen von `finance.fn_advisor_review`,
  `career.fn_advisor_review` UND (WS-4) `estate.fn_advisor_review` (1. `fn_config_get`-Arg = Provenienz
  `core|finance|career|estate`, **Kategorie geteilt** — wie die `cron_enable`-Keys `drift_check`/`plan_review`). Der Key
  ist je Paket eigen (`plan_stale_days`/`career_plan_stale_days`/`estate_review_days`; `UNIQUE(category,key)` global).
  Plan-Themen und Gesamtcheck schaltet finance mit `topic_max_chars`/`final_check_required` (ohne Präfix wie
  `plan_stale_days`, Lookup Domain → Paket über `core.advisors`); ein zweites Paket bekommt eigene, präfixierte Keys.
  **Kein** per-Domäne-Rename der Kategorie — das wäre *weniger* einheitlich.
- **estate als 2. `advisors`-Konsument mit household-`plan_context` OHNE Publish (WS-4, arch-challenge P5 REJECT-mit-Notiz):**
  estate registriert sich in `core.advisors` wie finance/career, aber (a) sein `plan_context` `estate_overview` ist ein
  **render-at-fetch-Lese-Context** (die estate-Register-Tabellen sind die Wahrheit), der **NIE publiziert** wird — anders
  als finance/career, deren `plan_context` das über `agent.advisor_plans`/`publish_plan` geschriebene Soll-Sidecar ist;
  `estate.fn_advisor_review` liest die Register-/Gap-Wahrheit direkt (Staleness je Erwachsenem + `v_directive_gaps` +
  guarded finance-Gaps via `fn_gap_report`), kein Plan-Sidecar. (b) estate meldet **nicht** unter `drift_check`
  (opt-in, publish-getriggert), sondern unter dem eigenen Schalter `review_register` (ab Werk an, `cron_labels.list`):
  `estate.fn_morning_due` ruft `core.fn_advisor_hint_due(pid, 'estate')`, jeder Punkt kommt einmal, solange er besteht. household →
  `person_id` NULL. **Kein** Publish-Ziel; `advisors.estate.own_review_cron: true` nimmt die Domäne aus Plan-Hinweisen und
  Quartals-Rückblick. „Erst einladen, dann mahnen": `estate.fn_advisor_review`
  liefert Alerts erst, wenn mindestens ein estate-Onboarding-Abschnitt `completed` ist.
- **Vision-Modell-Keys distinkt:** finance `model.vision_extract` ≠ career `model.cv_extract` (`UNIQUE(category,key)`
  verbietet Teilen; je Paket eigenes Privacy-getuntes Vision-Modell). Kein Rename.
- **Cron-Toggle-Modell (Owner-Direktive, gelockt):** ZWEI legitime Muster, unterschieden allein durch den
  `cron_enable`-**Default-Wert** (kein neues Schema). **Opt-in** (`value=false`, z. B. `drift_check`/`plan_review`/
  `learn_context`): startet AUS; SETUP-Aktivierung per Chat-Knopf `cron_on:<key>` (am Publish-/Onboarding-Angebot),
  LAUFZEIT-Abschaltung per `cron_off:<key>` (an Nudge/Karte), RE-AKTIVIEREN per `/reminders` (seit Paket B, s. u.)
  — **kein** `cron_on` am Laufzeit-Nudge. **Always-on** (`value=true`): startet AN; Plumbing (fx/market) nur über die
  Konsole, registrierte Erinnerungen (z. B. `remind_interest`) an der Karte und per `/reminders` (s. u.).
  `cron_toggle_lint` erzwingt die Muster (Opt-in braucht beide Knöpfe + eine `cron_labels`-Zeile; nicht registrierte
  always-on-Crons dürfen keinen Knopf haben). **Togglability-SoT seit WS-0c #2/#3 = MITGLIEDSCHAFT in `core.cron_labels`** (statt
  hartkodierter Whitelist): `core.fn_set_cron_enable` ist UPDATE-only und akzeptiert genau die Keys mit cron_labels-Zeile
  (= die Opt-in-Keys der Manifest-Liste `cron_labels.list`; die Toast-/Meldungstexte stehen seit Textkatalog Phase B im
  Katalog `<pkg>.cron.<key>.*` und kommen in der Sprache des Tippenden, fn bleibt rein `{ok,key,enabled}`); die Konsole (`config_cli`) schreibt direkt. Publish bietet **zwei getrennte**
  Aktivierungs-Knöpfe (`drift_check` + `plan_review`, unabhängig schaltbar) — Owner-Entscheid statt eines Sammel-Knopfs.
  **Person-Reminder (Roter Faden):** Manifest `cron_labels.person: { "<key>": { "default_enabled": bool } }` →
  `core.cron_labels.scope='person'`; jede Person schaltet ihre Zustellung selbst per `rem:on|off:<key>` (Registry-Handler
  `core.fn_handle_reminder_cb`, member_permeable → `agent.reminder_prefs`), die eine Prüf-Adresse ist
  `core.fn_reminder_allowed(key, person_id)` (Notschalter `cron_enable` UND Präferenz/Default). Ihr `cron_enable` ist
  always-on und nur Konsolen-Notschalter; `core.fn_set_cron_enable` lehnt person-Keys ab. Erster Konsument:
  `onboarding_nudge`. **Erinnerungs-Fenster:** nicht zeitkritische Reminder laufen nur in `general.reminders_from..until`
  (Default 10–20 Uhr, Owner-Entscheid): Cron-Defaults liegen im Fenster, der stündliche Wächter hält Datums-/Info-Trigger
  und Problemberichte außerhalb zurück (`core.fn_in_reminder_window`), Wert-Wächter melden sofort, dann ohne Ton.
  **`/reminders` (Roter Faden Paket B, ersetzt „Re-Aktivieren nur Konsole"):** `core.cron_labels` ist jetzt die Registry
  ALLER nutzer-sichtbaren Crons in drei Ebenen — `list` (Haushalt, Default an ODER aus; der Owner schaltet per
  `cron_off:<key>` an der Karte oder per `rem:on|off:<key>:m` im Menü), `person` (s. o.) und `mandatory` (Pflicht,
  z. B. Fristen im Ereignisfall: nur Anzeige, `fn_set_cron_enable` + Handler lehnen ab; CHECK nur household).
  `core.sub_send_reminders_menu` (Knöpfe build-time aus den Manifesten, Stand aus `core.fn_reminders_overview`, Owner
  alles / Mitglied nur `person`) sendet nach jedem Menü-Tipp neu (`route:'reminders'`). `cron_toggle_lint` erzwingt:
  jeder Telegram-sendende Cron ist registriert (Ausnahmen: der Wächter-Herzschlag `monitor_triggers` und `core.cron_morning`, dort hat jede Sache ihren eigenen Schalter), jede
  Haushalts-Erinnerung lässt sich an ihrer Karte abschalten (`cron_off:<key>` oder Fußzeile `core.reminders.card_footer`
  bei Bestätigungs-Karten; für Sachen der Morgen-Nachricht genügt deren Zeile `core.morning.footer`), Pflicht ohne Knopf, Default-Zeitplan im Fenster. `score_jobs` ist seit career:V006 ein
  Person-Reminder (Default aus, jede Person für sich).
- **Host-Rollen-Invariante (Callback-Dispatch & dynamic EXECUTE):** ein via Registry dispatchter `handler_fn` (z. B.
  `career.fn_*`) läuft unter der Orchestrator-Cred `N8N_DB_USER`, die per `apply_schema.sh _emit_pkg_owner_grants`
  EXECUTE auf **jedem** `<pkg>.*`-Schema hat — darum funktioniert der Core→Paket-Dispatch trotz D10 (die engen
  `<pkg>_rw/_ro` sind nur für Agenten, Werkzeuge und Zeitpläne). Schema-qualifizierte Aufrufe (kein search_path-Verlass).
- **career-Asymmetrien (gewollt):** 1 Instruktions-Datei (`career_advisor_instructions.md`) · Domänen-Crons nur für Stellen-Scan und Marktsignale (`provides.crons` in `packages/career/manifest.json`), die Advisor-Crons erbt es über die `core.advisors`-Registrierung ·
  Validator/Renderer-Asymmetrie (`career_planning` ist raw-authored → validiert; der finance-Plan ist derivativ).
- **career `read_surface`/`catalog` (Phase 0 WS-0d — Paritaet + WS-1-Scaffold):** die Aufsicht liest
  `core_ro` **wie bei finance** — `core.fn_provision_package_roles` grantet `core_ro` SELECT auf `career` (§4.1),
  **nicht** die enge `career_ro`-Isolationsrolle; `read_surface.preferred_views` = `[]` (die Job-Treffer sind person-privat, §4.1 — der Advisor liest die eigenen
  über `read_job_matches` → `career.fn_read_job_matches`). Der `catalog`-Block (`ord` 200)
  rendert die Tail-Sektion „Karriere-Beratung & Planung" **und** seit WS-2 die Kategorie „Jobsuche & Matching" (sie trägt
  jetzt `tool_record_job_match`). **WS-2-Konsumenten der §8-Nähte:** career-Prefix `job:` ist der erste echte
  `callback_handlers`-Eintrag (`career.fn_handle_job_feedback`); `career_preferences` ist der 2. Fakten-Kontext +
  `tool_set_career_preferences` die 2. Bindung des geteilten `core:set_own_context_facts` (KI-Name `tool_set_career_preferences`); `cron.score_jobs` der erste career-Opt-in-Cron
  (`cron_labels.score_jobs`); `tool_record_job_match` der neue Write-Verb `record_` (idempotenter UPSERT, arch-challenge).
- **career WS-3 Skill-Gap-Soll im Sidecar (Pattern-Paritaet, NICHT „bei uns anders"):** die Ziel-Skills
  (`target_roles[].required_skills[]{name,min_level?,is_blocker?}`) leben als Block des `targets`-Abschnitts im
  `career_planning`-Sidecar — exakt wie der finance-Soll `target_allocation.blocks[]` im `financial_planning`-Sidecar
  (kein Soll-Tabellen-Konstrukt; HITL ueber den bestehenden `publish_plan`-Pfad). Die 4-stufige Kompetenz-Skala
  (`beginner|intermediate|advanced|expert`) hat EINE Definition: `career.fn_skill_level_rank(text)` (IMMUTABLE,
  RAISE-frei, unbekannt->0), an die Validatoren (Ist+Soll) und die Gap-fn `career.fn_skill_gap` delegieren — kein
  Cross-Schema-ENUM (D4 Typ-USAGE-Falle) und keine Lookup-Tabelle (geschlossene, bereits validierte 4-Werte-Menge).
  min_level-Gueltigkeit + Skill-Unikat je Rolle prueft der `career_planning`-Validator (Backstop auf jsonb-Sub-Feld =
  Validator-Ebene, wie auf der Ist-Seite). Eine dedizierte `role_skill_requirements`-Tabelle ist DEFER (Trigger:
  Multi-Person-Scoping ODER plan-unabhaengige Cross-Role-Abfragen ODER Skill-Volumen sprengt die Hand-Kuratierung).
- **career P0c — `advisor_plans` person-skopiert (NULL=household + NULLS NOT DISTINCT; Pattern-Paritaet + arch-challenge ADOPT):**
  die GETEILTE Plan-Tabelle `agent.advisor_plans` traegt seit P0c `person_id text` — **NULL = Haushalt** (exakt die
  finance-Bestands-Konvention `owner_person_id NULL=Haushalt`, 5 Entitaeten). finance/`financial_planning` bleibt
  household (person_id NULL, kein Backfill, verhaltensneutral); career/`career_planning` ist per_user (reale
  `person_id` aus `fn_resolve_sender`, NIE LLM; Prosa-Doc suffigiert). Die DB-Gesetze "ein active/draft +
  Versions-Audit pro (domain, person_id)" halten ueber **`NULLS NOT DISTINCT`** (PG15+/PG17) AUCH fuer die
  household-NULL-Zeilen (sonst behandelt der Default zwei NULLs als verschieden -> stiller Verlust). Das ist die
  erste Repo-Nutzung von NULLS NOT DISTINCT — SQL:2023-Standard, kein Eigenbau; GUI-Index-Footgun (manche zeigen das
  Flag nicht) -> Verifikation via `\d+` + db_test `test_advisor_plans_person_keying` (2. household-NULL-active wird
  vom CONSTRAINT abgelehnt). arch-challenge A>B>>C: B (Owner-Anker statt NULL) = semantischer Smell + Fremd-Tenant-
  Backfill, C (Sentinel-Slug) = FK-Bruch. Owner-Quelle = `agent.fn_owner_person_id()` (LIMIT 1, RAISE-frei) als EINE
  deterministische Quelle (read_plan-Fallback/Review/refresh_market_signals/Migration). `fn_advisor_read_plan` ist
  jetzt `(text, text)` (chat_id-Person-Scope; `core:V014` droppt 1-Arg, Muster fn_fetch_context/V013). Multi-Person-
  Faecherung (Cron-Schleife, per-Person-Notify, `job_matches.person_id`) = P2.
- **#10 finance_ro/core_ro-Grant-Split = Design, kein Bug:** Agent-Layer-Reads laufen unter `core_ro` (Erlaubnisliste in
  `agent`/`core`, §4), Paket-Tabellen unter `<pkg>_ro` — bewusst getrennt (D10/D12).
- **career P2a — Multi-Person-Fundament (4 Entscheidungen, arch-challenge 5× ADOPT):**
  - **`career.job_matches.person_id` ist `text NOT NULL` + FK `ON DELETE RESTRICT`** (Backfill Owner via
    `career:V003`) — **wholly-per-person** Tabelle (kein Haushalts-Job-Match), darum NOT NULL, **anders** als die
    mixed-scope finance-`owner_person_id` (nullable, NULL=Haushalt). Person-Auflösung in `fn_record_job_match`/
    `fn_handle_job_feedback` IMMER aus dem Sender (`fn_resolve_sender(chat_id)`, NIE LLM); Owner-Fallback, wenn kein
    person_id/chat_id geliefert wird (P2a verhaltensneutral). `fn_handle_job_feedback` filtert `WHERE person_id=sender`
    (Eigentümer-Check; fremd ≡ nicht-existent → kein Enumeration-Leak).
  - **`career.market_signals` bleibt household-global (KEIN person_id)** — öffentlicher datierter Posting-Cache
    (Analog `finance.market_prices`); Person-Scoping lebt im per_user `career_planning` (`fn_market_trend` zieht die
    scope_keys aus dem Personen-Plan), eine person_id-Spalte wäre unechte Isolation (Dup-Zeile je Person).
  - **Notify person-Dimension als Suffix auf `core.notification_state.source`** (`advisor:<domain>:<person_id>`,
    NULL → `advisor:<domain>` byte-gleich), **nicht** als eigene `person_id`-Spalte — einziger Konsument ist
    exakt-match Key-Dedup über PK `(source,key)` (Alertmanager-nflog); `fn_should_notify`/`fn_notify_reconcile`
    bleiben source-agnostisch. Spalte (FK + sargable Filter) erst bei realem person-selektivem Bedarf → vertagt.
  - **`agent.fn_person_chat_id(person_id)`** = Umkehrung von `fn_resolve_sender` auf derselben SSOT (family-Facts
    `telegram_user_id` = private chat_id; private-only-Bot), **nicht** `pairing_state.chat_id` (nicht person-eindeutig).
  - **`career.onboarding_state.person_id` ist bewusst NICHT in P2a** (Sektions-Katalog + Haushalts-Status, koordiniert
    mit dem P2b-Onboarding-Gate + Seeder + Core-Onboarding-fns). Multi-Person-Cron-Schleifen/per-Person-Sends = P2b.
- **career P2b-1 — Onboarding pro Person + person-skopiertes Pflicht-Gate (arch-challenge F1 REJECT-extern / F2 ADOPT):**
  - **`career.onboarding_state` ist PRO PERSON** (`person_id text NOT NULL` + FK `agent.persons` ON DELETE RESTRICT +
    composite-PK `(section_key, person_id)`, `career:V004`) — **EINE Tabelle, composite-PK** (F2 ADOPT Citus/Azure-
    Multi-Tenant + byte-Parität `job_matches`/V003), **KEIN** Catalog/State-Split (das wäre die `core.onboarding_sections`-
    Registry, die P1-D1 schon REJECTed hat — Over-Normalisierung von ~6-12 Zeilen). `finance.onboarding_state` +
    `agent.guide_onboarding_state` bleiben household (PK `section_key`, unverändert). Seeder seedet nur Owner-Zeilen;
    weitere Personen lazy via `core.fn_ensure_onboarding_person` beim ersten Schreibzugriff.
  - **Scope-Mechanik = DERIVE aus `core.context_scopes`** (F1 REJECT des externen explicit-manifest-flag-Standards
    Backstage/Eclipse → ADOPT der internen `fn_fetch_context`-Mechanik, 3. Konsument/Rule of Three): die geteilten
    Core-fns leiten per_user-ness ab via `EXISTS(SELECT 1 FROM core.context_scopes WHERE package=<pkg> AND
    scope='per_user')` (career→true; finance/guide→false → byte-gleich household). **Kein** neuer Manifest-Flag
    (`provides.onboarding` bleibt `{agent}`), **kein** `package_registry`-Feld, **kein** neuer Lint (honoriert P1-D1
    durch Wiederverwendung der bestehenden P0a-Registry). person_id IMMER aus `fn_resolve_sender(chat_id)` (NIE LLM);
    `fn_onboarding_status`/`_overview` rechnen das Paket-Bein KATALOG-basiert (fehlende Zeile = `unknown` → kein
    vacuous-true, bleiben STABLE/kein Write); Materialisierung nur im Schreibpfad (`fn_set_onboarding_section` →
    `fn_ensure_onboarding_person`, INVOKER wie set). Arity-Wechsel `(text)→(text,text)` / `()→(text)` via `core:V016`-
    DROP + Grant-Re-Pinning an ALLEN Sites (`util_create_core_ro` core_ro + `fn_provision_package_roles` `<pkg>_rw/_ro`).
  - **Gate flag-gated, Default AN** (Owner-Entscheid): career-eigener Config-Key `feature/career_onboarding_gate`
    (Default `true` = verpflichtend out-of-the-box, per Konsole abschaltbar) — **nicht** finance's `feature/onboarding_gate`
    (UNIQUE(category,key) verbietet Key-Teilen; jedes Paket deklariert seinen Gate-Key im eigenen Manifest — finance seit Phase C). Career-lokales Gate beim
    Prompt-Bau, liest `fn_onboarding_status('career', chat_id)` unter Haupt-Cred (offen → Prompt-Abschnitt statt Redirect, s. §3.2); fail-open bei
    DB-Lesefehler (Parität Core-Gate). **Vertagt, Trigger (Rule of Three):** ein künftiges MIXED-Paket (per_user-Kontexte
    UND household-Onboarding-Wunsch) → dann expliziter `provides.onboarding.scope`-Flag (die EXISTS-any-Ableitung
    mis-derivt sonst). Cron-Fächerung/per-Person-Sends/Isolation-E2E = P2b-2.
