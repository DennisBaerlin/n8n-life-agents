-- ============================================================
-- fn_tax_assessment_report (rein, IMMUTABLE) -- was der Agent nach dem Uebernehmen eines Steuerbescheids sagen darf
--   Der fertige Sachverhalt auf Englisch (der Agent antwortet in der Sprache des Nutzers): Ergebnis, wer bis wann zahlt, alle
--   Termine der Vorauszahlungen auch dort, wo sich nichts aendert, Ersatz und Einspruchsfrist. Aus blossen Handles und ersten
--   Terminen reimte sich das Modell falsche Saetze zusammen (Zahlung entfalle, werde abgebucht, sei eingerechnet).
--   Eingabe: p_year und p_balance (NULL = nur Vorauszahlungen), p_replaces (Datum des alten Bescheids), p_ended (dessen
--   offene Zahlung endet), p_day (Zahltag), p_settled booked = gebucht | booked_less = weniger gebucht | assumed = muesste erledigt sein | NULL, p_debit und p_pre_debit yes|no|unknown, p_plan aus fn_tax_prepayment_plan, p_deadline, p_as_of.
--   Rueckgabe: text. Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_assessment_report(p_year int, p_replaces date, p_ended boolean, p_balance numeric, p_day date, p_settled text,
    p_debit text, p_plan jsonb, p_pre_debit text, p_deadline date, p_as_of date)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT concat_ws(' ', 'The user approved the card, everything is saved.',
        CASE WHEN p_balance IS NULL THEN NULL
             WHEN p_balance = 0 THEN format('Tax year %s: nothing to pay and nothing back.', p_year)
             WHEN p_settled = 'booked_less' THEN format('Tax year %s: a payment for this letter is already booked, but less than the %s of %s. Nothing is planned. The user should check whether something is still open.', p_year, x.kind, x.amount)
             WHEN p_settled = 'booked' THEN format('Tax year %s: %s of %s, already booked and not planned again.', p_year, x.kind, x.amount)
             WHEN p_settled = 'assumed' AND p_balance < 0 THEN format('Tax year %s: refund of %s, not planned because it should have arrived long ago. The user should check that it did.', p_year, x.amount)
             WHEN p_settled = 'assumed' THEN format('Tax year %s: back payment of %s was due on %s, not planned because it is assumed to be paid. The user should check that it is.', p_year, x.amount, p_day)
             WHEN p_balance < 0 THEN format('Tax year %s: the user gets %s back. The date is not known, and the refund is in no forecast until it is on the account.', p_year, x.amount)
             WHEN p_debit = 'yes' AND p_day < p_as_of THEN format('Tax year %s: back payment of %s was due to be collected by the tax office on %s. The user should check that this worked.', p_year, x.amount, p_day)
             WHEN p_debit = 'yes' THEN format('Tax year %s: back payment of %s. The tax office collects it, due %s.', p_year, x.amount, p_day)
             WHEN p_day < p_as_of AND p_debit = 'no' THEN format('Tax year %s: back payment of %s was due on %s. If the user has not transferred it yet, they should do it soon.', p_year, x.amount, p_day)
             WHEN p_day < p_as_of THEN format('Tax year %s: back payment of %s was due on %s. The letter does not say who pays it: the user has to check whether it has already left the account, otherwise transfer it soon.', p_year, x.amount, p_day)
             WHEN p_debit = 'no' THEN format('Tax year %s: back payment. The user must transfer %s themselves by %s.', p_year, x.amount, p_day)
             ELSE format('Tax year %s: back payment of %s, due on %s. The letter does not say who pays it: the user has to check whether the tax office collects it, otherwise transfer it themselves.', p_year, x.amount, p_day) END,
        CASE WHEN p_replaces IS NOT NULL THEN format('This replaces the assessment dated %s%s.', p_replaces, CASE WHEN p_ended THEN ', what was still planned from it is removed' END) END,
        CASE WHEN (p_plan->>'past')::boolean THEN 'The advance payments in this letter are all in the past, nothing is planned for them.'
             WHEN p_plan IS NOT NULL THEN format('Advance payments %s: %s. %s',
                 CASE WHEN p_plan->>'cut' IS NULL THEN 'were already planned exactly like this and stay'
                      WHEN (p_plan->>'extra')::boolean THEN 'now planned in addition, the other planned ones stay as they are'
                      WHEN p_plan->>'gap' IS NOT NULL THEN 'now planned' ELSE 'now planned, the complete list' END,
                 (SELECT string_agg(t.txt, ', ' ORDER BY t.ord) FROM (
                      SELECT e->>'date' AS ord, format('%s %s EUR', e->>'date', to_char((e->>'amount')::numeric, 'FM999999990.00')) AS txt
                      FROM jsonb_array_elements(p_plan->'terms') e
                      UNION ALL
                      SELECT p_plan->'from'->>'date', format('from %s on %s EUR every 3 months', p_plan->'from'->>'date',
                             to_char((p_plan->'from'->>'amount')::numeric, 'FM999999990.00'))
                      WHERE p_plan->'from'->>'date' IS NOT NULL) t),
                 CASE p_pre_debit WHEN 'yes' THEN 'The tax office collects them, the user does nothing.'
                      WHEN 'no' THEN 'The user must transfer each of them themselves.'
                      ELSE 'The user has to check in the letter whether the tax office collects them, otherwise transfer them themselves.' END) END,
        CASE WHEN p_plan->>'rest' IS NOT NULL THEN format('The letter says nothing after %s, from then on the previous advance payments apply again.', p_plan->>'rest') END,
        CASE WHEN p_plan->>'gap' IS NOT NULL THEN format('No advance payment was found in the letter for the due dates from %s to %s. If the letter does show one, the user should send it again as a PDF or a sharper photo.',
                 p_plan->'gap'->>'from', p_plan->'gap'->>'until') END,
        CASE WHEN p_deadline >= p_as_of THEN format('Objection possible until %s.', p_deadline) ELSE format('The objection period ended on %s.', p_deadline) END)
    FROM (SELECT to_char(abs(p_balance), 'FM999999990.00') || ' EUR' AS amount, CASE WHEN p_balance < 0 THEN 'refund' ELSE 'back payment' END AS kind) x;
$$;
