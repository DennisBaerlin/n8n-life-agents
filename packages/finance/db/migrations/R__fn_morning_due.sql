-- ============================================================
-- finance.fn_morning_due(p) (WRITE) -- was aus den Finanzen heute in die Morgen-Nachricht dieser Person gehoert (core.fn_morning_claim)
--   Bank-Auftraege, beendete Auftraege, auslaufende Kredite und Preise entscheidet je ihre eigene Quelle; hier dazu die Unterlagen (nur Owner):
--     statements  faellige Kontoauszuege (finance.fn_statements_due), je Monat eine Runde ab jedem Tag aus finance.statement_ask_days,
--                 frueheste Wiederholung nach finance.docs_ask_gap_days Tagen (Schalter reconcile_accounts);
--     pensions    faellige Renteninformationen, einmal im Monat ab finance.pension_ask_day (Schalter remind_pension_statement).
--   War der Rechner am Stichtag aus oder die Person in einer Pause, kommt die Runde am naechsten moeglichen Tag.
--   Merker 'finance:docs', Keys statements:<JJJJMM>:<runde> und pensions:<JJJJMM>, reserviert mit core.fn_morning_reserve.
--   p: {person_id, chat_id, role, on (Stichtag, default heute)}. RUECKGABE: [{key, latches:[{source, key}]}]; die Schluessel liefert
--   finance.fn_open_items (bank_end und loan_end nur auf Nachfrage).
--   INVOKER unter der Host-Credential. Tests: tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_morning_due(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src   CONSTANT text := 'finance:docs';
    v_on    date;
    v_day   int;
    v_month text;
    v_out   jsonb;
    v_round int;
    v_key   text;
BEGIN
    IF COALESCE(p->>'role', '') NOT IN ('owner', 'partner') THEN RETURN '[]'::jsonb; END IF;
    v_on    := COALESCE((core.fn_resolve_input_dates(p, ARRAY['on'])->'p'->>'on')::date, core.fn_today());
    v_day   := extract(day FROM v_on)::int;
    v_month := to_char(v_on, 'YYYYMM');
    v_out := finance.fn_bank_todo_morning(p, v_on) || finance.fn_bank_end_morning(p, v_on) || finance.fn_loan_end_morning(p, v_on)
          || finance.fn_price_up_morning(p);
    IF p->>'role' <> 'owner' THEN RETURN v_out; END IF;
    PERFORM core.fn_notify_forget_before(c_src, (v_on - 400)::timestamptz);

    v_round := (SELECT count(*) FROM unnest(string_to_array(core.fn_config_require('finance', 'finance', 'statement_ask_days'), ',')) d WHERE d::int <= v_day);
    v_key := 'statements:' || v_month || ':' || v_round;
    -- Abstand nur zu wirklich Gesendetem (ohne Frist festgeschrieben), nicht zu einem gestorbenen Lauf
    IF v_round > 0 AND core.fn_reminder_allowed('reconcile_accounts', NULL)
       AND NOT EXISTS (SELECT 1 FROM core.notification_state s
                        WHERE s.source = c_src AND s.key LIKE 'statements:%' AND s.state = 'fired' AND s.expires_at IS NULL
                          AND core.fn_today(s.last_fired_at) > v_on - core.fn_config_require('finance', 'finance', 'docs_ask_gap_days')::int)
       AND (finance.fn_docs_due_message('{"kind": "statements"}'::jsonb)->>'count')::int > 0
       AND core.fn_morning_reserve(c_src, v_key) THEN
        v_out := v_out || jsonb_build_object('key', 'statements', 'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_key)));
    END IF;

    v_key := 'pensions:' || v_month;
    IF v_day >= core.fn_config_require('finance', 'finance', 'pension_ask_day')::int AND core.fn_reminder_allowed('remind_pension_statement', NULL)
       AND (finance.fn_docs_due_message('{"kind": "pensions"}'::jsonb)->>'count')::int > 0
       AND core.fn_morning_reserve(c_src, v_key) THEN
        v_out := v_out || jsonb_build_object('key', 'pensions', 'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_key)));
    END IF;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_morning_due(jsonb) FROM public;
