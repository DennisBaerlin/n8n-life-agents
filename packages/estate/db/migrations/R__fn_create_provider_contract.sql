-- ============================================================
-- estate.fn_create_provider_contract (ATOMIC WRITE)
--   Legt einen neuen Nicht-finance-Vertrag im Register an (Energie/Telekom/Abo/Verein/Wohnen;
--   Versicherungs-/Konto-Stammdaten leben bei finance — Grenzregel). Den deterministischen
--   Dubletten-Backstop (gleicher Anbieter + Kategorie + Person, leer = Haushalt; fn_resolve_provider_contract) in der fn ({ok:false,
--   code:'duplicate', candidates}) und als create_*-Pflicht-Node im Tool vor dem Gate; Aenderungen -> set_provider_contract.
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) — Kind -> {ok:false}.
--   death_action NULL = bewusst offener Gap (die Gap-Analyse nudgt darauf).
--   finance_recurring_payment_id: lose Referenz ohne FK (stale = Gap-Anzeige, nie Crash);
--   das Tool sendet sie nicht (der estate-Agent liest finance nicht) — der Key bleibt
--   fuer privilegierte Aufrufer lesbar.
--   Eingabe jsonb: chat_id, owner_person_id (Slug, ''=Haushalt), category (Pflicht), provider (Pflicht),
--     customer_no, contract_no, contact_info, death_action (cancel|transfer|keep),
--     finance_recurring_payment_id, notes.
--   Rueckgabe: {ok:true, provider_contract_id} | {ok:false, reason} (korrigierbar, kein RAISE); reasons: 'Write rejected
--   (<perm>): …', 'provider is required (non-empty).', 'invalid category "<c>" — valid: …', 'invalid death_action …'.
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_create_provider_contract(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_dup_hits INT;
    v_dup_cand JSONB;
    v_perm     TEXT;
    v_provider TEXT := NULLIF(trim(COALESCE(p->>'provider', '')), '');
    v_category TEXT := lower(NULLIF(trim(COALESCE(p->>'category', '')), ''));
    v_action   TEXT := lower(NULLIF(trim(COALESCE(p->>'death_action', '')), ''));
    v_rp_id    BIGINT;
    v_id       BIGINT;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    IF v_provider IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'provider is required (non-empty).');
    END IF;
    IF v_category IS NULL OR v_category NOT IN
        ('utilities', 'telecom', 'media', 'subscription', 'membership', 'housing', 'mobility', 'other') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid category "' || COALESCE(v_category, '') || '" — valid: utilities | telecom | media | subscription | membership | housing | mobility | other.');
    END IF;
    IF v_action IS NOT NULL AND v_action NOT IN ('cancel', 'transfer', 'keep') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid death_action "' || v_action || '" — valid: cancel | transfer | keep (or omit = open gap).');
    END IF;
    -- Lose finance-Referenz: nur eine echte Zahl uebernehmen (kein Cast-RAISE auf Muell).
    IF COALESCE(p->>'finance_recurring_payment_id', '') ~ '^[0-9]{1,18}$' THEN
        v_rp_id := (p->>'finance_recurring_payment_id')::bigint;
    END IF;

    -- Dubletten-Backstop in der fn (dieselbe Regel wie der Resolver des Werkzeugs; der Probelauf meldet ihn vor der Karte)
    -- clone-lint: ok je Register-Tabelle eigene Texte, die Regel selbst liegt im Resolver
    SELECT r.hit_count, r.candidates INTO v_dup_hits, v_dup_cand
      FROM estate.fn_resolve_provider_contract(v_provider, v_category, COALESCE(NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), 'household')) r;
    IF v_dup_hits > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'duplicate', 'candidates', v_dup_cand,
            'reason', 'A provider contract with "' || v_provider || '" in this category already exists for the same person (or the household) - change it with the update tool, name the other household member it belongs to, or use a different category.');
    END IF;

    INSERT INTO estate.provider_contracts (owner_person_id, category, provider, customer_no,
                                           contract_no, contact_info, death_action,
                                           finance_recurring_payment_id, notes)
    VALUES (NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), v_category, v_provider,
            NULLIF(trim(COALESCE(p->>'customer_no', '')), ''),
            NULLIF(trim(COALESCE(p->>'contract_no', '')), ''),
            NULLIF(trim(COALESCE(p->>'contact_info', '')), ''),
            v_action, v_rp_id,
            NULLIF(trim(COALESCE(p->>'notes', '')), ''))
    RETURNING id INTO v_id;

    RETURN jsonb_build_object('ok', true, 'provider_contract_id', v_id);
END;
$$;
