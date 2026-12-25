-- ============================================================
-- Steuerbescheide: gelesene Rohwerte je Bescheid und die daraus eingeplanten Zahlungen.
--   Eigene Datei (laeuft alphabetisch nach finance.tables_init.sql). Steuer-ID, Steuernummer und IBAN des Bescheids werden
--   bewusst nirgends gespeichert. Geschrieben nur von finance.fn_import_tax_assessment.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.tax_assessments (
    id              serial PRIMARY KEY,
    kind            text NOT NULL,                  -- income_tax = Einkommensteuerbescheid | prepayment = Vorauszahlungsbescheid
    tax_year        smallint,                       -- Steuerjahr; NULL bei prepayment (gilt bis zum naechsten Bescheid)
    person_id       text REFERENCES agent.persons(person_id) ON DELETE RESTRICT,  -- NULL = gemeinsamer Bescheid
    assessment_date date NOT NULL,                  -- gedrucktes Bescheiddatum; die Einspruchsfrist leitet fn_tax_objection_deadline ab
    assessed_total  numeric(12,2),                  -- festgesetzte Steuer, alle Spalten (Soli, Kirchensteuer, Zinsen)
    paid_total      numeric(12,2),                  -- schon bezahlt: Lohnabzug, Kapitalertragsteuer, Vorauszahlungen
    refunded_total  numeric(12,2),                  -- schon erstattet (nur geaenderte Bescheide)
    balance         numeric(12,2) GENERATED ALWAYS AS (assessed_total - paid_total + refunded_total) STORED,  -- > 0 Nachzahlung, < 0 Erstattung
    due_date        date,                           -- gedruckter Zahltermin der Nachzahlung
    created_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_tax_assessments_kind_chk CHECK (
        (kind = 'income_tax' AND tax_year IS NOT NULL AND assessed_total IS NOT NULL AND paid_total IS NOT NULL AND refunded_total IS NOT NULL)
        OR (kind = 'prepayment' AND tax_year IS NULL AND assessed_total IS NULL AND paid_total IS NULL AND refunded_total IS NULL AND due_date IS NULL)),
    -- derselbe Bescheid nie doppelt
    CONSTRAINT finance_tax_assessments_uq UNIQUE NULLS NOT DISTINCT (kind, tax_year, person_id, assessment_date)
);

-- Bescheid <-> eingeplante Zahlung. Nach einer Aenderung zeigt der Eintrag auf ein altes Glied: immer ueber
-- finance.fn_recurring_lineage lesen.
CREATE TABLE IF NOT EXISTS finance.tax_assessment_payments (
    tax_assessment_id    int NOT NULL REFERENCES finance.tax_assessments(id) ON DELETE CASCADE,
    recurring_payment_id int NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    PRIMARY KEY (tax_assessment_id, recurring_payment_id)
);
CREATE INDEX IF NOT EXISTS finance_tax_assessment_payments_rp_idx ON finance.tax_assessment_payments (recurring_payment_id);

-- ============================================================
-- fn_tax_refund_expected (READ HELPER, STABLE) -- ist diese Zahlung eine erwartete Steuererstattung?
--   = Eingang, der mit einem Steuerbescheid verknuepft ist. Er ist faellig und im Kontoauszug abhakbar, zaehlt aber in keiner
--   Vorschau (finance.fn_account_planned_flows, fn_account_outlook), weil der Zeitpunkt offen ist.
--   Eingabe: p_rp_id. Rueckgabe: boolean. Init: LANGUAGE-sql-Leser unter den R__ brauchen sie vorher.
--   Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_refund_expected(p_rp_id int)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.tax_assessment_payments ap
                   JOIN finance.recurring_payments r ON r.id = ap.recurring_payment_id
                   WHERE ap.recurring_payment_id = p_rp_id AND r.amount > 0);
$$;
