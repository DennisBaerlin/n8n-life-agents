-- ============================================================
-- finance.fn_subscription_offer_due(p jsonb) (WRITE) — Cron offer_subscriptions: einmaliges Angebot „Abo-Ueberblick“
--   Je Person mit Rolle owner oder partner (core.fn_household_persons), die noch nie ein Angebot bekam (finance.subscription_offers),
--   einen Chat hat (core.fn_person_chat_id) und die Erinnerung erlaubt (core.fn_reminder_allowed offer_subscriptions), wenn
--     * der Ueberblick (finance.fn_subscription_overview) mindestens finance.subscriptions_offer_min_count Abos zeigt (Gebuehren
--       zaehlen nicht: der Text sagt „mehrere Abos“) und
--     * das aelteste Glied einer der Abo-Ketten des Ueberblicks vor mindestens finance.subscriptions_offer_min_age_days Tagen
--       eingetragen wurde (sonst kaeme das Angebot mitten im Einrichten) und
--     * core.fn_proactive_has_room (Slot subscription_offer) Platz hat:
--   in einem Block je Person Merker (offered_at), offene Frage der Art subscription_offer ueber core.fn_queue_package_prompt (Text
--   mit Fusszeile aus footer_key; Wortlaut mit „Abos und Gebuehren“, wenn Gebuehren vorkommen; Optionen yes/no), prompt_id am
--   Merker, Budget (core.fn_proactive_claim normal). Lehnt die Frage ab (busy oder anderer Grund), rollt nur dieser Block zurueck
--   (LA003): kein Merker, kein Budget, morgen erneut.
--   Eingabe p: {footer_key?}. Rueckgabe {ok:true, items:[{chat_id, prompt_id, person_id, offer_id}]}.
--   Tests: tests/db/finance/test_fn_subscription_offer_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_subscription_offer_due(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_footer text := NULLIF(p->>'footer_key', '');
    v_minc   int  := core.fn_config_require('finance', 'finance', 'subscriptions_offer_min_count')::int;
    v_mina   int  := core.fn_config_require('finance', 'finance', 'subscriptions_offer_min_age_days')::int;
    v_out    jsonb := '[]'::jsonb;
    v_ov     jsonb;
    v_card   jsonb;
    v_pid    text;
    v_chat   text;
    v_q      jsonb;
    v_oid    int;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM core.fn_household_persons() hp
                    WHERE hp.role IN ('owner', 'partner')
                      AND NOT EXISTS (SELECT 1 FROM finance.subscription_offers o WHERE o.person_id = hp.person_id)) THEN
        RETURN jsonb_build_object('ok', true, 'items', v_out);
    END IF;
    v_ov := finance.fn_subscription_overview();
    IF (v_ov->>'abo_count')::int < v_minc THEN
        RETURN jsonb_build_object('ok', true, 'items', v_out);
    END IF;
    -- Alter: das frueheste Glied der Abo-Ketten (Splits legen neue Glieder an, die Kette bleibt alt)
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_ov->'abos') a
                    CROSS JOIN LATERAL finance.fn_recurring_lineage((a->>'head_id')::int) AS m(id)
                    JOIN finance.recurring_payments rp ON rp.id = m.id
                   WHERE rp.created_at <= now() - make_interval(days => v_mina)) THEN
        RETURN jsonb_build_object('ok', true, 'items', v_out);
    END IF;
    v_card := jsonb_build_object(
        'lines', jsonb_build_array(jsonb_build_object('kind', 'text',
                     'key', CASE WHEN (v_ov->>'fee_count')::int > 0 THEN 'finance.subscriptions.offer_fees' ELSE 'finance.subscriptions.offer' END))
                 || CASE WHEN v_footer IS NOT NULL THEN jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', v_footer)) ELSE '[]'::jsonb END);

    FOR v_pid IN SELECT hp.person_id FROM core.fn_household_persons() hp
                  WHERE hp.role IN ('owner', 'partner') ORDER BY hp.role <> 'owner', hp.person_id LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM finance.subscription_offers o WHERE o.person_id = v_pid);
        v_chat := core.fn_person_chat_id(v_pid);
        CONTINUE WHEN v_chat IS NULL OR NOT core.fn_reminder_allowed('offer_subscriptions', v_pid);
        CONTINUE WHEN NOT core.fn_proactive_has_room(v_pid, 'subscription_offer');
        -- eigener Block je Person: ist ihr Chat beschaeftigt (busy), rollt nur ihr Merker zurueck
        BEGIN
            INSERT INTO finance.subscription_offers (person_id) VALUES (v_pid) RETURNING id INTO v_oid;
            v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'subscription_offer', 'chat_id', v_chat,
                       'agent', 'agent.finance', 'card', v_card,
                       'options', jsonb_build_array(
                           jsonb_build_object('key', 'yes', 'label_key', 'finance.subscriptions.btn_yes'),
                           jsonb_build_object('key', 'no', 'label_key', 'finance.subscriptions.btn_no')),
                       'payload', jsonb_build_object('offer_id', v_oid, 'label', 'subscription overview offer')));
            IF (v_q->>'ok')::boolean IS NOT TRUE THEN
                RAISE EXCEPTION USING ERRCODE = 'LA003', MESSAGE = 'queue: ' || COALESCE(v_q->>'reason', '?');
            END IF;
            UPDATE finance.subscription_offers SET prompt_id = (v_q->>'prompt_id')::bigint WHERE id = v_oid;
            PERFORM core.fn_proactive_claim(v_pid, 'subscription_offer', 'normal');
            v_out := v_out || jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->>'prompt_id', 'person_id', v_pid, 'offer_id', v_oid);
        EXCEPTION WHEN SQLSTATE 'LA003' THEN
            NULL;   -- Frage nicht anlegbar: kein Merker, kein Budget, morgen erneut
        END;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', v_out);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_subscription_offer_due(jsonb) FROM public;
