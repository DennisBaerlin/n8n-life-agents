# Contributing

Thanks for looking at this repo. It is a personal, self-hosted multi-agent system (n8n + PostgreSQL).
There is no live prod to build against — the author loop and every test tier run against throwaway
Docker containers (the DB and n8n substrates), and prod is a deploy-only target. This guide covers the
toolchain and the enforcement gates; conventions live in [AGENTS.md](AGENTS.md) and the deep
architecture in the [CLAUDE.md](CLAUDE.md) family.

**Before you start:**

- **Pull requests are welcome.** They are reviewed as time allows, and no support is promised. The issue
  tracker is switched off, so describe your reasoning in the PR. Security problems go privately via
  [SECURITY.md](SECURITY.md). Work on your own fork.
- The local dev tooling is **Windows-only** (PowerShell 7 + Docker Desktop); the deploy target is a Linux server (Debian 12/13 or Ubuntu 22.04/24.04).
  Without Windows you can still open a PR: once a maintainer approves the run, CI runs the lints on Windows and
  the free suites on Linux for you. You just cannot run the commit hooks yourself.
- Everything in this repo is public, including commit messages and PR texts. Use invented values only: no
  real names, amounts, account numbers or addresses, neither your own nor anyone else's.
- You need **no API credits** for the free gates (lints, `db_test`, the mock-based substrate suites). The
  paid LLM suites run against your own Anthropic key (`TEST_ANTHROPIC_API_KEY` for the agent suites,
  `ANTHROPIC_API_KEY` for `judge_eval` and `monitor_probe`); you do not have to run them for a PR.
- The PR template's **Real behavior proof** comes from your own throwaway Docker stack
  (`scripts/dev/bootstrap_test_stack.ps1`), not from a production instance.
- By contributing you agree that your contribution is licensed under the repository's
  [MIT License](LICENSE).

## Setup

**Prerequisite: PowerShell 7.6 or newer.** Every script, git hook and preview runs in `pwsh`; the
older PowerShell that ships with Windows is not used anywhere. On a fresh machine `setup.cmd` (below) installs it
(it asks for admin rights once), or install it by hand and then restart your terminal and editor so `pwsh` is on PATH:

```powershell
winget install --id Microsoft.PowerShell -e --version 7.6.10.0 --installer-type wix --source winget
```

**Fresh Windows machine? One command detects and installs the whole dev toolchain.** `setup.cmd` in the repo
root needs no PowerShell: it fetches PowerShell 7 if missing, then runs `scripts/setup_dev_env.ps1` in it.

```powershell
.\setup.cmd                         # detect + install everything missing (idempotent)
.\setup.cmd -Verify                 # only check, change nothing (exit code = number missing)
```

Once `pwsh` is there, `scripts/setup_dev_env.ps1` (same switches) does the same directly.
It installs the winget packages (PostgreSQL 17;
`prek`), `PSScriptAnalyzer`, and the three pinned
binaries (`gitleaks`, `squawk`, `dotenv-linter`) into `$HOME\.local\bin` — **and adds that directory
to your user PATH** — wires the git hooks, and creates `.env` from `.env.example` with an
`OWNER_CHAT_ID=0` placeholder (enough for lint/build; replace it with your numeric Telegram chat_id
for a real run). Add `-Site` to also fetch the pinned Hugo, `-Full` for a closing `prek run` smoke.

**Two things it deliberately does NOT do** — each needs a reboot or a personal choice, so install them
yourself: **Docker Desktop** (the DB / n8n test substrate; see below) and the **Windows developer
mode** (Settings → System → For developers → "Developer Mode", then sign out/in). Both are reported by
`-Verify`; a missing Docker keeps the "dev env incomplete" reminder up until you install it and re-run.
When the script finishes, **restart every open terminal *and* VS Code** (a new tab is not enough) so
the PATH/env changes take effect.

The rest of this section is the **manual per-tool reference** — what the one command automates, for
when you install a piece by hand or need to know why a pin exists — plus the **Windows quirks** it
works around (bottom).

### The hook runner: `prek`

`prek` is the only thing you strictly need for the standard linters — **no Python or Node** on your
machine (the `shellcheck`, `markdownlint` and `sqlfluff` hooks each fetch their own toolchain in
isolation). The exceptions are the PowerShell linter (a module) and the three prebuilt binaries below.

```powershell
winget install --id j178.Prek        # the hook runner (a single Rust binary)
scripts/install_git_hooks.ps1        # wire up the git hooks
```

### Required for editing `*.ps1`: `PSScriptAnalyzer`

The `ps-lint` hook (manual stage: CI and `scripts/pre_push_check.ps1 -Branch`, not every commit) runs [PSScriptAnalyzer](https://github.com/PowerShell/PSScriptAnalyzer)
over `scripts/**/*.ps1` and `packages/*/build/**/*.ps1` (rules curated in [config/PSScriptAnalyzerSettings.psd1](config/PSScriptAnalyzerSettings.psd1)).
It is a PowerShell **module**, not a binary `prek` can fetch, so it runs as a `language: system` hook —
which means it needs the module in **both** places (locally *and* in CI, where it is preinstalled on `windows-latest`).
Install it once locally, from PowerShell 7 (`pwsh`, the host of the git hooks):

```powershell
Install-Module PSScriptAnalyzer -Scope CurrentUser
```

If your `Documents` folder is redirected by OneDrive (Known-Folder-Move), `Install-Module` may fail
with a "part of the path … could not be found" error. In that case save the module to the fallback
location that [scripts/ps_lint.ps1](scripts/ps_lint.ps1) also checks:

```powershell
New-Item -ItemType Directory -Force "$HOME\.local\psmodules" | Out-Null
Save-Module PSScriptAnalyzer -Path "$HOME\.local\psmodules"
```

### Required: `gitleaks` (secret scan, runs on every commit)

The `gitleaks` commit-stage hook scans your **staged diff** for secrets on *every* commit (a second
net beside `detect-private-key`), so every contributor needs the binary. `prek` can't fetch it — the
upstream hook is `language: golang`, which prek would build from source (needs a Go toolchain), the
same class of gap as the Rust `dotenv-linter` below. So it runs as a `language: system` hook on a
prebuilt binary on your `PATH`. Install the pinned release once:

```powershell
scoop install gitleaks   # if you use scoop
# otherwise: download gitleaks_8.30.1_windows_x64.zip from the GitHub releases and put gitleaks.exe
# on PATH (e.g. "$HOME\.local\bin" — setup_dev_env.ps1 creates that dir and puts it on your user PATH)
```

CI does **not** use your binary — the dedicated `gitleaks` CI job downloads its own pinned copy and
scans the full git **history** (not just the tree). Allowlist for verified non-secrets:
[config/.gitleaks.toml](config/.gitleaks.toml).

`prek` reads [.pre-commit-config.yaml](.pre-commit-config.yaml) — the **single source of
enforcement**. To run the whole suite by hand:

```powershell
prek run --all-files                 # all stages
prek run --all-files --hook-stage pre-commit --show-diff-on-failure   # the fast, deterministic gates (exactly what CI runs)
```

For database / n8n work you also need `.env` filled in (there is no live prod anymore, so **no**
`N8N_*`/`PG_*` keys — just `OWNER_CHAT_ID`, `ANTHROPIC_API_KEY` (judge_eval) and the `TEST_*` substrate keys; gitignored)
and the PostgreSQL client `psql` on PATH. Layout: [.env.example](.env.example). See
[scripts/CLAUDE.md](scripts/CLAUDE.md).

### Optional: `dotenv-linter` (only if you edit `.env.example`)

A `local` commit-stage hook style-checks [.env.example](.env.example) with
[dotenv-linter](https://github.com/dotenv-linter/dotenv-linter). It fires **only when that file is
staged**, so you need the tool only if you touch it. `prek` can't fetch it — its Rust `cli:`
dependencies compile from source (`cargo install`), which needs the MSVC linker on Windows, and prek
has no prebuilt/binstall path ([j178/prek#681](https://github.com/j178/prek/issues/681)). So install
the small prebuilt binary once and put it on your `PATH`:

```powershell
scoop install dotenv-linter   # if you use scoop
# otherwise: download dotenv-linter-win-x64.zip from the GitHub releases and put dotenv-linter.exe on PATH
```

This hook is **local-only** — CI skips it (`SKIP=dotenv-linter`). The substantive `.env` invariants
(single template, `TEST_` key naming, all Docker-test-substrate keys present) are enforced by `doc_lint`, which
*does* run in CI.

### Required for migrations: `squawk` (only if you add a versioned migration)

Unlike `dotenv-linter` above, this is a **hard gate that also runs in CI** — "only if" refers to *when
the install is needed*, not to the gate being skippable. A `local` commit-stage hook lints
`packages/*/db/migrations/V*.sql` (Flyway versioned migrations) with
[squawk](https://squawkhq.com), catching unsafe migration patterns that *apply* cleanly but would
block or fail on a real DB — an unsafe `NOT NULL` add, `CREATE INDEX CONCURRENTLY` inside our
transaction-wrapped migrations, a stray `BEGIN/COMMIT`. It fires **only when a `V*.sql` is staged**, so
you need the tool only if you add one. `prek` can't fetch it (the Rust binary builds from source —
[j178/prek#681](https://github.com/j178/prek/issues/681)), so install the small prebuilt binary once:

```powershell
# Download squawk-windows-x64.exe from the v2.70.0 release and put it on PATH as squawk.exe
# (e.g. "$HOME\.local\bin" — the dir setup_dev_env.ps1 adds to your user PATH)
Invoke-WebRequest https://github.com/sbdchd/squawk/releases/download/v2.70.0/squawk-windows-x64.exe -OutFile "$HOME\.local\bin\squawk.exe"
```

CI installs the same pinned binary ([ci.yml](.github/workflows/ci.yml)), so it gates there too. Rules +
rationale (every excluded rule carries a reason; `assume_in_transaction` because our driver
wraps each migration in one transaction) live in [config/.squawk.toml](config/.squawk.toml).

**Hugo (showcase site, only if you edit `docs/site/`):** the site under `docs/site/` is built by
`scripts/build_site.ps1` around a pinned **Hugo v0.168.0** single binary (no Node/npm). Viewers never
need it — the generated `docs/site/public/` is tracked, opens via double-click (`file://`) and is
published unchanged to GitHub Pages by [pages.yml](.github/workflows/pages.yml) on every push to `main`
that touches it. Content editors install the pinned binary once:

```powershell
# Download hugo_0.168.0_windows-amd64.zip from github.com/gohugoio/hugo/releases/tag/v0.168.0,
# put hugo.exe into <repo>\.local\bin\ (gitignored) — or anywhere on PATH / point $env:HUGO_EXE at it.
# build_site.ps1 hard-asserts the version (a different Hugo changes the output byte-wise).
```

The Mini App sample screenshots (`docs/site/static/img/app-uebersicht-*.png`) are rendered, not hand-made:
`scripts/dev/render_app_screenshots.ps1` loads the real app page with invented sample values in headless Chrome
or Edge (light + dark). Re-run it whenever the net-worth screen changes visibly, then `build_site.ps1`.

### Required for the DB / n8n tiers: Docker Desktop

Every test substrate (`bootstrap_test_db.ps1` for the DB tier, `bootstrap_test_stack.ps1` for the n8n
tiers) runs as throwaway Docker containers — there is no live prod to test against. So `db_test`,
`n8n_test`, `e2e_test` and friends all need a running **Docker Desktop**. `setup_dev_env.ps1` only
*detects* it (a missing Docker blocks the success marker and keeps the session reminder up); it never
installs it, because Docker Desktop needs a reboot. Install it from
<https://www.docker.com/products/docker-desktop/>, restart Windows, then re-run `setup_dev_env.ps1`.

### Windows quirks (what `setup_dev_env.ps1` works around)

- **AppData junction-traversal block → `prek`/`uv`-managed Python fails.** On some Windows setups
  traversing a freshly-created directory under `%LOCALAPPDATA%` throws `ERROR_PATH_NOT_FOUND`
  (`0x80070003`) *even though the target exists by direct path* — which breaks how `prek` provisions
  its `uv`-managed Python. The fix is to move those trees out of AppData: `setup_dev_env.ps1` probes for
  the block and, only if it reproduces, sets the user env vars `PREK_HOME=$HOME\.prek` and
  `UV_PYTHON_INSTALL_DIR=$HOME\.uv\python`. `%LOCALAPPDATA%\Temp` is exempt from the block, so the probe
  deliberately does not run there. **Do not** work around this with a system Python — prek-managed
  Python is the supported path.
- **PEP-514 registry leftovers.** If a previous system/`uv` Python left stale entries under
  `HKCU\Software\Python` (e.g. `HKCU\Software\Python\Astral`), delete them so prek's Python discovery
  starts clean.
- **OneDrive-redirected `Documents` → `Install-Module` fails.** Known-Folder-Move breaks the default
  module path; `setup_dev_env.ps1` (and [scripts/ps_lint.ps1](scripts/ps_lint.ps1)) fall back to
  `Save-Module … -Path "$HOME\.local\psmodules"`.
- **winget PATH refresh.** A fresh `winget install` (PowerShell 7, PostgreSQL, prek) updates the *persisted* PATH but
  not your current shell. `setup_dev_env.ps1` mirrors every PATH/env change into the running process so
  its own later steps see it — but **you** still need to restart terminals *and* VS Code afterwards.
- **Success-marker limitation.** The marker `.local/devenv_state.json` fingerprints the *requirement
  list* (tool names + pins), not the live install state (no TTL — KISS). So a pin bump or an added tool
  correctly re-triggers the reminder, but a tool you *manually uninstall* later is not re-detected;
  re-run `setup_dev_env.ps1 -Verify` if in doubt.

## The enforcement gates

There are two enforcement points: **local (`prek`)** and **CI** ([.github/workflows/ci.yml](.github/workflows/ci.yml)).
CI runs the *same* commit-stage hooks via the same runner OS (Windows), so there is no local↔CI drift
(the exceptions are `dotenv-linter` and `gitleaks`, skipped in CI via `SKIP` — see Setup above).

Which hooks exist, what each one checks and when it runs is defined in
[.pre-commit-config.yaml](.pre-commit-config.yaml) (the `name` and comment of each hook); this section only
describes the stages and their hardness.

- **commit-stage** (every commit and CI) and **commit-msg** (Conventional Commits `type(scope): subject`,
  optional `!` before the colon for a breaking change, plus the privacy check on message and identity):
  **hard**. Deterministic and free: file hygiene, per-language linters, secret scan and the project's own
  lints. The migration linter `squawk` runs on versioned migrations locally and in CI; `dotenv-linter` is
  hard locally and skipped in CI.
- **pre-push**: **hard**, and only what must hold before anything becomes public: the privacy checks on
  everything going out, the review stamp and the release-pin check (the last two on the owner's machine only;
  contributors and CI need neither). A few advisory checks only warn and never block (**soft**). Nothing heavy
  runs here: every full check runs in CI, and `main` only receives a state that is green there
  (`scripts/main_push_guard.ps1`).
- **manual**: the heavy checks: lints that read the whole tree and took over ~30 s on a commit, and checks that
  need Docker or Hugo (`db_test`, `schema_upgrade_test`, `apt_repo_test`, `site-verify`), and every test script
  (`scripts/dev/*_test.ps1`, except the static `docker-volume-static` check). They run in CI (the lints and tests in
  the prek parts, the others in the job `scripts/ci_prek_shard.ps1 -Elsewhere` names). Locally, run them once per
  branch on its changed files before calling it done: `scripts/pre_push_check.ps1 -Branch`. Full Docker runs (`db_test` without
  `-Filter`, the test stack, `schema_upgrade_test`, `apt_repo_test`) do not run on a developer machine: they stop with a pointer
  to GitHub (`scripts/lib/local_runs.ps1`, an exception needs the owner's word) and `pre_push_check.ps1` skips their hooks; locally
  run `db_test.ps1 -Filter` for your own files.
- **post-merge / post-commit**: regenerate generated files after a merge; never commit anything.

**Which hooks run on a commit.** A lint that reads only part of the tree carries a `files:` filter: a commit that stages none of its inputs skips it. A `files:` filter sees no pure deletions. A merge with conflicts runs the commit stage, a clean merge only `ratchet_guard` (stage `pre-merge-commit`), a fast-forward, cherry-pick or rebase none of them: before a push `ratchet_guard -Outgoing` checks every outgoing commit on its own (owner machine only). `ratchet_guard` also refuses any change to a rule file (every `CLAUDE.md`, `.claude/rules`, skills, agents, hooks, the charter locks and the reference files that carry rules; list in `scripts/lib/ratchet.ps1`) without an owner note: rules change only on the owner's word. CI runs every commit-stage hook with `--all-files` (`scripts/ci_prek_shard.ps1`), which is the full run. Only a hook called with `-Staged` checks nothing there and needs a twin `<id>-full` (stage manual, `always_run`, same call) or a `no-full` reason. `scripts/hook_filter_lint.ps1` turns red when a filter misses a file the lint names (its scripts, dot-sourced libraries and path strings), when a `-Staged` hook lacks its twin, when a twin duplicates the CI run, or when an exception is stale; exceptions are comment lines inside the hook (`read-ok`, `skip-lib`, `ls-files-ok`, `no-full`, each with a reason; head of the script). Lints that need the whole tree run on every commit when they are fast (`doc_lint`, `size_lint`, `privacy_lint`, `owner_fact_lint`, `gitleaks`); the slow ones sit in stage manual (see above). `scripts/pre_push_check.ps1` runs the commit, manual and push stages over all files (everything CI checks, locally).

The n8n substrate suites are not prek hooks; they run in `free-gates.yml` (below). The **LLM-cost test suites** (the full list is the header of `.claude/hooks/enforce_owner_window.ps1`)
are **not** wired into the gates — they cost real credits and are owner-triggered;
`llm_suite_advice` only *recommends* them based on what you touched. For Claude Code sessions the
PreToolUse hook `.claude/hooks/enforce_owner_window.ps1` denies them (and the dev-instance reset) unless the
owner opened a window in the terminal with `scripts/grant_owner_window.ps1`. Changes to the Mini App are gated the
same way (`.claude/hooks/enforce_app_window.ps1`, window: `scripts/grant_app_window.ps1`): its presentation is always
the owner's own plan.

The **free substrate suites** (`scripts/dev/hitl_gate_test.ps1`, `real_ingress_test.ps1`, `mock_route_test.ps1`,
`bot_menu_test.ps1`, `cron_text_test.ps1` — the last one triggers every cron and checks its Telegram texts in the
recipient's language, ~3 min in total) run against the mock Telegram/LLM in your own Docker substrate;
`release_fetch_test.ps1` tests the anonymous release download against a mock GitHub in a container (no n8n
needed), `reachability_test.ps1` the installer/doctor reachability check (IPv4/IPv6, FritzBox trap) against mock
endpoints in a container, `runtime_test.ps1` the installer's runtime seam (Docker stack wrappers, the
`--unattended` answer reader that never executes, the Telegram webhook check) against stubs in a container,
`backup_test.ps1` backup and restore with the emergency sheet (key adoption, nothing changed on any failure, no key
in output or the process list) against the substrate's real PostgreSQL,
`bot_profile_photo_test.ps1` the installer step for the bot's profile photo against the mock
Telegram in a container. They are not
gates either (they need the substrate); run the one matching the surface you touched, or all of them at once, on GitHub with [free-gates.yml](.github/workflows/free-gates.yml) (a partial run by hand sets `suites`; on a developer machine `scripts/dev/run_free_gates.ps1` stops before the first container like the other full runs above, an exception needs the owner's word; `-ListSuites` prints the complete list locally, the suites above are only the most common ones).

[.github/workflows/free-gates.yml](.github/workflows/free-gates.yml) runs the same suites plus `db_test` on GitHub: PowerShell 7 on Linux, on the Docker stack, one runner per slice of the suite groups (short suites share a stack, long ones run in parts; cut by `|` in `run_free_gates.ps1`, listed by `-ListJobs`; a slice stays below a fixed budget of estimated minutes). One job installs the stack once and every slice restores it from a cache (`scripts/dev/test_stack_seed.ps1`). Invented values instead of secrets. **On feature branches and pull requests** the run is lighter, and `main` and tags always get the full, cold run: only the suites the branch touches since it left `main` run (`config/ci_suite_paths.json`, guarded by `scripts/ci_suite_paths_lint.ps1`), the stack is installed as an update over the newest older seed instead of cold (the job summary says `seed: Treffer`, `kalt` or `inkrementell`), and `free-gates` and `genericity` queue feature runs so two full sets never share the 40 runners (`scripts/ci_tempo_lint.ps1`). In the maintainers' flow a feature branch gets only `ci` (its own concurrency group, no queue); the full set runs on its own pull request to `main`, and the run after the push to `main` skips its test jobs when that commit, or a commit with the same tree (the merge commit of a pull request), already passed (job `seen`). A closing `job-budget` job in `ci`, `free-gates` and `genericity` warns about long jobs and fails a run whose job runs far too long (limits in the head of `scripts/ci_job_budget.ps1`); `scripts/dev/gate_timing_report.ps1` compares the latest runs with their history. It starts on every push to `main` unless the change only touches root `*.md`, `**/CLAUDE.md`, `docs/**` or `.claude/**`, and on every pull request to `main`; there the step `gate` of the job `seen` applies the same push filter and skips the test jobs (`scripts/lib/ci_required_run.ps1`), so a docs-only pull request runs nothing heavy and still reports. The closing job `free-gates-result` (in `genericity`: `genericity-result`) is the required check: green when every job passed or was skipped, red on any failure. A partial run by hand (`suites` set) reports it as `free-gates-partial`, so it never counts as the required check. Start it by hand with `gh workflow run free-gates.yml --ref <branch>`. **Only a local run covers** the real Telegram test bot, the real Anthropic API (case (h) of `llm_gateway_test.ps1`) and the LLM-cost suites.

**No Docker Hub in CI.** Docker Hub limits anonymous pulls per runner address, so CI jobs never pull from it.
[mirror-images.yml](.github/workflows/mirror-images.yml) is the only place that reaches it. It runs weekly, on a push that touches an
image source, and by hand (`gh workflow run mirror-images.yml --ref <branch>`). It copies every third-party image the tree names to
`ghcr.io/<owner>/mirror/<Docker Hub path>` with the same digest (`scripts/ci_images.ps1`; the list is derived by
`scripts/lib/ci_images.ps1`, never typed). Every Linux job that uses Docker starts with the step `./.github/actions/hub-mirror`:
Docker pulls Docker Hub images through the mirror, and Docker Hub itself is blocked for the rest of the job
(`scripts/ci/hub_mirror.sh`). `scripts/ci_hub_lint.ps1` keeps it that way. When a push pins a new image, the same push starts the
mirror workflow, and the step waits up to 15 minutes for every pinned image to arrive (`scripts/ci_images.ps1 -Preflight`). Local
machines and the installer are unchanged. When the mirror drops out for a moment, Docker falls back to the blocked Hub and reports only
that. A workflow step that pulls or builds an image therefore runs through `ci_net_retry` (`scripts/ci/net_retry.sh`: up to five tries,
only on a network line, red at the end), and a failing job prints `scripts/ci/hub_mirror.sh status` (answer of the redirector, nginx logs).

### `--no-verify`

`git push --no-verify` (or `git commit --no-verify`) bypasses the hooks. Do not use it: a red gate means fix the
underlying issue, never bypass to ship. On the maintainer's machine the shell guard refuses it. If a soft check is
flaky (e.g. the substrate is not running), it already exits 0 and will not block you.

## Branch protection

`main` and the `v*` release tags are protected by repository rulesets. The only bypass belongs to the one deploy
key of the release workflow (`config/process.json` `github_exceptions`); nobody else has one, not even the owner. It
covers two rulesets only: the pull request with its required checks on `main`, and the creation of `v*` tags. Force-push
and deletion of `main` and moving or deleting `v*` tags sit in rulesets without any bypass:

- **`main`** only changes through a pull request with one approving review by a code owner. A new push dismisses
  the approval, and the most recent push needs its own approval. Pull requests are merged as merge commits, so the
  commits of each work branch stay visible for history. The required
  checks are listed in `config/process.json` (`github_gate`); each is bound to the source GitHub Actions. No
  force-push, no deletion. The deploy key pushes the release pin commit only.
- **`v*` tags** are created only by the deploy key and cannot be moved or deleted by anyone. A broken release is
  never re-tagged; it gets a new patch version.

## Releases

A release starts with a manual run of [version.yml](.github/workflows/version.yml) on `main`. The job `overview`
shows the state, the release notes (`docs/releases/<tag>.md`) and the required runs on exactly this commit. The job
`freigabe` waits for the owner's approval in the environment `release` (deployment branch `main` only), then builds
the master image for amd64 and arm64, commits its pin, creates the annotated tag and pushes both in one atomic push
with the deploy key, which exists only as a secret of that environment. The tag starts
[release.yml](.github/workflows/release.yml): it builds a draft release with build provenance for the tarball and the
installers (the image gets its provenance from `version.yml`, where it is built). Its job `sign` (environment `release-sign`, `v*` tags only) checks the draft against the
tag, signs `SHA256SUMS` with the release key stored only as a secret of that environment and publishes. Installations
verify the signature against `provisioning/keys/release-signing.gpg`.

The check `rule-changes` is the job of the same name in [rules.yml](.github/workflows/rules.yml). It runs on
`pull_request_target`, which GitHub blocks in public repositories unless an Actions policy allows it; the repository's
policy allows only this event and only this workflow file. The job runs the workflow, the script and the
protected-zone list from `main`, only fetches and diffs the head of the pull request (no code of the pull request
runs) and writes the title ("changes rules: N files" or "no rule file") and the changed lines of the protected zone
and the knowledge files (`config/process.json` `protected_zone`, `knowledge`) into its own check run and into the
job summary on the run page (`scripts/lib/rule_changes.ps1`); the title also appears as a notice on the run. It ends
`success`, and `failure` only when the computation or writing the output fails. A check run created through the API
is not used: GitHub may attach it to any check suite of the commit, and a required check only counts the newest suite
of each workflow. A re-run of the job on the pull request runs the check again; a manual start does not count for
the required check.

The maintainer's Claude sessions reach GitHub only through the GitHub App `life-agents-claude`; its allowed and
forbidden permissions are listed in `config/process.json` (`app_permissions`). Workflow runs from outside
contributors wait for maintainer approval and, as fork `pull_request` runs, get no secrets and a read-only token.
The one exception is `rules.yml`: as a `pull_request_target` workflow it runs without approval, with only the
rights its `permissions:` block names, no secrets, and it runs no code of the pull request.
Before a merge the maintainer also runs the privacy check that CI cannot run, because its list of real values stays
on the maintainer's machine; this also covers the title and description of a pull request, which end up in the
merge commit.
[.github/CODEOWNERS](.github/CODEOWNERS) documents who owns the sensitive paths (secrets / auth / build /
db functions).

## Workflow

1. Read [AGENTS.md](AGENTS.md) for the conventions, then the relevant `CLAUDE.md` for the area you
   touch (`packages/` + `packages/<pkg>/`, `scripts/`, `tests/`, …); mechanics and case histories live in `docs/reference/<area>.md`, SQL/PowerShell rules in `.claude/rules/` (loaded when matching files are opened).
2. **Plan first** for every change (skill `/build-feature`), small ones in a few sentences: branch off
   `main`, then plan before any code — Scope → Plan (assumptions, touched surfaces, blast-radius gates,
   sources, the reference analog named, a `Vorhandenes:` line naming what already exists in the repo and
   is extended, or where it was searched without a hit) → plan review (short form with four questions for
   every plan, full form for `fn_*`/schema/trigger/new agent/tool/auth; result in a `Plan-Reviewer:` line)
   → **Established-Pattern Check** (skill `/arch-challenge`: one evidence-backed research pass vs.
   established OSS patterns) for any new architecture/mechanism. Every plan also names its effort in a
   `Denkstufe: medium` or `Denkstufe: high – <reason>` line; the ExitPlanMode hook checks the
   `Plan-Reviewer:`, `Vorhandenes:` and `Denkstufe:` lines.
3. Make surgical changes against the approved plan.
4. TDD for any `fn_*` / schema change: write `tests/db/<pkg>/test_*.sql` first; iterate with
   `db_test.ps1 -Filter '*<subject>*'`.
5. Build workflows via `build.ps1`; deploy to the ephemeral Docker stack via
   `scripts/dev/bootstrap_test_stack.ps1` (no live prod sync — prod is a deploy-only target via
   `lifeagents update`); verify against the substrate's real n8n run.
6. Before pushing a phase or a blast-radius change, run the built-in `/code-review high` on the diff
   and fold in the findings; a new package surface additionally gets the
   parity checklist from `docs/package-contract.md` §8 against its reference analog.
7. Commit (Conventional Commits) and open a PR using the template — the **Real behavior proof**
   section is required, and all chat ids must be redacted to `__OWNER_CHAT_ID__`.
