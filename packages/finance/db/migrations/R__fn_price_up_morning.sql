-- ============================================================
-- fn_price_up_morning (WRITE, VOLATILE) -- Meldungen "Preis gestiegen", die heute in die Morgen-Nachricht einer Person gehoeren
--   Schalter remind_price_up; aus -> nichts angelegt. Zwei Schritte:
--     1. Jede Erhoehung aus finance.fn_price_increases fuer diese Person bekommt ihre Zeile finance.price_up_notices (neu, oder
--        Nachfrage: ask_count + 1, asked_at neu; ging die vorige nie hinaus, bleibt der Zaehler) und ihre vorbereitete
--        offene Frage (finance.fn_notice_ask).
--     2. Dran ist jede noch offene Meldung (fn_price_up_open) mit Frage, deren Zaehlerstand noch nicht gemeldet ist (finance.fn_notice_due).
--   Merker 'finance:price_up', Key <meldung>:<ask_count>.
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
DROP FUNCTION IF EXISTS finance.fn_price_up_prompt(text, int);   -- jetzt finance.fn_notice_prompt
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
                        'symbol', finance.fn_recurring_symbol((p_item->>'head_id')::int),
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
    v_pid  text  := p->>'person_id';
    v_chat text  := p->>'chat_id';
    it     jsonb;
    v_id   int;
BEGIN
    IF NOT core.fn_reminder_allowed('remind_price_up', v_pid) THEN RETURN '[]'::jsonb; END IF;
    PERFORM core.fn_notify_forget_before('finance:price_up', (current_date - 400)::timestamptz);
    FOR it IN SELECT e FROM finance.fn_notice_items(finance.fn_price_increases('{}'::jsonb)->'items', v_pid) e LOOP
        INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
        VALUES ((it->>'root_id')::int, round((it->>'amount_new')::numeric * 100)::bigint,
                round((it->>'amount_old')::numeric * 100)::bigint, (it->>'due_date')::date, v_pid)
        ON CONFLICT ON CONSTRAINT price_up_notices_subject_key DO UPDATE
           SET ask_count = finance.fn_notice_next_count('price_up', finance.price_up_notices.id, finance.price_up_notices.ask_count),
               asked_at = now(), person_id = excluded.person_id
        RETURNING id INTO v_id;
        CONTINUE WHEN finance.fn_notice_prompt(v_chat, 'price_up', v_id) IS NOT NULL;
        -- Fusszeile nur fuer Mitglieder: der Owner hat den Abschalt-Knopf, ein Mitglied pausiert nur in /reminders
        PERFORM finance.fn_notice_ask(v_chat, 'price_up', v_id, it,
            finance.fn_price_up_card(it, CASE WHEN p->>'role' = 'owner' THEN NULL ELSE 'core.reminders.card_footer' END),
            format('price increase notice: %s', it->>'name'));
    END LOOP;
    RETURN finance.fn_notice_due(v_chat, 'price_up', (SELECT jsonb_agg(jsonb_build_object('id', x.id, 'ask_count', x.ask_count) ORDER BY x.asked_at, x.id)
        FROM finance.price_up_notices x WHERE x.person_id = v_pid AND x.status = 'asked' AND finance.fn_price_up_open(x.id)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_morning(jsonb) FROM public;
