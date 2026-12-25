-- ============================================================
-- finance.tax_assessment_overview (Lese-View)
--   Gespeicherte Steuer- und Vorauszahlungsbescheide, je Bescheid eine Zeile. superseded = ein juengerer Bescheid derselben
--   Art, desselben Jahres und derselben Person liegt vor. balance > 0 Nachzahlung, < 0 Erstattung. Die eingeplanten Zahlungen
--   stehen in active_recurring_payments.
--   Eigene Datei (R__v_*, sortiert nach R__fn_*): liest finance.fn_tax_objection_deadline.
-- ============================================================
DROP VIEW IF EXISTS finance.tax_assessment_overview CASCADE;
CREATE VIEW finance.tax_assessment_overview AS
SELECT t.id,
       t.kind,
       t.tax_year,
       coalesce((SELECT h.full_name FROM core.fn_household_persons() h WHERE h.person_id = t.person_id), 'Haushalt') AS person,
       t.assessment_date,
       t.assessed_total,
       t.paid_total,
       t.refunded_total,
       t.balance,
       finance.fn_tax_objection_deadline(t.assessment_date) AS objection_deadline,
       exists(SELECT 1 FROM finance.tax_assessments n
               WHERE n.kind = t.kind AND n.tax_year IS NOT DISTINCT FROM t.tax_year AND n.person_id IS NOT DISTINCT FROM t.person_id
                 AND n.assessment_date > t.assessment_date) AS superseded
FROM finance.tax_assessments t;
