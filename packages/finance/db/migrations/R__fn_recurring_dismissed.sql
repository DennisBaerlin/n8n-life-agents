-- ============================================================
-- fn_recurring_dismissed (READ, STABLE) -- hat der Nutzer diesen Dauerauftrags-Vorschlag schon abgelehnt?
--   Treffer = ein Grabstein in finance.recurring_suggestion_dismissals mit gleichem Konto, gleicher Art und Richtung und
--   einem Merkmal wie im Stapel-Abgleich von fn_import_stage_recurring (Gegen-IBAN, Mandat aus Glaeubiger-ID und
--   Mandatsreferenz, Serie oder Name ohne Gross-/Kleinschreibung; zwei verschiedene IBANs nie), Betrag im Band
--   fn_amount_within_tolerance um den abgelehnten Betrag.
--   Eingabe: p_entity (recurring_payment|recurring_transfer), p (Stapel-Payload: account_id, direction, amount,
--   counterparty_iban, creditor_id, mandate_ref, series, name). Rueckgabe: boolean.
--   Gerufen von fn_import_stage_recurring (Kandidat nicht in den Stapel).
--   Tests: tests/db/finance/test_fn_recurring_dismissed.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_dismissed(p_entity text, p jsonb)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_iban TEXT := NULLIF(p->>'counterparty_iban', '');
BEGIN
    RETURN EXISTS (
        SELECT 1 FROM finance.recurring_suggestion_dismissals d
        WHERE d.account_id = NULLIF(p->>'account_id', '')::int
          AND d.entity_type = p_entity
          AND d.direction IS NOT DISTINCT FROM NULLIF(p->>'direction', '')
          AND NOT (v_iban IS NOT NULL AND d.counterparty_iban IS NOT NULL AND d.counterparty_iban <> v_iban)
          AND ( (v_iban IS NOT NULL AND d.counterparty_iban = v_iban)
             OR (NULLIF(p->>'mandate_ref', '') IS NOT NULL AND d.creditor_id = p->>'creditor_id' AND d.mandate_ref = p->>'mandate_ref')
             OR lower(d.series) = lower(p->>'series')
             OR lower(d.name) = lower(p->>'name'))
          AND finance.fn_amount_within_tolerance(NULLIF(p->>'amount', '')::numeric, d.amount));
END;
$$;

-- ============================================================
-- fn_recurring_dismiss (WRITE HELPER) -- Grabstein fuer ein Nein des Nutzers zu einem Dauerauftrags-Vorschlag
--   Schreibt die Merkmale der Stapelzeile und den abgelehnten Betrag (positiv) nach
--   finance.recurring_suggestion_dismissals; dieselbe Ablehnung noch einmal aendert nichts (ON CONFLICT DO NOTHING).
--   Eingabe: p_entity, p (Stapel-Payload wie fn_recurring_dismissed). Rueckgabe: void.
--   Gerufen nur von fn_handle_recurring_suggestion_cb (Verb no), nie fuer Ablehnungen des Systems.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_dismiss(p_entity text, p jsonb)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO finance.recurring_suggestion_dismissals
        (account_id, entity_type, direction, counterparty_iban, creditor_id, mandate_ref, series, name, amount)
    VALUES (NULLIF(p->>'account_id', '')::int, p_entity, NULLIF(p->>'direction', ''), NULLIF(p->>'counterparty_iban', ''),
            NULLIF(p->>'creditor_id', ''), NULLIF(p->>'mandate_ref', ''), NULLIF(p->>'series', ''), NULLIF(p->>'name', ''),
            abs(round((p->>'amount')::numeric, 2)))
    ON CONFLICT ON CONSTRAINT recurring_suggestion_dismissals_key DO NOTHING;
END;
$$;
