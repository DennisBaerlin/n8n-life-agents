-- ============================================================
-- fn_debit_day_morning (WRITE, VOLATILE) -- Fragen zum neuen Abbuchungstag, die heute in die Morgen-Nachricht einer Person gehoeren
--   Ablauf wie finance.fn_price_up_morning: Jede Zeile aus finance.fn_debit_day_changes fuer diese Person bekommt ihren Merker
--   finance.debit_day_notices und eine vorbereitete Frage (finance.fn_notice_ask); dran ist jede noch offene (fn_debit_day_open), deren
--   Zaehlerstand noch nicht gemeldet ist (finance.fn_notice_due). Schalter remind_debit_day; aus -> nichts angelegt.
--   Ein neuer Anlass nach einem Ja oeffnet dieselbe Zeile wieder. Der Zaehler laeuft dabei weiter, sonst gaelte sie als schon gemeldet.
--   Merker 'finance:debit_day', Key <meldung>:<ask_count>.
--   p: {person_id, chat_id, role}. Rueckgabe: [{key 'debit_day:<meldung>', latches}].
--   Familie: fn_debit_day_card(p_item jsonb, p_footer text) = Karten-Spezifikation + zwei Knoepfe. Bild: Vorlage notice (Konto mit Bank, Zahlung mit Betrag,
--   Vorher/Nachher). Die Text-Fassung nennt dieselben Angaben, kein Fakt steht nur im Bild. Abschalt-Knopf nur an der Text-Fassung (text_only).
--   Familie: fn_debit_day_days(p_item jsonb) = {name, before, after} fuer Texte (Antwort, Offen-Liste).
--   Tests: tests/db/finance/test_fn_debit_day_morning.sql, tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_debit_day_days(p_item jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('name', p_item->>'name', 'before', core.fn_ui_month_day((p_item->>'old_day')::int), 'after', core.fn_ui_month_day((p_item->>'new_day')::int));
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_days(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_debit_day_card(p_item jsonb, p_footer text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN (WITH v AS (
        SELECT finance.fn_debit_day_days(p_item) AS days, core.fn_ui_money((p_item->>'amount')::numeric, p_item->>'currency') AS amount,
               jsonb_build_object('key', 'finance.debit_day.ask', 'params', jsonb_build_object('name', p_item->>'name',
                   'first', core.fn_ui_day((p_item->>'first_on')::date), 'last', core.fn_ui_day((p_item->>'last_on')::date))) AS ask
    )
    SELECT jsonb_build_object(
        'card', jsonb_build_object(
            'lines', jsonb_build_array(
                '{"kind": "text"}'::jsonb || v.ask,
                jsonb_build_object('kind', 'row', 'key', CASE WHEN p_item->'account' ? 'detail' THEN 'finance.debit_day.line_account_bank' ELSE 'finance.debit_day.line_account' END,
                    'params', jsonb_build_object('account', p_item->>'account_label', 'bank', p_item->'account'->>'detail')),
                jsonb_build_object('kind', 'row', 'key', 'finance.debit_day.line_amount', 'params', jsonb_build_object('amount', v.amount)),
                jsonb_build_object('kind', 'row', 'key', 'finance.debit_day.line_days', 'params', v.days))
                || CASE WHEN NULLIF(p_footer, '') IS NOT NULL THEN jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) ELSE '[]'::jsonb END,
            'extra_buttons', jsonb_build_array(jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_debit_day', 'text_only', true)),
            'picture', jsonb_build_object('template', 'notice',
                'data', jsonb_build_object(
                    'title', core.fn_ui_tpl('finance.debit_day.pic_title'),
                    'accounts', jsonb_build_array(p_item->'account'),
                    'body', jsonb_build_array(
                        jsonb_build_object('row', jsonb_build_object('name', p_item->>'name', 'value', v.amount,
                            'symbol', finance.fn_recurring_symbol((p_item->>'head_id')::int))),
                        jsonb_build_object('change', jsonb_build_object(
                            'before', jsonb_build_object('label', core.fn_ui_tpl('finance.card.before'), 'value', v.days->'before'),
                            'after', jsonb_build_object('label', core.fn_ui_tpl('finance.card.after'), 'value', v.days->'after')))),
                    'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(core.fn_today())))),
                'caption', v.ask)),
        'options', jsonb_build_array(jsonb_build_object('key', 'take', 'label_key', 'finance.debit_day.btn_take'),
                                     jsonb_build_object('key', 'keep', 'label_key', 'finance.debit_day.btn_keep')))
      FROM v);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_card(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_debit_day_morning(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pid  text  := p->>'person_id';
    v_chat text  := p->>'chat_id';
    it     jsonb;
    v_id   int;
BEGIN
    IF NOT core.fn_reminder_allowed('remind_debit_day', v_pid) THEN RETURN '[]'::jsonb; END IF;
    PERFORM core.fn_notify_forget_before('finance:debit_day', (core.fn_today() - 400)::timestamptz);
    -- clone-lint: ok nur die Aufruf-Folge der Bausteine fn_notice_* wie in fn_price_up_morning; Tabelle, Auswahl und Karte sind je Art eigene
    FOR it IN SELECT e FROM finance.fn_notice_items(finance.fn_debit_day_changes('{}'::jsonb)->'items', v_pid) e LOOP
        INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id)
        VALUES ((it->>'root_id')::int, (it->>'old_day')::smallint, (it->>'new_day')::smallint, (it->>'due_date')::date, v_pid)
        ON CONFLICT ON CONSTRAINT debit_day_notices_subject_key DO UPDATE
           SET ask_count = finance.fn_notice_next_count('debit_day', finance.debit_day_notices.id, finance.debit_day_notices.ask_count),
               status = 'asked', answered_at = NULL, answered_by = NULL, old_day = excluded.old_day, due_date = excluded.due_date,
               asked_at = now(), person_id = excluded.person_id
        RETURNING id INTO v_id;
        CONTINUE WHEN finance.fn_notice_prompt(v_chat, 'debit_day', v_id) IS NOT NULL;
        PERFORM finance.fn_notice_ask(v_chat, 'debit_day', v_id, it,
            finance.fn_debit_day_card(it, CASE WHEN p->>'role' = 'owner' THEN NULL ELSE 'core.reminders.card_footer' END),
            format('debit day question: %s', it->>'name'));
    END LOOP;
    RETURN finance.fn_notice_due(v_chat, 'debit_day', (SELECT jsonb_agg(jsonb_build_object('id', x.id, 'ask_count', x.ask_count) ORDER BY x.asked_at, x.id)
        FROM finance.debit_day_notices x WHERE x.person_id = v_pid AND x.status = 'asked' AND finance.fn_debit_day_open(x.id)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_morning(jsonb) FROM public;
