-- ============================================================
-- fn_import_normalize_payload (rein, IMMUTABLE — Zahl-Felder einer Staging-Row kanonisieren)
--   Wendet fn_parse_de_numeric auf die bekannten Zahl-Felder je entity_type an und schreibt
--   den Wert als JSON-Zahl zurueck in den Payload. Einmal beim Staging-Write angewandt (fn_import_stage
--   + fn_import_update_row) -> der gespeicherte Payload ist immer kanonisch, validate_row und
--   fn_import_bundle (bzw. die inneren fn_create_*) sehen saubere Werte. Die eine Stelle der
--   Normalisierung (keine Drift zwischen Validate- und Commit-Schicht).
--   Eingabe: p_type (entity_type), p (Payload). Rueckgabe: normalisierter Payload (jsonb).
--   * Nur String-Werte werden geparst; eine JSON-Zahl (LLM liefert 0.125) ist schon kanonisch und bleibt
--     unberuehrt -> idempotent (update_row normalisiert das ganze Payload erneut).
--   * Tausenderpunkt-Heuristik nur fuer Geld-Felder; Stueckzahl/Kurs/Zinssatz parsen rein dezimal.
--   * Ein nicht lesbarer String bleibt String (validate_row lehnt jeden Text in einem Zahl-Feld ab), ebenso Kurs und Stueckzahl mit Punkt vor genau
--     drei Ziffern (fn_price_text_ambiguous): nachfragen. Der Datei-Leser liefert echte Zahlen, die bleiben unberuehrt.
--   Nicht-Zahl-Felder (Namen, Datum, Enums) bleiben unberuehrt.
--   Depot-Position (Broker-Auszug ohne Stueckpreis):
--   * average_purchase_price = gedruckter Durchschnitts-Einstandskurs -> Alias fuer price_per_share (Rohwert, nicht
--     abgeleitet; nur bei stock_buy umbenannt, sonst greift die Derived-Denylist in fn_import_validate_row).
--   * cost_basis_total = gedruckter Gesamt-Einstand -> die DB leitet price_per_share = Einstand / Stueck ab (8 NK = Spaltenpraezision;
--     das LLM rechnet nie), wenn kein Stueckpreis gedruckt ist. Nur dann bleibt er an der Zeile stehen (fn_import_row_origin
--     prueft ihn); neben einem genannten Preis entfaellt er. Vor dem erneuten Normalisieren einer Zeile mit cost_basis_total
--     nimmt fn_import_update_row den gerechneten Preis heraus. average_purchase_price entfaellt immer.
--   * provider_symbol (Kurs-Feed-Symbol) und provider_currency in Grossbuchstaben (VWCE.DE).
--   * shares (stock_buy) wird auf 8 Nachkommastellen gerundet (Spaltenpraezision numeric(18,8); die Karte zeigt den
--     gerundeten Wert).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_normalize_payload(p_type text, p jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_money TEXT[];
    v_plain TEXT[];
    v_k     TEXT;
    v_num   NUMERIC;
    v_unit  NUMERIC;   -- Stueckpreis aus dem Gesamt-Einstand
BEGIN
    v_money := CASE p_type
        WHEN 'account'           THEN ARRAY['opening_balance']
        WHEN 'stock_buy'         THEN ARRAY['order_fee','cost_basis_total']
        WHEN 'insurance'         THEN ARRAY['premium_amount','annual_premium','coverage_amount']
        WHEN 'pension'           THEN ARRAY['current_value','contribution_amount','guaranteed_monthly_pension']
        WHEN 'recurring_payment' THEN ARRAY['amount']
        WHEN 'real_estate'       THEN ARRAY['current_value']
        WHEN 'savings_goal'      THEN ARRAY['target_amount','monthly_savings_rate','already_saved']
        WHEN 'loan'              THEN ARRAY['original_amount','current_balance','monthly_annuity']
        WHEN 'pension_statement' THEN ARRAY['reached_claim','projection','scenario_1pct','scenario_2pct','em_monthly']
        ELSE ARRAY[]::TEXT[]
    END;
    v_plain := CASE p_type
        WHEN 'account'           THEN ARRAY['interest_rate']
        WHEN 'stock_buy'         THEN ARRAY['shares','price_per_share','average_purchase_price']
        WHEN 'reward'            THEN ARRAY['shares']
        WHEN 'loan'              THEN ARRAY['interest_rate']
        WHEN 'pension_statement' THEN ARRAY['earning_points']   -- Entgeltpunkte "9,1234": rein dezimal, kein Tausenderpunkt
        ELSE ARRAY[]::TEXT[]
    END;

    FOREACH v_k IN ARRAY v_money || v_plain LOOP
        CONTINUE WHEN jsonb_typeof(p->v_k) IS DISTINCT FROM 'string' OR NULLIF(p->>v_k, '') IS NULL;
        -- unlesbar oder Kurs/Stueckzahl, die zweierlei heissen koennen -> der Rohtext bleibt stehen, validate_row lehnt jeden Text ab
        CONTINUE WHEN v_k IN ('shares', 'price_per_share', 'average_purchase_price') AND finance.fn_price_text_ambiguous(p, v_k);
        v_num := finance.fn_parse_numeric_or_null(p, v_k, v_k = ANY(v_money));
        IF v_num IS NOT NULL THEN p := jsonb_set(p, ARRAY[v_k], to_jsonb(v_num)); END IF;
    END LOOP;

    IF p_type = 'stock_buy' THEN
        -- Stueckzahl auf die Spaltenpraezision (numeric(18,8)), vor dem Stueckpreis -- sichtbar: die Karte zeigt den gerundeten Wert vor
        -- dem Bestaetigen (Boersen liefern bis 18 Stellen; das Einzel-Tool lehnt > 8 Stellen dagegen ab, fn_trade_amount_reason).
        IF jsonb_typeof(p->'shares') = 'number' THEN
            p := jsonb_set(p, '{shares}', to_jsonb(round((p->>'shares')::numeric, 8)));
        END IF;
        v_unit := CASE WHEN jsonb_typeof(p->'cost_basis_total') = 'number' AND jsonb_typeof(p->'shares') = 'number'
                       THEN finance.fn_unit_price_from_total((p->>'cost_basis_total')::numeric, (p->>'shares')::numeric) END;
        -- ein mehrdeutiger/unlesbarer Durchschnitt ("50.000") bleibt als Preis-Rohwert stehen, wenn nichts anderes den Preis traegt
        IF NULLIF(p->>'price_per_share', '') IS NULL AND NULLIF(p->>'average_purchase_price', '') IS NOT NULL
           AND (jsonb_typeof(p->'average_purchase_price') = 'number' OR v_unit IS NULL) THEN
            p := jsonb_set(p, '{price_per_share}', p->'average_purchase_price');
        END IF;
        IF NULLIF(p->>'price_per_share', '') IS NOT NULL THEN
            p := p - 'cost_basis_total';   -- genannter Preis geht vor
        ELSIF v_unit IS NOT NULL THEN
            p := jsonb_set(p, '{price_per_share}', to_jsonb(v_unit));
        ELSIF NULLIF(p->>'price_per_share', '') IS NULL AND jsonb_typeof(p->'cost_basis_total') = 'string' THEN
            -- nicht lesbarer/mehrdeutiger Gesamt-Einstand ("643,220") -> als Preis-Rohwert stehen lassen: validate_row meldet
            -- den Wert als "keine Zahl" (Rueckfrage) statt still "Preis fehlt"
            p := jsonb_set(p, '{price_per_share}', p->'cost_basis_total') - 'cost_basis_total';
        END IF;
        -- noch ohne Stueckzahl (kein Preis) bleibt ein lesbarer Gesamt-Einstand ebenfalls stehen
        p := p - 'average_purchase_price';
        IF jsonb_typeof(p->'cost_basis_total') IS DISTINCT FROM 'number' THEN p := p - 'cost_basis_total'; END IF;
        IF NULLIF(p->>'provider_symbol', '') IS NOT NULL THEN
            p := jsonb_set(p, '{provider_symbol}', to_jsonb(upper(trim(p->>'provider_symbol'))));
        END IF;
        IF NULLIF(p->>'provider_currency', '') IS NOT NULL THEN   -- Kurs-Waehrung einer Fremd-Notierung (USD)
            p := jsonb_set(p, '{provider_currency}', to_jsonb(upper(trim(p->>'provider_currency'))));
        END IF;
    END IF;
    RETURN p;
END;
$$;
