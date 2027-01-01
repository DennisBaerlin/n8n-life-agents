-- ============================================================
-- finance.fn_morning_due(p) (WRITE) -- was aus den Finanzen heute in die Morgen-Nachricht dieser Person gehoert (core.fn_morning_claim)
--   Bank-Auftraege, beendete Auftraege, auslaufende Kredite, Preise, Abbuchungstage, Kreditkarten, der Dauerauftrag zum Ausgleich, Zinsen und fehlende Kurse entscheidet je ihre eigene Quelle; hier dazu die Unterlagen (nur Owner):
--     statements  faellige Kontoauszuege (finance.fn_statements_due), je Monat eine Runde ab jedem Tag aus finance.statement_ask_days,
--                 frueheste Wiederholung nach finance.docs_ask_gap_days Tagen (Schalter reconcile_accounts);
--     pensions    faellige Renteninformationen, einmal im Monat ab finance.pension_ask_day (Schalter remind_pension_statement).
--   War der Rechner am Stichtag aus oder die Person in einer Pause, kommt die Runde am naechsten moeglichen Tag.
--   Merker 'finance:docs', Keys statements:<JJJJMM>:<runde> und pensions:<JJJJMM>, reserviert mit core.fn_morning_reserve.
--   p: {person_id, chat_id, role, on (Stichtag, default heute)}. RUECKGABE: [{key, latches:[{source, key}]}]; die Schluessel liefert
--   finance.fn_open_items (bank_end, loan_end und die Kurse nur auf Nachfrage). Wirft eine Quelle, steht dafuer {source, error}, die uebrigen gelten.
--   Familie: fn_docs_morning(kind statements|pensions, on) (WRITE) = die Unterlagen allein.
--   INVOKER unter der Host-Rolle. Tests: tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_docs_morning(p_kind text, p_on date)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src   CONSTANT text := 'finance:docs';
    v_day   int := extract(day FROM p_on)::int;
    v_key   text := p_kind || ':' || to_char(p_on, 'YYYYMM');
    v_round int;
BEGIN
    IF NOT core.fn_reminder_allowed(CASE p_kind WHEN 'statements' THEN 'reconcile_accounts' ELSE 'remind_pension_statement' END, NULL) THEN
        RETURN '[]'::jsonb;
    END IF;
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    IF p_kind = 'statements' THEN
        v_round := (SELECT count(*) FROM unnest(string_to_array(core.fn_config_require('finance', 'finance', 'statement_ask_days'), ',')) d WHERE d::int <= v_day);
        v_key := v_key || ':' || v_round;
        -- Abstand nur zu wirklich Gesendetem (ohne Frist festgeschrieben), nicht zu einem gestorbenen Lauf
        IF v_round = 0 OR EXISTS (SELECT 1 FROM core.notification_state s
                                   WHERE s.source = c_src AND s.key LIKE 'statements:%' AND s.state = 'fired' AND s.expires_at IS NULL
                                     AND core.fn_today(s.last_fired_at) > p_on - core.fn_config_require('finance', 'finance', 'docs_ask_gap_days')::int) THEN
            RETURN '[]'::jsonb;
        END IF;
    ELSIF v_day < core.fn_config_require('finance', 'finance', 'pension_ask_day')::int THEN
        RETURN '[]'::jsonb;
    END IF;
    IF (finance.fn_docs_due_message(jsonb_build_object('kind', p_kind))->>'count')::int > 0 AND core.fn_morning_reserve(c_src, v_key) THEN
        RETURN jsonb_build_array(jsonb_build_object('key', p_kind, 'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_key))));
    END IF;
    RETURN '[]'::jsonb;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_docs_morning(text, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_morning_due(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_on    date;
    v_out   jsonb := '[]'::jsonb;
    v_part  text;
BEGIN
    IF COALESCE(p->>'role', '') NOT IN ('owner', 'partner') THEN RETURN v_out; END IF;
    v_on := COALESCE((core.fn_resolve_input_dates(p, ARRAY['on'])->'p'->>'on')::date, core.fn_today());
    FOREACH v_part IN ARRAY ARRAY['bank_todo', 'bank_end', 'loan_end', 'price_up', 'debit_day', 'card_bill', 'balance_order', 'interest', 'price_gap', 'statements', 'pensions'] LOOP
        CONTINUE WHEN v_part IN ('statements', 'pensions') AND p->>'role' <> 'owner';
        BEGIN
            v_out := v_out || CASE v_part
                WHEN 'bank_todo' THEN finance.fn_bank_todo_morning(p, v_on)
                WHEN 'bank_end'  THEN finance.fn_bank_end_morning(p, v_on)
                WHEN 'loan_end'  THEN finance.fn_loan_end_morning(p, v_on)
                WHEN 'price_up'  THEN finance.fn_price_up_morning(p)
                WHEN 'debit_day' THEN finance.fn_debit_day_morning(p)
                WHEN 'card_bill' THEN finance.fn_card_bill_morning(p)
                -- nach debit_day und card_bill: eine dort eben gestellte Frage zum Konto geht vor
                WHEN 'balance_order' THEN finance.fn_balance_order_morning(p)
                WHEN 'interest'  THEN finance.fn_interest_morning(p, v_on)
                WHEN 'price_gap' THEN finance.fn_price_gap_morning(p)
                ELSE finance.fn_docs_morning(v_part, v_on) END;
        EXCEPTION WHEN OTHERS THEN
            v_out := v_out || jsonb_build_array(jsonb_build_object('source', v_part, 'error', SQLERRM));
        END;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_morning_due(jsonb) FROM public;
