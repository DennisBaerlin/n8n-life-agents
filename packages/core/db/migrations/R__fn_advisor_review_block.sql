-- ============================================================
-- core.fn_advisor_review_block (READ — Block im Berater-Gespraechskopf)
--   Was die taegliche Plan-Pruefung jetzt melden wuerde (Wortlaut aus der review_fn, gerendert in der Sprache des Absenders)
--   und was bewusst so ist (agent.advisor_accepted_alerts), damit der Berater beides vor dem Veroeffentlichen zeigt und nach
--   der Einschaltung nichts kommt, was nicht auf dem Tisch lag. Nur mit aktivem Plan oder in Phase publish
--   (core.fn_advisor_progress), nie fuer eine Domain mit eigenem Review-Cron (kein Publish).
--   Punkte nach priority absteigend, hoechstens advisor.review_block_max_items, dazu "… and n more"; Kennzeichen
--   acceptable -> "(can stay deliberately)", accept_via -> "(decided via the <accept_via>)".
--   Eingaben: p_domain, p_chat_id (Absender; per_user-Plaene lesen dessen Person).
--   Rueckgabe: text ('' = kein Block). Englische Rahmenzeilen (Modell-Instruktion), Punkte in der Sprache des Absenders.
--   SECURITY INVOKER (Haupt-RW wie der restliche Gespraechskopf).
--   Tests: tests/db/core/test_fn_advisor_review_block.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_review_block(p_domain text, p_chat_id text)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_adv    core.advisors%ROWTYPE;
    v_sender text := core.fn_chat_person(p_chat_id) ->> 'person_id';
    v_pid    text;
    v_lang   text;
    v_max    int := COALESCE(NULLIF(core.fn_config_get('core', 'advisor', 'review_block_max_items'), '')::int, 15);
    v_review jsonb;
    v_items  text[];
    v_acc    text;
    v_out    text := '';
BEGIN
    SELECT * INTO v_adv FROM core.advisors WHERE domain = p_domain;
    IF NOT FOUND OR v_adv.own_review_cron THEN
        RETURN '';
    END IF;
    IF (SELECT scope FROM core.context_scopes WHERE context_name = v_adv.plan_context) = 'per_user' THEN
        v_pid := v_sender;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = p_domain AND person_id IS NOT DISTINCT FROM v_pid AND status = 'active')
       AND core.fn_advisor_progress(jsonb_build_object('domain', p_domain, 'chat_id', p_chat_id)) ->> 'phase' IS DISTINCT FROM 'publish' THEN
        RETURN '';
    END IF;
    v_review := core.fn_advisor_review_read(p_domain, v_pid, '{}'::jsonb, true);
    IF NOT COALESCE((v_review->>'ok')::boolean, false) THEN
        RETURN '';
    END IF;
    v_lang := agent.fn_person_lang(v_sender) ->> 'lang';

    SELECT array_agg(format('[%s] %s%s', a->>'metric_key',
               COALESCE((SELECT string_agg(CASE WHEN jsonb_typeof(m) = 'string' THEN m #>> '{}'
                                                WHEN m->>'kind' = 'tpl' THEN core.fn_ui_text(m->>'value', v_lang, COALESCE(m->'params', '{}'::jsonb))
                                                ELSE m->>'value' END, ' ')
                           FROM jsonb_array_elements(CASE WHEN jsonb_typeof(a->'msg') = 'array' THEN a->'msg' ELSE '[]'::jsonb END) m),
                        a->>'label', ''),
               CASE WHEN COALESCE((a->>'acceptable')::boolean, false) THEN ' (can stay deliberately)'
                    WHEN a->>'accept_via' IS NOT NULL THEN ' (decided via the ' || (a->>'accept_via') || ')' ELSE '' END)
               ORDER BY COALESCE((a->>'priority')::int, 0) DESC, ord)
      INTO v_items
      FROM jsonb_array_elements(v_review->'alerts') WITH ORDINALITY t(a, ord)
     WHERE NOT a ? 'accepted';

    SELECT string_agg(format('[%s] %s (%s)', x.metric_key, x.note, to_char(x.accepted_at, 'YYYY-MM-DD')), '; ' ORDER BY x.accepted_at)
      INTO v_acc
      FROM agent.advisor_accepted_alerts x
     WHERE x.domain = p_domain AND x.person_id IS NOT DISTINCT FROM v_pid
       -- eine neue Stufe meldet neu: der Eintrag steht dann nicht zusaetzlich als bewusst so da
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_review->'alerts') a WHERE a->>'metric_key' = x.metric_key AND NOT a ? 'accepted');

    IF COALESCE(cardinality(v_items), 0) > 0 THEN
        v_out := 'daily_check (what the daily plan check would report now; before publishing show these points word for word together with the dates):';
        FOR i IN 1 .. LEAST(cardinality(v_items), v_max) LOOP
            v_out := v_out || E'\n' || i || '. ' || v_items[i];
        END LOOP;
        IF cardinality(v_items) > v_max THEN
            v_out := v_out || E'\n… and ' || (cardinality(v_items) - v_max) || ' more';
        END IF;
    END IF;
    IF v_acc IS NOT NULL THEN
        v_out := v_out || CASE WHEN v_out <> '' THEN E'\n' ELSE '' END || 'deliberately_accepted: ' || v_acc;
    END IF;
    RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_review_block(text, text) FROM public;
