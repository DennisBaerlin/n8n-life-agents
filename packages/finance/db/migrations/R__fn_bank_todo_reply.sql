-- ============================================================
-- fn_bank_todo_reply (READ, STABLE) -- die Nachricht zu einer Gruppe offener Bank-Auftraege (Morgen-Nachricht, „Was ist offen?“, „Als Text zeigen“)
--   Noch nicht jeder Auftrag gemeldet (fn_bank_todo_told_on): Liste mit Einleitung. Sonst ist es eine Nachfrage: bei genau einem Auftrag, der ein
--   eigener Uebertrag ist (kein Besitzer wie Sparziel, kein Ende, nicht stop), die Karte „Dauerauftrag noch offen“ mit Text-Fassung, sonst die Liste
--   mit der Frage davor. Ein Ende steht nur in der Liste (letzte Ausfuehrung), ohne diese Angabe liefe der Auftrag bei der Bank endlos.
--   „Vorher“ ist das Glied, das vor der ersten noch offenen Aenderung galt (fn_bank_todo_since): Das laeuft bei der Bank noch, auch nach
--   einer zweiten Aenderung. Ist es das geltende selbst (nachtraeglich korrigiert), kennt niemand den Stand bei der Bank, dann steht nur der neue Betrag da.
--   Eingabe: p_group (Eintrag aus fn_bank_todo_groups), p_pid, p_owner (Empfaenger), p_lang.
--   Rueckgabe: {text, buttons[, picture {template, lang, data, caption, buttons}]}; Abschalten nur am Text.
--   Familie: fn_bank_todo_bank(p_group, p_pid, p_owner) = {bank, holder} fuer die Texte; holder „ (Name)“ nur beim Owner und fremdem Konto.
--   fn_bank_todo_when(p_rp_id, p_lang) = Tag der Ausfuehrung in Worten („am 1. jedes Monats“).
--   Tests: tests/db/finance/test_fn_bank_todo_nudge.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_bank(p_group jsonb, p_pid text, p_owner boolean)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('bank', COALESCE(p_group->>'bank', ''),
        'holder', CASE WHEN p_owner AND p_group->>'holder_name' IS NOT NULL AND p_group->>'holder_person_id' IS DISTINCT FROM p_pid THEN ' (' || (p_group->>'holder_name') || ')' ELSE '' END);
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_bank(jsonb, text, boolean) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_bank_todo_when(p_rp_id int, p_lang text)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r finance.recurring_payments%ROWTYPE;
BEGIN
    SELECT * INTO r FROM finance.recurring_payments WHERE id = p_rp_id;
    IF cardinality(r.schedule_days_of_month) > 0 THEN
        RETURN core.fn_ui_text('finance.bank_todo.rhythm_days', p_lang, jsonb_build_object('days', array_to_string(r.schedule_days_of_month, ', ')));
    ELSIF r.schedule_unit = 'month' AND COALESCE(r.schedule_interval, 1) = 1 AND r.schedule_day_of_month > 0 THEN
        RETURN core.fn_ui_text('finance.card.every_month_day', p_lang, jsonb_build_object('day', r.schedule_day_of_month::text));
    ELSIF r.schedule_unit = 'month' AND COALESCE(r.schedule_interval, 1) = 1 AND r.schedule_day_of_month < 0 THEN
        RETURN core.fn_ui_render_values(core.fn_ui_month_day(r.schedule_day_of_month), p_lang) #>> '{}';
    END IF;
    RETURN finance.fn_recurring_rhythm_text(r.schedule_unit, r.schedule_interval, r.schedule_day_of_month, p_lang);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_when(int, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_bank_todo_reply(p_group jsonb, p_pid text, p_owner boolean, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_item jsonb := p_group->'items'->0;
    v_bank jsonb := finance.fn_bank_todo_bank(p_group, p_pid, p_owner);
    v_any  boolean := p_group->>'bank' IS NULL;
    v_tap  text := 'btodo:' || (p_group->>'first_id') || ':' || (p_group->>'max_id');
    v_off  jsonb := jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', p_lang),
                        'data', CASE WHEN p_owner THEN 'cron_off:remind_bank_todo' ELSE 'rem:off:remind_bank_todo_person' END));
    v_told boolean := NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_group->'items') i
                                   WHERE finance.fn_bank_todo_told_on((i->>'id')::int, CASE WHEN p_owner THEN 'owner' ELSE p_pid END) IS NULL);
    h      finance.recurring_payments%ROWTYPE;
    b      finance.recurring_payments%ROWTYPE;
    v_from jsonb; v_to jsonb; v_cur text; v_sum text; v_old text; v_when text; v_was text; v_ab text; v_hint text; v_ask text; v_yes jsonb;
BEGIN
    SELECT r.* INTO h FROM finance.recurring_payments r WHERE r.id = (v_item->>'head')::int;
    IF NOT v_told OR jsonb_array_length(p_group->'items') <> 1 OR v_item->>'event' = 'stop' OR v_item->>'kind' IS DISTINCT FROM 'standing_order'
       OR finance.fn_recurring_owner(h.id) IS NOT NULL OR h.valid_to IS NOT NULL THEN
        RETURN jsonb_build_object(
            'text', core.fn_ui_text(CASE WHEN v_told AND v_any THEN 'finance.bank_todo.nudge_generic' WHEN v_told THEN 'finance.bank_todo.nudge'
                                         WHEN v_any THEN 'finance.bank_todo.intro_generic' ELSE 'finance.bank_todo.intro' END, p_lang, v_bank)
                || E'\n\n' || (SELECT string_agg(i.o || '. ' || (SELECT string_agg(core.fn_ui_render_values(l.e, p_lang) #>> '{}', ' ' ORDER BY l.o)
                                        FROM jsonb_array_elements(i.e->'line') WITH ORDINALITY l(e, o) WHERE jsonb_typeof(l.e) <> 'null'),
                                    E'\n' ORDER BY i.o)
                                 FROM jsonb_array_elements(p_group->'items') WITH ORDINALITY i(e, o))
                || E'\n\n' || core.fn_ui_text('finance.bank_todo.howto', p_lang),
            'buttons', jsonb_build_array(
                jsonb_build_array(jsonb_build_object('data', v_tap, 'text',
                    core.fn_ui_text(CASE WHEN v_any THEN 'finance.bank_todo.btn_done_generic' ELSE 'finance.bank_todo.btn_done' END, p_lang, v_bank))),
                v_off));
    END IF;

    SELECT a.currency INTO v_cur FROM finance.accounts a WHERE a.id = h.account_id;
    v_sum := core.fn_fmt_money(abs(h.amount), v_cur, p_lang);
    v_when := finance.fn_bank_todo_when(h.id, p_lang);
    IF v_item->>'event' = 'change' THEN
        SELECT r.* INTO b FROM finance.recurring_payments r
         WHERE r.id IN (SELECT finance.fn_recurring_lineage(h.id)) AND r.created_at < finance.fn_bank_todo_since((v_item->>'id')::int)
         ORDER BY r.valid_from DESC, r.id DESC LIMIT 1;
        v_old := NULLIF(core.fn_fmt_money(abs(b.amount), v_cur, p_lang), v_sum);
        v_was := CASE WHEN b.id IS NOT NULL THEN NULLIF(finance.fn_bank_todo_when(b.id, p_lang), v_when) END;
    END IF;
    v_from := finance.fn_card_account(h.account_id);
    v_to := finance.fn_card_account(h.target_account_id);
    v_ab := core.fn_ui_render_values(core.fn_ui_day(GREATEST(h.first_payment_date, h.valid_from)), p_lang) #>> '{}';
    v_bank := v_bank || jsonb_build_object('amount', v_sum);
    v_hint := core.fn_ui_text(CASE WHEN v_item->>'event' = 'setup' THEN CASE WHEN v_any THEN 'finance.bank_todo.hint_setup_generic' ELSE 'finance.bank_todo.hint_setup' END
                                   WHEN v_old IS NULL AND v_was IS NOT NULL THEN CASE WHEN v_any THEN 'finance.bank_todo.hint_change_terms_generic' ELSE 'finance.bank_todo.hint_change_terms' END
                                   WHEN v_any THEN 'finance.bank_todo.hint_change_generic' ELSE 'finance.bank_todo.hint_change' END, p_lang, v_bank);
    v_ask := core.fn_ui_text(CASE WHEN v_item->>'event' = 'setup' THEN CASE WHEN v_any THEN 'finance.bank_todo.ask_setup_generic' ELSE 'finance.bank_todo.ask_setup' END
                                  WHEN v_any THEN 'finance.bank_todo.ask_change_generic' ELSE 'finance.bank_todo.ask_change' END, p_lang, v_bank);
    v_yes := jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('finance.bank_todo.btn_yes', p_lang), 'data', v_tap),
                               jsonb_build_object('text', core.fn_ui_text('finance.bank_todo.btn_later', p_lang), 'data', v_tap || ':later'));
    RETURN jsonb_build_object(
        'text', concat_ws(E'\n', v_hint, '',
            core.fn_ui_text(CASE WHEN v_from ? 'detail' THEN 'finance.card.line_from_bank' ELSE 'finance.card.line_from' END, p_lang, jsonb_build_object('account', v_from->>'name', 'bank', v_from->>'detail')),
            core.fn_ui_text(CASE WHEN v_to ? 'detail' THEN 'finance.card.line_to_bank' ELSE 'finance.card.line_to' END, p_lang, jsonb_build_object('account', v_to->>'name', 'bank', v_to->>'detail')),
            CASE WHEN v_old IS NULL THEN core.fn_ui_text('finance.card.line_amount', p_lang, jsonb_build_object('amount', v_sum))
                 ELSE core.fn_ui_text('finance.card.line_amount_change', p_lang, jsonb_build_object('before', v_old, 'after', v_sum)) END,
            core.fn_ui_text('finance.card.line_effective', p_lang, jsonb_build_object('date', v_ab)),
            CASE WHEN v_was IS NULL THEN core.fn_ui_text('finance.card.line_when', p_lang, jsonb_build_object('when', v_when))
                 ELSE core.fn_ui_text('finance.card.line_when_change', p_lang, jsonb_build_object('before', v_was, 'after', v_when)) END,
            '', v_ask),
        'buttons', jsonb_build_array(v_yes, v_off),
        'picture', jsonb_build_object('template', 'notice', 'lang', p_lang, 'caption', v_ask,
            'buttons', jsonb_build_array(v_yes, jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.list.show_text', p_lang), 'data', v_tap || ':text'))),
            'data', core.fn_ui_render_values(jsonb_build_object(
                'title', core.fn_ui_tpl('finance.bank_todo.pic_title'),
                'accounts', jsonb_build_array(
                    v_from || jsonb_build_object('name', core.fn_ui_tpl('finance.card.from_account', jsonb_build_object('account', v_from->>'name'))),
                    v_to || jsonb_build_object('name', core.fn_ui_tpl('finance.card.to_account', jsonb_build_object('account', v_to->>'name')))),
                'body', (SELECT jsonb_agg(x.e ORDER BY x.o) FROM (VALUES
                    (1, CASE WHEN v_old IS NOT NULL THEN finance.fn_bank_todo_change(v_old, v_sum)
                             WHEN v_was IS NULL THEN jsonb_build_object('single', jsonb_build_object('label', core.fn_ui_tpl('finance.card.amount'), 'value', v_sum)) END),
                    (2, CASE WHEN v_was IS NOT NULL THEN finance.fn_bank_todo_change(v_was, v_when) END),
                    (3, CASE WHEN v_old IS NULL AND v_was IS NOT NULL THEN jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.card.amount'), 'value', v_sum)) END),
                    (4, jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.label.effective_from'), 'value', v_ab))),
                    (5, CASE WHEN v_was IS NULL THEN jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.card.when'), 'value', v_when)) END)) x(o, e)
                    WHERE x.e IS NOT NULL),
                'hint', v_hint,
                'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(core.fn_today())))), p_lang)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_reply(jsonb, text, boolean, text) FROM public;

-- Vorher/Nachher-Paar der Karten-Vorlage notice
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_change(p_before text, p_after text)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('change', jsonb_build_object(
        'before', jsonb_build_object('label', core.fn_ui_tpl('finance.card.before'), 'value', p_before),
        'after', jsonb_build_object('label', core.fn_ui_tpl('finance.card.after'), 'value', p_after)));
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_change(text, text) FROM public;
