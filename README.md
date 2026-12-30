# lifeagents

[![ci](https://github.com/DennisBaerlin/n8n-life-agents/actions/workflows/ci.yml/badge.svg)](https://github.com/DennisBaerlin/n8n-life-agents/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**A big help for the whole family: whenever someone in your family needs a hand — with money, deadlines, a job change or planning ahead — your assistant is there, right in Telegram. It runs on your own hardware, and nothing is ever saved before you approve it with a tap.**

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/site/static/explain/greeting.en.dark.svg">
    <img src="docs/site/static/explain/greeting.en.light.svg" width="720" alt="Your assistant gets in touch on your phone by itself and asks before it saves anything. It runs on your own computer at home, your data lives with you, and it helps the whole family with finances, career, inheritance and documents.">
  </picture>
</p>

Write to your assistant in any language — it answers in yours. Behind the scenes a router picks the right specialist; you never notice and just start typing.

→ **[Documentation site](https://dennisbaerlin.github.io/n8n-life-agents/)** (German) · [Installation](#installation) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

**What it feels like:**

```
You: I paid €45.90 at Rewe for groceries today, from my checking account.
Bot: (picture) Book expense
     • Account: Checking · Amount: €45.90 · Category: Groceries · Date: 02.07.2026
     [✅ Book]  [✏️ Adjust]
     [❌ Cancel]  [Show as text]
You: (taps ✅)
Bot: Booked. New balance Checking: €1,234.56
```

Personal project · self-hosted · open source (MIT).

## What it is — and who it is for

You talk to a single Telegram bot, like a contact you already know. Behind it runs a small machine that belongs only to you (a Debian server at home, not someone else's cloud). Everything you tell the bot ends up in your own database there.

When you write, a router (the "orchestrator") reads the message and hands it to the right specialist — the bookkeeper, the financial advisor, or whoever you need. **Before anything is stored** — a booking, a plan change, a remembered fact — the bot shows you exactly what it is about to do. Only after you tap ✅ is it written, and then completely or not at all.

The system has a fixed core (router, approval logic, memory, onboarding) plus one pluggable **package** per area of life — today finance, career, estate planning and documents. A new area plugs in without touching the core.

**Who it is for:** families who want an AI assistant for everyday life whose data stays at home. Everyone you invite needs nothing but Telegram. The one person who sets it up today needs a small Linux server and should be comfortable with a terminal (a start app for a Mac or Windows PC is in the works, see [Installation](#installation)).

**Good to know before you start:** this is built for a household in **Germany**. Several features assume German conditions — German tax and estate-planning terms, deadlines computed with the public holidays of your federal state (*Bundesland*), and the job scan via the German Federal Employment Agency (*Bundesagentur für Arbeit*). The bot talks in any language, but the documentation site is German.

## The agents at a glance

| | Agent | What it does |
|---|---|---|
| 🚪 | `agent.guide` | **The start:** walks you through onboarding (household first, then each specialist takes over its topic), answers `/help` and — only if switched on — suggests facts worth remembering once a day, each stored only after individual approval. |
| 📒 | `agent.finance` | **Bookkeeper:** books accounts, expenses, transfers, securities, interest, loans (a running loan needs only today's remaining debt, interest rate, instalment and next due date), insurance and savings goals (including an ongoing maintenance reserve for a property: from living area and year built the database recommends the monthly amount per the German II. BV); when a new savings plan leaves its paying account short, asks once in plain words where the money comes from (a transfer from your own account, someone outside the household such as grandparents, or deliberately using up the balance) — every card already shows whether the account is covered afterwards; standing orders and savings plans are only recorded, never set up at your bank: the card names your bank or broker and reminds you to set up or change the order there, and the monthly check asks once when a new one never showed up; a savings plan can get a future end ("ends after March"), the card names its real last execution, and since many brokers have no end date, the bot reminds you to stop it there three days after that last execution; keeps balances up to date automatically; looks up the current interest rate on the web on request (with source and date). One entry = one approval; the database checks every value before the card is shown. Several entries or a statement as photo/PDF → bulk import with one approval that shows every entry with all fields (after a dry run that reports what would fail). A position you already hold can be taken over with its total cost (the database derives the unit price) or as a list of dated purchases, without touching the settlement account; undoing a booking reports the resulting change of every affected account. A yearly pension statement (Renteninformation) as PDF is kept with its date, including the 1 %/2 % adjustment scenarios, and the bot reminds you when it is more than 13 months old. A tax assessment (Steuerbescheid) as PDF or photo is checked and its payments are planned from one card. Every buy, correction and import says whether a live price was found; a daily price check reports any position without a current price (also without a financial plan) and offers a plausibility-checked exchange listing to adopt with one tap. |
| 🔭 | `agent.monitor` | **Reminders:** watches whatever you ask it to (threshold, drawdown, due date, recurrence) and speaks up exactly then. Deliberately gives no advice — that is the advisors' job. |
| 🧭 | `agent.finance_advisor` | **Financial advisor:** knows your plan and your real accounts, answers "is the money enough?", researches with dated sources and only reports new deviations. Never books anything. Once your finances are set up, `/onboarding` offers the financial plan as an optional next step (create, continue, complete or review — after checking that the minimum data is there). The plan is worked through in small topics, one topic and one question per message, each confirmed on a short card; before publishing, the advisor checks the whole draft against your current figures and clears every contradiction or gap with you one by one. What you agree to in the conversation (a savings goal, a savings plan, a standing order) is noted on the topic card and comes as a list after publishing: one tap on "Go through" and each item arrives on its own approval card, skippable, never entered twice. After you publish a new plan, one tap informs the other adults in their language; they can have it explained or send you a wish (the plan only changes when you change it). |
| 💼 | `agent.career_advisor` | **Career coach:** CV photo → profile, career plan, weekday job scan that learns from 👍/👎, skill gaps — and "can I afford the switch?" based on your real liquidity. |
| 🗂️ | `agent.estate_advisor` | **Estate-planning advisor:** keeps the emergency register (powers of attorney, contracts, digital accounts, contacts — only where things are, never passwords), produces the **emergency folder** as a document you can hand on, and guides you gently through a checklist with database-computed deadlines when a death or emergency happens. No legal advice. |
| 📄 | `agent.paperless_assistant` | **Document assistant:** finds, reads and queries your scanned papers in your existing **Paperless** instance ("When does my ID card expire?") — read-only, adults only, always with source. The bookkeeper, advisors and estate advisor use the same three tools. |

## Requirements and running costs

- A **Linux server** (Debian 12/13 or Ubuntu 22.04/24.04, amd64 or arm64, 4 GB RAM recommended, 10 GB free), preferably a VM. Docker is installed by the setup script if it is missing.
- **A way in from the internet** for the overview on your phone (the chat works without it), chosen in the questionnaire: a free **Tailscale** account for a Funnel tunnel (recommended, works with any connection, nothing to set up on the router), or a **FritzBox** share.
- A **Telegram bot token** from @BotFather.
- An **Anthropic API key** (required — every agent runs on Claude).
- Optional: a **Google Gemini API key on the paid tier**, only for voice messages. Without it the bot asks you to type instead.

**Costs:** there is no subscription. You pay for your own hardware and for AI usage by consumption, billed directly by Anthropic (and Google, if you use voice messages). The model choice is deliberately frugal: routing, plan reminders and the document assistant run on Haiku, bookkeeping, help, monitoring, web search, reading uploaded documents and job scoring on Sonnet, and only the advisor agents (and the stronger lane of their second-opinion panel) on Opus. Your server adds prompt caching for every agent (the identical start of each request costs only a fraction when re-read) and counts tokens — never content. If your monthly spend limit at Anthropic is reached or your prepaid credit runs out, the bot pauses and says so in plain words (this month's usage by its own measurement, the date it resumes by itself, a button with a short guide to raise the limit or top up); messages sent during the pause are kept and offered for answering afterwards. During an Anthropic outage only the person writing gets a short note.

## Installation

On a Linux server (Debian 12/13 or Ubuntu 22.04/24.04), as root, this one command downloads and starts the setup script (the `&&` keeps a failed download from running half a script):

```bash
curl -fsSL https://github.com/DennisBaerlin/n8n-life-agents/releases/latest/download/setup.sh -o setup.sh && bash setup.sh
```

To verify the file by hand first, fetch the release's `SHA256SUMS` next to it and run `sha256sum -c SHA256SUMS --ignore-missing` (it should print `setup.sh: OK`).

`setup.sh` checks the machine before it changes anything, installs Docker from Docker's official apt repository if it is missing (after asking; `--yes` answers yes), starts the stack through its control container and installs the `lifeagents` command plus a systemd unit (`lifeagents-stack.service`) that brings the stack back after a reboot or a Docker restart. It then prints an SSH command that forwards the **questionnaire** to your laptop and a link to open in the browser (valid for 10 minutes; a new one: `lifeagents wizard-url`).

The questionnaire asks **everything first**: how your phone reaches the overview (tunnel or FritzBox), details about you (including the language for the bot's fixed messages), Telegram token, Anthropic and (optionally) Google keys, which packages to install and where the nightly backup goes (a folder on another disk is best). Every answer is saved immediately, and a final **summary** lets you confirm, change a single answer or cancel. With the tunnel, the setup sets up Tailscale and shows the sign-in link; it then pairs you with the bot through a link in Telegram.

Remove it again with `bash setup.sh --uninstall` (data and Docker stay) or `--uninstall --delete-data` (asks first). On Proxmox a VM is recommended for Docker; a Debian LXC with `nesting=1,keyctl=1` works at your own risk. The control container holds the Docker socket, which means root on the server — the guide explains what that implies.

Step-by-step guide: **[Linux server page](https://dennisbaerlin.github.io/n8n-life-agents/docs/linux.html)** (German); Telegram bot setup and the way into the internet: **[Installation page](https://dennisbaerlin.github.io/n8n-life-agents/docs/installation.html)** (German); FritzBox users: **[FritzBox setup](https://dennisbaerlin.github.io/n8n-life-agents/docs/fritzbox.html)** (German).

**No server of your own?** A second, equivalent way is in the works: a desktop start app for a Mac or a Windows PC (tests on real machines are still open) that installs Docker if needed and walks you through every question in a window, no terminal. Your phone reaches the overview on it through a Tailscale Funnel tunnel (recommended) or a FritzBox share. Guide: **[Start app](https://dennisbaerlin.github.io/n8n-life-agents/docs/start-app.html)** (German).

<details>
<summary><strong>What the run does in detail</strong></summary>

`setup.sh` is a self-contained script (a release asset listed in `SHA256SUMS`) that carries the pinned digest of the control image. It starts the stack through that control container (`stack up`); inside it the actual installer (`provision.sh`) installs PostgreSQL 17 and n8n 2.50.19, loads the database schema and seeds, sets up the owner, injects the credentials, deploys the core workflows and installs the operations CLI (packages: chosen in the questionnaire, or later `lifeagents package install`). Schedules and "today" run in the household time zone (default Europe/Berlin, configurable via `HOUSEHOLD_TIMEZONE`), never in the container clock. For automation, `setup.sh --answers <file>` replaces the questionnaire (little exercised so far). Flow and release process: [provisioning/CLAUDE.md](provisioning/CLAUDE.md).

</details>

<details>
<summary><strong>The <code>lifeagents</code> operations CLI</strong> (on the instance)</summary>

```bash
lifeagents                           # no command (terminal): interactive menu — arrow keys + Enter
lifeagents update                    # self-update: latest release + DB migration (core + installed packages)
lifeagents package catalog|list|install|uninstall …  # install/uninstall packages individually
lifeagents reconfigure [core|<pkg>]  # change or add settings (address, bot token, keys) and re-apply
lifeagents config list|set|reset …   # central runtime config
lifeagents proxy show                # how the overview is reached from outside (tunnel or FritzBox route), read-only
lifeagents household …               # list/add/remove/pair-owner/block members
lifeagents backup export|restore|key # encrypted backup of your user data; key = emergency sheet
lifeagents rollback                  # after a failed update: back to the previous version (asks first)
lifeagents doctor                    # read-only health check
lifeagents version                   # installed release version
lifeagents help                      # THE complete reference (per area: lifeagents <command> help)
```

The help output is the **one** command reference (lint-checked against the code — `contract_lint` check 13); this list is only an overview. Setup flags: `setup.sh --help`; the installer inside the stack (including `--unattended`): `provision.sh --help`.

</details>

## Using it

Just write to the bot the way you would write to a person, in any language. There are no commands to memorise for booking, asking or getting advice. Fixed texts — greeting, approval cards, buttons, `/help`, the `/onboarding` menu and everything the bot sends on its own (reminders, advisor notes, job cards, emergency folder) — come in each person's chosen language (Deutsch, English or 한국어), switchable with `/language`.

A few fixed commands exist for special cases: `/start [code]` (first contact or redeeming an invitation code), `/help`, `/onboarding` (back to the setup steps), `/language`, `/persona` (pick the bot's character: butler, sports commentator or wise sage, or back to the default — it only flavours greetings, small talk and at most one sentence around an answer; numbers, cards and buttons stay neutral; every character, and the default robot, has a drawn sticker set the bot sends now and then before a reply, never in serious moments; a plain "thanks" gets a ❤️ reaction instead of an LLM run; with or without a character the bot reacts 👀 to a photo or document it reads, 👌 to a confirmed booking and, at most a few times a day and never in serious moments, ❤️ 🎉 🙏 😁 when a message carries thanks, good news, relief or a joke), `/open` (what is waiting for you, with a button per item; asking "what is open?" works too), `/reminders` (everything the bot sends on its own, switchable per tap), `/costs` (owner only: what Claude cost in the last 7 and 30 days, per assistant, model and cost type — computed by the database, the command itself is free) and `/notfall` (starts the estate advisor directly in an emergency).

Whenever the bot needs a decision, you get **buttons**: approval cards are pictures with a button that names the action (create, change, book, delete, end), **Adjust** to change something first and **Show as text**; 👍/👎 for job suggestions, on/off switches. While an approval card is open the bot accepts no new message — tap **Adjust**, then write your correction; the assistant keeps the other values. Attachments work too: a bank statement PDF runs the **monthly check** (its reminder, like the pension statement reminder, comes as a picture listing what is still missing, with **Show as text** for the step-by-step version; a bank's transaction export file works too, read by a fixed parser, never by a language model: a Trade Republic, N26 or Bitvavo CSV plus the balance the app shows (Bitvavo staking rewards are booked as units at zero cost), or the Bondora Go&Grow Excel statement, which prints its own balances; it may come without a caption, the bot then picks the account of the bank that made the file and refuses an account of another bank; transfers between your own accounts are recognized whichever statement comes first and listed after booking; a missing IBAN of one of your accounts is learned from a transfer to it, a statement of a new account creates it with the printed balance and suggests the printed holder as owner, each shown on the card for confirmation; a statement or an export can also propose the regular payments it shows that are not recorded yet: one message per suggestion with Add / Don't add buttons, sent without blocking the chat, nothing booked), a photo of a portfolio statement or insurance policy becomes one approval card, a CV goes to the career coach, and voice messages are transcribed and handled like text.

Asked for a whole list (accounts, savings goals, loans, insurance and pensions, standing orders), the bot sends it as a picture drawn on your own machine: one line of text below and a **Show as text** button that sends the same list as plain text. Long lists come as an announcement plus one picture per group. Pictures are protected against forwarding and saving; if drawing fails, the text list arrives instead.

**Account signs:** every account shows a small emoji before its name, chosen from its type. Ask for a different sign and the bot sends six suggestions as buttons; one tap saves it.

**First-time setup from one export file:** send a bank export once; the bot creates the account and depot and works out your positions with their real purchase dates, one confirmation card per step.

**Overview at a glance:** the **📊 Übersicht** button next to the input field opens a small read-only Telegram Mini App with your net worth, split into quickly available (accounts, P2P, securities) and tied-up assets (real estate, pensions, fixed deposits), debts and the children's wealth — computed by the database, rendered in your language and Telegram's light or dark theme. Owner and partner see the whole household, children only their own accounts, goals and portfolio; booking stays in the chat. The data goes straight from your server to the phone, and every request is checked against Telegram's signed login data. The button takes the place of Telegram's command menu; commands stay one `/` away. Further screens: **Goals** (reserves — emergency fund and maintenance reserve — first, then each savings goal with its progress and where its monthly rate comes from — savings plans by name or a standing order from an account — marked only when you can act: behind plan by the amount, or a portfolio more than 10 % below the money set aside in it; then the savings plans, each flagged when its paying account runs short within two years), **Portfolio** (holdings with value and price date, stale or missing prices flagged, and each portfolio's money-weighted return per year (XIRR) side by side once it has a full year; before that the gain since purchase shows how it is doing, so the page uses one starting point), **Accounts** (per account: the balance today and how much of it is free after money set aside for goals, the lowest balance before the next income — red below your buffer, yellow when tight — or, for savings accounts that pay plans and standing orders, until when the free money lasts, plus what goes out and what comes in over the next 30 days) and **Loans** (remaining debt, rate, interest, a warning before the fixed-rate period ends); warnings such as a goal falling behind, an account running short or a missing price show up on the start page, together with everything that waits for your answer; one tap brings that question into the chat. All screens follow one visual language: the amount on the right, a coloured mark only when you can act (yellow/red with the missing amount or date), every section sum labelled as a total, the derivation one tap away; when nothing needs doing, the start page says "All good". Every paired household member gets the button, and pairing or a language switch updates it within about a minute.

**Updates in the chat:** the bot announces new releases with a short summary; one tap on *Update now* installs it — backup first, one chat message with a progress bar while it runs, then a short result message once the bot answers again, with help if something fails (way back: `lifeagents rollback`). If the background part stops (update check, chat updates, daily backup), the bot tells only the owner — once, again after a day, then weekly — and gives the all-clear when it runs again; time the computer was asleep does not count.

## Security and privacy

- **Nothing is saved without asking.** Every booking, change or deletion shows all values first, including automatically added ones. In a household, members approve harmless things themselves, sensitive ones additionally need the owner (four-eyes principle), and some (financial plan, identity) only the owner may change.
- **All or nothing.** Every write runs in one database transaction — never half a booking.
- **Documents only via paid AI endpoints.** All agents use Claude through the paid Anthropic API, including reading statements, CVs and Paperless documents. Only voice messages are transcribed by Google Gemini, and only on the paid tier. Both providers state that they do not train on data from paid access.
- **No secrets in the code.** Keys live in the n8n credential store or on the server, never in the repository; the backup key is created in the database during installation and handed to you once on an emergency sheet, so a backup can be restored on a new computer, in the start app without a terminal ([Backup & new computer](https://dennisbaerlin.github.io/n8n-life-agents/docs/sicherung.html), German).
- **Strangers do not get in.** The bot only reacts to Telegram accounts that were explicitly admitted. Backups can be sent encrypted to your own Telegram chat.
- **Signed releases.** Updates are only applied with a valid project signature (`gpgv`, offline key).

Reporting a vulnerability: [SECURITY.md](SECURITY.md) (private, no public issues).

---

*From here on it gets technical — for developers and the curious.*

## Architecture (for developers)

Three decisions make the difference: **the model proposes — the database decides** (no agent computes balances, rates or signs; every derived number is computed by the database, every rule enforced by a constraint). **Every message travels a one-way DAG** (agents never call agents; a depth latch stops loops before the expensive model call). **Every area of life is an isolated package** (own schema, own roles, own manifest — packages only share a deliberately published read window).

<details>
<summary><strong>Diagram + details</strong></summary>

```mermaid
flowchart TD
    TG["Telegram (one central bot)"] -->|long polling| KERN["kern service (fetches the messages)"]
    PH["Overview on your phone"] -->|HTTPS| RP["HTTPS gate (Tailscale tunnel or FritzBox route – /webhook* routes only)"]
    RP --> N8N["n8n 2.50.19 (self-hosted, serves the overview)"]
    N8N --> PG
    KERN --> ORCH["orchestrator – LLM router"]
    ORCH --> FIN["📒 agent.finance"]
    ORCH --> ADV["🧭 agent.finance_advisor"]
    ORCH --> MON["🔭 agent.monitor"]
    ORCH --> GUI["🚪 agent.guide"]
    ORCH --> CAR["💼 agent.career_advisor"]
    ORCH --> EST["🗂️ agent.estate_advisor"]
    ORCH --> DOC["📄 agent.paperless_assistant"]
    FIN --> GATE["confirmation card – HITL gate"]
    CAR --> GATE
    EST --> GATE
    GATE --> PG[("PostgreSQL 17 – schemas core · agent · finance · career · estate · paperless")]
    ADV -. read only .-> PG
    DOC -. read only .-> PPL["your Paperless instance"]
    MON -. triggers as data rows .-> PG
    GUI --> GATE
```

- The orchestrator's routing is **read from the package manifests** — a new agent needs no orchestrator edit.
- Every domain package owns exactly one database schema and its own isolated read/write roles; cross-access only via deliberately published read windows.
- Memory has four layers (always-loaded instructions · lazily loaded knowledge docs · chat history per agent · structured domain tables) — details in [the docs](https://dennisbaerlin.github.io/n8n-life-agents/docs/so-funktionierts.html) (German).

</details>

## Documentation map

The README stays an overview — details live at exactly one address:

- **Documentation site (German, for users and operators):** <https://dennisbaerlin.github.io/n8n-life-agents/> — landing page with example chats plus docs (getting started, usage, agents, security, operations). Source in `docs/site/`; `docs/site/public/index.html` also opens offline by double-click.
- **Dev setup and enforcement gates:** [CONTRIBUTING.md](CONTRIBUTING.md); conventions in short for contributors and coding agents: [AGENTS.md](AGENTS.md).
- **Architecture and conventions (German):** the [CLAUDE.md](CLAUDE.md) family plus per-area files in [packages/](packages/CLAUDE.md), [scripts/](scripts/CLAUDE.md), [tests/](tests/CLAUDE.md), [provisioning/](provisioning/CLAUDE.md), and mechanics per area in [docs/reference/](docs/reference/). They are written as the working memory for AI-assisted development (Claude Code), but give human readers the full picture too.
- **Package contract (what an area-of-life package must provide):** [docs/package-contract.md](docs/package-contract.md)

## Stack and quality

n8n 2.50.19 · PostgreSQL 17 · Docker Compose stack with its own HTTPS gate (Tailscale Funnel or a FritzBox route) · Bash provisioning · PowerShell dev tooling · Docker test substrate · Telegram Bot API · Anthropic Claude for all language work, Google Gemini only for voice transcription.

Quality is enforced by tools, not discipline: five test tiers (deterministic DB tests up to end-to-end with real writes), local prek hooks identical to CI, secret scans over the full history. The current numbers live in the test and CI files themselves — deliberately none here that would go stale.

## Project status and support

This is a personal project, built for and used in one household, and shared so you can run your own instance. **Pull requests are welcome:** they are reviewed as time allows, and no support is promised. Start with [CONTRIBUTING.md](CONTRIBUTING.md). The issue tracker is switched off; security problems go through GitHub's private vulnerability reporting ([SECURITY.md](SECURITY.md)). Forks are welcome under the license.

## License and notices

- Code and documentation are licensed under the [MIT License](LICENSE).
- **Not an official n8n project.** n8n is a trademark of n8n GmbH; this project is not affiliated with or endorsed by n8n.
- **Image cards** (lists drawn as pictures in the chat) ship third-party files unmodified in `provisioning/card_renderer/vendor/`: [satori](https://github.com/vercel/satori) and [resvg](https://github.com/linebender/resvg) (MPL-2.0), the font [Pretendard](https://github.com/orioncactus/pretendard) (SIL Open Font License 1.1) and emoji graphics from [Twemoji](https://github.com/jdecked/twemoji), © Twitter, Inc and other contributors, licensed under [CC-BY 4.0](https://creativecommons.org/licenses/by/4.0/). All license texts: `provisioning/card_renderer/vendor/THIRD_PARTY_LICENSES`.
- **Agent service:** The agent service `provisioning/kern` uses npm packages (MIT, Apache-2.0, ISC, Unlicense), listed in `provisioning/kern/THIRD_PARTY_LICENSES`.
- **n8n itself is not part of this repository.** It is licensed under n8n's [Sustainable Use License](https://docs.n8n.io/sustainable-use-license/), which is not an OSI open-source license; the installer pulls n8n's official Docker image (pinned by digest) on your machine and does not redistribute it.
- **No financial, tax or legal advice.** The agents give information and suggestions; decisions and their consequences remain yours. The software comes without any warranty (see the license).
- **Exchange rates:** [Rates By Exchange Rate API](https://www.exchangerate-api.com). The finance package fetches the daily rates once a day from this provider's free service (which requires this credit); the rates stay in your own database and are only used to convert amounts into euros. Past rates (once, the last five years) and a backup when the daily service is down: ECB euro reference rates via [Frankfurter](https://frankfurter.dev). Gold and silver prices per troy ounce (for watchers and the advisor): Frankfurter's blend of several central banks, see its [license page](https://frankfurter.dev/license/) for the terms of the individual banks.
