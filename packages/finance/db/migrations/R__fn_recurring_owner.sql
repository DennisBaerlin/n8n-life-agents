-- ============================================================
-- fn_recurring_owner (READ, STABLE — wem gehoert eine Dauerzahlung?)
--   Die eine Abfrage, ob eine recurring_payments-Zeile einer Entitaet gehoert: 'insurance' | 'loan' | 'pension' |
--   'savings_goal' | 'savings_plan' | NULL (freistehend). Konsumenten: fn_delete_recurring_payment (Entitaets-Zahlung
--   nur ueber das Tool der Entitaet aenderbar), fn_set_recurring_payment (dito) + fn_recurring_name_check (Namenssperre nur
--   fuer freistehende). Besitzer zeigen auf den Kopf der Vorgaenger-Kette -> jedes Glied wird ueber den Kopf erkannt
--   (sonst galt ein noch laufendes Vorgaenger-Glied einer Kredit-/Versicherungs-Kette als freistehend).
--   Eingabe: p_rp_id. Rueckgabe: text.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_owner(p_rp_id int)
RETURNS text
LANGUAGE plpgsql STABLE
SET plan_cache_mode = force_generic_plan
AS $$
DECLARE
    v_head int := finance.fn_recurring_lineage_head(p_rp_id);
BEGIN
    RETURN CASE
        WHEN EXISTS (SELECT 1 FROM finance.insurances    WHERE recurring_payment_id = v_head) THEN 'insurance'
        WHEN EXISTS (SELECT 1 FROM finance.loans         WHERE recurring_payment_id = v_head) THEN 'loan'
        WHEN EXISTS (SELECT 1 FROM finance.pension       WHERE recurring_payment_id = v_head) THEN 'pension'
        WHEN EXISTS (SELECT 1 FROM finance.savings_goals WHERE recurring_payment_id = v_head) THEN 'savings_goal'
        WHEN EXISTS (SELECT 1 FROM finance.savings_plans WHERE recurring_payment_id = v_head) THEN 'savings_plan'
        ELSE NULL END;
END;
$$;
