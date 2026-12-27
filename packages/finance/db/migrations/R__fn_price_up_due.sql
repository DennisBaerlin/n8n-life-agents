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
--     * eine fruehere Meldung, deren Senden Telegram nie bestaetigt hat, geht zuerst hinaus (resume), an dem Tag keine weitere.
--   Eingabe p: {footer_key (Katalog-Key der Fusszeile, aus dem Cron-Workflow; nur fuer Mitglieder, der Owner hat den Abschalt-Knopf)}.
--   Rueckgabe {ok:true, items:[{chat_id, prompt_id, person_id, notice_id (fehlt beim Nachholen)}]}.
--   Familie: fn_price_up_card(p_item jsonb, p_footer text) = Karten-Spezifikation + zwei Knoepfe [Ja, Betrag aendern]
--   [Nein, Betrag lassen] (Satz finance.price_up.ask, beim Jahres-Takt ask_year ohne Jahreswert; Name immer mit
--   Konto, Baustein finance.price_up.name_on_account); Werte typisiert (core.fn_ui_money), gerendert beim Senden in der Sprache des Empfaengers.
--   Dazu card.picture (Bild-Karte, core.fn_render_prompt): Vorlage progress, Kopf mit Konto, Mehrbetrag je Takt, eine Zeile mit
--   Symbol, Name, neuem und altem Betrag; Zeile unter dem Bild finance.price_up.pic_caption; Abschalt-Knopf remind_price_up als
--   card.extra_buttons (Bild und Text-Fassung).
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
    -- Owner ueber das Paket-Fenster (agent.fn_owner_person_id ist fuer finance_rw gesperrt)
    v_owner  text   := (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' LIMIT 1);
    v_pid    text;
    v_chat   text;
    v_card   jsonb;
    v_q      jsonb;
    v_nid    int;
BEGIN
    FOR v_pid IN SELECT hp.person_id FROM core.fn_household_persons() hp LOOP
        v_chat := core.fn_person_chat_id(v_pid);
        CONTINUE WHEN v_chat IS NULL OR NOT core.fn_reminder_allowed('remind_price_up', v_pid);
        v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'price_up', 'chat_id', v_chat, 'agent', 'agent.finance',
                   'options', '[]'::jsonb, 'resume', true));
        IF (v_q->>'ok')::boolean THEN
            v_done := v_done || v_pid;
            v_out := v_out || jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->>'prompt_id', 'person_id', v_pid);
        END IF;
    END LOOP;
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
            -- Fusszeile nur fuer Mitglieder: der Owner hat den Abschalt-Knopf, ein Mitglied pausiert nur in /reminders
            v_card := finance.fn_price_up_card(it, CASE WHEN v_pid = v_owner THEN NULL ELSE v_footer END);
            v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'price_up', 'chat_id', v_chat,
                       'agent', 'agent.finance', 'card', v_card->'card', 'options', v_card->'options',
                       'payload', jsonb_build_object('notice_id', v_nid, 'subject', v_nid::text, 'item', it,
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
