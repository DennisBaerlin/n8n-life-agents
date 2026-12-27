-- ============================================================
-- fn_statement_report (rein, IMMUTABLE) -- was der Agent nach dem Buchen eines Kontoauszugs sagt: hoechstens zwei Saetze
--   Englisch, der Agent uebertraegt sie nur in die Sprache des Nutzers. Aus den Einzelwerten baute das Modell sonst eine zweite Karte
--   aus Text. Satz 2 ist das Dringendste: Geld wird knapp, sonst Ungeklaertes, sonst reicht es bis zum naechsten Geldeingang. Sind die
--   Alltagsausgaben unbekannt, gibt es keine Zusage, dass das Geld reicht.
--   Eingabe: p_label (Konto), p_currency, p_until (letzter bestaetigter Tag), p_open (open_difference der Prepare), p_outlook
--   (fn_account_outlook), p_as_of; p_balance und p_after (gebuchter Stand, Summe der Datei-Zeilen von heute, die erst die naechste
--   Datei bringt): ohne sie im Satz erklaert sich das Modell den Unterschied zur App selbst. Rueckgabe: text. Tests: tests/db/finance/test_fn_statement_report.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_statement_report(text, text, date, numeric, jsonb, date);
CREATE OR REPLACE FUNCTION finance.fn_statement_report(p_label text, p_currency text, p_until date, p_open numeric, p_outlook jsonb, p_as_of date,
                                                       p_balance numeric DEFAULT NULL, p_after numeric DEFAULT 0)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT concat_ws(' ',
        CASE WHEN p_after <> 0 AND p_balance IS NOT NULL
             THEN format('%s is up to date; it shows %s %s for now, the bookings of today (%s %s) come with the next file and then it matches the %s %s in the bank app.', p_label,
                         to_char(p_balance, 'FM999999990.00'), p_currency, to_char(p_after, 'FMSG999999990.00'), p_currency,
                         to_char(p_balance + p_after, 'FM999999990.00'), p_currency)
             WHEN p_until >= p_as_of - 1 THEN format('%s is up to date.', p_label)
             ELSE format('%s is correct up to %s.', p_label, p_until) END,
        CASE WHEN (p_outlook->>'shortfall')::numeric > 0 AND s.move IS NOT NULL
             THEN format('It will probably get tight from %s: moving %s from %s by %s would be enough.', p_outlook->>'short_date',
                         s.move, p_outlook->'suggestion'->>'from_account_label', p_outlook->'suggestion'->>'by_date')
             WHEN (p_outlook->>'shortfall')::numeric > 0
             THEN format('It will probably %s from %s, down to %s.', CASE WHEN p_outlook->>'negative_date' IS NULL THEN 'get tight' ELSE 'drop below zero' END,
                         COALESCE(p_outlook->>'negative_date', p_outlook->>'short_date'), s.low)
             WHEN p_open <> 0
             THEN format('There is %s %s on the account than the bookings explain; if the user knows %s, they can just write it.', s.open,
                         CASE WHEN p_open > 0 THEN 'more' ELSE 'less' END, CASE WHEN p_open > 0 THEN 'where it came from' ELSE 'what it was for' END)
             WHEN (p_outlook->>'everyday_known')::boolean AND p_outlook->>'next_income_date' IS NOT NULL
             THEN format('The money will probably last until %s arrives on %s.', p_outlook->>'next_income_name', p_outlook->>'next_income_date') END)
    FROM (SELECT to_char((p_outlook->'suggestion'->>'amount')::numeric, 'FM999999990.00') || ' ' || p_currency AS move,
                 to_char((p_outlook->>'min_projected')::numeric, 'FM999999990.00') || ' ' || p_currency AS low,
                 to_char(abs(p_open), 'FM999999990.00') || ' ' || p_currency AS open) s;
$$;
