-- ============================================================
-- fn_card_bill_line (READ, STABLE) -- ist diese Auszugszeile eine Kreditkartenabrechnung? Die eine Regel fuer den Auszug, die
--   Vorschlaege regelmaessiger Zahlungen und die unbekannten Mandate.
--   Abrechnung = Ausgabe eines Geld-Kontos, deren Gegenpart oder Zweck danach klingt (fn_card_bill_word) oder die das Mandat eines
--   bestaetigten Absenders traegt (der Zweck wechselt), ausser sie ist eine Kartengebuehr (fn_card_bill_fee). Keine ist sie, wenn die
--   Gegen-IBAN zu einem eigenen Konto gehoert oder eine laufende geplante Zahlung dieses Kontos dieselbe ist: gleiches Mandat, gleiche
--   IBAN oder ein Name, der selbst nach Abrechnung klingt. Der Betrag spielt dabei keine Rolle, er schwankt von Monat zu Monat.
--   Wie oft der Absender schon gefragt wurde, zaehlt hier nicht: sonst kaeme eine unbeantwortete Abrechnung als Vorschlag zurueck.
--   Eingabe: p_account_id, p_line {counterparty, purpose, counterparty_iban, creditor_id, mandate_ref, amount | cash_amount, kind, date}
--   RUECKGABE: 'yes' (Absender bestaetigt) | 'ask' (noch keine Antwort) | NULL (keine Abrechnung, oder Antwort Nein)
--   Familie: fn_card_bill_word(text) Wortregel; fn_card_bill_fee(text) Gebuehr, Beitrag oder Debitkarte; fn_card_bill_keys(line) Schluessel,
--   staerkster zuerst, nie leer: nennt der Auszug keinen, gilt der leere Name; fn_card_bill_sender(konto, keys) passender Absender, Mandat vor IBAN vor Name;
--   fn_card_bill_month(line) Abrechnungsmonat 1-12 aus dem Text, nur wenn eindeutig;
--   fn_card_payment_marked(rp) laeuft die Kette ueber die Kreditkarte ihres Kontos?
--   Tests: tests/db/finance/test_fn_card_bill_line.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_fee(p_text text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    -- "direct debit" ist die Lastschrift, nicht die Debitkarte, und ein Debitor ist der Kunde; der Punkt im Muster steht fuer Umlaut wie
    -- Umschreibung, auch wo lower() den Umlaut stehen laesst
    SELECT COALESCE(regexp_replace(lower(p_text), 'direct[\s-]*debit', ' ', 'g')
                    ~ 'geb.{1,2}hr|entgelt|beitrag|jahrespreis|monatspreis|debit(\M|[\s-]*(kart|card))|kartenzahlung|\mfee\M', false);
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_word(p_text text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(t ~ 'kreditkart|credit\s*card' OR (t ~ '\m(visa(card)?|mastercard|amex|american express|diners)\M' AND t ~ 'abrechnung'), false)
           AND NOT finance.fn_card_bill_fee(t)
    FROM (SELECT lower(p_text) AS t) x;
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_keys(p_line jsonb)
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(NULLIF(array_remove(ARRAY[
        'mandate:' || NULLIF(upper(regexp_replace(p_line->>'creditor_id', '\s', '', 'g')), '') || '|'
                   || NULLIF(upper(regexp_replace(p_line->>'mandate_ref', '\s', '', 'g')), ''),
        'iban:' || finance.fn_normalize_account_number(p_line->>'counterparty_iban'),
        'name:' || NULLIF(lower(btrim(regexp_replace(p_line->>'counterparty', '\s+', ' ', 'g'))), '')], NULL), '{}'), '{name:}');
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_sender(p_account_id int, p_keys text[])
RETURNS SETOF finance.card_bill_senders LANGUAGE sql STABLE AS $$
    SELECT s.* FROM unnest(p_keys) WITH ORDINALITY k(v, o)
    JOIN finance.card_bill_senders s ON s.account_id = p_account_id AND k.v = ANY (s.keys)
    ORDER BY k.o, s.id DESC LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_month(p_line jsonb)
RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN count(DISTINCT h.m) = 1 THEN min(h.m) END FROM (
        SELECT n.m FROM (SELECT lower(concat_ws(' ', p_line->>'counterparty', p_line->>'purpose')) AS t) x
        JOIN unnest(ARRAY['januar|january', 'februar|february', 'm.{1,2}rz|march', 'april', 'mai|may', 'juni|june', 'juli|july', 'august',
                          'september', 'oktober|october', 'november', 'dezember|december']) WITH ORDINALITY n(names, m) ON x.t ~ ('\m(' || n.names || ')\M')
        UNION ALL
        SELECT (q.g)[1]::int FROM regexp_matches(concat_ws(' ', p_line->>'counterparty', p_line->>'purpose'),
                                                 '(?<![0-9./-])(0?[1-9]|1[0-2])[/.]20[0-9]{2}(?![0-9])', 'g') q(g)) h(m);
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_payment_marked(p_rp_id int)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.card_payments c JOIN finance.recurring_payments r ON r.id = p_rp_id AND r.account_id = c.account_id
                   WHERE c.status = 'yes' AND c.root_id IN (SELECT finance.fn_recurring_lineage(p_rp_id)));
$$;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_line(p_account_id int, p_line jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_keys   TEXT[] := finance.fn_card_bill_keys(p_line);
    v_text   TEXT := concat_ws(' ', p_line->>'counterparty', p_line->>'purpose');
    v_day    DATE := COALESCE(NULLIF(p_line->>'date', '')::date, core.fn_today());
    v_status TEXT;
BEGIN
    IF COALESCE(NULLIF(p_line->>'amount', ''), p_line->>'cash_amount')::numeric >= 0 OR COALESCE(p_line->>'kind', 'cash') NOT IN ('', 'cash', 'card_bill')
       OR finance.fn_card_bill_fee(v_text)
       OR NOT (finance.fn_card_bill_word(v_text)
               OR EXISTS (SELECT 1 FROM finance.fn_card_bill_sender(p_account_id, ARRAY(SELECT k FROM unnest(v_keys) k WHERE k LIKE 'mandate:%')) m WHERE m.status = 'yes'))
       OR NOT EXISTS (SELECT 1 FROM finance.accounts a WHERE a.id = p_account_id AND a.account_type = 'cash')
       OR EXISTS (SELECT 1 FROM finance.accounts a WHERE a.account_number = finance.fn_normalize_account_number(p_line->>'counterparty_iban')) THEN
        RETURN NULL;
    END IF;
    IF EXISTS (SELECT 1 FROM finance.recurring_payments r
               WHERE r.account_id = p_account_id AND r.status = 'active' AND r.amount < 0 AND (r.valid_to IS NULL OR r.valid_to > v_day)
                 AND (finance.fn_card_bill_word(r.name)
                      OR EXISTS (SELECT 1 FROM finance.recurring_payment_keys k
                                 WHERE k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id))
                                   AND CASE k.key_type WHEN 'sepa_mandate' THEN 'mandate:' WHEN 'counterparty_iban' THEN 'iban:' END || k.key_value = ANY (v_keys)))) THEN
        RETURN NULL;
    END IF;
    SELECT s.status INTO v_status FROM finance.fn_card_bill_sender(p_account_id, v_keys) s;
    RETURN CASE v_status WHEN 'yes' THEN 'yes' WHEN 'no' THEN NULL ELSE 'ask' END;
END;
$$;
