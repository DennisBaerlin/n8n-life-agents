-- ============================================================
-- fn_statement_request (READ, IMMUTABLE) -- was der Monats-Check je Konto anfordert (graue Zeile im Bild)
--   Eine Adresse fuer den Zeitraum: Datei-Konto -> „Umsatz-Datei vom <Tag nach dem Stand> bis <Stichtag>“, ohne Stand
--   „Umsatz-Datei bis <Stichtag>“; Auszug mit eigenem Bank-Takt (Quartal, Zyklus nicht am Monatsersten) -> „Kontoauszug
--   bis <Stichtag>“, weil es keinen Monats-Auszug gibt; sonst Monate vom Monat des Tags nach dem Stand bis zum Monat des
--   Stichtags: einer -> „Kontoauszug für <Monat Jahr>“, mehrere -> „Kontoauszüge für <Monat> bis <Monat Jahr> (<k> Stück)“
--   (Anfang mit Jahr nur ueber den Jahreswechsel); ohne Stand der Monat des Stichtags (der juengste Auszug reicht).
--   Ein angefangener Monat zaehlt ganz: ein Auszug mehr schadet nicht, einer zu wenig liesse eine Luecke.
--   Eingabe: p_covered (bestaetigter Stand oder NULL), p_cut (Stichtag aus fn_statements_due), p_file (Datei-Export),
--   p_own_cycle (eigener Bank-Takt, fn_statements_due.own_cycle).
--   Rueckgabe: tpl (core.fn_ui_tpl) mit typisierten Werten.
--   Leser: finance.fn_docs_due_message. Tests: tests/db/finance/test_fn_statement_request.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_request(p_covered date, p_cut date, p_file boolean, p_own_cycle boolean)
RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v_from date;
    v_k    int;
BEGIN
    IF p_file THEN
        IF p_covered IS NULL THEN
            RETURN core.fn_ui_tpl('finance.dialog.monthly_check_pic_file_until', jsonb_build_object('date', core.fn_ui_date(p_cut)));
        END IF;
        RETURN core.fn_ui_tpl('finance.dialog.monthly_check_pic_file_range',
            jsonb_build_object('from', core.fn_ui_date(p_covered + 1), 'to', core.fn_ui_date(p_cut)));
    END IF;
    IF COALESCE(p_own_cycle, false) THEN
        RETURN core.fn_ui_tpl('finance.dialog.monthly_check_pic_stmt_until', jsonb_build_object('date', core.fn_ui_date(p_cut)));
    END IF;
    v_from := date_trunc('month', LEAST(COALESCE(p_covered + 1, p_cut), p_cut))::date;
    v_k := (extract(year FROM p_cut)::int * 12 + extract(month FROM p_cut)::int)
         - (extract(year FROM v_from)::int * 12 + extract(month FROM v_from)::int) + 1;
    IF v_k = 1 THEN
        RETURN core.fn_ui_tpl('finance.dialog.monthly_check_pic_stmt_one', jsonb_build_object('month', core.fn_ui_month(p_cut, true)));
    END IF;
    RETURN core.fn_ui_tpl('finance.dialog.monthly_check_pic_stmt_many', jsonb_build_object(
        'from', CASE WHEN extract(year FROM v_from) = extract(year FROM p_cut)
                     THEN core.fn_ui_tpl((ARRAY['core.fmt.month_1', 'core.fmt.month_2', 'core.fmt.month_3', 'core.fmt.month_4',
                              'core.fmt.month_5', 'core.fmt.month_6', 'core.fmt.month_7', 'core.fmt.month_8', 'core.fmt.month_9',
                              'core.fmt.month_10', 'core.fmt.month_11', 'core.fmt.month_12'])[extract(month FROM v_from)::int])
                     ELSE core.fn_ui_month(v_from, true) END,
        'to', core.fn_ui_month(p_cut, true),
        'k', v_k));
END $$;
