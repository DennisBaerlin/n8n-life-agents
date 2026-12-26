-- ============================================================
-- fn_statement_exception_notes (READ, STABLE, RAISE-frei) -- Karten-Hinweise des Monats-Checks zu Zeilen, die er bewusst nicht bucht
--   Eingabe p: {blocked (aus fn_statement_prepare), returned, earlier (aus fn_statement_returned),
--   share_changes (aus fn_statement_replace_shares)}, p_currency.
--   hand_booked: der Uebertrag steht schon als einfache Buchung da; ein zweiter Eintrag waere doppelt.
--   returned: die Zahlung kam zurueck; offen (statement_returned_open) oder von einer anderen Zeile getragen (statement_returned_paid).
--   earlier: sie ist schon gebucht. Nach dem Ja waere der Stand falsch, denn ein spaeteres Storno aendert den bestaetigten Saldo ohne
--   Rueckfrage (fn_void_transaction) -> der Text nennt die Reihenfolge: erst stornieren, dann den Auszug neu einlesen.
--   share_changes: die Bank nennt eine genauere Stueckzahl; uebernommen (statement_shares_replaced) oder nicht (statement_shares_kept, statement_shares_kept_split).
--   Rueckgabe: Kartenzeilen als Array, [] ohne Anlass.
--   Tests: tests/db/finance/test_bank_statement_transfer_orders.sql, test_fn_statement_returned.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_exception_notes(p jsonb, p_currency text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_hand_booked',
               'params', jsonb_build_object('name', COALESCE(b->>'other_account_label', b->>'label', b->>'name'),
                                            'amount', core.fn_ui_money(abs((b->>'amount')::numeric), p_currency),
                                            'date', core.fn_ui_date((b->>'line_date')::date))) ORDER BY (b->>'line_idx')::int)
           FROM jsonb_array_elements(p->'blocked') b WHERE b->>'reason' = 'hand_booked'), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', x.note,
               'params', jsonb_build_object('name', x.e->>'name', 'amount', core.fn_ui_money(abs((x.e->>'amount')::numeric), p_currency),
                                            'paid', core.fn_ui_date((x.e->>'paid_on')::date), 'back', core.fn_ui_date((x.e->>'returned_on')::date)))
                               ORDER BY x.e->>'returned_on', x.e->>'name')
           FROM (SELECT e, CASE WHEN (e->>'open')::boolean THEN 'finance.note.statement_returned_open' ELSE 'finance.note.statement_returned_paid' END AS note FROM jsonb_array_elements(p->'returned') e
                 UNION ALL SELECT e, 'finance.note.statement_returned_earlier' FROM jsonb_array_elements(p->'earlier') e) x), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note',
               'value', CASE WHEN (c->>'ok')::boolean THEN 'finance.note.statement_shares_replaced' WHEN (c->>'split')::boolean THEN 'finance.note.statement_shares_kept_split'
                             ELSE 'finance.note.statement_shares_kept' END,
               'params', jsonb_build_object('name', c->>'name', 'date', core.fn_ui_date((c->>'date')::date),
                                            'old', core.fn_ui_num((c->>'old')::numeric, scale(trim_scale((c->>'old')::numeric))),
                                            'new', core.fn_ui_num((c->>'new')::numeric, scale(trim_scale((c->>'new')::numeric)))))
                               ORDER BY c->>'date', c->>'name', (c->>'transaction_id')::int)
           FROM jsonb_array_elements(p->'share_changes') c), '[]'::jsonb);
$$;
