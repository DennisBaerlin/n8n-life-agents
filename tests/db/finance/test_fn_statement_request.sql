-- ============================================================
-- test_fn_statement_request -- was der Monats-Check je Konto anfordert (Zeile im Bild)
--   finance.fn_statement_request(p_covered, p_cut, p_file, p_own_cycle): Auszug als Monat (ein Monat oder Spanne mit
--   Stueckzahl, Jahr am Anfang nur ueber den Jahreswechsel), eigener Bank-Takt und Datei ohne Stand als „bis Stichtag“,
--   Datei mit Stand als Zeitraum ab dem Tag nach dem bestaetigten Stand. Reine Rechnung, Werte erfunden.
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.sr(p_covered date, p_cut date, p_file boolean, p_own boolean) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_statement_request(p_covered, p_cut, p_file, p_own)
$$;
DO $$
DECLARE
    C DATE := DATE '2030-10-31';
    v JSONB;
BEGIN
    -- [1] Auszug, ein Monat fehlt: „Kontoauszug für Oktober 2030“ (Monat mit Namen und Jahr)
    v := pg_temp.sr(DATE '2030-09-30', C, false, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_one'
       OR v->'params'->'month' IS DISTINCT FROM core.fn_ui_month(DATE '2030-10-01', true) THEN RAISE EXCEPTION 'FAIL [1 ein Monat]: %', v; END IF;
    -- [2] Auszug, nie bestaetigt: der juengste Monat (der juengste Auszug reicht)
    v := pg_temp.sr(NULL, C, false, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_one'
       OR v->'params'->'month'->>'value' IS DISTINCT FROM '2030-10' THEN RAISE EXCEPTION 'FAIL [2 nie]: %', v; END IF;
    -- [3] Auszug, Juli bis Oktober: Spanne, Anfang ohne Jahr (Monatsname aus dem Katalog), 4 Stueck
    v := pg_temp.sr(DATE '2030-06-30', C, false, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_many'
       OR v->'params'->'from' IS DISTINCT FROM core.fn_ui_tpl('core.fmt.month_7')
       OR v->'params'->'to' IS DISTINCT FROM core.fn_ui_month(DATE '2030-10-01', true)
       OR (v->'params'->>'k')::int IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'FAIL [3 Spanne]: %', v; END IF;
    -- [4] ueber den Jahreswechsel: Anfang mit Jahr
    v := pg_temp.sr(DATE '2029-10-31', DATE '2030-01-31', false, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_many'
       OR v->'params'->'from' IS DISTINCT FROM core.fn_ui_month(DATE '2029-11-01', true)
       OR v->'params'->'to' IS DISTINCT FROM core.fn_ui_month(DATE '2030-01-01', true)
       OR (v->'params'->>'k')::int IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'FAIL [4 Jahreswechsel]: %', v; END IF;
    -- [5] Stand mitten im Monat: der angefangene Monat zaehlt mit (September und Oktober)
    v := pg_temp.sr(DATE '2030-09-15', C, false, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_many'
       OR v->'params'->'from' IS DISTINCT FROM core.fn_ui_tpl('core.fmt.month_9')
       OR (v->'params'->>'k')::int IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL [5 halber Monat]: %', v; END IF;
    -- [6] eigener Bank-Takt (Quartal, Zyklus): „Kontoauszug bis 31.10.2030“
    v := pg_temp.sr(DATE '2030-06-30', C, false, true);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_stmt_until'
       OR v->'params'->'date' IS DISTINCT FROM core.fn_ui_date(C) THEN RAISE EXCEPTION 'FAIL [6 Quartal]: %', v; END IF;
    -- [7] Datei mit Stand: Zeitraum ab dem Tag nach dem Stand bis zum Stichtag
    v := pg_temp.sr(DATE '2030-08-31', C, true, false);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_file_range'
       OR v->'params'->'from' IS DISTINCT FROM core.fn_ui_date(DATE '2030-09-01')
       OR v->'params'->'to' IS DISTINCT FROM core.fn_ui_date(C) THEN RAISE EXCEPTION 'FAIL [7 Datei Zeitraum]: %', v; END IF;
    -- [8] Datei ohne Stand: „Umsatz-Datei bis 31.10.2030“; der Bank-Takt zaehlt bei Dateien nicht
    v := pg_temp.sr(NULL, C, true, true);
    IF v->>'value' IS DISTINCT FROM 'finance.dialog.monthly_check_pic_file_until'
       OR v->'params'->'date' IS DISTINCT FROM core.fn_ui_date(C) THEN RAISE EXCEPTION 'FAIL [8 Datei nie]: %', v; END IF;
    RAISE NOTICE 'PASS [1-8 Anforderung je Konto]';
END $$;
ROLLBACK;
