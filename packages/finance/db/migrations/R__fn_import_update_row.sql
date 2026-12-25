-- ============================================================
-- fn_import_update_row (Korrektur vor dem Gate — kein HITL: Staging ist keine Domaenen-Daten)
--   "Zeile 7: Saldo 5.230" -> Key-Merge in den Row-Payload + Revalidate des Batches.
--   Payload p: { batch_id, row_no, payload_merge (opt: Keys mergen; null-Wert = Key entfernen),
--                delete_row (opt true: Row entfernen), user_message (opt), chat_id (opt) }
--   Herkunft: mit user_message muss jeder geaenderte Wert der Feldliste in der Nachricht stehen, auch an Datei-Zeilen
--   (finance.fn_import_row_origin; opening_balance auch als Angebot an den Stapel der Zeile, eingeloest vor dem Write);
--   sonst die Ablehnung von dort, die Zeile bleibt unveraendert. Ohne user_message (tool_commit_import) ungeprueft.
--   Startstand einer Konto-Zeile: aendert die Korrektur opening_balance oder opening_balance_date, prueft die fn beide aus
--   der fertigen Zeile und schreibt Tag und Herkunft der Pruefung (opening_balance_origin) neu; ein neuer Betrag ohne Tag
--   loescht den alten Tag. opening_balance_origin in payload_merge entfaellt.
--   Depot-Position: steht der Gesamt-Einstand (cost_basis_total) an der Zeile, rechnet jede Korrektur den Stueckpreis daraus neu;
--   ein neuer price_per_share/average_purchase_price (null zaehlt nicht) loest ihn ab.
--   Rueckgabe: {ok:true, row_no, status, validation_error, valid, invalid} |
--              {ok:true, deleted_row, valid, invalid} bei delete_row |
--              {ok:false, reason} (Row fehlt, Row bereits committed, nichts zu tun, batch_id/row_no/
--              payload_merge formal ungueltig — Modell-Eingabe, ein Cast im DECLARE wuerde sonst RAISEn)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_update_row(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_batch   UUID;
    v_row_no  INT;
    v_row     finance.import_staging%ROWTYPE;
    v_payload JSONB;
    v_key     TEXT;
    v_summary JSONB;
    v_status  TEXT;
    v_err     TEXT;
    v_origin  JSONB;
    v_redeem  JSONB;
    v_pair    BOOLEAN;
    v_new     JSONB;     -- Depot-Position: genannte Werte der Korrektur (ohne null)
BEGIN
    IF COALESCE(p->>'batch_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', format('batch_id must be the UUID returned by tool_import_stage_rows, got %L', p->>'batch_id'));
    END IF;
    IF COALESCE(p->>'row_no', '') !~ '^\s*[0-9]{1,9}\s*$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', format('row_no must be a positive whole number, got %L', p->>'row_no'));
    END IF;
    v_batch  := (p->>'batch_id')::uuid;
    v_row_no := trim(p->>'row_no')::int;

    SELECT * INTO v_row FROM finance.import_staging
    WHERE batch_id = v_batch AND row_no = v_row_no
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false,
            'reason', format('row %s not found in this batch', v_row_no));
    END IF;
    IF v_row.status = 'committed' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'row is already committed');
    END IF;

    IF COALESCE((p->>'delete_row')::boolean, false) THEN
        DELETE FROM finance.import_staging WHERE id = v_row.id;
        v_summary := finance.fn_import_validate(v_batch);
        RETURN jsonb_build_object('ok', true, 'deleted_row', v_row_no,
            'valid', v_summary->'valid', 'invalid', v_summary->'invalid');
    END IF;

    IF jsonb_typeof(p->'payload_merge') IS DISTINCT FROM 'object' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'provide payload_merge (object) or delete_row=true');
    END IF;

    -- Merge; explizites null entfernt den Key ("Feld doch leer lassen"). opening_balance_origin setzt nur diese fn.
    v_payload := v_row.payload;
    v_pair := v_row.entity_type = 'account'
              AND (p->'payload_merge' ? 'opening_balance' OR p->'payload_merge' ? 'opening_balance_date');
    IF v_pair THEN
        -- neuer Betrag ohne Tag: ein alter Tag (etwa der eines Angebots) gilt nicht weiter; Herkunft neu aus der Pruefung
        v_payload := v_payload - 'opening_balance_origin'
                     - CASE WHEN p->'payload_merge' ? 'opening_balance_date' THEN '' ELSE 'opening_balance_date' END;
    END IF;
    FOR v_key IN SELECT k FROM jsonb_object_keys((p->'payload_merge') - 'opening_balance_origin') k LOOP
        IF jsonb_typeof(p->'payload_merge'->v_key) = 'null' THEN
            v_payload := v_payload - v_key;
        ELSE
            v_payload := jsonb_set(v_payload, ARRAY[v_key], p->'payload_merge'->v_key);
        END IF;
    END LOOP;

    IF v_row.entity_type = 'stock_buy' THEN
        -- genau eine Grundlage fuer den Stueckpreis: genannter Preis, genannter Durchschnitt oder Gesamt-Einstand (dann vor jedem
        -- Normalisieren ohne alten Preis, auch wenn nur die Kurs-Kennung dazukommt)
        v_new := jsonb_strip_nulls(p->'payload_merge');
        IF NULLIF(v_new->>'price_per_share', '') IS NOT NULL OR NULLIF(v_new->>'average_purchase_price', '') IS NOT NULL THEN
            IF NULLIF(v_new->>'price_per_share', '') IS NULL THEN v_payload := v_payload - 'price_per_share'; END IF;
            v_payload := v_payload - 'cost_basis_total';
        ELSIF v_row.payload ? 'cost_basis_total' OR NULLIF(v_new->>'cost_basis_total', '') IS NOT NULL THEN
            v_payload := v_payload - 'price_per_share';
        END IF;
    END IF;

    -- Zahl-Felder wieder kanonisieren (dieselbe Stelle wie beim Stage-Insert; eine Korrektur
    -- "Zeile 7: Saldo 5.230,50" wird genauso normalisiert wie der Erst-Import).
    v_payload := finance.fn_import_normalize_payload(v_row.entity_type, v_payload);

    IF p ? 'user_message' THEN
        -- Startstand: Betrag und Tag der fertigen Zeile zusammen (nicht nur die geaenderten Felder)
        v_origin := finance.fn_import_row_origin(p, v_row.entity_type,
            (SELECT COALESCE(jsonb_object_agg(k, v_payload->k), '{}'::jsonb) FROM jsonb_object_keys(p->'payload_merge') k
             WHERE v_payload ? k AND NOT (k = 'price_per_share' AND v_payload ? 'cost_basis_total')) || jsonb_build_object('currency', v_payload->'currency')
            -- der Durchschnitt steht nach dem Normalisieren als Stueckpreis in der Zeile
            || CASE WHEN NULLIF(v_new->>'average_purchase_price', '') IS NOT NULL
                    THEN jsonb_build_object('price_per_share', v_payload->'price_per_share') ELSE '{}'::jsonb END
            || CASE WHEN v_pair THEN jsonb_build_object('opening_balance', v_payload->'opening_balance',
                                                       'opening_balance_date', v_payload->'opening_balance_date') ELSE '{}'::jsonb END,
            v_batch, v_payload->>'name');
        IF NOT (v_origin->>'ok')::boolean THEN RETURN v_origin; END IF;
        IF v_origin ? 'balance' THEN
            v_payload := (v_payload - 'opening_balance_date') || jsonb_strip_nulls(v_origin->'balance');
        END IF;
        v_redeem := finance.fn_import_redeem_offers(v_origin->'offers');
        IF v_redeem IS NOT NULL THEN RETURN v_redeem; END IF;
    END IF;

    UPDATE finance.import_staging SET payload = v_payload WHERE id = v_row.id;

    v_summary := finance.fn_import_validate(v_batch);
    SELECT status, validation_error INTO v_status, v_err
    FROM finance.import_staging WHERE id = v_row.id;

    RETURN jsonb_build_object('ok', true, 'row_no', v_row_no,
        'status', v_status, 'validation_error', v_err,
        'valid', v_summary->'valid', 'invalid', v_summary->'invalid');
END;
$$;
