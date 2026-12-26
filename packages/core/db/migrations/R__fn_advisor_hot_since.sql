-- ============================================================
-- core.fn_advisor_hot_since() — ab wann ein Berater-Entwurf als laufendes Plan-Gespraech gilt (READ)
--   Die eine Regel "das Plan-Gespraech laeuft gerade": ein Entwurf (agent.advisor_plans status draft), dessen updated_at
--   nach dem gelieferten Zeitpunkt liegt; aelter = pausiert. Rueckgabe now() - advisor.draft_hot_minutes (core.config,
--   gelesen ueber core.fn_config_require). Gilt auch fuer die offene Frage eines Chats (agent.chat_prompts), die
--   wie ein laufendes Gespraech das Routing haelt.
--   Konsumenten: core.fn_advisor_pins, core.fn_advisor_hint_prompt, core.fn_advisor_hint_refresh (auch eben veroeffentlicht, active), core.fn_advisor_hint_state, core.fn_plan_rollout_claim.
--   plpgsql STABLE INVOKER (core.fn_config_require liegt alphabetisch spaeter), search_path gepinnt.
--   Tests: tests/db/core/test_fn_advisor_pins.sql, tests/db/finance/test_fn_advisor_hints.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_hot_since()
RETURNS timestamptz
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN now() - make_interval(mins => core.fn_config_require('core', 'advisor', 'draft_hot_minutes')::int);
END;
$$;
