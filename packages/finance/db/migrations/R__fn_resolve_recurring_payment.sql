-- ============================================================
-- fn_resolve_recurring_payment (READ, STABLE)
--   Loest den Namen einer wiederkehrenden Zahlung in ID auf (Vorbild fn_resolve_account).
--   Verglichen wird (fn_name_matches, erst exakt, dann ohne Gross-/Kleinschreibung) mit dem gespeicherten Namen und, bei
--   einer Kette ohne gespeicherten Namen (Kredit, Versicherung ...), mit ihrem Anzeige-Namen finance.recurring_name.<art>
--   in jeder Katalog-Sprache sowie mit dem nackten Bezugsnamen. So findet "Kreditrate Haus" wie "Loan instalment Haus"
--   genau die Kreditrate, "Haus" bei Kredit und Versicherung gleichen Namens beide (Rueckfrage, Kandidaten mit kind).
--   Texte nur ueber das Paket-Fenster core.fn_ui_texts_for (all_langs; enge Rollen lesen core.ui_texts nicht).
--   p_active_only: default TRUE -> nur status='active' (die aktuell laufende Zeile, die man aendert).
--   p_chat_id: Absender (optional): Sprache des Kandidaten-Namens, sonst Owner-Sprache.
--   Abgeloeste Glieder einer Vorgaenger-Kette (Zeile mit Nachfolger) sind keine Kandidaten:
--   nach einem Split traegt die alte Zeile denselben Namen; geaendert wird immer der Kopf.
--   Rueckgabe: TABLE(id, hit_count, candidates [{id, name, kind (Art oder NULL bei gespeichertem Namen), amount,
--   account_id, status, valid_from, last_valid_day}]); id nur bei genau einem Treffer.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_resolve_recurring_payment(text, boolean);
CREATE OR REPLACE FUNCTION finance.fn_resolve_recurring_payment(
    p_name        text,
    p_active_only boolean DEFAULT TRUE,
    p_chat_id     text    DEFAULT NULL
) RETURNS TABLE (
    id          int,
    hit_count   int,
    candidates  jsonb
) LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_keys       text[] := ARRAY['finance.recurring_name.loan', 'finance.recurring_name.insurance',
                                 'finance.recurring_name.pension', 'finance.recurring_name.savings_goal',
                                 'finance.recurring_name.savings_plan', 'finance.recurring_name.account_fee',
                                 'finance.recurring_name.depot_fee'];
    v_texts      jsonb;
    v_t_sender   jsonb;
    v_candidates JSONB;
    v_count      INT;
    v_id         INT;
    v_exact      BOOLEAN;
BEGIN
    v_texts := core.fn_ui_texts_for(jsonb_build_object('chat_id', p_chat_id, 'keys', to_jsonb(v_keys), 'all_langs', true));
    v_t_sender := v_texts->'t';
    FOREACH v_exact IN ARRAY ARRAY[TRUE, FALSE] LOOP
    SELECT
        jsonb_agg(jsonb_build_object(
            'id',         rp.id,
            'name',       COALESCE(rp.name, replace(v_t_sender->>('finance.recurring_name.' || (src->>'art')), '{name}', COALESCE(src->>'label', src->>'name'))),   -- Anzeige: Konto mit Zeichen
            'kind',       src->>'art',
            'amount',     rp.amount,
            'account_id', rp.account_id,
            'status',     rp.status,
            'valid_from', rp.valid_from,
            'last_valid_day', finance.fn_recurring_last_valid_day(rp.id)   -- inklusives Ende der Kette, wie in den Views
        ) ORDER BY rp.id),
        COUNT(*),
        MIN(rp.id)
    INTO v_candidates, v_count, v_id
    FROM finance.recurring_payments rp
    LEFT JOIN LATERAL finance.fn_recurring_label_source(rp.id) src ON rp.name IS NULL
    WHERE (finance.fn_name_matches(rp.name, p_name, v_exact)
           OR (rp.name IS NULL AND src IS NOT NULL AND (
                  finance.fn_name_matches(src->>'name', p_name, v_exact)
               OR EXISTS (SELECT 1 FROM jsonb_each(v_texts->'by_lang') bl
                           WHERE finance.fn_name_matches(replace(bl.value->>('finance.recurring_name.' || (src->>'art')), '{name}', src->>'name'),
                                                         p_name, v_exact)))))
      AND (p_active_only = FALSE OR rp.status = 'active')
      AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = rp.id);
    EXIT WHEN v_count > 0;
    END LOOP;

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
