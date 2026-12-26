-- ============================================================
-- fn_statement_exception_notes (READ, STABLE, RAISE-frei) -- Karten-Hinweise des Monats-Checks zu Zeilen, die er bewusst nicht bucht
--   Eingabe p: {blocked (aus fn_statement_prepare), returned, earlier, unclear (aus fn_statement_returned),
--   share_changes (aus fn_statement_replace_shares)}, p_currency.
--   blocked: Uebertraege, die schon erfasst sein koennen (hand_booked, pending_pair) oder drueben in einem bestaetigten Zeitraum laegen
--   (partner_reconciled). Die uebrigen Gruende nennt fn_statement_prepare selbst.
--   returned: die Zahlung kam zurueck; offen (statement_returned_open, ohne Abbuchung auf diesem Auszug statement_returned_reopened) oder
--   von einer anderen Zeile getragen (statement_returned_paid). unclear: mehrere Zahlungen kommen gleich gut infrage; stornierte sind nicht gebucht
--   und heissen darum nicht bezahlt (statement_returned_unclear_voided). Der Rat zum Storno (statement_returned_unclear_booked) nennt nur
--   Zahlungen, bei denen er hilft: Was erst dieser Auszug abbucht, laesst sich nicht vorher stornieren.
--   earlier: sie ist schon gebucht. Nach dem Ja waere der Stand falsch, denn ein spaeteres Storno aendert den bestaetigten Saldo ohne
--   Rueckfrage (fn_void_transaction) -> der Text nennt die Reihenfolge: erst stornieren, dann den Auszug neu einlesen.
--   share_changes: die Bank nennt eine genauere Stueckzahl; uebernommen (statement_shares_replaced) oder nicht (statement_shares_kept, statement_shares_kept_split).
--   Rueckgabe: Kartenzeilen als Array, [] ohne Anlass.
--   Tests: tests/db/finance/test_bank_statement_transfer_orders.sql, test_fn_statement_returned.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_exception_notes(p jsonb, p_currency text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', CASE b->>'reason'
                   WHEN 'hand_booked' THEN 'finance.note.statement_hand_booked'
                   WHEN 'pending_pair' THEN 'finance.note.statement_pending_pair'
                   ELSE 'finance.note.statement_partner_reconciled' END,
               'params', jsonb_build_object('name', COALESCE(b->>'other_account_label', b->>'label', b->>'name'),
                                            'amount', core.fn_ui_money(abs((b->>'amount')::numeric), p_currency),
                                            'date', core.fn_ui_date((b->>'line_date')::date))) ORDER BY (b->>'line_idx')::int)
           FROM jsonb_array_elements(p->'blocked') b WHERE b->>'reason' IN ('hand_booked', 'pending_pair', 'partner_reconciled')), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', x.art,
               'params', jsonb_build_object('name', x.e->>'name', 'amount', core.fn_ui_money(abs((x.e->>'amount')::numeric), p_currency),
                                            'paid', core.fn_ui_date((x.e->>'paid_on')::date), 'back', core.fn_ui_date((x.e->>'returned_on')::date)))
                               ORDER BY x.e->>'returned_on', x.e->>'name')
           FROM (SELECT e, CASE WHEN NOT (e->>'open')::boolean THEN 'finance.note.statement_returned_paid'
                                WHEN e->>'paid_on' IS NULL THEN 'finance.note.statement_returned_reopened'
                                ELSE 'finance.note.statement_returned_open' END AS art FROM jsonb_array_elements(p->'returned') e
                 UNION ALL SELECT e, 'finance.note.statement_returned_earlier' FROM jsonb_array_elements(p->'earlier') e) x), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', CASE WHEN (e->>'voided')::boolean THEN 'finance.note.statement_returned_unclear_voided'
                                                                                WHEN e->>'booked' IS NOT NULL THEN 'finance.note.statement_returned_unclear_booked'
                                                                                ELSE 'finance.note.statement_returned_unclear' END,
               'params', jsonb_build_object('names', e->>'names', 'booked', e->>'booked', 'amount', core.fn_ui_money((e->>'amount')::numeric, p_currency),
                                            'back', core.fn_ui_date((e->>'returned_on')::date))) ORDER BY e->>'returned_on', e->>'names')
           FROM jsonb_array_elements(p->'unclear') e), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note',
               'value', CASE WHEN (c->>'ok')::boolean THEN 'finance.note.statement_shares_replaced' WHEN (c->>'split')::boolean THEN 'finance.note.statement_shares_kept_split'
                             ELSE 'finance.note.statement_shares_kept' END,
               'params', jsonb_build_object('name', c->>'name', 'date', core.fn_ui_date((c->>'date')::date),
                                            'old', core.fn_ui_num((c->>'old')::numeric, scale(trim_scale((c->>'old')::numeric))),
                                            'new', core.fn_ui_num((c->>'new')::numeric, scale(trim_scale((c->>'new')::numeric)))))
                               ORDER BY c->>'date', c->>'name', (c->>'transaction_id')::int)
           FROM jsonb_array_elements(p->'share_changes') c), '[]'::jsonb);
$$;
