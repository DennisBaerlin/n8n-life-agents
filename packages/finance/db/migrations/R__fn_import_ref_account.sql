-- ============================================================
-- fn_import_ref_account / fn_import_ref_account_type — Referenz-Aufloesung fuer die
-- Validierung: existiert das Konto im Bestand (fn_resolve_account, eindeutig) oder als
-- account-Row im selben Batch? Liefert 'db'/'batch' bzw. den account_type (Bestand oder
-- Batch-Payload) — NULL = nicht auffindbar. Eingabe: p_batch_id (Staging-Batch), p_name (Kontoname der Zeile).
-- Dazu in dieser Datei: fn_import_ref_currency, fn_import_ref_count_from, fn_import_goal_saved_eur (liest already_saved und
-- reserve_account der Sparziel-Zeile). Gerufen von fn_import_validate_row, fn_import_card_rows und fn_import_resolve_depot.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_ref_account(p_batch_id uuid, p_name text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_hits INT;
BEGIN
    SELECT hit_count INTO v_hits FROM finance.fn_resolve_account(p_name, NULL, TRUE);
    IF v_hits = 1 THEN RETURN 'db'; END IF;
    IF EXISTS (SELECT 1 FROM finance.import_staging s
               WHERE s.batch_id = p_batch_id AND s.entity_type = 'account'
                 AND lower(s.payload->>'name') = lower(p_name) AND s.status <> 'committed') THEN
        RETURN 'batch';
    END IF;
    RETURN NULL;
END;
$$;

-- fn_import_ref_currency — Waehrung des referenzierten Kontos (Batch-Zeile oder Bestand), exakt wie
-- fn_create_account sie setzen wird: genannte currency, sonst bei einem Depot die seines Verrechnungskontos,
-- sonst EUR. Die eine Adresse fuer validate_row (EUR-Pflicht Versicherung/Kredit vor dem Gate) und die
-- Import-Karte (Betrag in der Zeilen-Waehrung). NULL = Konto nicht auffindbar.
CREATE OR REPLACE FUNCTION finance.fn_import_ref_currency(p_batch_id uuid, p_name text)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE v_row JSONB; v_ccy TEXT;
BEGIN
    SELECT s.payload INTO v_row FROM finance.import_staging s
    WHERE s.batch_id = p_batch_id AND s.entity_type = 'account'
      AND lower(s.payload->>'name') = lower(p_name) AND s.status <> 'committed'
    LIMIT 1;
    IF v_row IS NOT NULL THEN
        v_ccy := upper(NULLIF(v_row->>'currency', ''));
        IF v_ccy IS NULL AND NULLIF(v_row->>'settlement_account', '') IS NOT NULL
           AND lower(v_row->>'settlement_account') <> lower(p_name) THEN
            v_ccy := finance.fn_import_ref_currency(p_batch_id, v_row->>'settlement_account');
        END IF;
        RETURN COALESCE(v_ccy, 'EUR');
    END IF;
    SELECT a.currency INTO v_ccy FROM finance.accounts a
    WHERE lower(a.name) = lower(p_name) AND a.status = 'active'
    LIMIT 1;
    RETURN v_ccy;
END;
$$;

-- Ab wann Termine zaehlen, wenn das Konto erst in diesem Import entsteht: sein genannter Stand enthaelt alles davor.
-- Dieselbe Regel wie fn_create_account (Stand ohne Tag = heute) und fn_recurring_valid_from (vergangener Stichtag -> Folgetag).
-- NULL = Konto besteht schon (fn_recurring_valid_from liest es selbst) oder ohne genannten Stand.
CREATE OR REPLACE FUNCTION finance.fn_import_ref_count_from(p_batch_id uuid, p_name text)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT max(x.d + CASE WHEN x.d < core.fn_today() THEN 1 ELSE 0 END)
    FROM finance.import_staging s
    CROSS JOIN LATERAL (SELECT COALESCE(NULLIF(s.payload->>'opening_balance_date', '')::date, core.fn_today()) AS d) x
    WHERE s.batch_id = p_batch_id AND s.entity_type = 'account' AND s.status <> 'committed'
      AND lower(s.payload->>'name') = lower(p_name) AND NULLIF(s.payload->>'opening_balance', '') IS NOT NULL;
$$;

-- Startbestand einer Sparziel-Zeile in EUR, wie fn_create_savings_goal ihn wertet (Depot-Topf in EUR, sonst Kontowaehrung).
-- NULL = kein Kurs fuer die Waehrung des Topfs.
CREATE OR REPLACE FUNCTION finance.fn_import_goal_saved_eur(p_batch_id uuid, p jsonb)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_saved NUMERIC := COALESCE(NULLIF(p->>'already_saved', '')::numeric, 0);
    v_pot   TEXT    := trim(COALESCE(p->>'reserve_account', ''));
    v_ccy   TEXT    := finance.fn_import_ref_currency(p_batch_id, v_pot);
BEGIN
    IF v_saved = 0 OR v_ccy IS NULL OR v_ccy = 'EUR'
       OR finance.fn_import_ref_account_type(p_batch_id, v_pot) IN ('stocks_depot', 'crypto_depot') THEN
        RETURN v_saved;
    END IF;
    RETURN finance.fn_to_eur(v_saved, v_ccy);
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_import_ref_account_type(p_batch_id uuid, p_name text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_type TEXT;
BEGIN
    SELECT a.account_type::text INTO v_type
    FROM finance.accounts a WHERE lower(a.name) = lower(p_name) AND a.status = 'active'
    LIMIT 1;
    IF v_type IS NOT NULL THEN RETURN v_type; END IF;
    SELECT s.payload->>'account_type' INTO v_type
    FROM finance.import_staging s
    WHERE s.batch_id = p_batch_id AND s.entity_type = 'account'
      AND lower(s.payload->>'name') = lower(p_name) AND s.status <> 'committed'
    LIMIT 1;
    RETURN v_type;
END;
$$;
