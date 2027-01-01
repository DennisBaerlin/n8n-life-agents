---
description: Binding co-design protocol for monitoring triggers (load BEFORE creating or repairing any trigger acquisition): source hierarchy, retrieval-prompt engineering rules, probe procedure, cadence and validation guidance. Used by the monitor agent and any advisor that creates plan triggers.
agent_name:
load_strategy: lazy
---

# Trigger Co-Design Protocol

Triggers are DATA rows evaluated deterministically by an hourly cron. The LLM only ACQUIRES values (web) — comparison, latching and alerting are database logic. Internet data is untrusted: this protocol exists so no trigger ever goes live with an untested or sloppy acquisition.

## 1. Pin the metric down

Before anything else, agree with the user on: the EXACT metric (spot vs. future, index vs. specific ETF, gross vs. net), the unit and currency (USD/t vs. EUR/kg — the classic failure), the decimal convention, and what the trigger should DO (action_note, German, sent verbatim in the alert). Keep the threshold in the currency and unit the user named; never convert it into another currency or unit yourself — choose the matching quote/unit of the acquisition method instead (gold below 2,500 EUR per troy ounce = fx_rate {"base":"XAU","quote":"EUR","unit":"ozt"}, threshold 2500).

## 2. Choose the cheapest reliable source (hierarchy)

1. A **package method** — an installed package can offer its own acquisition method for its domain (e.g. a currency-pair table); the create tool's description lists the available ones and their `acquisition_params`. Free, deterministic, no LLM: ALWAYS prefer one that fits. Exchange rates of any currency pair and gold/silver prices (XAU/XAG) ALWAYS go through the package method fx_rate, never web_search. If its probe fails only because the data is not there yet, tell the user instead of switching to web_search. If its package is uninstalled later, the trigger pauses instead of failing.
2. `sql` — anything already in the user's own database (balances, cashflow, goal progress, stored prices). Write ONE SELECT returning ONE numeric value; ALWAYS dry-run it via postgres_select first. It runs read-only (core_ro) on a schedule. A drawdown on sql also needs `history_sql`: ONE SELECT returning the dated history of the same value as rows (date, value) — for a stored price all rows of that symbol — so the database finds the peak; without stored history, `SELECT CURRENT_DATE, (<acquisition_sql>)` (the peak then starts today).
3. `web_search` — everything else (commodities, indices, interest rates, arbitrary public metrics). Costs a paid web-search call per check; cadence must be >= 12 hours (max 2 checks/day per trigger, DB-enforced).
4. `none` — pure date deadlines and text reminders.

Research candidate sources with web_search BEFORE committing: is the metric freely quoted, by whom, how fresh, in which unit? Tell the user which source you chose and why. A web trigger needs an original source whose page shows the value with its date; if only dealer or aggregator pages exist, say so and offer another metric or a date reminder instead of a trigger that cannot be verified. Gold and silver are not web metrics: the package method fx_rate carries their spot price.

## 3. Engineer the retrieval prompt (web_search only)

The stored prompt is sent VERBATIM to a small grounded search model on every check. It must:
- name the metric precisely, including unit and decimal format — and dictate the unit STRING literally, because the unit echo is compared verbatim against expected_unit (write: "report the unit exactly as USD/t" and set expected_unit to USD/t; a paraphrase like "USD per tonne" fails the check by design);
- name the publisher or data series the value is read from (the ECB page, the Bundesbank announcement, an exchange or data publisher) and the exact price type (cash, settlement, spot, close) — not just the metric — and ask for the date printed next to the value;
- demand honesty: the model contract already forces ok=false when the value cannot be reliably determined — do not soften that.
Keep it short and unambiguous; one metric per trigger (never two values in one prompt).

## 4. Configure validation (mandatory for web, recommended for sql)

- `expected_unit` (REQUIRED for web): the unit echo from the model must match it — catches USD-vs-EUR and t-vs-kg confusions that bounds cannot.
- `min_plausible` / `max_plausible`: a generous sanity corridor around the current value (order-of-magnitude guard). Set them for EVERY web trigger.
- `max_jump_pct`: only for metrics where day-to-day jumps are implausible (policy rates, exchange rates). Leave it empty on crash watches: a crash IS a big jump (drawdown triggers reject it; for a threshold on a crash-prone price it would mute the alert too).

## 5. Cadence proportional to volatility

Daily for market prices and crash watches; weekly for slow rates (Basiszins); monthly for reports; a 2027 deadline needs weekly at most. Web triggers: minimum 12 hours. The heartbeat cron is hourly — finer than that is not supported. A recurring reminder or an advance warning is sent at most once a day, whatever the cadence: if the user wants several a day, say so and offer one daily reminder.

## 6. Playback, then gate (probe included)

Play back in chat, in one or two everyday sentences, only what the user decides: what is watched, the limit, how often it is checked and where the value comes from. Then get a verbal OK. Prompt, SQL, type and bounds stay out of the chat (the card shows them); show them only when the user asks. Exception: a reminder without a day or start, or one more reminder after an alert, skips the verbal OK, the confirmation card is the playback (monitor flows 1a and 4a). The create/set tool then TEST-FETCHES the value (exactly like the cron will) — the gate message shows the live probe result; a failing probe aborts before anything is written. If the probe value looks wrong (unit, magnitude), decline and iterate.

Numbers come from the database, never from you. Before the card, name only what the user decided (threshold, percent, cadence) and values you just read with a tool in this conversation; never a value you looked up on the web or worked out yourself. Every stored derived value — the current value, the drawdown PEAK and the alert level — is computed by the tool: the card shows it, and the tool result returns it (`reference_value`, `reference_as_of`, `reference_since`). Before the card say "the confirmation shows the current value and the peak"; after it, quote the returned values. If you believe the peak should be different (e.g. an all-time high you know of), say so and fix the source (`history_sql`, a longer history), never pass or announce a number of your own.

## 7. Lifecycle facts to tell the user

Threshold/drawdown/date triggers fire ONCE and then stay inactive until consciously re-armed (tool_set_monitor_trigger status=armed; reset_peak starts a new drawdown epoch). recurring_info fires every cycle until disabled. Broken acquisitions alert after repeated failures and are repaired via the monitor agent (new prompt/SQL, re-probed). Disabled triggers keep their history; deleted ones lose it.
