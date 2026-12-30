# AGENTS.md

Fast onboarding surface for contributors — human or coding agent. The conventions live in the
`CLAUDE.md` family (root + `packages/`, `packages/<pkg>/`, `scripts/`, `scripts/build/`, `tests/`, `provisioning/**`), path-scoped rules in `.claude/rules/` (SQL, PowerShell, code comments, agents, UI surfaces) and per-area reference material in `docs/reference/`; when this file and a `CLAUDE.md` disagree, `CLAUDE.md` wins.

## What this project is

A personal multi-agent system on self-hosted **n8n 2.50.19** + **PostgreSQL 17**. The service `kern`
(`provisioning/kern`) fetches the messages of one Telegram bot and runs the orchestrator, the specialist agents, their tools
and the schedules; n8n serves the overview app and three helper workflows. Agent instructions and cross-agent memory
live in PostgreSQL (`agent.core_contexts`); the workflows are build-generated into
`packages/core/workflows/*.json` and deployed from the tracked tree (no live sync). Full picture: root
[CLAUDE.md](CLAUDE.md).

## Quick start

The dev tooling is **Windows-only** (PowerShell 7.6 or newer + Docker Desktop); the deploy target is a Linux server (Debian or Ubuntu). Every
script and git hook runs in `pwsh`; the older PowerShell that ships with Windows is not used (install command:
[CONTRIBUTING.md](CONTRIBUTING.md) *Setup*). From a fresh clone:

1. `setup.cmd` — fetches PowerShell 7 if missing, then installs and wires the whole toolchain (details and the two manual steps:
   [CONTRIBUTING.md](CONTRIBUTING.md) *Setup*).
2. `prek run --all-files --hook-stage pre-commit` — the deterministic, free lint gates (CI runs the same,
   minus the local-only hooks listed in [CONTRIBUTING.md](CONTRIBUTING.md) *The enforcement gates*).
3. `scripts/db_test.ps1 -Filter '*<subject>*'` — the deterministic DB tests for your own files against a throwaway Docker
   database (the full suite runs in CI; a full local run stops at once, see `scripts/lib/local_runs.ps1`).

No API credits are needed for any of this. The paid LLM suites need your own Anthropic key in `.env` (`TEST_ANTHROPIC_API_KEY` for the agent suites, `ANTHROPIC_API_KEY` for `judge_eval`).

## Hard rules (the rest is in CLAUDE.md)

- **Data integrity is law:** DB constraints/triggers → `fn_*` enforcement → tool/prompt are convenience.
  **The LLM does not do arithmetic** — derived values are computed in the DB, never by a field the model fills.
- **HITL before persistent writes** as `approval_matrix` decides (exceptions: [.claude/rules/agents.md](.claude/rules/agents.md) → *Schreibzugriffe*, `packages/CLAUDE.md`), via the
  shared confirmation card (`provisioning/kern/src/write_tool.ts`); all writes of a tool run in one PL/pgSQL function. Finance is CQRS:
  reads via `postgres_select`, writes only via `tool_*`.
- **Secrets never enter the repo**; no PII in the tracked tree (owner chat id is redacted to `__OWNER_CHAT_ID__`).
- **Workflows are generated** — write `packages/<pkg>/workflows/` only via `scripts/build/build.ps1`;
  every workflow carries sticky notes (German) as its documentation.
- **Run repo scripts through the PowerShell tool**, never ad-hoc `psql`/`curl`/`Invoke-RestMethod`;
  `.ps1` files are UTF-8, new ones without BOM (`.claude/hooks/*.ps1`: ASCII only).
- **LLM-cost test suites** (the list is the header of `.claude/hooks/enforce_owner_window.ps1`) and the
  dev-instance reset run only inside an owner-opened window (`scripts/grant_owner_window.ps1`, terminal);
  a PreToolUse hook denies them otherwise. The hook only gates Claude Code sessions; the "owner" is
  whoever sits at the terminal of their own clone, and the suites bill that person's Anthropic key.
- **The Mini App** (`packages/*/build/app`, `core.main_app_serve`, `provisioning/kern/src/app.ts`, `fn_app_*`, `<pkg>.app.*` texts, `app_screens`)
  changes only with the owner's consent, as its own plan: a PreToolUse hook denies edits and commits outside a
  window opened with `scripts/grant_app_window.ps1` in the terminal. It only gates Claude Code sessions.
- **Conventional Commits** (`type(scope): subject`), enforced by the commit-msg hook; multi-line messages
  via `git commit -F <file>`.

## How work gets done

- Ceremony scales to the task: a one-sentence diff needs no plan. Blast-radius work (`fn_*`, schema,
  workflows, build engine, provisioning, auth, new agent/tool) follows the five steps
  in the root [CLAUDE.md](CLAUDE.md): clarify → build (test first) → check by a fresh reviewer → merge → release.
  Each step is one skill in `.claude/skills/`.
- Every plan weighs the options first: own model, rules that apply, how others solve it (agent `web-research`), one option turned down; when the look outside may be left out: skill `/clarify`, step 3.
- Gates: the deterministic lints run via prek on commit; `db_test` and the other Docker checks run in CI — matrix in
  [CONTRIBUTING.md](CONTRIBUTING.md) *The enforcement gates*.

## Language policy

English for model instructions, manifests, code identifiers and OSS-facing docs (`README.md`, this
file, `CONTRIBUTING.md`, `SECURITY.md`); German for the user documentation site (`docs/site/`) and
developer-only docs (the `CLAUDE.md` family, sticky notes,
comments, skills); user-facing replies in the user's language. See root
[CLAUDE.md](CLAUDE.md) → *Sprache*.

Pull requests are welcome, reviewed as time allows: [CONTRIBUTING.md](CONTRIBUTING.md). Reporting a vulnerability: [SECURITY.md](SECURITY.md).
