# Security Policy

This is a personal, self-hosted system that handles financial data and credentials. Please treat
any weakness that could expose secrets, PII, or allow unauthorized writes as a security issue.

## Reporting a vulnerability

**Do not open a public issue for a security problem.** Report it privately through GitHub's
**private vulnerability reporting** — the "Report a vulnerability" button under the repository's
*Security* tab (Security advisories). It opens a private thread visible only to the maintainer; no
email address is needed. Include a description, the affected path/component, and a deterministic
reproduction if you have one.

Please allow a reasonable window for a fix before any public disclosure. There is no bounty — this is
a personal project — but credit is given on request.

## Scope

The supported version is the current `main` branch. PostgreSQL is pinned to
**17**; issues that only reproduce on other versions are still welcome but may not be actionable. n8n is no longer
part of the system; on updated installations its stopped containers, its tables, including the encrypted credential store, its volumes and the
old settings file `n8n.env` may remain.

Highest-value areas: anything touching credentials, the ways in (Telegram messages, edge proxy and its public paths),
the HITL approval gate, the PostgreSQL roles and `fn_*` write path, the service `kern` (model calls, overview app), and the
provisioning / multi-user bootstrap.

**Service `kern`** (`provisioning/kern`, container `kern`): it sends every Claude request itself, only to
`api.anthropic.com`, and sets the prompt-caching breakpoints. It writes token counts, model, agent name and time to
`core.llm_usage` (13 months) and logs only token counts plus fixed error codes — never headers, keys, prompt or
response content. A log line containing prompt text or a key is a security bug. It listens on two ports inside the
stack: 8095 (loopback only) and 5678, which serves the overview app and nothing else; the edge proxy forwards only
the listed public paths to 5678.
For the cache keep-alive it holds, **in memory only**, the shared prefix of recent agent requests (tool
definitions + system prompt, never the conversation), for up to
`LLM_GATEWAY_KEEPALIVE_HOURS` (default 24, `0` = off) after the last real use, and re-sends that prefix to
`api.anthropic.com` with `max_tokens: 0` every 55 minutes.

## What keeps secrets out

These are the mechanisms already in place — understanding them helps when reporting:

- **No secrets in the repo.** Tokens and API keys live on the instance in `/etc/lifeagents/<pkg>.env`; local
  author/test secrets (`TEST_*`) live in `.env` (gitignored). Install and update need no GitHub token (anonymous
  download from the public repo, SHA256-verified). The backup encryption key lives in `core.backup_key`
  (database), set out-of-band — never through the chat or the repo. Installer secrets on the instance
  live in `/etc/lifeagents/<pkg>.env` (`core.env` = host; one file per package, removed on `--purge`).
- **PII redaction.** Where a text or test needs the owner's Telegram chat id, it carries the placeholder
  `__OWNER_CHAT_ID__`; personal-data contexts are created only by onboarding on the
  instance and are never seeded from the repo. The tracked tree contains no PII.
- **`detect-private-key`** runs as a commit-stage hook (see
  [.pre-commit-config.yaml](.pre-commit-config.yaml)) and blocks committed private keys.
- **`gitleaks`** is the broader secret scanner (hundreds of token/credential patterns) — a second
  net beside `detect-private-key`. It runs locally on every commit (staged diff) and in CI over the
  **full git history** (the [`gitleaks` CI job](.github/workflows/ci.yml)). Verified non-secrets
  (the redaction placeholder, synthetic test-crypto keys) are allowlisted with reasons in
  [config/.gitleaks.toml](config/.gitleaks.toml).
- **`zizmor` + `actionlint`** audit our own GitHub Actions for supply-chain and misconfiguration
  issues; third-party actions are SHA-pinned, and [Dependabot](.github/dependabot.yml) keeps those
  pins current (with a cooldown so a freshly published/compromised version is not proposed on day
  zero).

If you find a path where any of the above can be bypassed, that is exactly the kind of report we
want.
