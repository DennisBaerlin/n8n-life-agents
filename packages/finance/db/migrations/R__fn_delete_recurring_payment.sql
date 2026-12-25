-- ============================================================
-- fn_delete_planned_change (INTERNAL HELPER — not tool-facing)
--   Nimmt die geplante Aenderung am Kopf einer Kette zurueck: loescht den Kopf, das Glied davor laeuft weiter, als haette es sie nie
--   gegeben. Nur bei einem Kopf mit Vorgaenger, Beginn ab heute und ohne Buchung; sonst NULL, nichts geschrieben.
--   Vorher ziehen auf das Glied davor: Besitzer, Konto-Gebuehr und Bank-Punkt (fn_repoint_recurring_owners), uebersprungene Termine
--   und gelernte Schluessel (beide gingen sonst per CASCADE verloren). Schliesst das Glied davor an, erbt es das Ende des Kopfs; hatte
--   die Aenderung auch den Tag verlegt, wird das Ende auf den alten Tag zurueckgerechnet (fn_recurring_day_shift). Hat es schon ein
--   frueheres Ende (gekuendigt), behaelt es das.
--   Eingabe: p_head_id. Rueckgabe: {recurring_payment_id (Glied davor), planned_from, remaining_amount (positiv), currency, status,
--   remaining_day (diese vier vom neuesten nicht leeren Glied: ist auch die vorletzte Aenderung schon gekuendigt, gilt ihr Betrag nie;
--   remaining_day = Tag im Monat, -1/-2 vom Monatsende, nur bei Monats-Rhythmus und nur, wenn die Aenderung ihn verlegt, sonst null),
--   last_valid_day|null (fn_recurring_last_valid_day), runs_on (true: der Kopf waere wirklich gelaufen)} | NULL.
--   Tests: tests/db/finance/test_fn_delete_recurring_payment.sql (P1-P7)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_delete_planned_change(p_head_id int)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    h     finance.recurring_payments%ROWTYPE;
    pr    finance.recurring_payments%ROWTYPE;
    g     finance.recurring_payments%ROWTYPE;   -- das Glied, dessen Bedingungen bleiben
    v_end DATE;
BEGIN
    SELECT * INTO h FROM finance.recurring_payments r
     WHERE r.id = p_head_id AND r.predecessor_id IS NOT NULL AND r.valid_from >= core.fn_today()
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = r.id)
     FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT * INTO pr FROM finance.recurring_payments WHERE id = h.predecessor_id FOR UPDATE;

    v_end := pr.valid_to;
    IF pr.valid_to = h.valid_from THEN
        v_end := h.valid_to;
        IF h.valid_to IS NOT NULL AND h.schedule_interval = pr.schedule_interval AND h.schedule_unit = pr.schedule_unit
           AND pr.schedule_days_of_month IS NULL THEN
            v_end := COALESCE((SELECT s.valid_to FROM finance.fn_recurring_day_shift(h.id, h.valid_from,
                         COALESCE(pr.schedule_day_of_month, extract(day FROM pr.first_payment_date)::smallint)) s), v_end);
        END IF;
    END IF;

    PERFORM finance.fn_repoint_recurring_owners(h.id, pr.id);
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, skipped_at, paused)
        SELECT pr.id, s.due_date, s.skipped_at, s.paused FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id = h.id
        ON CONFLICT DO NOTHING;
    UPDATE finance.recurring_payment_keys k SET recurring_payment_id = pr.id
     WHERE k.recurring_payment_id = h.id
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_keys o
                        WHERE o.recurring_payment_id = pr.id AND o.key_type = k.key_type AND o.key_value = k.key_value);
    DELETE FROM finance.recurring_payments WHERE id = h.id;
    UPDATE finance.recurring_payments SET valid_to = v_end WHERE id = pr.id;

    SELECT * INTO g FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(pr.id))
     ORDER BY (r.valid_to IS NULL OR r.valid_to > r.valid_from) DESC, r.valid_from DESC, r.id DESC LIMIT 1;
    RETURN jsonb_build_object('recurring_payment_id', pr.id, 'planned_from', h.valid_from, 'remaining_amount', abs(g.amount),
        'currency', (SELECT a.currency FROM finance.accounts a WHERE a.id = g.account_id), 'status', g.status,
        'remaining_day', (SELECT NULLIF(x.g_day, x.h_day) FROM (SELECT
             COALESCE(g.schedule_day_of_month, CASE WHEN extract(day FROM g.first_payment_date) = 31 THEN -1 ELSE extract(day FROM g.first_payment_date) END)::int AS g_day,
             COALESCE(h.schedule_day_of_month, CASE WHEN extract(day FROM h.first_payment_date) = 31 THEN -1 ELSE extract(day FROM h.first_payment_date) END)::int AS h_day) x
             WHERE g.schedule_unit = 'month' AND h.schedule_unit = 'month' AND COALESCE(g.schedule_days_of_month, h.schedule_days_of_month) IS NULL),
        'last_valid_day', finance.fn_recurring_last_valid_day(pr.id),
        'runs_on', pr.valid_to = h.valid_from AND (h.valid_to IS NULL OR h.valid_to > h.valid_from));
END;
$$;

-- ============================================================
-- fn_delete_recurring_payment (ATOMIC WRITE) -- Hard-DELETE einer standalone Fehlanlage oder nur ihrer geplanten Aenderung
--   Nur fuer standalone wiederkehrende Zahlungen (Gehalt/Miete/Abo/Rente). Eine entitaets-besessene
--   recurring_payment (Versicherung/Kredit/Pension/Sparziel/Sparplan) geht ueber das set_/close_-Tool der
--   besitzenden Entitaet (sonst broken FK / Cashflow-Leiche).
--   Eingabe jsonb: recurring_payment_name (Pflicht; Resolve findet auch paused, p_active_only=FALSE),
--   confirm_feeds_savings (optional, 'true' = Nutzer bestaetigt ausdruecklich, siehe feeds_savings), card_action und card_head_id
--   (optional, setzt nur das Gate aus effective des Probelaufs): was die Karte gezeigt hat.
--   Hat die Zahlung eine geplante Aenderung (noch nicht begonnen, nichts daran gebucht), geht nur die letzte davon weg
--   (fn_delete_planned_change), auch bei einem Zubringer ohne Bestaetigung: der Auftrag laeuft weiter. Ein zweiter Aufruf nimmt die
--   naechste bzw. die Zahlung selbst.
--   Rueckgabe: {ok:true, action:'deleted', recurring_payment_id} | {ok:true, action:'planned_change_deleted', recurring_payment_id (das
--   weiterlaufende Glied), planned_from, remaining_amount, currency, status, remaining_day|null, last_valid_day|null, card_lines (Bank-Hinweis bank_change,
--   wenn die Aenderung bei einem laufenden Auftrag gegolten haette)}. Beide mit effective {card_action, card_head_id}: das Gate mischt es
--   in den echten Write. Was wegfaellt, haengt vom Tag ab: Nach dem Stichtag gibt es keine geplante Aenderung mehr, derselbe Aufruf
--   loeschte dann das laufende Glied und die Zahlung endete still.
--   {ok:false} (kein RAISE -> kein Owner-Alert):
--     - code 'not_found' (candidates []) / 'ambiguous' (candidates)
--     - code 'changed_since_card': es ginge etwas anderes weg, als die Karte gezeigt hat (nichts geschrieben)
--     - von einer Entitaet besessen -> reason + owner (Verweis aufs set_/close_-Tool)
--     - Zubringer: Transfer in das Verrechnungskonto eines aktiven Sparplans oder den Topf eines aktiven Sparziels
--       -> code 'feeds_savings', ausser confirm_feeds_savings=true
--     - >=1 gebuchte Transaktion (recurring_payment_id, RESTRICT) -> reason + transaction_count (erst voiden)
--   Seiteneffekt: recurring_payment_skips, recurring_payment_keys und bank_todos (head_id) gehen per ON DELETE CASCADE mit.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_delete_recurring_payment(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_name    TEXT := p->>'recurring_payment_name';
    v_resolve RECORD;
    v_id      INT;
    v_owner   TEXT;
    v_cnt     INT;
    v_target  INT;
    v_feeds   TEXT;
    v_planned JSONB;
    v_shown   TEXT := NULLIF(p->>'card_action', '');
    v_head    INT  := NULLIF(p->>'card_head_id', '')::int;
    v_changed CONSTANT JSONB := jsonb_build_object('ok', false, 'code', 'changed_since_card',
        'reason', 'This payment changed after the confirmation card was shown (for example a planned change has started or was added), '
               || 'so the confirmed deletion no longer fits. Nothing was deleted. Tell the user and call the tool again to show a new card.');
BEGIN
    SELECT r.id, r.hit_count, r.candidates INTO v_resolve
    FROM finance.fn_resolve_recurring_payment(v_name, FALSE) r;

    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_found',
            'reason', 'Recurring payment "' || COALESCE(v_name, '') || '" not found - ask the user for the exact name.', 'candidates', '[]'::jsonb);
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
            'reason', 'Multiple recurring payments match "' || v_name || '" - ask the user which one (candidates).', 'candidates', v_resolve.candidates);
    END IF;
    v_id := v_resolve.id;

    -- Entitaets-besessen: Verweis aufs set_/close_-Tool der Entitaet.
    v_owner := finance.fn_recurring_owner(v_id);
    IF v_owner IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This recurring payment belongs to a ' || v_owner
                   || ' and cannot be deleted standalone. Change or end it via the ' || v_owner || ' tool '
                   || '(set_/close_' || v_owner || ').',
            'owner', v_owner);
    END IF;

    IF v_head IS DISTINCT FROM v_id AND v_head IS NOT NULL THEN
        RETURN v_changed;
    END IF;
    BEGIN
        v_planned := finance.fn_delete_planned_change(v_id);
        IF v_shown IS DISTINCT FROM (CASE WHEN v_planned IS NULL THEN 'deleted' ELSE 'planned_change_deleted' END) AND v_shown IS NOT NULL THEN
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'changed since card';
        END IF;
    EXCEPTION WHEN SQLSTATE 'LA002' THEN
        RETURN v_changed;
    END;
    IF v_planned IS NOT NULL THEN
        RETURN jsonb_build_object('ok', true, 'action', 'planned_change_deleted') || (v_planned - 'runs_on')
            || jsonb_build_object('effective', jsonb_build_object('card_action', 'planned_change_deleted', 'card_head_id', v_id))
            || jsonb_build_object('card_lines', CASE WHEN (v_planned->>'runs_on')::boolean AND v_planned->>'status' = 'active'
                   THEN finance.fn_bank_note_recorded((v_planned->>'recurring_payment_id')::int, 'bank_change') ELSE '[]'::jsonb END);
    END IF;

    -- Ein Dauerauftrag, der das Verrechnungskonto eines aktiven Sparplans oder den Topf eines aktiven Sparziels
    -- fuellt, ist kein Duplikat einer Ziel-Rate; geloescht wird er nur mit ausdruecklicher Nutzer-Bestaetigung
    -- (confirm_feeds_savings=true), dass es ihn nicht mehr gibt.
    SELECT rp.target_account_id INTO v_target FROM finance.recurring_payments rp WHERE rp.id = v_id;
    IF v_target IS NOT NULL AND lower(COALESCE(p->>'confirm_feeds_savings', '')) IS DISTINCT FROM 'true' THEN
        SELECT string_agg(x.what, '; ') INTO v_feeds FROM (
            SELECT 'savings plan "' || sp.name || '" (settlement account)' AS what
              FROM finance.savings_plans sp
              JOIN finance.recurring_payments r ON r.id = finance.fn_recurring_current(sp.recurring_payment_id, current_date)
             WHERE sp.status = 'active' AND r.account_id = v_target
            UNION
            SELECT 'savings goal "' || g.name || '" (savings account)'
              FROM finance.savings_goals g
             WHERE g.status = 'active'
               AND (EXISTS (SELECT 1 FROM finance.savings_goal_account_share s
                             WHERE s.goal_id = g.id AND s.account_id = v_target AND s.share_eur <> 0)
                    OR EXISTS (SELECT 1 FROM finance.recurring_payments gr
                                WHERE gr.id = g.recurring_payment_id AND gr.target_account_id = v_target))) x;
        IF v_feeds IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'feeds_savings',
                'reason', 'This standing transfer feeds ' || v_feeds || ' - it is not a duplicate of a savings goal rate '
                       || 'and keeps that money flowing. Do not delete it. Only if the user explicitly says the transfer '
                       || 'itself no longer exists at the bank, call again with confirm_feeds_savings=true.');
        END IF;
    END IF;

    -- Gebuchte Transaktionen (FK RESTRICT) als Daten.
    SELECT COUNT(*) INTO v_cnt FROM finance.transactions WHERE recurring_payment_id = v_id;
    IF v_cnt > 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This recurring payment has ' || v_cnt || ' booked occurrence(s) and cannot be deleted. '
                   || 'Void the transaction(s) first.', 'transaction_count', v_cnt);
    END IF;

    DELETE FROM finance.recurring_payments WHERE id = v_id;  -- skips per CASCADE

    RETURN jsonb_build_object('ok', true, 'action', 'deleted', 'recurring_payment_id', v_id,
        'effective', jsonb_build_object('card_action', 'deleted', 'card_head_id', v_id));
END;
$$;
