-- ============================================================
-- fn_price_up_due (WRITE, VOLATILE) -- welche Meldung "Preis gestiegen" heute rausgeht (Cron remind_price_up)
--   Liest finance.fn_price_increases (groesste Jahres-Mehrbelastung zuerst) und waehlt je Empfaenger hoechstens eine:
--     * Empfaenger hat einen Chat (core.fn_person_chat_id), die Erinnerung ist an (core.fn_reminder_allowed
--       remind_price_up) und er bekam heute noch keine (price_up_notices.asked_at heute; ein zweiter Lauf am selben Tag
--       sendet nichts Neues, auch wenn der Budget-Slot schon belegt ist);
--     * core.fn_proactive_has_room(person, 'price_up'), danach core.fn_proactive_claim (Klasse normal);
--     * in einem Block je Empfaenger: Merker finance.price_up_notices (asked; Nachfrage: ask_count + 1, asked_at neu), dann die
--       offene Frage ueber core.fn_queue_package_prompt (Art price_up, Agent agent.finance), dann das Budget. Lehnt das Fenster
--       ab (busy: wartende Frage, laufender Lauf, Berater-Gespraech laeuft; oder ein anderer Grund), rollt der Block zurueck:
--       kein Merker, kein Budget, morgen erneut. Die Uebrigen kommen an den Folgetagen (kein Stau).
--   Eingabe p: {footer_key (Katalog-Key der Fusszeile, aus dem Cron-Workflow)}.
--   Rueckgabe {ok:true, items:[{chat_id, prompt_id, person_id, notice_id}]}.
--   Familie: fn_price_up_card(p_item jsonb, p_footer text) = Karten-Spezifikation + zwei Knoepfe [Ja, Betrag aendern]
--   [Nein, Betrag lassen] (Satz finance.price_up.ask, beim Jahres-Takt ask_year ohne Jahreswert; Haushalts- oder Kinderkonto: Name mit
--   Konto, Baustein finance.price_up.name_on_account); Werte typisiert (core.fn_ui_money), gerendert beim Senden in der Sprache des Empfaengers.
--   Familie: fn_price_up_per_key(per) = Katalog-Key des Takt-Bausteins (finance.price_up.per_*), auch fuer die Antwort-Zeilen.
--   Tests: tests/db/finance/test_fn_price_up_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_price_up_per_key(p_per text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE p_per WHEN 'month' THEN 'finance.price_up.per_month' WHEN 'quarter' THEN 'finance.price_up.per_quarter'
                      WHEN 'year' THEN 'finance.price_up.per_year' WHEN 'week' THEN 'finance.price_up.per_week'
                      ELSE 'finance.price_up.per_term' END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_per_key(text) FROM public;
CREATE OR REPLACE FUNCTION finance.fn_price_up_card(p_item jsonb, p_footer text)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'card', jsonb_build_object('lines',
            -- Jahres-Takt: Mehrbetrag und Jahreswert sind dieselbe Zahl -> eigener Satz ohne Jahreswert
            jsonb_build_array(jsonb_build_object('kind', 'text',
                'key', CASE WHEN p_item->>'per' = 'year' THEN 'finance.price_up.ask_year' ELSE 'finance.price_up.ask' END,
                'params', jsonb_build_object(
                    'name', CASE WHEN (p_item->>'shared')::boolean
                                 THEN core.fn_ui_tpl('finance.price_up.name_on_account',
                                          jsonb_build_object('name', p_item->>'name', 'account', p_item->>'account_name'))
                                 ELSE to_jsonb(p_item->>'name') END,
                    'new', core.fn_ui_money((p_item->>'amount_new')::numeric, p_item->>'currency'),
                    'old', core.fn_ui_money((p_item->>'amount_old')::numeric, p_item->>'currency'),
                    'diff', core.fn_ui_money((p_item->>'diff')::numeric, p_item->>'currency'),
                    'annual', core.fn_ui_money((p_item->>'annual')::numeric, p_item->>'currency'),
                    'per', core.fn_ui_tpl(finance.fn_price_up_per_key(p_item->>'per'), '{}'::jsonb))))
            || CASE WHEN NULLIF(p_footer, '') IS NOT NULL
                    THEN jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) ELSE '[]'::jsonb END),
        'options', jsonb_build_array(jsonb_build_object('key', 'take', 'label_key', 'finance.price_up.btn_take'),
                                     jsonb_build_object('key', 'wrong', 'label_key', 'finance.price_up.btn_wrong')));
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_card(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_price_up_due(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_today  date   := current_date;
    v_footer text   := NULLIF(p->>'footer_key', '');
    v_done   text[] := ARRAY[]::text[];
    v_out    jsonb  := '[]'::jsonb;
    it       jsonb;
    v_pid    text;
    v_chat   text;
    v_card   jsonb;
    v_q      jsonb;
    v_nid    int;
BEGIN
    FOR it IN SELECT e FROM jsonb_array_elements(finance.fn_price_increases('{}'::jsonb)->'items') e LOOP
        v_pid := it->>'recipient_person_id';
        CONTINUE WHEN v_pid IS NULL OR v_pid = ANY (v_done);
        v_done := v_done || v_pid;
        v_chat := core.fn_person_chat_id(v_pid);
        CONTINUE WHEN v_chat IS NULL OR NOT core.fn_reminder_allowed('remind_price_up', v_pid);
        CONTINUE WHEN EXISTS (SELECT 1 FROM finance.price_up_notices n
                               WHERE n.person_id = v_pid AND n.asked_at >= v_today AND n.asked_at < v_today + 1);
        CONTINUE WHEN NOT core.fn_proactive_has_room(v_pid, 'price_up');
        -- eigener Block je Empfaenger: ist sein Chat beschaeftigt (busy), rollt nur sein Merker zurueck
        BEGIN
            INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
            VALUES ((it->>'root_id')::int, round((it->>'amount_new')::numeric * 100)::bigint,
                    round((it->>'amount_old')::numeric * 100)::bigint, (it->>'due_date')::date, v_pid)
            ON CONFLICT ON CONSTRAINT price_up_notices_subject_key DO UPDATE
               SET ask_count = finance.price_up_notices.ask_count + 1, asked_at = now(), person_id = excluded.person_id
            RETURNING id INTO v_nid;
            v_card := finance.fn_price_up_card(it, v_footer);
            v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'price_up', 'chat_id', v_chat,
                       'agent', 'agent.finance', 'card', v_card->'card', 'options', v_card->'options',
                       'payload', jsonb_build_object('notice_id', v_nid, 'item', it,
                           'label', format('price increase notice: %s', it->>'name'))));
            IF (v_q->>'ok')::boolean IS NOT TRUE THEN
                RAISE EXCEPTION USING ERRCODE = 'LA003', MESSAGE = 'queue: ' || COALESCE(v_q->>'reason', '?');
            END IF;
            PERFORM core.fn_proactive_claim(v_pid, 'price_up', 'normal');
            v_out := v_out || jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->>'prompt_id', 'person_id', v_pid,
                                                 'notice_id', v_nid);
        EXCEPTION WHEN SQLSTATE 'LA003' THEN
            NULL;   -- Frage nicht anlegbar (busy oder anderer Grund): kein Merker, kein Budget, morgen erneut
        END;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', v_out);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_due(jsonb) FROM public;
