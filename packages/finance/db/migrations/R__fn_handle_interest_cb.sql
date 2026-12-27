-- ============================================================
-- fn_handle_interest_cb (CALLBACK HANDLER) -- Registry-Handler des Callback-Prefix 'int' (nur Owner)
--   Knoepfe der Frage "Zinsgutschrift buchen?" (cron_remind_interest). Der Tipp ist das HITL: die Frage zeigt denselben Betrag, den
--   der Knopf traegt, und genau der wird gebucht (keine zweite Rechnung zwischen Frage und Tipp).
--   int:book:<konto>:<periode>:<gutschrift>:<betrag> -> fn_book_interest_occurrence -> Zeile interest_booked | already_booked | book_failed.
--   int:other:<konto>:<periode> -> neue Nachricht (reply) interest_defer mit den Knoepfen int:later und int:skip; den richtigen Betrag
--     schreibt der Nutzer, tool_book_interest bucht ihn.
--   int:later:<konto>:<periode> -> kein Write (das Vorkommen bleibt offen, der Cron fragt morgen wieder), Zeile remind_tomorrow.
--   int:skip:<konto>:<periode>  -> fn_skip_interest_occurrence, Zeile skipped.
--   Schon gebuchte Periode: bei jedem Knopf nur die Zeile already_booked, nie ein Skip dazu.
--   p: {data, chat_id, chat_type}. Rueckgabe {ok:true, edit?:{keep_text, append}, reply?:{text, buttons}} |
--   {ok:false, reason (not_allowed|bad_data|already_booked|not_booked), toast?, edit?}. Nie RAISE (EXCEPTION WHEN OTHERS).
--   Tests: tests/db/finance/test_fn_handle_interest_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_interest_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_m    text[] := regexp_match(COALESCE(p->>'data', ''),
        '^int:(?:(book):([0-9]{1,9}):([0-9]{4}-[0-9]{2}-[0-9]{2}):([0-9]{4}-[0-9]{2}-[0-9]{2}):([0-9]{1,12}(?:[.][0-9]{1,4})?)|(other|later|skip):([0-9]{1,9}):([0-9]{4}-[0-9]{2}-[0-9]{2}))$');
    v_act  text := COALESCE(v_m[1], v_m[6]);
    v_acct int  := COALESCE(v_m[2], v_m[7])::int;
    v_tap  jsonb;
    v_lang text;
    v_name text;
    v_pend date;
    v_r    jsonb;
BEGIN
    v_tap := finance.fn_owner_tap(p->>'chat_id');
    v_lang := v_tap->>'lang';
    IF v_tap ? 'refusal' THEN RETURN v_tap->'refusal'; END IF;
    SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_name FROM finance.accounts a WHERE a.id = v_acct;
    IF v_name IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_data', 'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
    END IF;
    v_pend := COALESCE(v_m[3], v_m[8])::date;

    IF EXISTS (SELECT 1 FROM finance.transactions t
                WHERE t.account_id = v_acct AND t.category = 'interest' AND t.interest_period_end = v_pend) THEN
        v_r := jsonb_build_object('ok', false, 'code', 'already_booked');
    ELSIF v_act = 'book' THEN
        v_r := finance.fn_book_interest_occurrence(jsonb_build_object(
            'account_id', v_acct, 'period_end', v_pend, 'value_date', v_m[4], 'amount', v_m[5]));
    ELSIF v_act = 'other' THEN
        RETURN jsonb_build_object('ok', true, 'reply', jsonb_build_object(
            'text', core.fn_ui_text('finance.dialog.interest_defer', v_lang, jsonb_build_object('account', v_name)),
            'buttons', jsonb_build_array(jsonb_build_array(
                jsonb_build_object('text', core.fn_ui_text('finance.dialog.btn_tomorrow', v_lang), 'data', format('int:later:%s:%s', v_acct, v_pend)),
                jsonb_build_object('text', core.fn_ui_text('finance.dialog.btn_skip', v_lang), 'data', format('int:skip:%s:%s', v_acct, v_pend))))));
    ELSIF v_act = 'skip' THEN
        PERFORM finance.fn_skip_interest_occurrence(jsonb_build_object('account_id', v_acct, 'period_end', v_pend));
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append',
            core.fn_ui_text('finance.dialog.skipped', v_lang, jsonb_build_object('name', v_name))));
    ELSE
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append',
            core.fn_ui_text('finance.dialog.remind_tomorrow', v_lang, jsonb_build_object('name', v_name))));
    END IF;

    IF (v_r->>'ok')::boolean THEN
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append',
            core.fn_ui_text('finance.dialog.interest_booked', v_lang, jsonb_build_object('account', v_name))));
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', CASE v_r->>'code' WHEN 'already_booked' THEN 'already_booked' ELSE 'not_booked' END,
        'edit', jsonb_build_object('keep_text', true, 'append', core.fn_ui_text(
            CASE v_r->>'code' WHEN 'already_booked' THEN 'finance.dialog.already_booked' ELSE 'finance.dialog.book_failed' END,
            v_lang, jsonb_build_object('name', v_name))));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_data', 'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
END;
$$;
