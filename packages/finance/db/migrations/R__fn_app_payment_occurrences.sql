-- ============================================================
-- fn_app_payment_occurrences (READ, STABLE) -- die Dauerauftrags-Vorkommen EINES Kontos in [p_from, p_until] als
--   Eingabe-Zeilen fuer finance.fn_app_payment_rows (Mini-App-Tab „Konten“). Betraege allein aus
--   finance.fn_account_planned_flows (dieselbe Quelle wie die Tagesreihe: Quell-Seite signiert, Ziel-Seite eines
--   Uebertrags in ZIELwaehrung) -> ein eigener Uebertrag erscheint bei der Quelle als Abgang UND beim Ziel als Eingang.
--   Label: bei einem Sparplan der Plan-Name ueber den Lineage-Kopf (sonst stuende „Sparplan <Plan>" doppelt), sonst der
--   Name der Zahlung aus finance.fn_recurring_label_value (Kette ohne gespeicherten Namen: Art + Bezugsname als Vorlage, die
--   App rendert sie in der Sprache des Lesers); nur bei sichtbarer Quelle (das eigene Konto ist immer sichtbar), sonst
--   neutral „vom Haushalt" (Zero-Trust wie fn_app_screen_accounts: p_hh = Haushalts-Sicht, sonst sichtbar =
--   owner_person_id IS NOT DISTINCT FROM p_person).
--   key = Lineage-Kopf + Seite (Gruppierung wiederholter Vorkommen).
--   RUECKGABE: {rows: [{key, date, amount, cur, label}], fx_gap, currencies (Waehrungen der Quell-Konten: weicht eine von cur
--   ab, ist der Betrag umgerechnet -> Quellen-Hinweis, finance.fn_app_fx_footer)} (Reihenfolge Datum, Name bzw. Bezugsname)
--   Tests: tests/db/finance/test_fn_app_payment_occurrences.sql
-- ============================================================
-- plpgsql: ruft finance.fn_recurring_label_value (R__ alphabetisch spaeter; LANGUAGE sql pruefte den Body beim CREATE)
CREATE OR REPLACE FUNCTION finance.fn_app_payment_occurrences(p_account_id int, p_from date, p_until date,
                                                              p_hh boolean, p_person text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT jsonb_build_object(
        'rows', COALESCE(jsonb_agg(jsonb_build_object(
                    'key', lh.head::text || CASE WHEN pf.amount < 0 THEN ':out' ELSE ':in' END,
                    'date', pf.due_date,
                    'amount', pf.amount,
                    'cur', acc.currency,
                    'label', CASE WHEN r.account_id = p_account_id OR p_hh OR sa.owner_person_id IS NOT DISTINCT FROM p_person
                                  THEN COALESCE(to_jsonb(sp.name), finance.fn_recurring_label_value(r.id))
                                  ELSE core.fn_ui_tpl('finance.app.accounts.from_household') END)
                    ORDER BY pf.due_date, COALESCE(sp.name, r.name, finance.fn_recurring_label_source(r.id)->>'name')), '[]'::jsonb),
        'fx_gap', COALESCE(bool_or(pf.fx_gap), false),
        'currencies', COALESCE(jsonb_agg(DISTINCT sa.currency), '[]'::jsonb))
      FROM finance.fn_account_planned_flows(p_account_id, p_from, p_until) pf
      JOIN finance.accounts acc ON acc.id = p_account_id
      JOIN finance.recurring_payments r ON r.id = pf.recurring_payment_id
      JOIN finance.accounts sa ON sa.id = r.account_id
      -- Kettenkopf einmal je Vorkommen (nicht je Sparplan-Paar im Join)
      CROSS JOIN LATERAL (SELECT finance.fn_recurring_lineage_head(r.id) AS head) lh
      LEFT JOIN finance.savings_plans sp ON sp.recurring_payment_id = lh.head);
END $$;
