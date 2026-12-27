-- ============================================================
-- finance.fn_account_short_due(p) (WRITE, VOLATILE) -- „Konto wird knapp“ als eigene Meldung an den Owner (Cron remind_account_short)
--   Quelle sind die Kontohinweise des Beraters (finance.fn_advisor_hints): ein Konto mit Auszug, das unter den Puffer faellt, oder jeder
--   Hinweis der Klasse urgent. Ein veralteter Auszug zaehlt nicht. Je Lauf hoechstens eine Meldung, das frueheste Datum zuerst.
--   Merker core.notification_state Quelle 'finance:account_short', Key = Hinweis-Key: einmal je Lage, nach der Entwarnung wieder. Dieselbe
--   Lage schon gesagt (Antwort nach dem Kontoauszug, finance.fn_apply_bank_statement; Plan-Waechter 'advisor:finance') oder mit
--   „spaeter“ zurueckgestellt ('advisor_hint') -> still.
--   Abgeschaltet (core.fn_reminder_allowed remind_account_short) oder Owner ohne Chat -> nichts. Chat beschaeftigt -> kein Merker, der
--   naechste Lauf versucht es wieder; eine nie bestaetigte Meldung geht zuerst hinaus. Budget Slot account_short deadline: weder
--   Tagesgrenze noch Pause halten sie auf.
--   Eingabe p: footer_key (optional; Katalog-Key der Fusszeile der Text-Fassung, aus dem Cron-Workflow).
--   Rueckgabe {ok:true, items:[{chat_id, prompt_id}]}.
--   Familie: finance.fn_account_short_card(p_hint, p_footer) = {card, options, payload}: Bild, Text-Fassung aus denselben Saetzen (Warnung,
--   Alltagsausgaben), Knoepfe Lösungen zeigen, Alltagsausgaben aendern (nicht beim Sparkonto), Abschalten.
--   Tests: tests/db/finance/test_fn_account_short_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_short_card(p_hint jsonb, p_footer text DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'card', jsonb_build_object(
            'lines', CASE WHEN c.cap->>'key' = 'finance.account_short.with_everyday'
                          THEN jsonb_build_array(
                              jsonb_build_object('kind', 'warning', 'key', c.cap->'params'->'main'->>'value', 'params', c.cap->'params'->'main'->'params'),
                              jsonb_build_object('kind', 'text', 'key', c.cap->'params'->'everyday'->>'value', 'params', c.cap->'params'->'everyday'->'params'))
                          ELSE jsonb_build_array(jsonb_build_object('kind', 'warning', 'key', c.cap->>'key', 'params', c.cap->'params')) END
                     || CASE WHEN p_footer IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) END,
            'picture', p_hint->'picture',
            'extra_first', true,
            'extra_buttons', jsonb_build_array(
                jsonb_build_object('label_key', 'finance.account_short.btn_what', 'data', format('plan:ask:finance:%s:%s', c.topic, c.acc)),
                jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_account_short'))),
        'options', CASE WHEN c.topic = 'account_short'
                        THEN jsonb_build_array(jsonb_build_object('key', 'everyday', 'label_key', 'finance.account_short.btn_everyday')) ELSE '[]'::jsonb END,
        'payload', jsonb_build_object('subject', p_hint->>'key', 'account_id', c.acc, 'label', 'account short ' || c.acc))
      FROM (SELECT p_hint->'picture'->'caption' AS cap, split_part(p_hint->>'key', ':', 2)::int AS acc,
                   CASE p_hint->>'kind' WHEN 'savings_funding' THEN 'savings_funding' ELSE 'account_short' END AS topic) c;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_card(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_due(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src   CONSTANT text := 'finance:account_short';
    c_agent CONSTANT text := 'agent.finance_advisor';
    v_chat  text := finance.fn_owner_reminder_chat('remind_account_short')::text;
    v_hits  jsonb;
    v_all   jsonb;
    h       jsonb;
    v_card  jsonb;
    v_q     jsonb;
BEGIN
    IF v_chat IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'items', '[]'::jsonb);
    END IF;
    v_all := finance.fn_advisor_hints('finance');
    SELECT COALESCE(jsonb_agg(e ORDER BY (e->>'runs_out_on')::date NULLS LAST, e->>'key'), '[]'::jsonb) INTO v_hits
      FROM jsonb_array_elements(v_all) e
     WHERE e->>'class' = 'urgent' OR (e->>'kind' = 'account_coverage' AND (e->>'has_history')::boolean);

    -- Entwarnung: der Merker faellt, sobald die Lage aus den Daten verschwunden ist
    PERFORM core.fn_notify_resolve(c_src, k.key)
       FROM (SELECT x.kind || ':' || a.id AS key FROM finance.accounts a CROSS JOIN (VALUES ('account_coverage'), ('savings_funding')) AS x(kind)) k
      WHERE NOT v_hits @> jsonb_build_array(jsonb_build_object('key', k.key)) AND core.fn_notify_told(c_src, k.key);
    PERFORM core.fn_notify_resolve('advisor_hint', 'finance:' || k.key)
       FROM (SELECT x.kind || ':' || a.id AS key FROM finance.accounts a CROSS JOIN (VALUES ('account_coverage'), ('savings_funding')) AS x(kind)) k
      WHERE NOT v_all @> jsonb_build_array(jsonb_build_object('key', k.key)) AND core.fn_notify_told('advisor_hint', 'finance:' || k.key);

    v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'account_short', 'chat_id', v_chat, 'agent', c_agent,
               'options', '[]'::jsonb, 'resume', true));
    IF (v_q->>'ok')::boolean THEN
        RETURN jsonb_build_object('ok', true, 'items', jsonb_build_array(jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->'prompt_id')));
    END IF;

    FOR h IN SELECT e FROM jsonb_array_elements(v_hits) WITH ORDINALITY AS x(e, i) ORDER BY i LOOP
        CONTINUE WHEN core.fn_notify_told(c_src, h->>'key') OR core.fn_notify_told('advisor:finance', h->>'key')
                   OR core.fn_notify_told('advisor:finance', (h->>'key') || '#' || (h->>'runs_out_on'))
                   OR core.fn_notify_told('advisor_hint', 'finance:' || (h->>'key'));
        v_card := finance.fn_account_short_card(h, NULLIF(p->>'footer_key', ''));
        v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'account_short', 'chat_id', v_chat, 'agent', c_agent,
                   'card', v_card->'card', 'options', v_card->'options', 'payload', v_card->'payload'));
        EXIT WHEN (v_q->>'ok')::boolean IS NOT TRUE;
        PERFORM core.fn_should_notify(c_src, h->>'key');
        PERFORM core.fn_proactive_claim(NULL, 'account_short', 'deadline');
        RETURN jsonb_build_object('ok', true, 'items', jsonb_build_array(jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->'prompt_id')));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_due(jsonb) FROM public;
