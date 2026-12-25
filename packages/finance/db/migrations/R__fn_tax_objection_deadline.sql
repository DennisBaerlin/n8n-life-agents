-- ============================================================
-- fn_tax_objection_deadline (rein, IMMUTABLE) -- letzter Tag fuer einen Einspruch gegen einen Steuerbescheid
--   Ein Monat nach der Bekanntgabe (fn_tax_notice_date; § 355 AO), Ende am naechsten Werktag. Landes-Feiertage zaehlen nicht
--   (core.fn_next_workday): im Zweifel der fruehere Tag. Ohne Rechtsbehelfsbelehrung gaelte ein Jahr (§ 356 AO), das bleibt aussen vor.
--   Eingabe: p_assessment_date. Rueckgabe: date (NULL -> NULL).
--   Tests: tests/db/finance/test_fn_tax_objection_deadline.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_objection_deadline(p_assessment_date date)
RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN core.fn_next_workday((finance.fn_tax_notice_date(p_assessment_date) + interval '1 month')::date);
END;
$$;

-- ============================================================
-- fn_tax_notice_date (rein, IMMUTABLE) -- Tag, an dem ein Steuerbescheid als bekannt gegeben gilt
--   Bescheiddatum + 4 Tage (§ 122 Abs. 2, § 122a Abs. 4 AO; Post und elektronisch gleich), bei Bescheiden bis 31.12.2024 noch
--   3 Tage; faellt der Tag auf ein Wochenende oder einen bundesweiten Feiertag, der naechste Werktag (§ 108 Abs. 3 AO).
--   Annahme: versendet am Bescheiddatum, im Inland. Eingabe: p_assessment_date. Rueckgabe: date (NULL -> NULL).
--   Tests: tests/db/finance/test_fn_tax_objection_deadline.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_notice_date(p_assessment_date date)
RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT core.fn_next_workday(p_assessment_date + CASE WHEN p_assessment_date < DATE '2025-01-01' THEN 3 ELSE 4 END);
$$;
