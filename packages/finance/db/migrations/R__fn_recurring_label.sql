-- ============================================================
-- fn_recurring_label / fn_recurring_label_text (READ HELPER, STABLE -- Anzeige-Name einer Zahlungs-Zeile)
--   Die eine Adresse fuer den Namen, den Nutzer und Modell fuer eine recurring_payments-Zeile sehen. Gespeicherter Name
--   (freistehende Zahlung, Gebuehren-Kette mit Nutzer-Name, geerbter Altname) -> woertlich; name NULL -> Katalog-Text
--   finance.recurring_name.<art> mit dem aktuellen Bezugsnamen, ein Konto mit Zeichen (finance.fn_recurring_label_source,
--   Init). Jeder Key steht als volles Literal hier, damit locale_lint de/en/ko je Art prueft.
--   fn_recurring_label(p_rp_id): {kind:'text', value} | {kind:'tpl', value:<key>, params:{name}} (core.fn_ui_tpl) |
--     NULL (unbekannte id). Fuer Karten, Bild-Listen und Mini-App, die je Empfaenger rendern.
--   fn_recurring_label_value(p_rp_id): derselbe Name als Platzhalter-Wert: gespeicherter Name als jsonb-Text, sonst die tpl
--     | NULL. Fuer Text-Parameter und Bild-Daten, die core.fn_ui_text, core.fn_ui_render_values oder uiRender.fill
--     aufloesen (diese kennen kind 'text' nicht).
--   fn_recurring_label_text(p_rp_id, p_lang): derselbe Name fertig in p_lang (core.fn_ui_text) | NULL. Fuer Stellen,
--     die schon in der Sprache des Lesers arbeiten (Sortierung). Liest den Textkatalog: nur unter dem Owner oder in einer
--     SECURITY-DEFINER-fn (enge Paket-Rollen sehen core.ui_texts nicht; Crons laden Texte ueber core.fn_ui_texts_for).
--   Tests: tests/db/finance/test_fn_recurring_label.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_label(p_rp_id int)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN r.name IS NOT NULL THEN jsonb_build_object('kind', 'text', 'value', r.name)
        ELSE (SELECT core.fn_ui_tpl(CASE s->>'art'
                                        WHEN 'loan'         THEN 'finance.recurring_name.loan'
                                        WHEN 'insurance'    THEN 'finance.recurring_name.insurance'
                                        WHEN 'pension'      THEN 'finance.recurring_name.pension'
                                        WHEN 'savings_goal' THEN 'finance.recurring_name.savings_goal'
                                        WHEN 'savings_plan' THEN 'finance.recurring_name.savings_plan'
                                        WHEN 'account_fee'  THEN 'finance.recurring_name.account_fee'
                                        WHEN 'depot_fee'    THEN 'finance.recurring_name.depot_fee' END,
                                    jsonb_build_object('name', COALESCE(s->>'label', s->>'name')))   -- Konto nur mit Zeichen
                FROM finance.fn_recurring_label_source(r.id) s
               WHERE s IS NOT NULL) END
      FROM finance.recurring_payments r
     WHERE r.id = p_rp_id;
$$;

CREATE OR REPLACE FUNCTION finance.fn_recurring_label_value(p_rp_id int)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN l->>'kind' = 'text' THEN l->'value' ELSE l END FROM finance.fn_recurring_label(p_rp_id) l;
$$;

CREATE OR REPLACE FUNCTION finance.fn_recurring_label_text(p_rp_id int, p_lang text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE l->>'kind' WHEN 'tpl' THEN core.fn_ui_text(l->>'value', p_lang, l->'params') ELSE l->>'value' END
      FROM finance.fn_recurring_label(p_rp_id) l;
$$;
