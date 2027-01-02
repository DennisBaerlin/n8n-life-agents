# Einstellungs-Übersicht

GENERIERT von `scripts/gen_config_catalog.ps1` aus `packages/*/manifest.json` (`.config`) und den Lese-Stellen (`scripts/lib/config_reads.ps1`), nie hand-editieren. Wert ändern: `lifeagents config set <kategorie> <key> <wert>`. Der Standard steht nur im Manifest; Leser nehmen `core.fn_config_require` (fehlt die Zeile: Fehler statt Ersatzwert, Wächter `config_fallback_lint`).

## career

### career / advisor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `career_plan_stale_days` | `365` | integer >= 1 | Nach so vielen Tagen erinnert der Berater, deinen Karriereplan zu überprüfen. | packages/career/db/migrations/R__fn_advisor_review.sql |

### career / career

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `job_max_per_run` | `7` | integer >= 1 | Höchstens so viele Stellen-Treffer zeigt dir der Bot pro Lauf (weitere bleiben abrufbar). | packages/career/kern/crons/score_jobs.ts |
| `job_offer_days` | `14` | integer >= 1 | So viele Tage lang kann ein Stellen-Treffer noch in die Morgen-Nachricht kommen. | packages/career/db/migrations/R__fn_morning_due.sql |
| `job_score_threshold` | `3` | integer 1..4 | Ab dieser Passgenauigkeit (1–4) wird dir ein Stellenangebot gemeldet. | packages/career/kern/crons/score_jobs.ts |
| `job_source_adzuna` | `true` | boolean | Sucht zusätzlich bei Adzuna, inkl. StepStone-Anzeigen (true/false; braucht Zugangsdaten). | packages/career/kern/crons/score_jobs.ts |
| `job_source_bundesagentur` | `true` | boolean | Sucht Stellen bei der Bundesagentur für Arbeit (true/false). | packages/career/kern/crons/score_jobs.ts |
| `job_source_jsearch` | `true` | boolean | Sucht zusätzlich bei JSearch, inkl. LinkedIn-Stellen (true/false; braucht Zugangsdaten). | packages/career/kern/crons/score_jobs.ts |

### career / cron_enable

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `refresh_market_signals` | `true` | boolean | Schaltet die wöchentliche Stellenmarkt-Zählung (Nachfrage-Trend) ein oder aus (true/false). | packages/career/kern/crons/refresh_market_signals.ts |
| `score_jobs` | `true` | boolean | Notschalter des Stellen-Scans für alle (true/false); jede Person schaltet ihre Vorschläge selbst. | packages/career/db/migrations/R__fn_morning_due.sql<br>packages/career/kern/crons/score_jobs.ts<br>packages/career/kern/tools/record_job_match.ts |

### career / feature

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `career_onboarding_gate` | `true` | boolean | Karriere-Beratung erst nach dem Karriere-Einstieg (/onboarding) der Person (true/false). | packages/career/kern/agents/career_advisor.ts |

### career / model

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `career_advisor` | `claude-opus-latest` | text | KI-Modell für den Karriere-Berater (Gespräch, Beratung, Karriereplan). | packages/career/kern/agents/career_advisor.ts |
| `cv_extract` | `claude-sonnet-latest` | text | KI-Modell, das Fotos/PDFs von Lebensläufen ausliest. | packages/career/kern/tools/extract_cv.ts |
| `job_scorer` | `claude-sonnet-latest` | text | KI-Modell, das Stellenangebote nach Passgenauigkeit bewertet. | packages/career/kern/crons/score_jobs.ts |

### career / schedule

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `job_scan` | `15 9 * * 1-5` | cron | Zeitplan der Stellensuche (Cron; „15 9 \* \* 1-5“ = werktags 9:15 Uhr, vor der Morgen-Nachricht) | packages/career/kern/crons/score_jobs.ts |
| `refresh_market_signals` | `0 6 * * 1` | cron | Zeitplan der Stellenmarkt-Zählung (Cron; „0 6 \* \* 1“ = montags 6:00 Uhr) | packages/career/kern/crons/refresh_market_signals.ts |

## core

### core / advisor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `accepted_alert_grace_days` | `7` | integer >= 1 | So viele Tage ohne Anlass bleibt ein „bewusst so“ stehen, bevor es wegfällt. | packages/core/db/migrations/R__fn_advisor_review_read.sql |
| `button_starts_per_day` | `3` | integer >= 1 | So viele Berater-Starts per Knopf gibt es am Tag. | packages/core/db/migrations/R__fn_handle_plan_cb.sql |
| `cashflow_buffer_nudge` | `true` | boolean | Schaltet die Warnung „zu wenig Puffer am Monatsende“ ein oder aus (true/false). | packages/finance/db/migrations/R__fn_advisor_review.sql |
| `cashflow_buffer_pct` | `0.10` | number 0..1 | Warnt, wenn monatlich weniger als dieser Anteil vom Einkommen übrig bleibt (0.10 = 10 %). | packages/finance/db/migrations/R__fn_advisor_review.sql |
| `check_max_passes` | `2` | integer 1..5 | So oft liest der Berater den Plan zum Schluss höchstens durch. | packages/core/db/migrations/R__fn_advisor_check_max_passes.sql |
| `derisk_accepted_final_months` | `12` | integer >= 0 | So viele Monate vor dem Zieldatum erinnert der Berater trotz bewusstem Risiko noch einmal. | packages/finance/db/migrations/R__fn_savings_goal_derisk_status.sql |
| `derisk_stress_pct` | `30` | number 0..100 | Mit diesem Kurssturz in Prozent rechnet die Warnkarte vor, wie viel dir fehlen würde. | packages/finance/db/migrations/R__fn_savings_goal_derisk_status.sql |
| `derisk_tolerance_pp` | `10` | number 0..100 | Erst ab so vielen Prozentpunkten zu viel Depot-Geld meldet sich der Berater zum Umschichten. | packages/finance/db/migrations/R__fn_savings_goal_derisk_status.sql |
| `derisk_window_months` | `60` | integer >= 1 | So viele Monate vor dem Zieldatum rät der Berater, Depot-Geld eines Sparziels umzuschichten. | packages/finance/db/migrations/R__fn_goal_in_derisk_window.sql<br>packages/finance/db/migrations/R__fn_savings_goal_derisk_status.sql |
| `draft_hot_minutes` | `120` | integer >= 1 | So viele Minuten nach der letzten Änderung gilt ein Plan-Entwurf als laufendes Gespräch. | packages/core/db/migrations/R__fn_advisor_hot_since.sql |
| `drift_pace_pp` | `10` | number >= 0 | Ab so vielen Prozentpunkten Rückstand meldet sich ein Sparziel als „hinter Plan“. | packages/finance/db/migrations/R__fn_advisor_review.sql<br>packages/finance/db/migrations/R__fn_savings_goal_pace.sql |
| `handoff_claim_ttl_minutes` | `120` | integer 5..10080 | Nach wie vielen Minuten ein angefangener Eintrag aus dem Plan-Gespräch neu gestartet werden darf. | packages/core/db/migrations/R__fn_handoff_claim_ttl.sql |
| `plan_stale_days` | `365` | integer >= 1 | Nach so vielen Tagen erinnert der Finanzberater, deinen Finanzplan zu überprüfen. | packages/finance/db/migrations/R__fn_advisor_review.sql |
| `price_stale_days` | `7` | integer >= 1 | Ab so vielen Tagen ohne neuen Kurs gilt ein Wertpapierpreis als veraltet. | packages/finance/db/finance.tables_init.sql |
| `reminder_deadline_warn_days` | `7` | integer >= 0 | So viele Tage vor einer Frist kommt die erste Warnung. | packages/core/db/migrations/R__fn_plan_sync.sql |
| `resume_first_days` | `4` | integer >= 1 | Nach so vielen Tagen Pause erinnert der Bot an eine angefangene Beratung. | packages/core/db/migrations/R__fn_advisor_resume_due.sql |
| `resume_last_days` | `14` | integer >= 1 | Nach so vielen Tagen Pause kommt die letzte Erinnerung an eine Beratung. | packages/core/db/migrations/R__fn_advisor_resume_due.sql<br>packages/core/db/migrations/R__fn_get_next_step.sql |
| `resume_rearm_days` | `14` | integer >= 1 | So viele Tage nach der letzten Erinnerung darf eine neue Pause wieder erinnert werden. | packages/core/db/migrations/R__fn_advisor_resume_due.sql |
| `review_block_max_items` | `15` | integer 1..50 | So viele Punkte der täglichen Prüfung sieht der Berater höchstens auf einmal. | packages/core/db/migrations/R__fn_advisor_review_block.sql |
| `risk_profile_stale_days` | `365` | integer >= 1 | Nach so vielen Tagen erinnert der Berater, deine Risiko-Einstellung neu zu prüfen. | packages/finance/db/migrations/R__fn_advisor_review.sql |
| `rollout_draft_stale_days` | `30` | integer >= 0 | Bis zu diesem Alter hält ein offener Entwurf die Schritte zurück. | packages/core/db/migrations/R__fn_advisor_pins.sql<br>packages/core/db/migrations/R__fn_advisor_resume_due.sql<br>packages/core/db/migrations/R__fn_get_next_step.sql<br>packages/core/db/migrations/R__fn_plan_rollout_next.sql |
| `rollout_gap_hours` | `20` | integer >= 0 | Mindestabstand vor dem Schluss-Schritt in Stunden. | packages/core/db/migrations/R__fn_plan_rollout_next.sql |
| `rollout_wait_days` | `7` | integer >= 0 | So viele Tage wartet die Abfolge auf einen offenen Schritt. | packages/core/db/migrations/R__fn_plan_rollout_next.sql<br>packages/finance/db/migrations/R__fn_plan_rollout.sql |
| `savings_squeeze_nudge` | `true` | boolean | Warnt, wenn das Sparen dein Girokonto leerzieht (true/false). | packages/finance/db/migrations/R__fn_advisor_review.sql |
| `tax_year_nudge` | `true` | boolean | Erinnert einmal im Jahr, Steuerwerte (z. B. Freistellungsauftrag) zu prüfen (true/false). | packages/finance/db/migrations/R__fn_advisor_review.sql |

### core / api

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `core_version` | `0.4.0` | text (verwaltet: system) | Interne Versionsnummer der Paket-Schnittstelle – nicht ändern (setzt jedes Update neu). | packages/core/db/migrations/R__fn_core_api_version.sql<br>packages/core/db/migrations/R__fn_pkg_check_deps.sql |

### core / app

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `action_max_age_s` | `300` | integer 60..3600 | So lange nach dem Öffnen der Übersicht kann man dort ein Konto-Zeichen ändern (Sekunden). | packages/core/db/migrations/R__fn_app_screen.sql |
| `audience` | `household` | text | Wer die Übersicht-App öffnen darf: owner (nur du) oder household (die ganze Familie). | packages/core/db/migrations/R__fn_app_screen.sql<br>provisioning/lib/telegram_cli.sh |
| `enabled` | `true` | boolean | Hauptschalter der Übersicht-App im Telegram-Menü (true/false). | packages/core/db/migrations/R__fn_app_screen.sql<br>provisioning/lib/telegram_cli.sh |
| `init_data_max_age_s` | `3600` | integer 60..86400 | So viele Sekunden bleibt eine geöffnete Übersicht gültig, danach neu öffnen. | packages/core/db/migrations/R__fn_app_verify_init_data.sql |

### core / cards

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `confirm_budget_ms` | `8000` | integer 2000..20000 | So lange (Millisekunden) wartet eine Bestätigungs-Karte auf ihr Bild, danach kommt die Text-Fassung. | provisioning/kern/src/pictures.ts |
| `confirm_keep_days` | `7` | integer 1..90 | So viele Tage merkt sich der Bot abgelaufene Bestätigungs-Karten. | packages/core/db/migrations/R__fn_claim_hitl_unchanged.sql<br>packages/core/db/migrations/R__fn_open_hitl_card.sql |
| `confirm_picture` | `true` | text | Bestätigungs-Karten als Bild (true) oder als Text (false). | provisioning/kern/src/pictures.ts |
| `list_max_rows` | `7` | integer 2..7 | Höchstens so viele Einträge stehen in einem Listen-Bild. | packages/core/kern/lib/list_picture.ts<br>packages/finance/db/migrations/R__fn_card_bill_ask.sql<br>packages/finance/db/migrations/R__fn_docs_due_message.sql<br>packages/finance/db/migrations/R__fn_queue_card_bill.sql<br>packages/finance/db/migrations/R__fn_queue_recurring_group.sql<br>packages/finance/db/migrations/R__fn_reconcile_open_due_names.sql |
| `list_min_rows` | `2` | integer 2..7 | Ab so vielen Einträgen kommt eine Liste als Bild, darunter als Text. | packages/core/kern/lib/list_picture.ts<br>packages/finance/db/migrations/R__fn_queue_recurring_group.sql |
| `max_images` | `4` | integer 1..4 | Höchstens so viele Bilder je Liste oder Bestätigungs-Karte, sonst kommt sie als Text. | packages/core/kern/lib/list_picture.ts<br>provisioning/kern/src/pictures.ts |
| `paint_budget_ms` | `20000` | integer 2000..60000 | So lange (Millisekunden) wartet der Bot auf die Bild-Karten, danach kommt die Text-Fassung. | provisioning/kern/src/pictures.ts |
| `theme` | `light` | text | Farbe der Bild-Karten im Chat (Listen, Erinnerungen): light (hell) oder dark (dunkel). | provisioning/kern/src/pictures.ts |

### core / cost

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `cold_start_min_tokens` | `20000` | integer >= 1000 | Ab so vielen neu geschriebenen Cache-Tokens zählt die Kostenübersicht eine Anfrage als Kaltstart. | packages/core/db/migrations/R__fn_get_llm_cost_report.sql |
| `display_currency` | `EUR` | text | Zweite Währung neben dem Dollar in der Kostenübersicht (Währungscode, z. B. EUR; leer = nur Dollar). | packages/core/db/migrations/R__fn_get_llm_cost_report.sql |

### core / cron_enable

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `advisor_resume` | `true` | boolean | Notschalter der Beratungs-Erinnerung für alle (true/false); jede Person schaltet ihre per Knopf. | packages/core/db/migrations/R__fn_advisor_resume_due.sql<br>packages/core/db/migrations/R__fn_get_next_step.sql<br>packages/core/db/migrations/R__fn_open_items.sql |
| `backup_telegram_copy` | `true` | boolean | Neueste Sicherung als angeheftete Kopie in deinem Telegram-Chat (true/false). | provisioning/lib/backup_cli.sh |
| `drift_check` | `false` | boolean | Schaltet die Plan-Hinweise in der Morgen-Nachricht ein oder aus (true/false). | packages/core/db/migrations/R__fn_advisor_hint_due.sql<br>packages/core/db/migrations/R__fn_plan_rollout_next.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `learn_context` | `false` | boolean | Schaltet die täglichen Merk-Vorschläge aus deinen Chats ein oder aus (true/false). | packages/core/db/migrations/R__fn_learn_list.sql<br>packages/core/db/migrations/R__fn_onboarding_progress_event.sql<br>packages/core/kern/crons/learn_context.ts |
| `onboarding_nudge` | `true` | boolean | Notschalter der Einrichtungs-Erinnerung für alle (true/false); jede Person schaltet ihre per Knopf. | packages/core/db/migrations/R__fn_onboarding_nudges_due.sql |
| `plan_news` | `true` | boolean | Notschalter der Plan-Nachrichten an Erwachsene (true/false); jede Person schaltet ihre per Knopf. | packages/core/db/migrations/R__fn_plan_adult_recipients.sql |
| `plan_review` | `false` | boolean | Schaltet den regelmäßigen Plan-Rückblick ein oder aus (true/false). | packages/core/db/migrations/R__fn_plan_rollout_next.sql<br>packages/core/kern/crons/review.ts |
| `plan_rollout` | `true` | boolean | Schaltet die geführten Schritte nach dem Veröffentlichen ein oder aus. | packages/core/db/migrations/R__fn_open_items.sql<br>packages/core/db/migrations/R__fn_plan_rollout_claim.sql<br>packages/core/db/migrations/R__fn_plan_rollout_due.sql<br>packages/finance/db/migrations/R__fn_bank_todos.sql |

### core / feature

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `monitor_triggers` | `true` | boolean | Hauptschalter für alle Wert-Beobachtungen, z. B. Kurs-Alarme (true/false). | packages/core/kern/crons/check_triggers.ts |
| `update_check` | `true` | boolean | Regelmäßig nach neuen Versionen schauen und dir eine Update-Karte schicken (true/false). | packages/core/db/migrations/R__fn_release_card.sql<br>provisioning/lib/update_runner.sh |

### core / general

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `docs_base_url` | `https://dennisbaerlin.github.io/n8n-life-agents/docs` | text (verwaltet: system) | Adresse der Doku-Seiten, die Chat-Texte verlinken – nicht ändern. | packages/core/db/migrations/R__fn_ui_texts.sql |
| `morning_note_quiet_days` | `7` | integer 1..60 | So viele Tage nennt der Bot dieselbe Störung oder dieselben offenen Zinsen nicht noch einmal. | packages/core/db/migrations/R__fn_advisor_hint_due.sql<br>packages/core/db/migrations/R__fn_morning_note.sql<br>packages/core/db/migrations/R__fn_plan_rollout_due.sql<br>packages/finance/db/migrations/R__fn_interest_morning.sql<br>packages/finance/db/migrations/R__fn_price_gap_morning.sql |
| `morning_quiet_minutes` | `30` | integer 5..55 | So viele Minuten muss der Chat ruhig sein, bevor die Morgen-Nachricht kommt. | packages/core/db/migrations/R__fn_chat_quiet.sql |
| `morning_retry_minutes` | `30` | integer 10..240 | Nach so vielen Minuten versucht der Bot eine Morgen-Nachricht erneut, deren Versand abgebrochen ist. | packages/core/db/migrations/R__fn_morning_reserve.sql |
| `proactive_age_days` | `3` | integer 1..7 | Nach so vielen Tagen Warten kommt eine zurückgestellte Nachricht auf jeden Fall. | packages/core/db/migrations/R__fn_proactive_has_room.sql |
| `proactive_daily_max` | `2` | integer 0..20 | So viele normale Nachrichten schickt der Bot höchstens von sich aus am Tag. | packages/core/db/migrations/R__fn_proactive_has_room.sql |
| `proactive_pause_days` | `14` | integer 1..90 | So viele Tage dauert eine Pause der Erinnerungen. | packages/core/db/migrations/R__fn_set_proactive_pause.sql<br>provisioning/kern/src/ingress/menus/reminders.ts |
| `reminders_from` | `10` | integer 0..23 | Ab dieser Uhrzeit (volle Stunde) schickt der Bot Erinnerungen, die nicht eilen. | packages/core/db/migrations/R__fn_create_monitor_trigger.sql<br>packages/core/db/migrations/R__fn_in_reminder_window.sql<br>provisioning/kern/src/ingress/menus/reminders.ts |
| `reminders_until` | `20` | integer 1..24 | Ab dieser Uhrzeit (volle Stunde) schickt der Bot keine Erinnerungen mehr, die nicht eilen. | packages/core/db/migrations/R__fn_create_monitor_trigger.sql<br>packages/core/db/migrations/R__fn_in_reminder_window.sql<br>provisioning/kern/src/ingress/menus/reminders.ts |

### core / learn_context

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `daily_cap` | `3` | integer >= 0 | Höchstens so viele neue Merk-Vorschläge am Tag. | packages/core/db/migrations/R__fn_record_learn_candidates.sql |
| `expiry_days` | `7` | integer >= 1 | Nach so vielen Tagen verfällt ein unbeantworteter Merk-Vorschlag. | packages/core/db/migrations/R__fn_record_learn_candidates.sql |

### core / model

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `advisor_review` | `claude-haiku-latest` | text | KI-Modell für den Text des Plan-Rückblicks. | packages/core/kern/crons/review.ts |
| `guide` | `claude-sonnet-latest` | text | KI-Modell für freie Fragen zum System und die Einrichtung im Gespräch (/help läuft ohne KI). | packages/core/kern/agents/guide.ts |
| `learn_context` | `claude-sonnet-latest` | text | KI-Modell, das aus deinen Chats Merk-Vorschläge für den Haushalt herausliest. | packages/core/kern/crons/learn_context.ts |
| `monitor` | `claude-sonnet-latest` | text | KI-Modell für den Beobachtungs-Assistenten (Kurs-Alarme anlegen und pflegen). | packages/core/kern/agents/monitor.ts |
| `monitor_acquisition` | `claude-sonnet-latest` | text | KI-Modell, das beobachtete Werte im Web nachschlägt. | packages/core/kern/crons/check_triggers.ts<br>packages/core/kern/tools/create_monitor_trigger.ts<br>packages/core/kern/tools/set_monitor_trigger.ts |
| `orchestrator` | `claude-haiku-latest` | text | KI-Modell, das jede Nachricht an den passenden Assistenten weiterleitet. | packages/core/kern/lib/llm_probe.ts<br>provisioning/kern/src/ingress/router.ts |
| `panel_a` | `claude-sonnet-latest` | text | Erstes KI-Modell der Zweitmeinungs-Runde. | packages/core/kern/tools/expert_panel.ts |
| `panel_b` | `claude-opus-latest` | text | Zweites KI-Modell der Zweitmeinungs-Runde, stärkeres Modell. | packages/core/kern/tools/expert_panel.ts |
| `web_search` | `claude-sonnet-latest` | text | KI-Modell für die Websuche der Assistenten (kostet ca. 10 $ je 1.000 Suchen). | packages/core/kern/lib/search_web.ts |

### core / monitor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `fail_alert_streak` | `3` | integer >= 1 | Nach so vielen Fehlversuchen in Folge meldet eine Beobachtung ein Problem. | packages/core/db/migrations/R__fn_monitor_evaluate.sql |
| `unsent_retry_days` | `3` | integer >= 0 | So viele Tage nach dem Termin wird eine nicht zugestellte Erinnerung noch erneut versucht. | packages/core/db/migrations/R__fn_monitor_reset_unsent.sql |

### core / next_step

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `offer_max_repeats` | `3` | integer 0..20 | Derselbe Vorschlag höchstens so oft ohne Tipp, dann Ruhe (0 = ohne Grenze). | packages/core/db/migrations/R__fn_next_step_offer_keys.sql |
| `offer_per_day` | `1` | integer 0..20 | Vorschlag mit Knopf beim Gruß höchstens so oft am Tag (0 = ohne Grenze). | packages/core/db/migrations/R__fn_next_step_offer_keys.sql |

### core / persona

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `reactions_enabled` | `true` | boolean | Emoji-Reaktionen an Nachrichten setzen (true/false). | packages/core/db/migrations/R__fn_claim_reaction.sql |
| `sticker_cooldown_hours` | `4` | integer 0..168 | Höchstens ein Sticker je Person in so vielen Stunden (0 = ohne Pause). | packages/core/db/migrations/R__fn_claim_persona_sticker.sql |
| `stickers_enabled` | `true` | boolean | Gezeichnete Sticker vor manchen Antworten schicken (true/false). | packages/core/db/migrations/R__fn_claim_persona_sticker.sql |

### core / runtime

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `burst_gap_ms` | `1500` | integer >= 1 | Nachrichten, die höchstens so viele Millisekunden auseinander ankommen, werden zusammen beantwortet. | packages/core/db/migrations/R__fn_claim_update.sql |
| `burst_max_ms` | `5000` | integer >= 1 | Nach so vielen Millisekunden antwortet der neue Dienst, auch wenn weiter Nachrichten kommen. | packages/core/db/migrations/R__fn_claim_update.sql |
| `burst_quiet_ms` | `1000` | integer >= 1 | So viele Millisekunden Ruhe wartet der neue Dienst nach der letzten Nachricht, bevor er antwortet. | packages/core/db/migrations/R__fn_claim_update.sql |
| `burst_sent_gap_s` | `3` | integer >= 1 | Mehr als so viele Sekunden auseinander geschriebene Nachrichten werden einzeln beantwortet. | packages/core/db/migrations/R__fn_claim_update.sql |
| `failed_window_s` | `86400` | integer >= 3600 | So viele Sekunden zurück zählt der Zustandsbericht gescheiterte Läufe des neuen Dienstes. | packages/core/db/migrations/R__fn_kern_status.sql |
| `run_content_days` | `14` | integer >= 1 | Nach so vielen Tagen werden Inhalte beendeter Läufe geleert und fertige Zeitplan-Läufe gelöscht. | packages/core/db/migrations/R__fn_run_prune.sql |
| `schedule_valid_s` | `120` | integer >= 1 | So viele Sekunden nach der geplanten Zeit startet eine Aufgabe noch; danach fällt sie aus. | packages/core/db/migrations/R__fn_schedule_claim.sql |
| `uncollected_after_s` | `90` | integer 60..600 | So viele Sekunden wartet der Dienst, bevor er eine liegen gebliebene Antwort selbst schickt. | packages/core/db/migrations/R__fn_run_collect.sql |
| `uncollected_until_s` | `3600` | integer 900..86400 | Bis so viele Sekunden nach dem Ende schickt der neue Dienst eine liegen gebliebene Antwort noch. | packages/core/db/migrations/R__fn_run_collect.sql |
| `update_attempts` | `3` | integer >= 1 | So oft beginnt der neue Dienst eine Nachricht, bevor er sie nach Abstürzen aufgibt. | packages/core/db/migrations/R__fn_recover_updates.sql |
| `update_keep_days` | `2` | integer 1..6 | Nach so vielen Tagen wird der Vermerk über eine erledigte Nachricht gelöscht. | packages/core/db/migrations/R__fn_chat_quiet.sql<br>packages/core/db/migrations/R__fn_prune_updates.sql |

### core / schedule

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `heartbeat_watch` | `*/10 * * * *` | cron | Wie oft der Wächter den Hintergrund-Teil prüft (Cron; „\*/10 \* \* \* \*“ = alle 10 Minuten) | packages/core/kern/crons/heartbeat_watch.ts |
| `learn_scan` | `20 9 * * *` | cron | Suche nach Merk-Vorschlägen (Cron; „20 9 \* \* \*“ = täglich 9:20 Uhr, vor der Morgen-Nachricht) | packages/core/kern/crons/learn_context.ts |
| `llm_probe` | `*/2 * * * *` | cron | Wie oft der Bot in einer KI-Pause nachschaut (Cron; „\*/2 \* \* \* \*“ = alle 2 Minuten) | packages/core/kern/crons/llm_probe.ts |
| `monitor_triggers` | `10 * * * *` | cron | Grundtakt der Beobachtungs-Prüfung (Cron; „10 \* \* \* \*“ = stündlich zur Minute 10) | packages/core/kern/crons/check_triggers.ts |
| `morning` | `*/15 10-19 * * *` | cron | Zeitplan der gemeinsamen Morgen-Nachricht (Cron-Ausdruck). | packages/core/kern/crons/morning.ts |
| `plan_review` | `5 10 1 1,4,7,10 *` | cron | Zeitplan des Plan-Rückblicks (Cron; „5 10 1 1,4,7,10 \*“ = quartalsweise am 1., 10:05) | packages/core/kern/crons/review.ts |

### core / telegram

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `bot_username` | `your_bot` | text (verwaltet: instance) | Name deines Telegram-Bots (ohne @) – für Einladungs-Links an Haushaltsmitglieder. | packages/core/db/migrations/R__fn_app_bot_username.sql |

### core / transcription

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `provider` | `google` | text | Dienst, der Sprachnachrichten in Text umwandelt (nur google). | provisioning/kern/src/media/voice.ts |

### core / watch

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `backup_notify_quiet_s` | `72000` | integer >= 3600 | Kam eine Sicherungs-Meldung in so vielen Sekunden, schweigt der Wächter dazu. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `backup_s` | `93600` | integer >= 600 | Nach so vielen Sekunden ohne Lauf der täglichen Sicherung meldet sich der Bot. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `check_s` | `43200` | integer >= 600 | Nach so vielen Sekunden ohne erfolgreiche Update-Prüfung meldet sich der Bot. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `gap_s` | `1800` | integer >= 120 | Längere Pausen des Wächters (Sekunden) zählen nicht, z. B. ein zugeklappter Rechner. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `lookback_s` | `82800` | integer >= 3600 | War der Bot länger als so viele Sekunden weg, sagt er danach einmal Bescheid. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `loop_s` | `900` | integer >= 60 | Nach so vielen Sekunden ohne Lebenszeichen der Update-Schleife meldet sich der Bot. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `not_release_s` | `3600` | integer >= 60 | So lange darf die Version unbekannt sein, bevor der Bot es meldet (Sekunden). | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `repeat_first_s` | `86400` | integer >= 3600 | Nach so vielen Sekunden kommt die erste Erinnerung (Standard ein Tag). | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `repeat_s` | `604800` | integer >= 3600 | Danach erinnert der Bot in diesem Abstand (Sekunden, Standard eine Woche). | packages/core/db/migrations/R__fn_heartbeat_claim.sql |
| `step_cap_s` | `600` | integer >= 60 | So viele Sekunden zählt ein Lauf des Wächters höchstens. | packages/core/db/migrations/R__fn_heartbeat_claim.sql |

## estate

### estate / advisor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `estate_review_days` | `365` | integer >= 1 | Nach so vielen Tagen erinnert der Berater, die Angaben im Notfall-Register zu prüfen. | packages/estate/db/migrations/R__fn_advisor_review.sql |

### estate / cron_enable

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `remind_case_tasks` | `true` | boolean | Schaltet die Fristen-Erinnerung im Todes- oder Vorsorgefall ein oder aus (true/false). | packages/estate/kern/crons/remind_case_tasks.ts |
| `review_register` | `true` | boolean | Schaltet die Hinweise zum Notfall-Register ein oder aus (true/false). | packages/estate/db/migrations/R__fn_morning_due.sql<br>packages/estate/db/migrations/R__fn_open_items.sql |

### estate / general

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `bundesland` | (leer) | text | Euer Bundesland – nötig, um Fristen mit Feiertagen richtig zu berechnen (z. B. bayern). | packages/estate/db/migrations/R__fn_preview_case.sql |

### estate / model

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `estate_advisor` | `claude-opus-latest` | text | KI-Modell für den Nachlass- und Vorsorge-Berater. | packages/estate/kern/agents/estate_advisor.ts |

### estate / schedule

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `remind_case_tasks` | `0 10 * * *` | cron | Zeitplan der Fristen-Erinnerung im Ernstfall (Cron; „0 10 \* \* \*“ = täglich 10:00 Uhr) | packages/estate/kern/crons/remind_case_tasks.ts |

## finance

### finance / advisor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `final_check_required` | `true` | boolean | Vor dem Veröffentlichen prüft der Berater den ganzen Plan auf Widersprüche und Lücken (true/false). | packages/core/db/migrations/R__fn_advisor_publish_plan.sql |
| `handoff_urgent_days` | `30` | integer 1..365 | Bis so viele Tage voraus gilt eine Konto-Warnung im Plan-Gespräch als dringend. | packages/finance/db/migrations/R__fn_warning_due_soon.sql |
| `plan_sync_required` | `true` | boolean | Beim Veröffentlichen müssen die Erinnerungen des Plans mitgegeben werden. | packages/core/db/migrations/R__fn_advisor_progress.sql<br>packages/core/db/migrations/R__fn_advisor_publish_plan.sql<br>packages/core/db/migrations/R__fn_plan_rollout_next.sql |
| `topic_max_chars` | `900` | integer 300..3500 | So viele Zeichen darf ein Thema im Finanzplan höchstens haben (900 ≈ eine Handyseite). | packages/core/db/migrations/R__fn_advisor_save_section.sql |

### finance / cron_enable

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `networth_snapshot` | `true` | boolean | Schaltet das tägliche Festhalten des Vermögensstands ein oder aus (true/false). | packages/finance/kern/crons/networth_snapshot.ts |
| `reconcile_accounts` | `true` | boolean | Schaltet die Monats-Check-Erinnerung (Kontoauszug schicken) ein oder aus (true/false). | packages/finance/db/migrations/R__fn_morning_due.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `refresh_fx_rates` | `true` | boolean | Schaltet den täglichen Wechselkurs-Abruf ein oder aus (true/false). | packages/finance/db/migrations/R__fn_fx_feed_gap.sql<br>packages/finance/kern/crons/refresh_fx_rates.ts |
| `refresh_market_prices` | `true` | boolean | Schaltet den täglichen Wertpapierkurs-Abruf ein oder aus (true/false). | packages/finance/kern/crons/refresh_market_prices.ts |
| `remind_account_short` | `true` | boolean | Meldung, dass auf einem Konto das Geld voraussichtlich knapp wird. | packages/finance/kern/crons/remind_account_short.ts |
| `remind_balance_order` | `true` | boolean | Fragen, ob der Dauerauftrag zum Ausgleich geändert oder eingerichtet werden soll. | packages/finance/db/migrations/R__fn_balance_order_morning.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `remind_bank_end` | `true` | boolean | Schaltet die Bank-Erinnerung an den Owner (beendete Aufträge) ein oder aus (true/false). | packages/finance/db/migrations/R__fn_bank_end_reminders.sql<br>packages/finance/db/migrations/R__fn_set_savings_plan.sql |
| `remind_bank_end_person` | `true` | boolean | Schaltet die Bank-Erinnerung an die Mitglieder für alle ein oder aus (true/false). | packages/finance/db/migrations/R__fn_bank_end_reminders.sql |
| `remind_bank_todo` | `true` | boolean | Bank-Zettel an den Haushalts-Inhaber. | packages/finance/db/migrations/R__fn_bank_todos.sql<br>packages/finance/db/migrations/R__fn_handle_bank_todo_cb.sql |
| `remind_bank_todo_person` | `true` | boolean | Bank-Zettel an erwachsene Mitglieder. | packages/finance/db/migrations/R__fn_bank_todos.sql<br>packages/finance/db/migrations/R__fn_handle_bank_todo_cb.sql |
| `remind_debit_day` | `true` | boolean | Fragen, ob sich der Bot einen neuen Abbuchungstag merken soll. | packages/finance/db/migrations/R__fn_debit_day_morning.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `remind_interest` | `true` | boolean | Schaltet die Erinnerung an Zinsgutschriften ein oder aus (true/false). | packages/finance/db/migrations/R__fn_interest_morning.sql<br>packages/finance/db/migrations/R__fn_open_items.sql<br>packages/finance/kern/crons/remind_interest.ts |
| `remind_loan_end` | `true` | boolean | Schaltet die Kredit-Erinnerung (Kredit läuft aus) ein oder aus (true/false). | packages/finance/db/migrations/R__fn_loan_end_morning.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `remind_missing_prices` | `true` | boolean | Schaltet den Kurs-Check (fehlende Wertpapierkurse melden) ein oder aus (true/false). | packages/finance/db/migrations/R__fn_price_gap_morning.sql |
| `remind_pension_statement` | `true` | boolean | Schaltet die Renten-Check-Erinnerung (Renteninformation schicken) ein oder aus (true/false). | packages/finance/db/migrations/R__fn_morning_due.sql<br>packages/finance/db/migrations/R__fn_open_items.sql |
| `remind_price_up` | `true` | boolean | Meldungen, dass eine regelmäßige Zahlung teurer geworden ist. | packages/finance/db/migrations/R__fn_open_items.sql<br>packages/finance/db/migrations/R__fn_price_up_morning.sql |
| `remind_tax_objection` | `true` | boolean | Schaltet die Erinnerung an die Einspruchsfrist eines Steuerbescheids ein oder aus (true/false). | packages/finance/kern/crons/remind_tax_objection.ts |

### finance / feature

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `onboarding_gate` | `true` | boolean | Finanzberatung erst nach abgeschlossenem Einstieg (/onboarding) (true/false). | packages/finance/kern/agents/finance_advisor.ts |

### finance / finance

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `account_short_quiet_days` | `5` | integer >= 1 | Lief „Konto wird knapp“ so viele Tage nicht, wird ein schon gemeldetes Konto erneut gemeldet. | packages/finance/db/migrations/R__fn_account_short_due.sql |
| `app_calendar_months` | `2` | integer 1..12 | Wie viele Monate der Kalender je Konto in der Übersicht zeigt (der laufende Monat zählt mit). | packages/finance/db/migrations/R__fn_app_account_calendar.sql |
| `app_history_days` | `365` | integer 14..3650 | Wie viele Tage zurück die Linie „Verlauf“ auf der Startseite der Übersicht höchstens reicht. | packages/finance/db/migrations/R__fn_app_networth_history.sql |
| `app_history_min_days` | `14` | integer 1..365 | Ab so vielen Tagen mit festgehaltenem Vermögen zeigt die Startseite der Übersicht den Verlauf. | packages/finance/db/migrations/R__fn_app_networth_history.sql |
| `balance_order_buffer` | `50` | number >= 0 | Puffer im Monat, den der Dauerauftrag zum Ausgleich über die Zahlungen hinaus bringen soll. | packages/finance/db/migrations/R__fn_balance_order_card.sql<br>packages/finance/db/migrations/R__fn_balance_order_need.sql |
| `balance_order_lead_days` | `3` | integer 0..27 | So viele Tage vor der nächsten Ausführung schlägt der Bot eine Änderung am Dauerauftrag noch vor. | packages/finance/db/migrations/R__fn_balance_order_findings.sql |
| `balance_order_max_accounts` | `6` | integer 1..20 | So viele Konten stehen höchstens zur Wahl, wenn ein Dauerauftrag zum Ausgleich fehlt. | packages/finance/db/migrations/R__fn_balance_order_card.sql |
| `balance_order_step` | `50` | number >= 1 | Auf so volle Beträge rundet der Bot einen Dauerauftrag zum Ausgleich auf. | packages/finance/db/migrations/R__fn_balance_order_card.sql<br>packages/finance/db/migrations/R__fn_balance_order_findings.sql |
| `balance_order_wait_days` | `14` | integer >= 0 | So viele Tage wartet die Frage zum Dauerauftrag auf eine andere offene Frage zum selben Konto. | packages/finance/db/migrations/R__fn_balance_order_changes.sql |
| `bank_todo_lead_days` | `2` | integer 0..6 | So viele Tage vor „Gilt ab“ fragt der Bot beim Bank-Zettel spätestens nach. | packages/finance/db/migrations/R__fn_bank_todo_ask_days.sql |
| `bank_todo_nudge_days` | `7,21` | string | Nach so vielen Tagen fragt der Bot beim Bank-Zettel nach. | packages/finance/db/migrations/R__fn_advisor_review.sql<br>packages/finance/db/migrations/R__fn_bank_todo_ask_days.sql<br>packages/finance/db/migrations/R__fn_bank_todos.sql |
| `card_payment_open_days` | `70` | integer 31..180 | Wie viele Tage eine Zahlung über die Kreditkarte auf die Abrechnung wartet. | packages/finance/db/migrations/R__fn_account_planned_flows.sql<br>packages/finance/db/migrations/R__fn_advisor_review.sql<br>packages/finance/db/migrations/R__fn_prompt_answer_card_bill.sql<br>packages/finance/db/migrations/R__fn_statement_card_bill.sql |
| `cash_tracking_declined` | `false` | boolean | Bar-Einkäufe nicht eintragen; der Bot fragt beim nächsten Bar-Einkauf kurz nach. | packages/finance/db/migrations/R__fn_cash_route.sql |
| `corporate_action_repeat_days` | `14` | integer >= 0 | Innerhalb so vieler Tage bucht der Bot denselben Aktiensplit kein zweites Mal. | packages/finance/db/finance.tables_init.sql<br>packages/finance/db/migrations/R__fn_corporate_action_guard.sql<br>packages/finance/db/migrations/R__fn_statement_corporate.sql |
| `corporate_action_same_ratio_days` | `180` | integer >= 0 | Steht derselbe Aktiensplit in zwei Depots, gelten so viele Tage Abstand noch als ein und derselbe. | packages/finance/db/finance.tables_init.sql |
| `coverage_buffer_eur` | `250` | number >= 0 | Puffer in Euro, unter den der vorausgesagte Kontostand nicht fallen soll. | packages/finance/db/migrations/R__fn_account_outlook.sql |
| `debit_day_tolerance_days` | `3` | integer 0..27 | Ab mehr Tagen Abstand zum geplanten Tag zählt eine Abbuchung als neuer Abbuchungstag. | packages/finance/db/migrations/R__fn_debit_day_changes.sql |
| `depot_cover_warn_pct` | `10` | number 0..100 | Ab wie viel Prozent Kursminus unter dem Ziel-Geld ein Depot gelb wird (darunter grau). | packages/finance/db/migrations/R__fn_depot_cover_state.sql |
| `docs_ask_gap_days` | `7` | integer 1..28 | So viele Tage liegen mindestens zwischen zwei Bitten um Kontoauszüge. | packages/finance/db/migrations/R__fn_morning_due.sql |
| `everyday_list_eur` | `100` | number >= 1 | Ab welchem Betrag eine Ausgabe aus dem Kontoauszug einzeln gespeichert und gezeigt wird | packages/finance/db/migrations/R__fn_statement_expenses.sql |
| `everyday_min_months` | `2` | integer 1..12 | Ab wie vielen Monaten Kontoauszügen der Assistent die Alltagsausgaben eines Kontos schätzt. | packages/finance/db/migrations/R__fn_account_everyday_basis.sql<br>packages/finance/db/migrations/R__fn_account_everyday_per_day.sql<br>packages/finance/db/migrations/R__fn_app_screen_accounts.sql |
| `everyday_oneoff_eur` | `250` | number >= 1 | Ab welchem Einzelbetrag eine Ausgabe als einmalig gilt (zählt nicht zu den Alltagsausgaben). | packages/finance/db/migrations/R__fn_statement_expenses.sql<br>packages/finance/db/migrations/R__fn_statement_prepare.sql |
| `everyday_window_months` | `6` | integer 1..24 | Aus wie vielen der letzten Monate die Alltagsausgaben geschätzt werden (bis dahin „vorläufig“). | packages/finance/db/migrations/R__fn_account_everyday_basis.sql<br>packages/finance/db/migrations/R__fn_account_everyday_per_day.sql<br>packages/finance/db/migrations/R__fn_advisor_review.sql |
| `fixed_rate_warn_months` | `12` | integer 1..120 | Wie viele Monate vor Ende der Zinsbindung die Übersicht warnt. | packages/finance/db/migrations/R__fn_loan_fixed_rate_warn.sql |
| `funding_alert_months` | `3` | integer 1..24 | Ab wie vielen Monaten bis zur Lücke die Übersicht rot warnt. | packages/finance/db/migrations/R__fn_account_funding.sql |
| `funding_horizon_months` | `24` | integer 1..120 | Wie viele Monate voraus die Übersicht prüft, ob das Geld für Sparpläne und Daueraufträge reicht. | packages/finance/db/migrations/R__fn_account_funding.sql |
| `fx_feed_alert_days` | `2` | integer >= 1 | Ab so vielen Tagen ohne neue Wechselkurse meldet der Bot den Ausfall. | packages/finance/db/migrations/R__fn_fx_feed_gap.sql |
| `fx_stale_days` | `7` | integer >= 1 | Ab so vielen Tagen ohne neuen Wechselkurs gilt er als veraltet; der Finanzberater weist darauf hin. | packages/finance/db/migrations/R__fn_advisor_fx_alerts.sql<br>packages/finance/db/migrations/R__fn_fx_rate_status.sql |
| `loan_end_last_differs_pct` | `10` | integer 1..50 | Ab wie viel Prozent weniger die Kredit-Erinnerung die kleinere letzte Rate nennt. | packages/finance/db/migrations/R__fn_loan_runoff.sql |
| `loan_end_max_fields` | `8` | integer 1..8 | Wie viele Kästchen die Kredit-Erinnerung höchstens zeigt (eine Handy-Zeile). | packages/finance/db/migrations/R__fn_loan_runoff.sql |
| `loan_end_notice_months` | `2` | integer 1..12 | Wie viele Monate vor der letzten Kreditrate der Bot Bescheid gibt. | packages/finance/db/migrations/R__fn_loan_end_due.sql |
| `maintenance_rate_from22_eur_m2` | `14.58` | number >= 0 | Instandhaltung je m² und Jahr für Gebäude ab 22 Jahren (II. BV, Stand 2026). | packages/finance/db/finance.tables_init.sql |
| `maintenance_rate_from32_eur_m2` | `18.62` | number >= 0 | Instandhaltung je m² und Jahr für Gebäude ab 32 Jahren (II. BV, Stand 2026). | packages/finance/db/finance.tables_init.sql |
| `maintenance_rate_under22_eur_m2` | `11.50` | number >= 0 | Instandhaltung je m² und Jahr für Gebäude unter 22 Jahren (II. BV, Stand 2026). | packages/finance/db/finance.tables_init.sql |
| `manual_rate_far_pct` | `20` | number >= 1 | Ab so viel Prozent Abstand zum letzten Kurs bittet die Karte, einen Hand-Kurs zu prüfen. | packages/finance/db/migrations/R__fn_set_manual_fx_rate.sql |
| `manual_rate_stale_days` | `30` | integer >= 1 | Ab so vielen Tagen gilt ein von Hand eingetragener Kurs als veraltet. | packages/finance/db/finance.tables_init.sql<br>packages/finance/db/migrations/R__fn_advisor_fx_alerts.sql<br>packages/finance/db/migrations/R__fn_fx_rate_status.sql |
| `pension_ask_day` | `5` | integer 1..28 | Ab diesem Tag im Monat bittet der Bot um fehlende Renteninformationen. | packages/finance/db/migrations/R__fn_morning_due.sql |
| `recurring_amount_tolerance_pct` | `7.5` | number 0.1..50 | Bis zu so viel Prozent Abweichung gilt ein Betrag als derselbe Dauerauftrag. | packages/finance/db/migrations/R__fn_amount_within_tolerance.sql |
| `returned_payment_days` | `14` | integer 1..60 | Wie viele Tage nach der Abbuchung eine Rückgabe (Rücklastschrift) noch erkannt wird. | packages/finance/db/migrations/R__fn_statement_returned.sql |
| `returned_payment_open_days` | `60` | integer 14..180 | Wie viele Tage eine zurückgegebene Zahlung offen bleibt. | packages/finance/db/migrations/R__fn_statement_link_savings.sql<br>packages/finance/db/migrations/R__fn_statement_returned.sql |
| `setup_session_days` | `7` | integer 1..90 | So viele Tage merkt sich die Einrichtung aus einer Export-Datei ihren Stand. | packages/finance/db/migrations/R__fn_setup_session_cutoff.sql |
| `spending_price_abs` | `1` | number >= 0.01 | Mindest-Aufschlag in Euro, ab dem der Bot eine Preiserhöhung meldet. | packages/finance/db/migrations/R__fn_price_increases.sql<br>packages/finance/db/migrations/R__fn_statement_plan_change.sql |
| `spending_price_max_age_days` | `60` | integer >= 1 | Zu älteren Preiserhöhungen und Abbuchungstagen fragt der Bot nicht mehr nachträglich. | packages/finance/db/migrations/R__fn_debit_day_changes.sql<br>packages/finance/db/migrations/R__fn_price_increases.sql |
| `spending_price_max_asks` | `2` | integer >= 1 | So oft fragt der Bot höchstens zu Preis, Abbuchungstag, Dauerauftrag oder Kreditkartenzahlung. | packages/finance/db/migrations/R__fn_balance_order_changes.sql<br>packages/finance/db/migrations/R__fn_card_bill_ask.sql<br>packages/finance/db/migrations/R__fn_debit_day_changes.sql<br>packages/finance/db/migrations/R__fn_price_increases.sql |
| `spending_price_pct` | `5` | integer >= 1 | Ab so viel Prozent Aufschlag meldet der Bot, dass eine regelmäßige Zahlung teurer geworden ist. | packages/finance/db/migrations/R__fn_price_increases.sql<br>packages/finance/db/migrations/R__fn_statement_plan_change.sql |
| `spending_price_reask_days` | `7` | integer >= 1 | Nach so vielen Tagen fragt der Bot noch einmal zu Preis, Abbuchungstag oder Dauerauftrag. | packages/finance/db/migrations/R__fn_balance_order_changes.sql<br>packages/finance/db/migrations/R__fn_card_bill_ask.sql<br>packages/finance/db/migrations/R__fn_debit_day_changes.sql<br>packages/finance/db/migrations/R__fn_price_increases.sql |
| `split_price_clear_pct` | `40` | number >= 1 | Ab so viel Prozent Abstand erkennt der Bot am Kurs selbst, ob er schon nach einem Aktiensplit gilt. | packages/finance/db/finance.tables_init.sql |
| `split_price_wait_days` | `7` | integer >= 0 | So viele Tage nach einem Aktiensplit wartet der Bot auf den neuen Kurs, bevor er ihn vermisst. | packages/finance/db/finance.tables_init.sql |
| `statement_ask_days` | `3,17` | string | Ab diesen Tagen im Monat bittet der Bot um fehlende Kontoauszüge. | packages/finance/db/migrations/R__fn_morning_due.sql |
| `statement_stale_days` | `45` | integer >= 1 | Ab so vielen Tagen ohne neuen Kontoauszug bittet der Berater um einen frischen Auszug. | packages/finance/db/migrations/R__fn_account_low_state.sql<br>packages/finance/db/migrations/R__fn_advisor_hints.sql<br>packages/finance/db/migrations/R__fn_advisor_review.sql<br>packages/finance/db/migrations/R__fn_balance_order_findings.sql<br>packages/finance/db/migrations/R__fn_balance_order_need.sql |
| `tax_objection_notice_days` | `7` | integer 1..25 | Wie viele Tage vor dem Ende der Einspruchsfrist der Bot an einen Steuerbescheid erinnert. | packages/finance/db/migrations/R__fn_tax_objection_claim.sql |
| `tax_refund_wait_days` | `60` | integer 11..180 | Wie viele Tage der Bot auf eine angekündigte Steuererstattung wartet. | packages/finance/db/migrations/R__fn_import_tax_assessment.sql<br>packages/finance/db/migrations/R__fn_reconcile_open_due.sql<br>packages/finance/db/migrations/R__fn_statement_combined.sql<br>packages/finance/db/migrations/R__fn_statement_match_corrected.sql<br>packages/finance/db/migrations/R__fn_statement_tax_refund.sql |

### finance / model

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `finance` | `claude-sonnet-latest` | text | KI-Modell für den Finanz-Assistenten (Buchungen, Konten, Depot). | packages/finance/kern/agents/finance.ts |
| `finance_advisor` | `claude-opus-latest` | text | KI-Modell für den Finanzberater (Gespräch, Beratung, Finanzplan). | packages/finance/kern/agents/finance_advisor.ts |
| `vision_extract` | `claude-sonnet-latest` | text | KI-Modell, das Fotos/PDFs von Finanz-Unterlagen ausliest. | packages/finance/kern/lib/vision.ts |

### finance / monitor

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `fx_stale_days` | `5` | integer >= 1 | Ab so vielen Tagen ohne neuen Wechselkurs schlägt eine Kurs-Beobachtung Alarm. | packages/finance/db/migrations/R__fn_monitor_acquire_fx_rate.sql |

### finance / schedule

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `networth_snapshot` | `55 * * * *` | cron | Zeitplan des Vermögens-Tagesstands (Cron; „55 \* \* \* \*“ = stündlich, letzter Lauf des Tages zählt) | packages/finance/kern/crons/networth_snapshot.ts |
| `refresh_catchup` | `15 3-23 * * *` | cron | Zeitplan der Nachhol-Prüfung der Kurs-Abrufe (Cron; „15 3-23 \* \* \*“ = stündlich ab 3:15 Uhr) | packages/finance/kern/crons/refresh_catchup.ts |
| `refresh_fx_rates` | `0 6 * * *` | cron | Zeitplan des Wechselkurs-Abrufs (Cron; „0 6 \* \* \*“ = täglich 6:00 Uhr) | packages/finance/kern/crons/refresh_fx_rates.ts |
| `refresh_market_prices` | `0 7 * * *` | cron | Zeitplan des Wertpapierkurs-Abrufs (Cron; „0 7 \* \* \*“ = täglich 7:00 Uhr) | packages/finance/kern/crons/refresh_market_prices.ts |
| `remind_account_short` | `7 10-19 * * *` | cron | Wann der Bot prüft, ob auf einem Konto das Geld knapp wird. | packages/finance/kern/crons/remind_account_short.ts |
| `remind_interest` | `10 10 * * *` | cron | Wann Zinsen still gebucht werden, wo das eingestellt ist (Cron; „10 10 \* \* \*“ = täglich 10:10 Uhr) | packages/finance/kern/crons/remind_interest.ts |
| `remind_tax_objection` | `18 10 * * *` | cron | Zeitplan der Erinnerung an die Einspruchsfrist (Cron-Ausdruck). | packages/finance/kern/crons/remind_tax_objection.ts |

## paperless

### paperless / general

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `paperless_url` | (leer) | text | Adresse deiner Paperless-Instanz, z. B. <http://192.168.1.50:8000> (leer = aus). | packages/paperless/kern/lib/paperless.ts |

### paperless / model

| Key | Standard | Typ | Bedeutung | Leser |
|---|---|---|---|---|
| `paperless_assistant` | `claude-haiku-latest` | text | KI-Modell für den Dokumenten-Assistenten. | packages/paperless/kern/agents/paperless_assistant.ts |
