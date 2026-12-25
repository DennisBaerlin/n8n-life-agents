-- ============================================================
-- fn_set_statement_expense (ATOMIC WRITE) -- eine Einzelausgabe eines Kontoauszugs umsortieren (Alltag <-> Sonderausgabe)
--   Eingabe jsonb: account_id, expense_id (finance.large_expenses), expense_kind (oneoff | everyday). Aufruf nur ueber
--   fn_set_account (tool_set_account), das andere Felder im selben Aufruf ablehnt.
--   Gebucht wird nichts: nur die Schaetzung der Alltagsausgaben rechnet danach anders (fn_account_everyday_basis).
--   card_lines: Empfaenger, Betrag mit Datum und Konto, neue und bisherige Einordnung, Schaetzung vorher/nachher. Aendert
--   sie sich nicht (fester Betrag, zu wenige Auszuege, Auszug zaehlt nicht mit), steht stattdessen ein Hinweis.
--   Rueckgabe: {ok:true, account_id, label, expense_kind, everyday_per_month (neue Schaetzung, positiv; NULL = unveraendert),
--   card_lines[]} | {ok:false, code: invalid_kind | expense_unknown | already_set, reason}
--   Tests: tests/db/finance/test_fn_set_statement_expense.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_statement_expense(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_acct   INT  := (p->>'account_id')::int;
    v_kind   TEXT := lower(btrim(COALESCE(p->>'expense_kind', '')));
    v_id     INT  := CASE WHEN btrim(COALESCE(p->>'expense_id', '')) ~ '^[0-9]{1,9}$' THEN btrim(p->>'expense_id')::int END;
    v_e      RECORD;
    v_before RECORD;
    v_after  RECORD;
    v_moves  BOOLEAN;
BEGIN
    IF v_kind NOT IN ('oneoff', 'everyday') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_kind', 'reason', 'expense_kind must be oneoff or everyday.');
    END IF;
    SELECT e.*, a.currency, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label INTO v_e
    FROM finance.statement_expenses e
    JOIN finance.bank_statements s ON s.id = e.statement_id
    JOIN finance.accounts a ON a.id = s.account_id
    WHERE e.id = v_id AND s.account_id = v_acct
    FOR UPDATE OF e;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'code', 'expense_unknown',
            'reason', 'This account has no such expense. Read finance.large_expenses again and pass its expense_id.');
    END IF;
    IF v_e.is_oneoff = (v_kind = 'oneoff') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_set', 'reason', 'This expense already counts as '
            || CASE v_kind WHEN 'oneoff' THEN 'a one-off expense.' ELSE 'everyday spending.' END);
    END IF;

    SELECT * INTO v_before FROM finance.fn_account_everyday_per_day(v_acct);
    UPDATE finance.statement_expenses SET is_oneoff = (v_kind = 'oneoff') WHERE id = v_id;
    SELECT * INTO v_after FROM finance.fn_account_everyday_per_day(v_acct);
    v_moves := v_after.source = 'estimate' AND v_after.per_month IS DISTINCT FROM v_before.per_month;

    RETURN jsonb_build_object('ok', true, 'account_id', v_acct, 'label', v_e.label, 'expense_kind', v_kind,
        'everyday_per_month', CASE WHEN v_moves THEN -v_after.per_month END,
        'card_lines', jsonb_build_array(
            CASE WHEN v_e.payee IS NULL THEN jsonb_build_object('kind', 'key', 'value', 'finance.label.expense_unnamed')
                 ELSE jsonb_build_object('kind', 'text', 'value', v_e.payee) END
                || jsonb_build_object('label', 'finance.label.expense_payee', 'object', true),
            core.fn_ui_money(abs(v_e.amount), v_e.currency) || jsonb_build_object('label', 'finance.label.expense_on', 'headline', true,
                'label_params', jsonb_build_object('date', core.fn_ui_date(v_e.expense_date), 'account', v_e.label)),
            jsonb_build_object('label', 'finance.label.expense_kind', 'kind', 'key',
                'value', CASE v_kind WHEN 'oneoff' THEN 'finance.label.expense_oneoff' ELSE 'finance.label.expense_everyday' END,
                'before', core.fn_ui_tpl('finance.tpl.before', jsonb_build_object('value', jsonb_build_object('kind', 'key',
                    'value', CASE v_kind WHEN 'oneoff' THEN 'finance.label.expense_everyday' ELSE 'finance.label.expense_oneoff' END)))),
            CASE WHEN v_moves
                 THEN core.fn_ui_tpl('finance.tpl.about', jsonb_build_object('amount', core.fn_ui_money(-v_after.per_month, v_e.currency, false, true)))
                      || jsonb_build_object('label', 'finance.label.everyday_estimate',
                             'before', core.fn_ui_tpl('finance.tpl.before_about',
                                           jsonb_build_object('amount', core.fn_ui_money(-v_before.per_month, v_e.currency, false, true))))
                 ELSE jsonb_build_object('kind', 'note', 'value', 'finance.note.expense_no_effect') END));
END;
$$;
