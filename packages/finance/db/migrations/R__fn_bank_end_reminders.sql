-- ============================================================
-- fn_bank_end_due (READ, STABLE) -- welche beendeten Bank-Auftraege heute eine Erinnerung ausloesen
--   Das System notiert Dauerauftraege und Sparplaene nur; ohne eingetragenes Ende bucht die Bank weiter.
--   Faellig: Kopf aktiv (pausiert hat schon die Karte bank_stop gesagt), letzter Termin L (fn_recurring_last_due) mit
--   L + 3 <= p_on <= L + 60, Ausfuehrung bei Bank/Broker (fn_bank_setup_kind mit p_existing; Handueberweisung,
--   Lastschrift, Eingang, Kredit-Rate nie). 3 Tage: ein Termin am Wochenende bucht erst am naechsten Bankarbeitstag,
--   frueheres Loeschen kostete die letzte gewollte Ausfuehrung. 60 Tage: keine Rueckwirkung auf laengst Beendetes.
--   Eingabe: p_on (Stichtag, default heute).
--   Rueckgabe: jsonb-Array nach last_due, name: {head, last_due, kind standing_order|savings_plan, execution bank|unknown,
--   name, amount (positiv, der letzten Ausfuehrung: fn_recurring_last_terms), currency, bank|null, to_name, to_label (Anzeige), goal|null, holder_person_id|null, holder_name|null (Vorname),
--   holder_role|null}. Inhaber = owner_person_id des Quell-Kontos, beim Sparplan des Depots.
--   plpgsql: fn_recurring_last_due und fn_transfer_executed_by sortieren als R__ spaeter.
--   Tests: tests/db/finance/test_fn_bank_end_reminders.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_end_due(p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_out jsonb;
BEGIN
    WITH heads AS (
        SELECT DISTINCT finance.fn_recurring_lineage_head(id) AS head FROM finance.recurring_payments
    ), c AS (
        SELECT r.*, h.head, finance.fn_recurring_last_due(h.head) AS last_due,
               finance.fn_bank_setup_kind(h.head, true) AS kind,
               (SELECT abs(lt.amount) FROM finance.recurring_payments lt WHERE lt.id = finance.fn_recurring_last_terms(h.head)) AS last_amount
          FROM heads h JOIN finance.recurring_payments r ON r.id = h.head
         WHERE r.status = 'active' AND r.valid_to IS NOT NULL
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'head', c.head, 'last_due', c.last_due, 'kind', c.kind,
               'execution', CASE WHEN c.kind = 'savings_plan' THEN 'bank' ELSE finance.fn_transfer_executed_by(c.head) END,
               'name', COALESCE(sp.name, c.name), 'amount', c.last_amount, 'currency', src.currency,
               'bank', NULLIF(btrim(CASE WHEN c.kind = 'savings_plan' THEN dep.bank ELSE src.bank END), ''),
               'to_name', CASE WHEN c.kind = 'savings_plan' THEN dep.name ELSE tgt.name END,
               'to_label', CASE WHEN c.kind = 'savings_plan' THEN finance.fn_account_label(dep.emoji, dep.account_type, dep.name) ELSE finance.fn_account_label(tgt.emoji, tgt.account_type, tgt.name) END,
               'goal', g.name,
               'holder_person_id', p.person_id,
               'holder_name', split_part(p.full_name, ' ', 1),
               'holder_role', p.role)
             ORDER BY c.last_due, COALESCE(sp.name, c.name)), '[]'::jsonb)
      INTO v_out
      FROM c
      JOIN finance.accounts src ON src.id = c.account_id
      LEFT JOIN finance.accounts tgt ON tgt.id = c.target_account_id
      LEFT JOIN LATERAL (SELECT s.name, s.depot_id FROM finance.savings_plans s
                          WHERE s.recurring_payment_id = c.head ORDER BY s.id LIMIT 1) sp ON true
      LEFT JOIN finance.accounts dep ON dep.id = sp.depot_id
      LEFT JOIN finance.savings_goals g ON g.recurring_payment_id = c.head
      LEFT JOIN core.fn_household_persons() p
             ON p.person_id = CASE WHEN c.kind = 'savings_plan' THEN dep.owner_person_id ELSE src.owner_person_id END
     WHERE c.kind IS NOT NULL
       AND p_on BETWEEN c.last_due + 3 AND c.last_due + 60;
    RETURN v_out;
END $$;

-- ============================================================
-- fn_bank_end_morning (WRITE, Merker) -- beendete Bank-Auftraege, die heute in die Morgen-Nachricht einer Person gehoeren
--   Owner: alle faelligen (Schalter remind_bank_end). Mitglied mit Rolle partner: die eigenen (remind_bank_end_person). Kinder nie
--   (ein Kinderdepot fuehren die Eltern).
--   Merker 'finance:bank_end' (Reset raeumt <pkg>:<sub>), Key <head>:<L>:owner|<person_id>, reserviert mit core.fn_morning_reserve:
--   genau einmal je Auftrag, Termin und Empfaenger. Wer heute nicht darf, hinterlaesst keinen: Koppeln oder Wieder-Einschalten im Fenster
--   holt die Erinnerung nach. Merker aelter als 400 Tage werden geloescht; ihr L liegt laengst ausserhalb des Fensters.
--   p: {person_id, role}; p_on (Stichtag, default heute). Rueckgabe: [{key 'bank_end:<head>', latches}].
--   Tests: tests/db/finance/test_fn_bank_end_reminders.sql, tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_end_morning(p jsonb, p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    c_src  CONSTANT text := 'finance:bank_end';
    v_item jsonb;
    v_key  text;
    v_out  jsonb := '[]'::jsonb;
BEGIN
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    FOR v_item IN SELECT e FROM jsonb_array_elements(finance.fn_bank_end_for(p, p_on)) e LOOP
        v_key := (v_item->>'head') || ':' || (v_item->>'last_due') || ':' || CASE WHEN p->>'role' = 'owner' THEN 'owner' ELSE p->>'person_id' END;
        IF core.fn_morning_reserve(c_src, v_key) THEN
            v_out := v_out || jsonb_build_object('key', 'bank_end:' || (v_item->>'head'),
                                                 'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_key)));
        END IF;
    END LOOP;
    RETURN v_out;
END $$;

-- fn_bank_end_for (READ, STABLE) -- die Zeilen aus fn_bank_end_due, die diese Person etwas angehen; leer, wenn ihre Erinnerung aus ist
--   p: {person_id, role}. Rueckgabe wie fn_bank_end_due.
CREATE OR REPLACE FUNCTION finance.fn_bank_end_for(p jsonb, p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT (CASE p->>'role' WHEN 'owner' THEN core.fn_reminder_allowed('remind_bank_end', NULL)
                           WHEN 'partner' THEN core.fn_reminder_allowed('remind_bank_end_person', p->>'person_id') ELSE false END) THEN
        RETURN '[]'::jsonb;
    END IF;
    RETURN COALESCE((SELECT jsonb_agg(e ORDER BY o) FROM jsonb_array_elements(finance.fn_bank_end_due(p_on)) WITH ORDINALITY x(e, o)
                      WHERE p->>'role' = 'owner' OR e->>'holder_person_id' = p->>'person_id'), '[]'::jsonb);
END $$;

-- fn_bank_end_message (READ, STABLE) -- die Nachricht zu einem beendeten Auftrag {text, buttons}
--   Eingabe: p_item (Zeile aus fn_bank_end_due), p_owner (Empfaenger ist der Owner: sein Abschalt-Knopf), p_own (eigener Auftrag: ohne Inhaber), p_lang.
CREATE OR REPLACE FUNCTION finance.fn_bank_end_message(p_item jsonb, p_owner boolean, p_own boolean, p_lang text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_extra text := concat_ws(', ', CASE WHEN NOT p_own THEN p_item->>'holder_name' END,
        CASE WHEN p_item->>'goal' IS NOT NULL THEN core.fn_ui_text('finance.dialog.bank_end_goal', p_lang, jsonb_build_object('goal', p_item->>'goal')) END);
    v_bank  boolean := p_item->>'bank' IS NOT NULL;
BEGIN
    RETURN jsonb_build_object(
        'text', core.fn_ui_text('finance.dialog.bank_end_intro', p_lang) || E'\n\n'
            || core.fn_ui_text(CASE
                   WHEN p_item->>'kind' = 'savings_plan' AND v_bank THEN 'finance.dialog.bank_end_line_savings_plan'
                   WHEN p_item->>'kind' = 'savings_plan' THEN 'finance.dialog.bank_end_line_savings_plan_generic'
                   WHEN p_item->>'execution' = 'unknown' AND v_bank THEN 'finance.dialog.bank_end_line_standing_order_unsure'
                   WHEN p_item->>'execution' = 'unknown' THEN 'finance.dialog.bank_end_line_standing_order_unsure_generic'
                   WHEN v_bank THEN 'finance.dialog.bank_end_line_standing_order'
                   ELSE 'finance.dialog.bank_end_line_standing_order_generic' END, p_lang, jsonb_build_object(
                   'name', p_item->>'name', 'extra', CASE WHEN v_extra = '' THEN '' ELSE ' (' || v_extra || ')' END,
                   'to', p_item->>'to_label', 'bank', p_item->>'bank',
                   'amount', core.fn_ui_money((p_item->>'amount')::numeric, p_item->>'currency'),
                   'date', core.fn_ui_date((p_item->>'last_due')::date)))
            || E'\n\n' || core.fn_ui_text('finance.dialog.bank_end_howto', p_lang),
        'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', p_lang),
            'data', CASE WHEN p_owner THEN 'cron_off:remind_bank_end' ELSE 'rem:off:remind_bank_end_person' END))));
END $$;

-- ============================================================
-- fn_bank_stop_note_told (WRITE, Latch) -- Karten-Notiz bank_stop; was die Karte sagt, erinnert die Morgen-Nachricht nicht noch einmal
--   = fn_bank_note_recorded(p_rp_id, 'bank_stop', p_params) (schreibt den offenen Bank-Punkt in finance.bank_todos); ist die
--   Notiz nicht leer und L <= heute, setzt sie den Owner-Key
--   von fn_bank_end_morning im selben Commit (der Probelauf rollt ihn mit zurueck). Nur der Owner-Key: der Owner sieht die
--   Karte immer (Schreiber oder Freigeber), der Inhaber nicht, und die Write-fns kennen den Absender nicht.
--   Kein Trigger: test_dry_run_finance verbietet aufgeschobene Trigger, und Import oder Restore haben keine Karte gezeigt.
--   Eingabe: p_rp_id (beliebiges Glied), p_params (wie fn_bank_setup_note). Rueckgabe: die Notiz.
--   Tests: tests/db/finance/test_fn_bank_end_reminders.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_stop_note_told(p_rp_id int, p_params jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v_note jsonb := finance.fn_bank_note_recorded(p_rp_id, 'bank_stop', p_params);
    v_last date  := finance.fn_recurring_last_due(p_rp_id);
BEGIN
    IF v_note <> '[]'::jsonb AND v_last <= core.fn_today() THEN
        PERFORM core.fn_should_notify('finance:bank_end',
            finance.fn_recurring_lineage_head(p_rp_id) || ':' || v_last || ':owner', NULL);
    END IF;
    RETURN v_note;
END $$;
