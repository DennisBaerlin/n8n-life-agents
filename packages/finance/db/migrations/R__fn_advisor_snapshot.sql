-- ============================================================
-- fn_advisor_snapshot (READ, STABLE) -- das Gesamtbild des Finanzberaters in einer Abfrage
--   Der Gateway schaltet parallele Tool-Aufrufe ab, jede Lese-Abfrage kostet damit eine Iteration (maxIterations).
--   Der Berater liest das Bild beim ersten Pre-Fill eines Gespraechs, beim Plan-Knopf und beim Plan-Review einmal
--   hier (postgres_select, finance_ro); enge Fragen bleiben bei den Einzel-Views. Keine Eingabe.
--   Die fn rechnet nichts: sie fasst nur zusammen, was die Views und Funktionen schon liefern.
--   Zeilen = to_jsonb(view) minus feste Entfernliste: Vertrags-/Kontonummern und notes (Freitext ohne Laengengrenze; wer
--   sie braucht, liest die Einzel-View) plus rein technische Spalten. Neue fachliche View-Spalten kommen so automatisch
--   mit; eine neue Nummern-Spalte oder eine neue finance-View faellt im Test auf (Drift-Waechter, Ausschlussliste dort).
--   valid_to entfaellt ebenfalls: es ist der erste nicht mehr gueltige Tag und wurde als letzter Termin gelesen; das Ende
--   traegt last_valid_day, bei Dauerauftraegen zusaetzlich last_execution.
--   Beendetes fehlt, Pausiertes bleibt: nur aktive Konten, Immobilien und Ziele (ein Ziel kennt keinen Status pausiert,
--   goal_status zeigt es), Vorsorge ohne ausgezahlte (pausiert = beitragsfrei, der Vertrag besteht), nur offene Kredite
--   (finance.fn_loan_is_outstanding), Sparplaene ohne beendete (Soft-Close: fn_close_savings_plan setzt pausiert + ein
--   Raten-Ende, das bei geplanter Aenderung auch in der Zukunft liegen kann; einfach pausiert hat kein Ende).
--   Kaufkraftwerte der Rente fehlen hier: sie brauchen die Plan-Inflation (eigener Aufruf von fn_pension_outlook). Darum
--   entfaellt auch real_note: der Satz „keine Inflationsannahme im Plan“ stimmt nur, wenn der Aufrufer sie kennt.
--   plpgsql: liest R__v_*-Views und alphabetisch spaetere fns (late-bound). INVOKER (finance_ro liest alle Quellen).
--   Erfasstes ist nie unsichtbar: recurring traegt auch Zahlungen, deren erster Termin innerhalb eines
--   Rhythmus aussteht (starts_on, sie zaehlen), planned_recurring die, die spaeter starten (zaehlen noch nicht).
--   Rueckgabe jsonb, Listen (leer = []): persons, recurring, planned_recurring, accounts (+ has_history, everyday_per_day, everyday_per_month,
--   everyday_provisional, everyday_source nur an Geld-Konten), networth, savings_plans, standing_orders, loans, insurances, pensions,
--   pension_outlook, real_estate, goals (+ goal_status), depot_risk (fn_savings_goal_derisk_status je Ziel im Fenster:
--   Rat, Entscheidung accepted/acceptance_expired, letzter Check), depot_holdings, depot_performance, warnings (Eintraege von
--   finance.fn_advisor_hints mit key + class, ohne Kartenfelder text_key/params/picture; ohne monthly_check und ohne die mit Merker
--   "spaeter" (core.fn_advisor_hint_state); bei offenem Finanz-Entwurf nur class urgent und zusaetzlich das Objekt hints_held
--   {entry, after_plan, monthly_check} mit den Zaehlwerten des Rests),
--   open_handoffs (im Plan-Gespraech vereinbart, noch nicht eingetragen: {kind, text, topic, section_key, status, open_since} aus core.fn_advisor_open_handoffs; eine Warnung kann genau daher kommen);
--   Objekte: cashflow_summary, parent_cashflow_summary, loan_summary, emergency_reserve; Zahl open_bank_steps
--   (offene Bank-Einrichtungs-Schritte finance.bank_todos, keine Vormerkungen)
--   Tests: tests/db/finance/test_fn_advisor_snapshot.sql, tests/db/finance/test_fn_warning_due_soon.sql,
--   tests/db/cross/test_role_permissions.sql (2-adv),
--   tests/db/core/test_fn_advisor_open_handoffs.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_snapshot()
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_drop CONSTANT text[] := ARRAY['account_number', 'contract_number', 'policy_number', 'notes',
                                    'holding_id', 'current_rp_id', 'head_rp_id', 'recurring_payment_id', 'valid_to'];
    v_hints jsonb := finance.fn_advisor_hints('finance');
    v_state jsonb := core.fn_advisor_hint_state('finance');
    v_draft boolean := COALESCE((v_state->>'draft_open')::boolean, false);
BEGIN
    RETURN jsonb_build_object(
        'open_bank_steps', (SELECT count(*)::int FROM finance.bank_todos t WHERE t.status = 'open' AND finance.fn_bank_todo_visible(t.id)),
        'open_handoffs', core.fn_advisor_open_handoffs('finance'),
        'persons', (SELECT COALESCE(jsonb_agg(to_jsonb(p) ORDER BY p.person_id), '[]'::jsonb)
                      FROM core.fn_household_persons() p),
        'cashflow_summary', (SELECT to_jsonb(s) FROM finance.monthly_cashflow_summary s),
        'parent_cashflow_summary', (SELECT to_jsonb(s) FROM finance.parent_cashflow_summary s),
        'recurring', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                        FROM finance.monthly_cashflow_overview v),
        'planned_recurring', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.starts_on, v.id), '[]'::jsonb)
                                FROM finance.upcoming_recurring_payments v
                               WHERE NOT v.counted_in_cashflow),
        'accounts', (SELECT COALESCE(jsonb_agg(
                                (to_jsonb(v) - v_drop)
                                || CASE WHEN e.account_id IS NOT NULL THEN jsonb_build_object(
                                        'has_history', e.has_history,
                                        'everyday_per_day', e.everyday_per_day,
                                        'everyday_per_month', e.everyday_per_month,
                                        'everyday_provisional', e.provisional,
                                        'everyday_source', e.everyday_source) ELSE '{}'::jsonb END
                                ORDER BY v.id), '[]'::jsonb)
                       FROM finance.account_overview v
                       LEFT JOIN finance.account_everyday_spending e ON e.account_id = v.id
                      WHERE v.status = 'active'),
        'networth', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.bucket, v.asset_class, v.owner_person_id), '[]'::jsonb)
                       FROM finance.networth_by_asset_class v),
        'savings_plans', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                            FROM finance.savings_plan_overview v
                           WHERE NOT (v.status = 'paused' AND EXISTS (SELECT 1 FROM finance.recurring_payments r
                                                                       WHERE r.id = v.head_rp_id AND r.valid_to IS NOT NULL))),
        'standing_orders', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.from_account, v.name, v.recurring_payment_id), '[]'::jsonb)
                              FROM finance.standing_order_overview v),
        'loans', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                    FROM finance.loan_overview v
                   WHERE finance.fn_loan_is_outstanding(v.status)),
        'loan_summary', (SELECT to_jsonb(s) FROM finance.loan_summary s),
        'insurances', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                         FROM finance.active_insurances v),
        'pensions', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                       FROM finance.pension_overview v
                      WHERE v.status <> 'paid_out'),
        'pension_outlook', (SELECT COALESCE(jsonb_agg(x.e - 'real_note' ORDER BY x.n), '[]'::jsonb)
                              FROM jsonb_array_elements(finance.fn_pension_outlook('{}'::jsonb)->'pensions') WITH ORDINALITY x(e, n)),
        'real_estate', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.id), '[]'::jsonb)
                          FROM finance.real_estate_overview v
                         WHERE v.status = 'active'),
        'goals', (SELECT COALESCE(jsonb_agg((to_jsonb(v) - v_drop)
                                            || jsonb_build_object('goal_status', finance.fn_savings_goal_pace(v.id))
                                            ORDER BY v.id), '[]'::jsonb)
                    FROM finance.savings_goal_progress v
                   WHERE v.status = 'active'),
        'emergency_reserve', finance.fn_emergency_reserve_status(),
        -- Sparziel kurz vor dem Termin im Depot: Glide Path + bewusste Entscheidung je Ziel im Fenster
        -- (accepted = der Nutzer hat das Risiko bewusst angenommen -> hoechstens ein Satz, kein Vorschlag)
        'depot_risk', (SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.goal_id), '[]'::jsonb)
                         FROM finance.fn_savings_goal_derisk_status() d WHERE d.in_window),
        'depot_holdings', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.account_id, v.id), '[]'::jsonb)
                             FROM finance.depot_holdings_overview v),
        'depot_performance', (SELECT COALESCE(jsonb_agg(to_jsonb(v) - v_drop ORDER BY v.is_total, v.account_id), '[]'::jsonb)
                                FROM finance.depot_performance v),
        -- Was das Modell nicht sieht, kann es nicht ansprechen: darum filtert die DB, nicht der Prompt.
        'warnings', (SELECT COALESCE(jsonb_agg(h.e - 'text_key' - 'params' - 'picture' ORDER BY h.n), '[]'::jsonb)
                       FROM jsonb_array_elements(v_hints) WITH ORDINALITY AS h(e, n)
                      WHERE NOT (v_state->'deferred' ? (h.e->>'key')) AND h.e->>'class' <> 'monthly_check'
                        AND (NOT v_draft OR h.e->>'class' = 'urgent')))
        || CASE WHEN v_draft THEN jsonb_build_object('hints_held', (SELECT jsonb_build_object(
                    'entry',         count(*) FILTER (WHERE h->>'class' = 'entry'),
                    'after_plan',    count(*) FILTER (WHERE h->>'class' = 'after_plan'),
                    'monthly_check', count(*) FILTER (WHERE h->>'class' = 'monthly_check'))
                  FROM jsonb_array_elements(v_hints) h WHERE NOT (v_state->'deferred' ? (h->>'key'))))
                ELSE '{}'::jsonb END;
END;
$$;
