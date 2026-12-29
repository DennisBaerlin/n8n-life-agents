-- ============================================================
-- fn_create_recurring_payment (ATOMIC WRITE)
--   Legt eine standalone wiederkehrende Einnahme/Ausgabe an (Gehalt, Miete, Abo, Rentenzahlung,
--   Mitgliedschaft) — nicht fuer Versicherung/Kredit/Sparrate (eigene Tools). Vorzeichen aus
--   direction: income -> +amount, expense -> -amount. INSERT via gemeinsamen Helper
--   fn_add_recurring_payment. Eingabe jsonb: name, account_id (vom Werkzeug aufgeloest), direction
--   ('income'|'expense'), amount (positiv), schedule_interval (opt, default 1), schedule_unit,
--   schedule_day_of_month (opt), first_payment_date, valid_from (opt, default first_payment_date),
--   valid_to (opt; letzter gueltiger Tag, inklusiv wie vom Nutzer genannt -> gespeichert wird der Folgetag,
--   Speicher-Konvention [valid_from, valid_to) exklusiv), notes (opt), counterparty_iban (opt; "Import zuerst": die
--   Gegen-IBAN aus fn_get_recurring_suggestions -> recurring_payment_keys counterparty_iban, source user, damit der
--   Monats-Check die Zahlung per Schluessel trifft (Stufe A, auch bei schwankendem Betrag); Kartenzeile
--   finance.note.recurring_iban_key; keine echte IBAN (fn_iban_strict) -> {ok:false} ohne Write). creditor_id + mandate_ref (opt,
--   beide gedruckt, aus einem Kontoauszugs-Vorschlag) -> Schluessel sepa_mandate (Stufe A), schon vergeben -> still nicht.
--   chat_id (opt, Absender; core.fn_mark_told im cashflow_coverage-Hinweis).
--   first_payment_date wird auf den ersten Termin >= Eingabe im Raster verankert (fn_schedule_first_occurrence: passt das
--   Datum nicht zum festen Monatstag, gilt der naechste solche Tag); valid_from ohne Angabe = dieser Termin, dann
--   fn_recurring_valid_from (fruehestens der Eroeffnungssaldo-Stichtag des Kontos). effective meldet beide wie gespeichert.
--   Rueckgabe: Erfolg -> {ok:true, recurring_payment_id, monthly_equivalent, card_lines} + optional cashflow_coverage
--   + optional savings_funding (fn_savings_funding_fold, Bericht ohne Frage: Spar-Deckung des Kontos nach dem Write,
--   Einnahme wie Ausgabe, z. B. eine Zuwendung von aussen auf das Konto eines Sparplans). cashflow_coverage
--   (fn_cashflow_coverage_fold) ist gelatcht: core.fn_should_notify meldet nur beim Uebergang, Erholung -> fn_notify_resolve.
--   Korrigierbar (direction, amount <= 0 oder unlesbar, schedule_unit unbekannt, Konto nicht buchbar [Depot/Kredit: die Faelligkeit bliebe
--   sonst ewig offen], Buchungstag (fn_schedule_dom_reason)) -> {ok:false, reason} ohne Write; laufende/startende
--   freistehende Zahlung gleichen Namens -> {ok:false, code:'duplicate_name', candidates} (fn_recurring_name_check);
--   unaufloesbares Datum -> {ok:false, code:'invalid_date'}; Ende vor dem ersten Termin -> code end_before_first_payment mit
--   first_payment (fn_recurring_end_reject).
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_recurring_payment(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account  INT      := (p->>'account_id')::int;
    v_dir      TEXT     := p->>'direction';
    -- Geld wie in fn_resolve_numeric_inputs ("1.200" = 1200); unlesbar -> {ok:false}
    v_amount   NUMERIC  := finance.fn_parse_numeric_or_null(p, 'amount', true);
    v_interval SMALLINT := COALESCE(NULLIF(p->>'schedule_interval','')::smallint, 1);
    v_unit     finance.schedule_unit;   -- Cast erst nach dem Enum-Guard
    v_reason   TEXT     := COALESCE(finance.fn_enum_reason('finance.schedule_unit'::regtype, p->>'schedule_unit', 'schedule_unit'),
                                    finance.fn_bookable_account_reason((p->>'account_id')::int));
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month','')::smallint;
    v_first    DATE;
    v_from     DATE;
    v_to       DATE;
    v_signed   NUMERIC;
    v_rp_id    INT;
    v_me       NUMERIC;
    v_cf       JSONB := '{}'::jsonb;   -- gefaltete cashflow_coverage-Note (nur bei Latch-Flanke)
    v_nc       JSONB;
    v_dates    JSONB;
    v_end      JSONB;
    v_fold     JSONB;
    v_iban     TEXT     := finance.fn_normalize_account_number(p->>'counterparty_iban');
    -- Glaeubiger-ID|Mandatsreferenz wie fn_statement_match (Grossschrift, ohne Leerraum)
    v_mand     TEXT     := CASE WHEN NULLIF(btrim(p->>'creditor_id'), '') IS NOT NULL AND NULLIF(btrim(p->>'mandate_ref'), '') IS NOT NULL
                                THEN upper(regexp_replace(p->>'creditor_id', '\s', '', 'g')) || '|'
                                     || upper(regexp_replace(p->>'mandate_ref', '\s', '', 'g')) END;
    v_card     JSONB;
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_create_recurring_payment(jsonb)'::regprocedure, p);
    END IF;
    -- relative Datumsangaben ("in 2 weeks") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['first_payment_date', 'valid_from', 'valid_to']), ARRAY['amount']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;   -- clone-lint: ok Aufruf des gemeinsamen Lesers, die Ablehnung gibt jede fn selbst zurueck
    p := v_dates->'p';
    v_first := (p->>'first_payment_date')::date;
    v_from  := COALESCE(NULLIF(p->>'valid_from','')::date, (p->>'first_payment_date')::date);
    v_to    := NULLIF(p->>'valid_to','')::date + 1;   -- inklusiver letzter Tag -> exklusives Ende
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    IF v_iban IS NOT NULL AND NOT finance.fn_iban_strict(v_iban) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'counterparty_iban is not a valid IBAN - pass it exactly as the suggestion gives it, or leave it empty.');
    END IF;
    -- Laufende freistehende Zahlung gleichen Namens -> ok:false; Entitaets-Zahlung -> Karten-Hinweis
    v_nc := finance.fn_recurring_name_check(p->>'name');
    IF (v_nc->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_nc;
    END IF;
    v_unit := (p->>'schedule_unit')::finance.schedule_unit;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Korrigierbare Input-Pruefungen -> {ok:false}.
    IF v_dir IS NULL OR v_dir NOT IN ('income','expense') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Direction must be income or expense, got ' || COALESCE(v_dir,'null') || '.');
    END IF;
    IF v_amount IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Amount must be a positive number, got ' || COALESCE(p->>'amount','null') || '.');
    END IF;

    v_signed := CASE v_dir WHEN 'expense' THEN -v_amount ELSE v_amount END;

    -- Anker auf den ersten echten Termin ("today" + Zahltag 1 -> naechster 1.); ohne eigenes valid_from folgt es ihm.
    -- Karte und Write lesen beides aus effective (Probelauf = Write).
    v_first := finance.fn_schedule_first_occurrence(v_first, v_interval, v_unit, v_dom, NULL);
    IF NULLIF(p->>'valid_from', '') IS NULL THEN
        v_from := v_first;
    END IF;
    v_from := finance.fn_recurring_valid_from(v_account, v_from);
    v_end := finance.fn_recurring_end_reject(finance.fn_schedule_first_from(v_first, v_interval, v_unit, v_dom, NULL, v_from), v_to);
    IF v_end IS NOT NULL THEN
        RETURN v_end;
    END IF;

    v_rp_id := finance.fn_add_recurring_payment(
        v_account, v_signed, p->>'name',
        v_interval, v_unit, v_dom, v_first, v_from, v_to, NULL, NULLIF(p->>'notes',''));

    SELECT monthly_equivalent INTO v_me FROM finance.recurring_payments WHERE id = v_rp_id;

    -- Schluessel fuer den Monats-Check (fn_statement_match Stufe A), sichtbar auf der Karte
    v_card := COALESCE(v_nc->'card_lines', '[]'::jsonb);
    IF v_iban IS NOT NULL THEN
        INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
        VALUES (v_rp_id, 'counterparty_iban', v_iban, 'user');
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.recurring_iban_key',
                      'params', jsonb_build_object('iban', v_iban)));
    END IF;
    -- Mandat global eindeutig (Partial-UNIQUE): gehoert es schon einer anderen Kette, lernt diese Zahlung es nicht
    IF v_mand IS NOT NULL THEN
        INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
        VALUES (v_rp_id, 'sepa_mandate', v_mand, 'user') ON CONFLICT DO NOTHING;
    END IF;

    -- Cashflow-Sofort-Hinweis (Event-Fold). Post-State nach dem INSERT: die soeben angelegte Zahlung
    -- ist (sofern aktiv + gestartet oder innerhalb fn_recurring_starts_within_cycle) in der Live-View. Der eine
    -- Fold-Helfer (Pflichtausgaben > Einnahmen, gelatcht, Re-Arm bei Erholung) ist mit fn_set_recurring_payment geteilt.
    v_cf := finance.fn_cashflow_coverage_fold(p->>'chat_id');
    -- Spar-Deckung des Kontos nach dem Write (nur ein Deckungs-Konto rechnet; sonst nur der Index-Check);
    -- „gedeckt" berichtet nur eine Einnahme (Geldeingang), eine Ausgabe nur bei einer Luecke
    v_fold := finance.fn_savings_funding_fold(ARRAY[v_account], false, false,
                                              CASE WHEN v_dir = 'income' THEN ARRAY[v_account] ELSE '{}'::int[] END);

    RETURN finance.fn_merge_fold(
        jsonb_build_object('ok', true, 'recurring_payment_id', v_rp_id, 'monthly_equivalent', v_me,
                           'card_lines', v_card,
                           'effective', COALESCE(v_dates->'resolved', '{}'::jsonb)
                                        || jsonb_build_object('first_payment_date', to_char(v_first, 'YYYY-MM-DD'),
                                                              'valid_from', to_char(v_from, 'YYYY-MM-DD'))) || v_cf,
        v_fold);
END;
$$;
