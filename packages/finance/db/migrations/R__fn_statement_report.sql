-- ============================================================
-- fn_statement_report (rein, IMMUTABLE) -- was der Agent nach dem Buchen eines Kontoauszugs sagt: hoechstens zwei Saetze
--   Englisch, der Agent uebertraegt sie nur in die Sprache des Nutzers. Aus den Einzelwerten baute das Modell sonst eine zweite Karte
--   aus Text. Satz 2 ist das Dringendste: Geld wird knapp, sonst Ungeklaertes, sonst reicht es bis zum naechsten Geldeingang. Sind die
--   Alltagsausgaben unbekannt, gibt es keine Zusage, dass das Geld reicht. Die Warnung nennt immer, welche Alltagsausgaben eingerechnet sind und dass man sie aendern kann.
--   Eingabe: p_label (Konto), p_currency, p_until (letzter bestaetigter Tag), p_open (open_difference der Prepare), p_outlook
--   (fn_account_outlook), p_as_of; p_after (Summe der Datei-Zeilen von heute, die erst die naechste Datei
--   bringt): ohne sie im Satz erklaert sich das Modell den Unterschied zur App selbst. Rueckgabe: text. Tests: tests/db/finance/test_fn_statement_report.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_statement_report(text, text, date, numeric, jsonb, date);
CREATE OR REPLACE FUNCTION finance.fn_statement_report(p_label text, p_currency text, p_until date, p_open numeric, p_outlook jsonb, p_as_of date,
                                                       p_after numeric DEFAULT 0)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT concat_ws(' ',
        CASE WHEN p_after <> 0
             THEN format('%s is up to date except for the bookings of today (%s %s), which come with the next file.', p_label, to_char(p_after, 'FMSG999999990.00'), p_currency)
             WHEN p_until >= p_as_of - 1 THEN format('%s is up to date.', p_label)
             ELSE format('%s is correct up to %s.', p_label, p_until) END,
        CASE WHEN (p_outlook->>'shortfall')::numeric > 0 AND s.move IS NOT NULL
             THEN format('It will probably get tight from %s%s: moving %s from %s by %s would be enough.', p_outlook->>'short_date', s.everyday,
                         s.move, p_outlook->'suggestion'->>'from_account_label', p_outlook->'suggestion'->>'by_date')
             WHEN (p_outlook->>'shortfall')::numeric > 0
             THEN format('It will probably %s from %s%s, down to %s.', CASE WHEN p_outlook->>'negative_date' IS NULL THEN 'get tight' ELSE 'drop below zero' END,
                         COALESCE(p_outlook->>'negative_date', p_outlook->>'short_date'), s.everyday, s.low)
             WHEN p_open <> 0
             THEN format('There is %s %s on the account than the bookings explain; if the user knows %s, they can just write it.', s.open,
                         CASE WHEN p_open > 0 THEN 'more' ELSE 'less' END, CASE WHEN p_open > 0 THEN 'where it came from' ELSE 'what it was for' END)
             WHEN (p_outlook->>'everyday_known')::boolean AND p_outlook->>'next_income_date' IS NOT NULL
             THEN format('The money will probably last until %s arrives on %s.', p_outlook->>'next_income_name', p_outlook->>'next_income_date') END)
    FROM (SELECT to_char((p_outlook->'suggestion'->>'amount')::numeric, 'FM999999990.00') || ' ' || p_currency AS move,
                 to_char((p_outlook->>'min_projected')::numeric, 'FM999999990.00') || ' ' || p_currency AS low,
                 to_char(abs(p_open), 'FM999999990.00') || ' ' || p_currency AS open,
                 CASE CASE WHEN p_outlook->>'everyday_source' IN ('collecting', 'none') AND (p_outlook->>'everyday_known')::boolean THEN '' ELSE p_outlook->>'everyday_source' END WHEN 'estimate' THEN format(' (counting an estimated %s of everyday spending a month; the user can change it by just writing the amount)', e.amount)
                      WHEN 'account' THEN format(' (counting the %s of everyday spending a month the user set; just writing a new amount changes it)', e.amount)
                      WHEN 'collecting' THEN ' (everyday spending is not counted yet; the user can add it by just writing the amount)' WHEN 'none' THEN ' (everyday spending is not counted yet; the user can add it by just writing the amount)'
                      ELSE '' END AS everyday
            FROM (SELECT to_char(abs((p_outlook->>'everyday_per_month')::numeric), 'FM999999990.00') || ' ' || p_currency AS amount) e) s;
$$;
