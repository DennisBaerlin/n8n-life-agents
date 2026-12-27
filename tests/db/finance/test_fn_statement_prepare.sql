-- ============================================================
-- test_fn_statement_prepare -- Rueckgabe-Felder fuer die Dauerauftrags-Erkennung auf einem bestaetigten Monat
--   already_covered und already_imported tragen account_id und balance_verified (Saldo-Probe), der Fingerprint und
--   die uebrigen Codes bleiben (test_bank_statement*). Erfundene IBAN.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_acct INT;
    v_stmt JSONB;
    v_r    JSONB;
BEGIN
    v_acct := (finance.fn_create_account(jsonb_build_object('name', '__t_sp_giro__', 'account_type', 'cash', 'currency', 'EUR',
                 'account_number', 'DE89370400440532013000', 'opening_balance', 1000, 'opening_balance_date', (T - 40)::text))->>'account_id')::int;
    v_stmt := jsonb_build_object('account_number', 'DE89 3704 0044 0532 0130 00', 'currency', 'EUR',
        'period_start', (T - 70)::text, 'period_end', (T - 41)::text, 'opening_balance', 1100, 'closing_balance', 1000,
        'lines', jsonb_build_array(jsonb_build_object('date', (T - 60)::text, 'amount', -100, 'counterparty', 'Vermieter Test',
                                                      'counterparty_iban', '', 'creditor_id', '', 'mandate_ref', '', 'purpose', 'Miete')));
    -- Zeitraum endet vor dem Startbetrag -> already_covered (nach der Saldo-Probe, die hier stimmt)
    v_r := finance.fn_statement_prepare(v_stmt);
    IF v_r->>'code' IS DISTINCT FROM 'already_covered' OR (v_r->>'account_id')::int IS DISTINCT FROM v_acct
       OR (v_r->>'balance_verified')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAIL [already_covered + account_id + balance_verified true]: %', v_r;
    END IF;
    UPDATE finance.accounts SET emoji = '🐷' WHERE id = v_acct;
    v_r := finance.fn_statement_prepare(v_stmt);
    IF v_r->>'account_name' IS DISTINCT FROM '__t_sp_giro__' OR v_r->>'account_label' IS DISTINCT FROM (SELECT finance.fn_account_label(emoji, account_type, name) FROM finance.accounts WHERE id = v_acct)
       OR position('"🐷 __t_sp_giro__"' IN v_r->>'reason') = 0 THEN
        RAISE EXCEPTION 'FAIL [already_covered nennt das Konto mit Zeichen]: %', v_r;
    END IF;
    -- bestaetigt bis period_end (last_reconciled_at)
    UPDATE finance.accounts SET last_reconciled_at = T - 41 WHERE id = v_acct;
    v_r := finance.fn_statement_prepare(v_stmt);
    IF v_r->>'code' IS DISTINCT FROM 'already_covered' OR (v_r->>'account_id')::int IS DISTINCT FROM v_acct
       OR (v_r->>'balance_verified')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAIL [bestaetigt: already_covered + Felder]: %', v_r;
    END IF;
    -- bestaetigt: der Ruecksprung kommt vor der Saldo-Pflicht, die Probe steht im Feld
    v_r := finance.fn_statement_prepare(v_stmt || jsonb_build_object('closing_balance', 990));
    IF v_r->>'code' IS DISTINCT FROM 'already_covered' OR (v_r->>'balance_verified')::boolean IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'FAIL [already_covered, Saldo-Probe falsch -> balance_verified false]: %', v_r;
    END IF;
    RAISE NOTICE 'PASS [fn_statement_prepare already_covered traegt account_id + balance_verified]';
END $$;

-- Monats-Check nennt Versicherungen ohne Beitrag (Hinweis auf der Karte, nicht im Fingerprint: er bucht nichts).
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_stmt JSONB;
    v_r    JSONB;
    v_fp   TEXT;
    v_note JSONB;
BEGIN
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_sp_ins_giro__', 'account_type', 'cash', 'currency', 'EUR',
                 'account_number', 'DE09000000000000000001', 'opening_balance', 1000, 'opening_balance_date', (T - 40)::text));
    v_stmt := jsonb_build_object('account_number', 'DE09000000000000000001', 'currency', 'EUR',
        'period_start', (T - 30)::text, 'period_end', (T - 1)::text, 'opening_balance', 1000, 'closing_balance', 900,
        'lines', jsonb_build_array(jsonb_build_object('date', (T - 20)::text, 'amount', -100, 'counterparty', 'Laden Test',
                                                      'counterparty_iban', '', 'creditor_id', '', 'mandate_ref', '', 'purpose', 'Einkauf')));
    v_r := finance.fn_statement_prepare(v_stmt);
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'card_lines') l WHERE l->>'value' = 'finance.note.statement_insurance_premium_missing') THEN
        RAISE EXCEPTION 'FAIL [ohne Luecke kein Versicherungs-Hinweis]: %', v_r;
    END IF;
    v_fp := v_r->>'fingerprint';
    PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__t_sp_ins_b__'));
    PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__t_sp_ins_a__'));
    v_r := finance.fn_statement_prepare(v_stmt);
    SELECT l INTO v_note FROM jsonb_array_elements(v_r->'card_lines') l
     WHERE l->>'value' = 'finance.note.statement_insurance_premium_missing';
    IF v_note IS NULL OR v_note->'params'->>'names' NOT LIKE '%__t_sp_ins_a__, __t_sp_ins_b__%'
       OR v_r->>'fingerprint' IS DISTINCT FROM v_fp THEN
        RAISE EXCEPTION 'FAIL [Versicherung ohne Beitrag -> Hinweis mit Namen, Fingerprint gleich]: %', v_r;
    END IF;
    RAISE NOTICE 'PASS [fn_statement_prepare nennt Versicherungen ohne Beitrag]';
END $$;
ROLLBACK;

-- Durchstich Handbuchung: eine von Hand gebuchte Ausgabe, die der Auszug als Zeile fuehrt, ist erklaert (bereits
-- gebucht), kein unerklaerter Rest, kein Dubletten-Kandidat; apply bucht sie nicht doppelt. Eine Handbuchung ohne
-- Zeile bleibt als Abweichung sichtbar. Werte erfunden.
BEGIN;
DO $$
DECLARE
    ps DATE := date_trunc('month', CURRENT_DATE - 120)::date;
    pe DATE := (date_trunc('month', CURRENT_DATE - 120) + interval '1 month - 1 day')::date;
    a INT; v_tx INT; v_stmt JSONB; v_prep JSONB; v_app JSONB;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_sph_giro__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
    v_tx := (finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 37.40, 'direction', 'outflow',
               'description', 'Buchladen Beispiel', 'transaction_date', (ps + 16)::text))->>'tx_id')::int;
    v_stmt := jsonb_build_object('account_name', '__t_sph_giro__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 500, 'closing_balance', 2012.60, 'lines', jsonb_build_array(
            jsonb_build_object('date', (ps + 16)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster'),
            jsonb_build_object('date', (pe - 1)::text, 'amount', 1550, 'counterparty', 'Arbeitgeber Beispiel', 'purpose', 'Lohn')));
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true
       OR jsonb_array_length(v_prep->'already_booked') <> 1
       OR (v_prep->'already_booked'->0->>'transaction_id')::int IS DISTINCT FROM v_tx
       OR (v_prep->>'unmatched_out')::numeric <> 0 OR (v_prep->>'unmatched_in')::numeric <> 1550
       OR (v_prep->>'rest_unexplained')::numeric <> 0 OR (v_prep->>'lump')::numeric <> 1550
       OR v_prep->'difference_candidates' IS DISTINCT FROM '[]'::jsonb THEN
        RAISE EXCEPTION 'FAIL [MH1 Handbuchung erklaert]: %', v_prep;
    END IF;
    -- Karte: nach dem Block "Schon erfasst" beginnt der Schlussteil mit einer eigenen Ueberschrift; hier ohne Zinskorrektur
    -- und Hinweise, also direkt vor der Rest-Zeile (Geldzeile; ihr Label haengt vom Rest ab, hier Ungeklaerter Eingang)
    IF (SELECT count(*) FROM jsonb_array_elements(v_prep->'card_lines') e
        WHERE e->>'kind' = 'heading' AND e->>'label' = 'finance.label.statement_other_heading') <> 1
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') e WHERE e->>'label' = 'finance.label.statement_booked')
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') WITH ORDINALITY h(e, o)
                      JOIN jsonb_array_elements(v_prep->'card_lines') WITH ORDINALITY n(e, o) ON n.o = h.o + 1
                      WHERE h.e->>'label' = 'finance.label.statement_other_heading'
                        AND n.e->>'kind' = 'money' AND (n.e->>'value')::numeric = (v_prep->>'lump')::numeric) THEN
        RAISE EXCEPTION 'FAIL [MH1b Ueberschrift Alles andere nach Schon erfasst]: %', v_prep->'card_lines';
    END IF;
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'rest_unexplained')::numeric <> 0
       OR (SELECT count(*) FROM finance.transactions WHERE account_id = a AND amount = -37.40) <> 1
       OR (SELECT balance FROM finance.account_balances WHERE account_id = a) <> 2012.60 THEN
        RAISE EXCEPTION 'FAIL [MH2 apply]: %', v_app;
    END IF;
    RAISE NOTICE 'PASS [MH1-MH2 Handbuchung mit Auszugszeile]';

    -- Handbuchung ohne Zeile: bleibt unerklaert und als Kandidat sichtbar
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_sph_giro2__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
    v_tx := (finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 37.40, 'direction', 'outflow',
               'description', 'Buchladen Beispiel', 'transaction_date', (ps + 16)::text))->>'tx_id')::int;
    v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('account_name', '__t_sph_giro2__', 'closing_balance', 2050,
                  'lines', jsonb_build_array(v_stmt->'lines'->1)));
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'already_booked') <> 0
       OR (v_prep->>'rest_unexplained')::numeric <> 37.40
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'difference_candidates') c
                      WHERE (c->>'transaction_id')::int = v_tx AND c->>'for' = 'unexplained') THEN
        RAISE EXCEPTION 'FAIL [MH3 Handbuchung ohne Zeile bleibt sichtbar]: %', v_prep;
    END IF;
    -- ohne Block davor bleibt die Karte wie bisher: keine Rest-Ueberschrift
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') e WHERE e->>'kind' = 'heading' AND (e->>'detail')::boolean IS NOT TRUE) THEN
        RAISE EXCEPTION 'FAIL [MH3b ohne Block keine Ueberschrift]: %', v_prep->'card_lines';
    END IF;
    RAISE NOTICE 'PASS [MH3 Handbuchung ohne Zeile]';
END $$;
ROLLBACK;

-- Einnahme mit Schluessel ueber 150 % des Solls (Gehalt plus Sonderzahlung in einer Ueberweisung): das Gehalt gilt nicht
-- als fehlend, die Zeile wird mit dem Ist-Betrag gebucht, nichts davon steht im Rest.
-- Plan-Anpassung (2. gleicher Ist-Betrag): die Kartenzeile nennt bisher und neu.
BEGIN;
DO $$
DECLARE
    ps DATE := date_trunc('month', CURRENT_DATE - 120)::date;
    pe DATE := (date_trunc('month', CURRENT_DATE - 120) + interval '1 month - 1 day')::date;
    a INT; r INT; v_stmt JSONB; v_prep JSONB; v_app JSONB; v_res JSONB;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_spx_giro__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
    r := finance.fn_add_recurring_payment(a, 2400, 'Lohn Beispielfirma', 1::smallint, 'month'::finance.schedule_unit, 25::smallint,
             ps, ps, NULL, NULL, NULL);
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (r, 'counterparty_iban', 'DE09000000000000000001', 'user');
    v_stmt := jsonb_build_object('account_name', '__t_spx_giro__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 500, 'closing_balance', 4700, 'lines', jsonb_build_array(
            jsonb_build_object('date', (ps + 24)::text, 'amount', 4200, 'counterparty', 'Arbeitgeber Muster',
                               'counterparty_iban', 'DE09 0000 0000 0000 0000 01', 'purpose', 'Bezuege')));
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'matched') m
                      WHERE (m->>'recurring_payment_id')::int = r AND (m->>'amount')::numeric = 4200)
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'missing') x WHERE (x->>'recurring_payment_id')::int = r)
       OR (v_prep->>'unmatched_in')::numeric <> 0 OR (v_prep->>'lump')::numeric <> 0 THEN
        RAISE EXCEPTION 'FAIL [SX1 Gehalt plus Sonderzahlung: zugeordnet, nicht fehlend, kein Rest]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'lump_amount')::numeric IS DISTINCT FROM 0
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = r AND recurring_due_date = ps + 24) IS DISTINCT FROM 4200
       OR EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = r AND due_date = ps + 24)
       OR (SELECT balance FROM finance.account_balances WHERE account_id = a) <> 4700 THEN
        RAISE EXCEPTION 'FAIL [SX2 apply bucht den Ist-Betrag aufs Vorkommen, kein Skip]: %', v_app;
    END IF;
    RAISE NOTICE 'PASS [SX1-SX2 Gehalt plus Sonderzahlung ueber 150 %% in einer Ueberweisung]';

    -- Plan-Anpassung: Vormonat schon 2472, jetzt wieder 2472 -> Zeile "bisher 2400 -> neu 2472"
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_spx_giro2__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 40)::text))->>'account_id')::int;
    r := finance.fn_add_recurring_payment(a, 2400, 'Lohn Beispielfirma', 1::smallint, 'month'::finance.schedule_unit, 25::smallint,
             (ps - interval '2 months')::date, (ps - interval '2 months')::date, NULL, NULL, NULL);
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (r, 'counterparty_iban', 'DE09000000000000000001', 'user');
    v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r,
                 'due_date', (ps - interval '1 month' + interval '24 days')::date, 'amount', 2472));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vormonat: %', v_res; END IF;
    v_stmt := jsonb_build_object('account_name', '__t_spx_giro2__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 2972, 'closing_balance', 5444, 'lines', jsonb_build_array(
            jsonb_build_object('date', (ps + 24)::text, 'amount', 2472, 'counterparty', 'Arbeitgeber Muster',
                               'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'plan_adjustments') <> 1 THEN
        RAISE EXCEPTION 'SETUP Plan-Anpassung erwartet: %', v_prep;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c
                   WHERE c->'value'->>'value' = 'finance.tpl.statement_plan_adjust_row'
                     AND (c->'value'->'params'->'planned'->>'value')::numeric = 2400
                     AND (c->'value'->'params'->'amount'->>'value')::numeric = 2472) THEN
        RAISE EXCEPTION 'FAIL [SX3 Kartenzeile Plan wird angepasst nennt bisher und neu]: %', v_prep->'card_lines';
    END IF;
    RAISE NOTICE 'PASS [SX3 Kartenzeile Plan-Anpassung bisher -> neu]';

    -- Zweimal derselbe Betrag ueber 150 % (Stufe C, Soll plus Zusatz): keine Plan-Anpassung
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_spx_giro3__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 40)::text))->>'account_id')::int;
    r := finance.fn_add_recurring_payment(a, 2400, 'Lohn Beispielfirma', 1::smallint, 'month'::finance.schedule_unit, 25::smallint,
             (ps - interval '2 months')::date, (ps - interval '2 months')::date, NULL, NULL, NULL);
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (r, 'counterparty_iban', 'DE09000000000000000001', 'user');
    v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r,
                 'due_date', (ps - interval '1 month' + interval '24 days')::date, 'amount', 3700));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vormonat 3700: %', v_res; END IF;
    v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('account_name', '__t_spx_giro3__',
                  'opening_balance', 4200, 'closing_balance', 7900, 'lines', jsonb_build_array(
                      jsonb_build_object('date', (ps + 24)::text, 'amount', 3700, 'counterparty', 'Arbeitgeber Muster',
                                         'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege'))));
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'matched') m
                      WHERE (m->>'recurring_payment_id')::int = r AND m->>'stage' = 'C')
       OR jsonb_array_length(v_prep->'plan_adjustments') <> 0 THEN
        RAISE EXCEPTION 'FAIL [SX4 Stufe C loest keine Plan-Anpassung aus]: %', v_prep;
    END IF;
    RAISE NOTICE 'PASS [SX4 Stufe C ohne Plan-Anpassung]';
END $$;
ROLLBACK;

-- Sammelzahlung (Gehalt plus Sonderzahlung in einer Zeile, Auszug endet vor dem Gehaltstermin): Karte, Buchen, Lernen,
-- Zuruecknehmen, Folgeauszug und die Korrekturen aus "Anpassen".
BEGIN;
DO $$
DECLARE
    ps DATE := date_trunc('month', CURRENT_DATE - 120)::date;
    pe DATE := (date_trunc('month', CURRENT_DATE - 120) + interval '24 days')::date;
    me DATE := (date_trunc('month', CURRENT_DATE - 120) + interval '1 month - 1 day')::date;
    a INT; sal INT; xm INT; v_stmt JSONB; v_next JSONB; v_prep JSONB; v_app JSONB; v_res JSONB; v_txt TEXT;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_sammel_giro__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 500, 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
    sal := finance.fn_add_recurring_payment(a, 2400, 'Lohn Beispielfirma', 1::smallint, 'month'::finance.schedule_unit, (-1)::smallint,
             ps, ps, NULL, NULL, NULL);
    xm := finance.fn_add_recurring_payment(a, 1200, 'Jahresbonus Beispiel', 1::smallint, 'year'::finance.schedule_unit, 27::smallint,
             ps + 26, ps + 26, NULL, NULL, NULL);
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (sal, 'counterparty_iban', 'DE09000000000000000001', 'user');
    v_stmt := jsonb_build_object('account_name', '__t_sammel_giro__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 500, 'closing_balance', 4500, 'lines', jsonb_build_array(
            jsonb_build_object('date', pe::text, 'amount', 4000, 'counterparty', 'Arbeitgeber Muster',
                               'counterparty_iban', 'DE09 0000 0000 0000 0000 01', 'purpose', 'Bezuege')));

    -- (SY1) Karte: beide abgehakt, nichts im Rest, Hinweis mit Gesamtbetrag, keine Plan-Anpassung
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true
       OR (SELECT sum((m->>'amount')::numeric) FROM jsonb_array_elements(v_prep->'matched') m WHERE (m->>'recurring_payment_id')::int = sal) IS DISTINCT FROM 2400
       OR (SELECT sum((m->>'amount')::numeric) FROM jsonb_array_elements(v_prep->'matched') m WHERE (m->>'recurring_payment_id')::int = xm) IS DISTINCT FROM 1600
       OR (v_prep->>'unmatched_in')::numeric <> 0 OR (v_prep->>'lump')::numeric <> 0
       OR jsonb_array_length(v_prep->'missing') <> 0 OR jsonb_array_length(v_prep->'plan_adjustments') <> 0 THEN
        RAISE EXCEPTION 'FAIL [SY1 Sammelzahlung auf der Karte]: %', v_prep;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c
                   WHERE c->>'kind' = 'note' AND c->>'value' = 'finance.note.statement_combined_extra'
                     AND c->'params'->>'main' = 'Lohn Beispielfirma' AND c->'params'->>'extra' = 'Jahresbonus Beispiel'
                     AND (c->'params'->'total'->>'value')::numeric = 4000)
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c
                      WHERE c->>'kind' = 'note' AND c->>'value' = 'finance.note.statement_combined_guess') THEN
        RAISE EXCEPTION 'FAIL [SY1b Hinweis und Annahme zum Absender]: %', v_prep->'card_lines';
    END IF;

    -- (SY2) Buchen: zwei Buchungen, Summe = Zahlung, Absender gelernt, Kontostand = Auszug
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'lump_amount')::numeric IS DISTINCT FROM 0
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = sal AND recurring_due_date = me) IS DISTINCT FROM 2400
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = xm AND recurring_due_date = ps + 26) IS DISTINCT FROM 1600
       OR NOT EXISTS (SELECT 1 FROM finance.recurring_payment_keys WHERE recurring_payment_id = xm AND key_type = 'counterparty_iban'
                        AND key_value = 'DE09000000000000000001' AND source = 'statement')
       OR (SELECT balance FROM finance.account_balances WHERE account_id = a) <> 4500 THEN
        RAISE EXCEPTION 'FAIL [SY2 Buchen und Lernen]: %', v_app;
    END IF;

    -- (SY3) der naechste Auszug meldet keinen der beiden Termine als fehlend
    v_next := v_stmt || jsonb_build_object('period_start', pe + 1, 'period_end', me + 15, 'opening_balance', 4500, 'closing_balance', 4480,
        'lines', jsonb_build_array(jsonb_build_object('date', (me + 2)::text, 'amount', -20, 'counterparty', 'Laden', 'purpose', 'Einkauf')));
    v_prep := finance.fn_statement_prepare(v_next);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'missing') <> 0 THEN
        RAISE EXCEPTION 'FAIL [SY3 Folgeauszug]: %', v_prep;
    END IF;

    -- (SY4) Zuruecknehmen loest beide Buchungen und den gelernten Absender
    v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', a));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true
       OR EXISTS (SELECT 1 FROM finance.transactions WHERE recurring_payment_id IN (sal, xm))
       OR EXISTS (SELECT 1 FROM finance.recurring_payment_keys WHERE recurring_payment_id = xm)
       OR (SELECT balance FROM finance.account_balances WHERE account_id = a) <> 500 THEN
        RAISE EXCEPTION 'FAIL [SY4 Zuruecknehmen]: %', v_res;
    END IF;
    RAISE NOTICE 'PASS [SY1-SY4 Sammelzahlung: Karte, Buchen, Folgeauszug, Zuruecknehmen]';

    -- (SY5) Anpassen: "alles Gehalt", Name ohne Gross-/Kleinschreibung
    v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('payment_corrections', 'jahresbonus beispiel = 0'));
    IF jsonb_array_length(v_prep->'matched') IS DISTINCT FROM 1 OR (v_prep->'matched'->0->>'amount')::numeric IS DISTINCT FROM 4000 THEN
        RAISE EXCEPTION 'FAIL [SY5 alles Gehalt]: %', v_prep;
    END IF;
    -- (SY6) anderer Betrag, deutsche Schreibweise; apply mit derselben Eingabe bucht genau das
    v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('payment_corrections', 'Jahresbonus Beispiel = 1.300,50'));
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('payment_corrections', 'Jahresbonus Beispiel = 1.300,50',
                                                                         'fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = sal) IS DISTINCT FROM 2699.50
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = xm) IS DISTINCT FROM 1300.50 THEN
        RAISE EXCEPTION 'FAIL [SY6 anderer Betrag]: % / %', v_prep, v_app;
    END IF;
    PERFORM finance.fn_void_bank_statement(jsonb_build_object('account_id', a));
    -- (SY7) kein Gehalt: alles bleibt offener Eingang; ohne dieselbe Eingabe gilt die Vorschau als veraltet
    v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('payment_corrections', 'Lohn Beispielfirma = 0; Jahresbonus Beispiel = 0'));
    IF jsonb_array_length(v_prep->'matched') <> 0 OR (v_prep->>'unmatched_in')::numeric <> 4000 THEN
        RAISE EXCEPTION 'FAIL [SY7 kein Gehalt]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF v_app->>'code' IS DISTINCT FROM 'stale_preview' THEN RAISE EXCEPTION 'FAIL [SY7b stale_preview]: %', v_app; END IF;
    -- (SY8) nicht zuordenbare oder unmoegliche Korrektur: nichts wird gebucht, der Nutzer kann sie berichtigen
    FOREACH v_txt IN ARRAY ARRAY['Unbekannte Zahlung = 100', 'Jahresbonus Beispiel', 'Jahresbonus Beispiel = viel', 'Jahresbonus Beispiel = -5'] LOOP
        v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('payment_corrections', v_txt));
        IF v_prep->>'ok' IS DISTINCT FROM 'false' OR v_prep->>'code' IS DISTINCT FROM 'correction_unknown'
           OR NOT (v_prep->'candidates' @> '["Lohn Beispielfirma", "Jahresbonus Beispiel"]'::jsonb) THEN
            RAISE EXCEPTION 'FAIL [SY8 unbekannte Korrektur %]: %', v_txt, v_prep;
        END IF;
    END LOOP;
    FOREACH v_txt IN ARRAY ARRAY['Jahresbonus Beispiel = 9999', 'Jahresbonus Beispiel = 1000; Lohn Beispielfirma = 1000'] LOOP
        v_prep := finance.fn_statement_prepare(v_stmt || jsonb_build_object('payment_corrections', v_txt));
        IF v_prep->>'ok' IS DISTINCT FROM 'false' OR v_prep->>'code' IS DISTINCT FROM 'correction_not_possible' THEN
            RAISE EXCEPTION 'FAIL [SY8b unmoeglicher Betrag %]: %', v_txt, v_prep;
        END IF;
    END LOOP;
    -- (SY9) zwei Gehaelter im Auszug: ohne Datum mehrdeutig, mit dem Datum der Zahlung nur diese
    v_next := v_stmt || jsonb_build_object('period_end', me + 28, 'closing_balance', 6900,
        'lines', (v_stmt->'lines') || jsonb_build_array(jsonb_build_object('date', (me + 26)::text, 'amount', 2400, 'counterparty', 'Arbeitgeber Muster',
                               'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
    v_prep := finance.fn_statement_prepare(v_next || jsonb_build_object('payment_corrections', 'Lohn Beispielfirma = 0'));
    IF v_prep->>'code' IS DISTINCT FROM 'correction_unknown' OR jsonb_array_length(v_prep->'payment_dates') IS DISTINCT FROM 2 THEN
        RAISE EXCEPTION 'FAIL [SY9 mehrdeutig]: %', v_prep;
    END IF;
    v_prep := finance.fn_statement_prepare(v_next || jsonb_build_object('payment_corrections', 'Lohn Beispielfirma | ' || pe || ' = 0'));
    IF (v_prep->>'unmatched_in')::numeric IS DISTINCT FROM 4000
       OR (SELECT sum((m->>'amount')::numeric) FROM jsonb_array_elements(v_prep->'matched') m WHERE (m->>'recurring_payment_id')::int = sal) IS DISTINCT FROM 2400 THEN
        RAISE EXCEPTION 'FAIL [SY9b mit Datum]: %', v_prep;
    END IF;
    RAISE NOTICE 'PASS [SY5-SY9 Korrekturen]';
END $$;
ROLLBACK;

-- Plan-Anpassung und Angebot: ein Auszug bleibt buchbar, wenn die naechste Zahlung schon erledigt ist oder die Kette endet.
BEGIN;
CREATE FUNCTION pg_temp.month(n int) RETURNS date LANGUAGE sql AS $$ SELECT (date_trunc('month', CURRENT_DATE - 150) + make_interval(months => n))::date $$;
-- Konto mit einer Zahlung am 10. (Vorgabe: 85 Ausgabe); p_booked = gebuchte Betraege der Monate -1, -2, ... davor
CREATE FUNCTION pg_temp.setup(p_tag text, p_booked numeric[], p_valid_to date DEFAULT NULL, p_amount numeric DEFAULT -85) RETURNS int LANGUAGE plpgsql AS $$
DECLARE a int; r int; v jsonb;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__t_pc_' || p_tag || '__', 'account_type', 'cash', 'currency', 'EUR',
          'opening_balance', 1000, 'opening_balance_date', (pg_temp.month(-6))::text))->>'account_id')::int;
  r := finance.fn_add_recurring_payment(a, p_amount, 'Stadtwerke ' || p_tag, 1::smallint, 'month'::finance.schedule_unit, 10::smallint,
         pg_temp.month(-4) + 9, pg_temp.month(-4) + 9, p_valid_to, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (r, 'counterparty_iban', 'DE78000000000000000020', 'user');
  FOR i IN 1 .. cardinality(p_booked) LOOP
    v := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r, 'due_date', pg_temp.month(-i) + 9, 'amount', p_booked[i]));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP %: %', p_tag, v; END IF;
  END LOOP;
  RETURN r;
END $$;
-- Auszug ueber p_months Monate ab Monat 0 mit den Betraegen p_amts am 10.
CREATE FUNCTION pg_temp.stmt(p_tag text, p_amts numeric[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('account_name', '__t_pc_' || p_tag || '__', 'currency', 'EUR', 'period_start', pg_temp.month(0),
    'period_end', pg_temp.month(cardinality(p_amts)) - 1, 'opening_balance', 700, 'closing_balance', 700 - (SELECT sum(x) FROM unnest(p_amts) x),
    'lines', (SELECT jsonb_agg(jsonb_build_object('date', pg_temp.month(n::int - 1) + 9, 'amount', -x, 'counterparty', 'Versorger',
                'counterparty_iban', 'DE78000000000000000020', 'purpose', 'Abschlag') ORDER BY n) FROM unnest(p_amts) WITH ORDINALITY u(x, n))) $$;
CREATE FUNCTION pg_temp.run(p_stmt jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_prep jsonb; v_app jsonb;
BEGIN
  v_prep := finance.fn_statement_prepare(p_stmt);
  v_app := finance.fn_apply_bank_statement(p_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Auszug nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN v_prep;
END $$;
DO $$
DECLARE r int; v jsonb;
BEGIN
  -- (PC1) die naechste Zahlung ist schon mit dem neuen Betrag gebucht: die Anpassung gilt danach
  r := pg_temp.setup('A', ARRAY[92, 85]);
  v := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r, 'due_date', pg_temp.month(1) + 9, 'amount', 92));
  v := pg_temp.run(pg_temp.stmt('A', ARRAY[92]));
  IF jsonb_array_length(v->'plan_adjustments') <> 1 OR (v->'plan_adjustments'->0->>'eff_from')::date <> pg_temp.month(1) + 10
     OR (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(r)) <> -92 THEN
    RAISE EXCEPTION 'FAIL [PC1 naechste schon gebucht]: %', v->'plan_adjustments'; END IF;
  -- (PC2) die naechste Zahlung ist mit dem alten Betrag gebucht: keine Anpassung
  r := pg_temp.setup('B', ARRAY[92, 85]);
  v := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r, 'due_date', pg_temp.month(1) + 9, 'amount', 85));
  v := pg_temp.run(pg_temp.stmt('B', ARRAY[92]));
  IF v->'plan_adjustments' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC2 naechste mit altem Betrag]: %', v->'plan_adjustments'; END IF;
  -- (PC3) die naechste Zahlung ist uebersprungen
  r := pg_temp.setup('C', ARRAY[92, 85]);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (r, pg_temp.month(1) + 9);
  v := pg_temp.run(pg_temp.stmt('C', ARRAY[92]));
  IF (v->'plan_adjustments'->0->>'eff_from')::date IS DISTINCT FROM pg_temp.month(1) + 10 THEN RAISE EXCEPTION 'FAIL [PC3 uebersprungen]: %', v->'plan_adjustments'; END IF;
  -- (PC4) letzte Zahlung der Kette: nichts mehr anzupassen
  r := pg_temp.setup('D', ARRAY[92, 85], pg_temp.month(0) + 10);
  v := pg_temp.run(pg_temp.stmt('D', ARRAY[92]));
  IF v->'plan_adjustments' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC4 Kettenende]: %', v->'plan_adjustments'; END IF;
  -- (PC5) derselbe Auszug zeigt danach wieder den alten Betrag
  r := pg_temp.setup('E', ARRAY[92, 85]);
  v := pg_temp.run(pg_temp.stmt('E', ARRAY[92, 85]));
  IF v->'plan_adjustments' <> '[]'::jsonb OR v->'plan_suggestions' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC5 wieder alter Betrag]: %', v; END IF;
  RAISE NOTICE 'PASS [PC1-PC5 Auszug bleibt buchbar]';

  -- (PC6) teurere Ausgabe zum ersten Mal: kein Angebot hier, das fragt remind_price_up
  r := pg_temp.setup('F', ARRAY[85, 85]);
  v := pg_temp.run(pg_temp.stmt('F', ARRAY[92]));
  IF v->'plan_adjustments' <> '[]'::jsonb OR v->'plan_suggestions' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC6 Ausgabe]: %', v; END IF;
  -- (PC7) Einnahme bisher immer 2400, jetzt 2550: ein Angebot ab dem naechsten Termin
  r := pg_temp.setup('G', ARRAY[2400, 2400], NULL, 2400);
  v := pg_temp.run(pg_temp.stmt('G', ARRAY[-2550]));
  IF v->'plan_adjustments' <> '[]'::jsonb OR jsonb_array_length(v->'plan_suggestions') <> 1
     OR (v->'plan_suggestions'->0->>'amount')::numeric <> 2550 OR (v->'plan_suggestions'->0->>'planned')::numeric <> 2400
     OR (v->'plan_suggestions'->0->>'from_date')::date <> pg_temp.month(1) + 9 OR v->'plan_suggestions'->0->>'next_step' NOT LIKE '%tool_set_recurring_payment with valid_from = from_date%' THEN
    RAISE EXCEPTION 'FAIL [PC7 Angebot Einnahme]: %', v; END IF;
  -- (PC8) schwankend, nur eine Vorbuchung oder unter der Schwelle: kein Angebot
  r := pg_temp.setup('H', ARRAY[2470, 2400], NULL, 2400);
  v := pg_temp.run(pg_temp.stmt('H', ARRAY[-2550]));
  IF v->'plan_suggestions' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC8 schwankend]: %', v->'plan_suggestions'; END IF;
  r := pg_temp.setup('I', ARRAY[2400], NULL, 2400);
  v := pg_temp.run(pg_temp.stmt('I', ARRAY[-2550]));
  IF v->'plan_suggestions' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC8b eine Vorbuchung]: %', v->'plan_suggestions'; END IF;
  r := pg_temp.setup('J', ARRAY[2400, 2400], NULL, 2400);
  v := pg_temp.run(pg_temp.stmt('J', ARRAY[-2410]));
  IF v->'plan_suggestions' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC8c kleine Abweichung]: %', v->'plan_suggestions'; END IF;
  -- (PC9) der neue Betrag kam nicht zweimal hintereinander (dazwischen der Planbetrag im selben Auszug)
  r := pg_temp.setup('K', ARRAY[92, 85]);
  v := pg_temp.run(pg_temp.stmt('K', ARRAY[85, 92]));
  IF v->'plan_adjustments' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [PC9 dazwischen Planbetrag]: %', v->'plan_adjustments'; END IF;
  -- (PC10) nach dem neuen Betrag fehlt eine Zahlung: die Anpassung gilt erst nach dem uebersprungenen Termin
  r := pg_temp.setup('L', ARRAY[92, 85]);
  v := pg_temp.run(pg_temp.stmt('L', ARRAY[92]) || jsonb_build_object('period_end', pg_temp.month(2) - 1));
  IF (v->'plan_adjustments'->0->>'eff_from')::date IS DISTINCT FROM pg_temp.month(1) + 10 THEN RAISE EXCEPTION 'FAIL [PC10 naechste fehlt]: %', v; END IF;
  -- (PC11) zweimal 95 und danach eine Zahlung, die mit einer zweiten aufgeteilt wird (85 + 30): buchbar, keine Anpassung
  r := pg_temp.setup('M', ARRAY[95, 85]);
  r := finance.fn_add_recurring_payment((SELECT account_id FROM finance.recurring_payments WHERE id = r), -30, 'Stellplatz M', 1::smallint,
         'month'::finance.schedule_unit, 10::smallint, pg_temp.month(1) + 9, pg_temp.month(1) + 9, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (r, 'counterparty_iban', 'DE78000000000000000020', 'user');
  v := pg_temp.run(pg_temp.stmt('M', ARRAY[95, 115]));
  IF v->'plan_adjustments' <> '[]'::jsonb OR (v->>'matched_count')::int <> 3 THEN RAISE EXCEPTION 'FAIL [PC11 danach aufgeteilt]: %', v; END IF;
  -- (PC12) Auszug ohne gedruckte IBAN, am Namen erkannt: gebucht, die Karte sagt woran, kein Absender gelernt
  r := pg_temp.setup('N', ARRAY[]::numeric[]);
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = r;
  v := pg_temp.stmt('N', ARRAY[100]);
  v := pg_temp.run(jsonb_set(v, '{lines,0,counterparty}', '"Stadtwerke Musterstadt"') #- '{lines,0,counterparty_iban}');
  IF v->'matched'->0->>'stage' IS DISTINCT FROM 'F' OR v->'learn' <> '[]'::jsonb
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'value' = 'finance.note.statement_named')
     OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = r) IS DISTINCT FROM -100 THEN
    RAISE EXCEPTION 'FAIL [PC12 am Namen erkannt]: %', v; END IF;
  RAISE NOTICE 'PASS [PC6-PC12 Angebot neuer Planbetrag]';
END $$;

-- (PC13) neuer Plan 550 ab Monat 0, die Bank bucht dort noch einmal 500: gebucht wie abgebucht, der Plan bleibt, die Karte sagt es.
--   Danach 550 = nichts zu melden (P); noch einmal 500 = Anpassung wie ohne Planaenderung (Q, auch beide Monate in einem Auszug: R).
CREATE FUNCTION pg_temp.kept(p_prep jsonb, p_key text DEFAULT 'finance.note.statement_plan_kept') RETURNS text LANGUAGE sql AS $$
  SELECT string_agg((l->'params'->'planned'->>'value')::numeric::int || ' statt ' || (l->'params'->'amount'->>'value')::numeric::int, ',')
  FROM jsonb_array_elements(p_prep->'card_lines') l WHERE l->>'value' = p_key $$;
CREATE FUNCTION pg_temp.plan(p_rp int, p_amount numeric) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v jsonb := finance.fn_split_recurring_payment(p_rp, pg_temp.month(0) + 9, p_amount, NULL, NULL, NULL, NULL, NULL, NULL);
BEGIN
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Plan: %', v; END IF;
  RETURN finance.fn_recurring_lineage_head(p_rp);
END $$;
DO $$
DECLARE r int; h int; k text; v jsonb; v_prep jsonb; v_void jsonb; v_next jsonb;
BEGIN
  FOREACH k IN ARRAY ARRAY['P', 'Q', 'R'] LOOP
    r := pg_temp.setup(k, ARRAY[500, 500], NULL, -500);
    h := pg_temp.plan(r, -550);
    v := pg_temp.stmt(k, CASE WHEN k = 'R' THEN ARRAY[500, 500] ELSE ARRAY[500] END);
    v_prep := pg_temp.run(v);
    IF k = 'R' THEN
      IF jsonb_array_length(v_prep->'plan_adjustments') <> 1 OR pg_temp.kept(v_prep) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [PC13 zwei Termine in einem Auszug]: %', v_prep; END IF;
      CONTINUE;
    END IF;
    IF v_prep->'plan_adjustments' <> '[]'::jsonb OR pg_temp.kept(v_prep) IS DISTINCT FROM '550 statt 500'
       OR (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(r)) <> -550
       OR (SELECT amount FROM finance.transactions WHERE recurring_payment_id = h AND recurring_due_date = pg_temp.month(0) + 9) IS DISTINCT FROM -500 THEN
      RAISE EXCEPTION 'FAIL [PC13 Plan bleibt %]: %', k, v_prep; END IF;
    -- Ruecknahme und noch einmal: Plan unveraendert, dieselbe Karte
    v_void := finance.fn_void_bank_statement(jsonb_build_object('account_id', (SELECT account_id FROM finance.recurring_payments WHERE id = r)));
    IF (v_void->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.transactions WHERE recurring_payment_id = h)
       OR (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(r)) <> -550 THEN
      RAISE EXCEPTION 'FAIL [PC13 Ruecknahme %]: %', k, v_void; END IF;
    v_prep := pg_temp.run(v);
    IF pg_temp.kept(v_prep) IS DISTINCT FROM '550 statt 500' THEN RAISE EXCEPTION 'FAIL [PC13 noch einmal %]: %', k, v_prep; END IF;
    v_next := jsonb_build_object('period_start', pg_temp.month(1), 'period_end', pg_temp.month(2) - 1, 'opening_balance', 200,
        'closing_balance', CASE k WHEN 'P' THEN -350 ELSE -300 END,
        'lines', jsonb_set(jsonb_set(v->'lines', '{0,date}', to_jsonb(pg_temp.month(1) + 9)), '{0,amount}', CASE k WHEN 'P' THEN '-550' ELSE '-500' END::jsonb));
    v_prep := pg_temp.run(v || v_next);
    IF pg_temp.kept(v_prep) IS NOT NULL OR jsonb_array_length(v_prep->'plan_adjustments') <> (CASE k WHEN 'P' THEN 0 ELSE 1 END)
       OR (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(r)) <> (CASE k WHEN 'P' THEN -550 ELSE -500 END) THEN
      RAISE EXCEPTION 'FAIL [PC13 naechster Termin %]: %', k, v_prep; END IF;
  END LOOP;
  -- Einnahme: der Satz spricht vom Eingang
  r := pg_temp.setup('S', ARRAY[2400, 2400], NULL, 2400);
  h := pg_temp.plan(r, 2500);
  v_prep := pg_temp.run(pg_temp.stmt('S', ARRAY[-2400]));
  IF v_prep->'plan_adjustments' <> '[]'::jsonb OR pg_temp.kept(v_prep, 'finance.note.statement_plan_kept_in') IS DISTINCT FROM '2500 statt 2400' THEN
    RAISE EXCEPTION 'FAIL [PC13 Einnahme]: %', v_prep; END IF;
  RAISE NOTICE 'PASS [PC13 geplanter Betrag bleibt]';
END $$;
ROLLBACK;

-- Beitrag einer Versicherung bzw. Vorsorge aendert sich: beim 2. gleichen Ist-Betrag wird die besessene Kette wie ein
-- einfacher Dauerauftrag angepasst (der Beitrag steht nur an der Kette; der Split haengt den Besitzer um). Sonst rechnete
-- die Monatsrechnung dauerhaft mit dem alten Beitrag.
BEGIN;
DO $$
DECLARE
    ps DATE := date_trunc('month', CURRENT_DATE - 120)::date;
    pe DATE := (date_trunc('month', CURRENT_DATE - 120) + interval '1 month - 1 day')::date;
    a INT; r_ins INT; r_pen INT; v_ins INT; v_pen INT; v_res JSONB; v_stmt JSONB; v_prep JSONB; v_app JSONB;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_spo_giro__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 1000, 'opening_balance_date', (ps - 40)::text))->>'account_id')::int;
    v_res := finance.fn_create_insurance(jsonb_build_object('name', '__t_spo Hausrat__', 'insurance_company', 'Beispiel AG',
                 'premium_amount', 20, 'schedule_unit', 'month', 'schedule_day_of_month', 5,
                 'first_payment_date', (ps - interval '2 months' + interval '4 days')::date::text, 'debit_account_id', a));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP insurance: %', v_res; END IF;
    SELECT id, recurring_payment_id INTO v_ins, r_ins FROM finance.insurances WHERE name = '__t_spo Hausrat__';
    v_res := finance.fn_create_pension(jsonb_build_object('name', '__t_spo Rente__', 'pension_type', 'private',
                 'contribution_amount', 100, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 15,
                 'debit_account_id', a, 'first_payment_date', (ps - interval '2 months' + interval '14 days')::date::text));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP pension: %', v_res; END IF;
    v_pen := (v_res->>'pension_id')::int; r_pen := (v_res->>'recurring_payment_id')::int;
    -- Vormonat schon mit neuem Beitrag gebucht
    v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_ins,
                 'due_date', (ps - interval '1 month' + interval '4 days')::date, 'amount', 23));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vormonat Versicherung: %', v_res; END IF;
    v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_pen,
                 'due_date', (ps - interval '1 month' + interval '14 days')::date, 'amount', 110));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vormonat Vorsorge: %', v_res; END IF;
    -- Vor-Monat 2 (aelter als der Vormonat) ist nicht im Auszug: als erledigt markieren, sonst stuende er unter fehlt
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
    VALUES (r_ins, (ps - interval '2 months' + interval '4 days')::date), (r_pen, (ps - interval '2 months' + interval '14 days')::date);
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (r_ins, 'sepa_mandate', 'DE00ZZZ00000000003|SPO-INS', 'user'), (r_pen, 'sepa_mandate', 'DE00ZZZ00000000004|SPO-PEN', 'user');

    v_stmt := jsonb_build_object('account_name', '__t_spo_giro__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 1000 - 23 - 110, 'closing_balance', 1000 - 23 - 110 - 23 - 110, 'lines', jsonb_build_array(
            jsonb_build_object('date', (ps + 4)::text, 'amount', -23, 'counterparty', 'Beispiel AG', 'creditor_id', 'DE00ZZZ00000000003', 'mandate_ref', 'SPO-INS', 'purpose', 'Hausrat Beitrag'),
            jsonb_build_object('date', (ps + 14)::text, 'amount', -110, 'counterparty', 'Vorsorgekasse', 'creditor_id', 'DE00ZZZ00000000004', 'mandate_ref', 'SPO-PEN', 'purpose', 'Rente Beitrag')));
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'matched') <> 2 THEN
        RAISE EXCEPTION 'SETUP Treffer erwartet: %', v_prep;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'plan_adjustments') x WHERE (x->>'head')::int = r_ins)
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'plan_adjustments') x WHERE (x->>'head')::int = r_pen) THEN
        RAISE EXCEPTION 'FAIL [SO1 Versicherung und Vorsorge: Plan-Anpassung beim 2. gleichen Beitrag]: %', v_prep->'plan_adjustments';
    END IF;
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_app->'plan_adjusted') <> 2 THEN
        RAISE EXCEPTION 'FAIL [SO2 apply passt beide Ketten an]: %', v_app;
    END IF;
    -- Besitzer zeigen auf den neuen Kopf, die Monatsrechnung kennt den neuen Beitrag
    IF (SELECT r.amount FROM finance.insurances i JOIN finance.recurring_payments r ON r.id = i.recurring_payment_id WHERE i.id = v_ins) IS DISTINCT FROM -23
       OR (SELECT r.amount FROM finance.pension p JOIN finance.recurring_payments r ON r.id = p.recurring_payment_id WHERE p.id = v_pen) IS DISTINCT FROM -110 THEN
        RAISE EXCEPTION 'FAIL [SO3 Besitzer zeigen auf die Kette mit neuem Beitrag]';
    END IF;
    RAISE NOTICE 'PASS [SO1-SO3 Beitrag von Versicherung und Vorsorge wird angepasst]';

    -- Schon geplante kuenftige Beitragsaenderung (Nachfolger-Glied): keine zweite Anpassung am alten Glied, apply bucht
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_spo_giro2__', 'account_type', 'cash', 'currency', 'EUR',
             'opening_balance', 1000, 'opening_balance_date', (ps - 40)::text))->>'account_id')::int;
    v_res := finance.fn_create_insurance(jsonb_build_object('name', '__t_spo Glas__', 'insurance_company', 'Beispiel AG',
                 'premium_amount', 20, 'schedule_unit', 'month', 'schedule_day_of_month', 5,
                 'first_payment_date', (ps - interval '2 months' + interval '4 days')::date::text, 'debit_account_id', a));
    SELECT id, recurring_payment_id INTO v_ins, r_ins FROM finance.insurances WHERE name = '__t_spo Glas__';
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
    VALUES (r_ins, 'sepa_mandate', 'DE00ZZZ00000000005|SPO-GLAS', 'user');
    v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_ins,
                 'due_date', (ps - interval '1 month' + interval '4 days')::date, 'amount', 23));
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (r_ins, (ps - interval '2 months' + interval '4 days')::date);
    v_res := finance.fn_split_recurring_payment(r_ins, pe + 60, -25, NULL, NULL, NULL, NULL, NULL, NULL);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP kuenftige Aenderung: %', v_res; END IF;
    v_stmt := jsonb_build_object('account_name', '__t_spo_giro2__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', 977, 'closing_balance', 954, 'lines', jsonb_build_array(
            jsonb_build_object('date', (ps + 4)::text, 'amount', -23, 'counterparty', 'Beispiel AG',
                               'creditor_id', 'DE00ZZZ00000000005', 'mandate_ref', 'SPO-GLAS', 'purpose', 'Glas Beitrag')));
    v_prep := finance.fn_statement_prepare(v_stmt);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'matched') <> 1
       OR jsonb_array_length(v_prep->'plan_adjustments') <> 0 THEN
        RAISE EXCEPTION 'FAIL [SO4 geplante Aenderung: keine Anpassung am alten Glied]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [SO5 apply mit geplanter Aenderung]: %', v_app; END IF;
    RAISE NOTICE 'PASS [SO4-SO5 geplante kuenftige Aenderung bleibt, Auszug bucht]';
END $$;
-- Nach der Ruecknahme eines Chat-Abgleichs ist ein Auszug bis gestern nicht mehr already_covered.
DO $$
DECLARE
  d0 DATE := core.fn_today() - 40;
  v_a INT; v_stmt JSONB; v_res JSONB;
BEGIN
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_sp_undo__', 'account_type', 'cash',
            'account_number', 'DE02000000000000000030', 'opening_balance', '500', 'opening_balance_date', d0::text))->>'account_id')::int;
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 490,
             'reconciliation_date', (core.fn_today() - 1)::text));
  v_stmt := jsonb_build_object('account_number', 'DE02000000000000000030', 'currency', 'EUR',
              'period_start', d0 + 1, 'period_end', core.fn_today() - 1, 'opening_balance', 500, 'closing_balance', 490,
              'lines', jsonb_build_array(jsonb_build_object('date', d0 + 4, 'amount', -10, 'counterparty', 'Kiosk Test')));
  v_res := finance.fn_statement_prepare(v_stmt);
  IF v_res->>'code' IS DISTINCT FROM 'already_covered' THEN RAISE EXCEPTION 'FAIL [Undo-1 vorher already_covered]: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Undo-2 Ruecknahme]: %', v_res; END IF;
  v_res := finance.fn_statement_prepare(v_stmt);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'code' IS NOT DISTINCT FROM 'already_covered' THEN
    RAISE EXCEPTION 'FAIL [Undo-3 Auszug danach]: %', v_res; END IF;
  RAISE NOTICE 'PASS [Undo: nach der Ruecknahme eines Chat-Abgleichs ist der Auszug wieder einspielbar]';
END $$;

ROLLBACK;
