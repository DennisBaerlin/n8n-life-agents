-- ============================================================
-- fn_price_up_morning (WRITE, VOLATILE) -- Meldungen "Preis gestiegen", die heute in die Morgen-Nachricht einer Person gehoeren
--   Schalter remind_price_up; aus -> nichts angelegt. Zwei Schritte:
--     1. Jede Erhoehung aus finance.fn_price_increases fuer diese Person bekommt ihre Zeile finance.price_up_notices (neu, oder
--        Nachfrage: ask_count + 1, asked_at neu; ging die vorige nie hinaus, bleibt der Zaehler) und ihre offene Frage ueber
--        core.fn_queue_package_prompt (prepared: sie wartet, bis die Person sie antippt oder die Morgen-Nachricht genau sie sendet).
--     2. Dran ist jede noch offene Meldung (fn_price_up_open) mit Frage, deren Zaehlerstand noch nicht gemeldet ist.
--   Merker 'finance:price_up', Key <meldung>:<ask_count>, reserviert mit core.fn_morning_reserve.
--   p: {person_id, chat_id, role}. Rueckgabe: [{key 'price_up:<meldung>', latches}].
--   Familie: fn_price_up_open(notice_id) (READ) = die Meldung ist unbeantwortet, die Zahlung laeuft und der Betrag ist noch nicht angepasst.
--   Familie: fn_price_up_card(p_item jsonb, p_footer text) = Karten-Spezifikation + zwei Knoepfe [Ja, Betrag aendern]
--   [Nein, Betrag lassen] (Satz finance.price_up.ask, beim Jahres-Takt ask_year ohne Jahreswert; Name immer mit
--   Konto, Baustein finance.price_up.name_on_account); Werte typisiert (core.fn_ui_money), gerendert beim Senden in der Sprache des Empfaengers.
--   Dazu card.picture (Bild-Karte, core.fn_render_prompt): Vorlage progress, Kopf mit Konto, Mehrbetrag je Takt, eine Zeile mit
--   Symbol, Name, neuem und altem Betrag; Zeile unter dem Bild finance.price_up.pic_caption; Abschalt-Knopf remind_price_up als
--   card.extra_buttons (Bild und Text-Fassung).
--   Familie: fn_price_up_per_key(per) = Katalog-Key des Takt-Bausteins (finance.price_up.per_*), auch fuer die Antwort-Zeilen.
--   Tests: tests/db/finance/test_fn_price_up_morning.sql, tests/db/finance/test_fn_morning_due.sql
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
    WITH v AS (
        SELECT core.fn_ui_money((p_item->>'amount_new')::numeric, p_item->>'currency') AS new,
               core.fn_ui_money((p_item->>'amount_old')::numeric, p_item->>'currency') AS old,
               core.fn_ui_money((p_item->>'diff')::numeric, p_item->>'currency') AS diff,
               core.fn_ui_tpl(finance.fn_price_up_per_key(p_item->>'per'), '{}'::jsonb) AS per
    )
    SELECT jsonb_build_object(
        'card', jsonb_build_object('lines',
            -- Jahres-Takt: Mehrbetrag und Jahreswert sind dieselbe Zahl -> eigener Satz ohne Jahreswert
            jsonb_build_array(jsonb_build_object('kind', 'text',
                'key', CASE WHEN p_item->>'per' = 'year' THEN 'finance.price_up.ask_year' ELSE 'finance.price_up.ask' END,
                'params', jsonb_build_object(
                    'name', core.fn_ui_tpl('finance.price_up.name_on_account',
                                jsonb_build_object('name', p_item->>'name', 'account', p_item->>'account_label')),
                    'new', v.new, 'old', v.old, 'diff', v.diff,
                    'annual', core.fn_ui_money((p_item->>'annual')::numeric, p_item->>'currency'),
                    'per', v.per)))
            || CASE WHEN NULLIF(p_footer, '') IS NOT NULL
                    THEN jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) ELSE '[]'::jsonb END,
            -- Bild-Karte (Vorlage progress wie die Erinnerung „Kredit bald abbezahlt“, ohne Feld-Reihe): dieselben Werte, eine Zahl
            -- je Zeitraum (der Jahreswert steht nur im Text); Symbol wie in der Liste der festen Ausgaben.
            -- Abschalten als Zusatz-Knopf: Bild und Text-Fassung tragen ihn gleich, fn_render_prompt zeigt ihn nur dem Owner
            'extra_buttons', jsonb_build_array(jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_price_up')),
            'picture', jsonb_build_object('template', 'progress',
                'data', jsonb_build_object(
                    'title', core.fn_ui_tpl('finance.price_up.pic_title', jsonb_build_object('account', p_item->>'account_label')),
                    'headline', core.fn_ui_money((p_item->>'diff')::numeric, p_item->>'currency', true),
                    'headline_note', core.fn_ui_tpl('finance.price_up.pic_more', jsonb_build_object('per', v.per)),
                    'cells', 0, 'filled', 0,
                    'rows', jsonb_build_array(jsonb_build_object(
                        'symbol', finance.fn_list_symbol('recurring',
                                      CASE WHEN EXISTS (SELECT 1 FROM finance.insurances i
                                                         WHERE i.recurring_payment_id = (p_item->>'head_id')::int) THEN 'insurance' ELSE 'expense' END),
                        'name', p_item->>'name', 'value', v.new,
                        'note', core.fn_ui_tpl('finance.price_up.pic_source', '{}'::jsonb),
                        'detail', core.fn_ui_tpl('finance.price_up.pic_before', jsonb_build_object('old', v.old, 'per', v.per)))),
                    'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(current_date)))),
                'caption', jsonb_build_object('key', 'finance.price_up.pic_caption',
                    'params', jsonb_build_object('name', p_item->>'name', 'account', p_item->>'account_label',
                                                 'diff', v.diff, 'per', v.per, 'new', v.new)))),
        'options', jsonb_build_array(jsonb_build_object('key', 'take', 'label_key', 'finance.price_up.btn_take'),
                                     jsonb_build_object('key', 'wrong', 'label_key', 'finance.price_up.btn_wrong')))
      FROM v;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_card(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_price_up_open(p_notice_id int)
RETURNS boolean
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM finance.price_up_notices n
                     JOIN finance.recurring_payments h ON h.id = COALESCE(finance.fn_recurring_lineage_head(n.root_id), n.root_id)
                    WHERE n.id = p_notice_id AND n.status = 'asked' AND h.status = 'active'
                      AND (h.valid_to IS NULL OR h.valid_to > CURRENT_DATE) AND round(abs(h.amount) * 100) <> n.amount_cents);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_open(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_price_up_morning(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src  CONSTANT text := 'finance:price_up';
    v_pid  text  := p->>'person_id';
    v_chat text  := p->>'chat_id';
    v_out  jsonb := '[]'::jsonb;
    it     jsonb;
    v_card jsonb;
    n      finance.price_up_notices%ROWTYPE;
BEGIN
    IF NOT core.fn_reminder_allowed('remind_price_up', v_pid) THEN RETURN v_out; END IF;
    PERFORM core.fn_notify_forget_before(c_src, (current_date - 400)::timestamptz);
    FOR it IN SELECT e FROM jsonb_array_elements(finance.fn_price_increases('{}'::jsonb)->'items') WITH ORDINALITY x(e, o)
               WHERE e->>'recipient_person_id' = v_pid ORDER BY o LOOP
        INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
        VALUES ((it->>'root_id')::int, round((it->>'amount_new')::numeric * 100)::bigint,
                round((it->>'amount_old')::numeric * 100)::bigint, (it->>'due_date')::date, v_pid)
        ON CONFLICT ON CONSTRAINT price_up_notices_subject_key DO UPDATE
           SET ask_count = finance.price_up_notices.ask_count
                         + CASE WHEN core.fn_notify_told(c_src, finance.price_up_notices.id || ':' || finance.price_up_notices.ask_count) THEN 1 ELSE 0 END,
               asked_at = now(), person_id = excluded.person_id
        RETURNING * INTO n;
        CONTINUE WHEN finance.fn_price_up_prompt(v_chat, n.id) IS NOT NULL;
        -- Fusszeile nur fuer Mitglieder: der Owner hat den Abschalt-Knopf, ein Mitglied pausiert nur in /reminders
        v_card := finance.fn_price_up_card(it, CASE WHEN p->>'role' = 'owner' THEN NULL ELSE 'core.reminders.card_footer' END);
        PERFORM core.fn_queue_package_prompt(jsonb_build_object('kind', 'price_up', 'chat_id', v_chat, 'prepared', true,
                   'agent', 'agent.finance', 'card', v_card->'card', 'options', v_card->'options',
                   'payload', jsonb_build_object('notice_id', n.id, 'subject', n.id::text, 'item', it,
                       'label', format('price increase notice: %s', it->>'name'))));
    END LOOP;
    FOR n IN SELECT * FROM finance.price_up_notices x WHERE x.person_id = v_pid AND x.status = 'asked' ORDER BY x.asked_at, x.id LOOP
        IF finance.fn_price_up_open(n.id) AND finance.fn_price_up_prompt(v_chat, n.id) IS NOT NULL
           AND core.fn_morning_reserve(c_src, n.id || ':' || n.ask_count) THEN
            v_out := v_out || jsonb_build_object('key', 'price_up:' || n.id,
                'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', n.id || ':' || n.ask_count)));
        END IF;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_morning(jsonb) FROM public;

-- lebende Frage zu dieser Meldung im Chat (READ): id | NULL
CREATE OR REPLACE FUNCTION finance.fn_price_up_prompt(p_chat text, p_notice_id int)
RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT max(c.id) FROM agent.chat_prompts c
     WHERE c.chat_id = p_chat AND c.kind = 'price_up' AND c.status IN ('open', 'queued') AND c.payload->>'subject' = p_notice_id::text;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_prompt(text, int) FROM public;
