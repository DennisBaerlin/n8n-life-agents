-- ============================================================
-- fn_bank_note_recorded (WRITE) -- Karten-Notiz zum Bank-Hinweis und offener Bank-Punkt der Kette in einem Aufruf
--   Eingabe wie fn_bank_setup_note (p_rp_id beliebiges Glied, p_event 'bank_setup'|'bank_change'|'bank_stop', p_params).
--   Rueckgabe: die Notiz. Leere Notiz -> kein Punkt. Offener Punkt je Kopf hoechstens einer (Partial-UNIQUE):
--     setup+change und setup+stop bleiben setup; change+stop -> stop; stop+setup/change -> change, lief die eigene Kette nie -> setup;
--     change ohne offenen Punkt und nie gelaufen -> setup. Gelaufen heisst gebucht oder laut Angabe bei der Bank (executed_by bank). Lief die Kette bei offenem setup schon, ist sie eingerichtet, auch ohne Tipp:
--     setup ist erledigt, das neue Ereignis wird ein eigener Punkt (als setup bliebe es unsichtbar, fn_bank_todo_visible).
--     Ebenso ein offenes change, das ein Kontoauszug schon zeigte (fn_bank_change_seen_at), geschlossen mit dessen Zeit: kein Nachfolger.
--   Ein schon gesendeter Punkt wird ersetzt statt geaendert (erledigt + neue Zeile in derselben Transaktion): Merker und Knopf haengen an
--   der id, und der alte Knopf darf keinen Betrag oder Tag abhaken, den seine Nachricht nicht nannte. Nur ein stop, der die Art
--   nicht aendert, behaelt die Zeile: Bei der Bank ist dann nichts Neues zu tun.
--   Im Eintragen einer Vormerkung (transaktionslokaler Wert finance.handoff_task_id, gesetzt nur von finance.fn_with_handoff)
--   traegt der Punkt deren id (handoff_task_id), und ist er danach sichtbar (fn_bank_todo_visible), kommt statt des Absatzes
--   die Kurz-Zeile finance.bank_note.on_list: die Bank-Liste kommt am Ende des Durchgehens (finance.fn_plan_rollout).
--   Probelauf rollt alles zurueck. Tests: tests/db/finance/test_fn_bank_todos.sql, tests/db/finance/test_fn_with_handoff.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_note_recorded(p_rp_id int, p_event text, p_params jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v_note jsonb := finance.fn_bank_setup_note(p_rp_id, p_event, p_params);
    v_new  text := CASE p_event WHEN 'bank_setup' THEN 'setup' WHEN 'bank_change' THEN 'change' WHEN 'bank_stop' THEN 'stop' END;
    v_hid  int := NULLIF(current_setting('finance.handoff_task_id', true), '')::int;
    v_head int;
    v_ran  boolean;
    v_seen timestamptz;
    v_row  finance.bank_todos%ROWTYPE;
    v_res  text;
    v_id   int;
BEGIN
    IF v_new IS NULL THEN RAISE EXCEPTION 'fn_bank_note_recorded: unknown event %', p_event; END IF;
    IF v_note = '[]'::jsonb THEN RETURN v_note; END IF;
    v_head := finance.fn_recurring_lineage_head(p_rp_id);
    -- die Angabe des Nutzers zaehlt wie eine Buchung: ein aus dem Auszug uebernommener Dauerauftrag laeuft schon, gebucht ist sein Lauf noch nicht
    v_ran := EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)))
             OR finance.fn_transfer_executed_by(v_head) = 'bank';
    SELECT * INTO v_row FROM finance.bank_todos WHERE head_id = v_head AND status = 'open' FOR UPDATE;
    v_seen := finance.fn_bank_change_seen_at(v_row.id);
    IF v_row.event = 'setup' AND v_ran OR v_seen IS NOT NULL THEN
        UPDATE finance.bank_todos SET status = 'done', closed_at = COALESCE(v_seen, now()) WHERE id = v_row.id;
        v_row := NULL;
    END IF;
    IF v_row.id IS NULL THEN
        v_res := CASE WHEN v_new = 'change' AND NOT v_ran THEN 'setup' ELSE v_new END;
        INSERT INTO finance.bank_todos (head_id, event, handoff_task_id) VALUES (v_head, v_res, v_hid) RETURNING id INTO v_id;
        RETURN finance.fn_bank_note_on_list(v_id, v_hid, v_note);
    END IF;
    v_res := CASE
        WHEN v_row.event = 'setup' THEN 'setup'
        WHEN v_row.event = 'change' AND v_new = 'stop' THEN 'stop'
        WHEN v_row.event = 'change' THEN 'change'
        WHEN v_new = 'stop' THEN 'stop'
        WHEN NOT v_ran THEN 'setup'
        ELSE 'change' END;
    IF v_row.first_sent_at IS NOT NULL AND (v_res <> v_row.event OR v_new <> 'stop') THEN
        UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE id = v_row.id;
        INSERT INTO finance.bank_todos (head_id, event, source, handoff_task_id)
        VALUES (v_head, v_res, v_row.source, COALESCE(v_hid, v_row.handoff_task_id)) RETURNING id INTO v_id;
    ELSE
        UPDATE finance.bank_todos SET event = v_res, event_at = now(), handoff_task_id = COALESCE(v_hid, handoff_task_id)
         WHERE id = v_row.id;
        v_id := v_row.id;
    END IF;
    RETURN finance.fn_bank_note_on_list(v_id, v_hid, v_note);
END $$;

-- ============================================================
-- fn_bank_todo_since (READ) -- seit wann bei der Bank etwas zu aendern ist: Anlage des ersten Punkts, den das System seither nur ersetzt hat
--   (fn_bank_note_recorded: closed_at = created_at des Nachfolgers). Bis davor reicht, was bei der Bank noch laeuft („Vorher“ in
--   fn_bank_todo_reply). Ein ersetztes setup zaehlt nicht: Folgt ihm change oder stop, lief die Kette schon, also ist sie eingerichtet.
--   Eingabe: p_id (bank_todos.id). Rueckgabe: timestamptz | NULL. Tests: tests/db/finance/test_fn_bank_todo_nudge.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_since(p_id int)
RETURNS timestamptz LANGUAGE sql STABLE AS $$
    WITH RECURSIVE c AS (
        SELECT t.id, t.head_id, t.created_at FROM finance.bank_todos t WHERE t.id = p_id
        UNION ALL
        SELECT f.id, f.head_id, f.created_at
          FROM c JOIN finance.bank_todos f ON f.head_id = c.head_id AND f.id < c.id AND f.closed_at = c.created_at AND f.event <> 'setup')
    SELECT min(c.created_at) FROM c;
$$;

-- ============================================================
-- fn_bank_change_seen_at (READ) -- seit wann ein Kontoauszug zeigt, dass der neue Betrag dieses change-Punkts bei der Bank gilt
--   Beleg ist eine Ausfuehrung der Kette mit Faelligkeit ab „Gilt ab“ und genau dem neuen Betrag, die aus einem Auszug gebucht oder dort
--   abgehakt wurde; eine Buchung im Chat belegt nichts, sie uebernimmt den geplanten Betrag. Nur bei geaendertem Betrag: Ein neuer Tag oder
--   ein neues Ziel laesst sich am Betrag nicht erkennen. Massgeblich ist das Glied, das beim Ereignis (event_at) galt, nicht ein spaeteres.
--   Eingabe: p_id (bank_todos.id). Rueckgabe: bank_statements.created_at des ersten Belegs | NULL (auch setup, stop, kein Punkt).
--   Tests: tests/db/finance/test_fn_bank_change_seen.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_change_seen_at(p_id int)
RETURNS timestamptz LANGUAGE sql STABLE AS $$
    SELECT min(s.created_at)
      FROM finance.bank_todos t
      CROSS JOIN LATERAL (SELECT r.* FROM finance.recurring_payments r
                           WHERE r.id IN (SELECT finance.fn_recurring_lineage(t.head_id)) AND r.created_at <= t.event_at
                           ORDER BY r.valid_from DESC, r.id DESC LIMIT 1) g
      JOIN finance.recurring_payments o ON o.id = g.predecessor_id AND o.amount <> g.amount
      JOIN finance.transactions x ON x.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(t.head_id))
                                 AND x.recurring_due_date >= g.valid_from AND abs(x.amount) = abs(g.amount)
      JOIN finance.bank_statements s ON s.id = x.bank_statement_id OR x.id = ANY (s.checked_tx_ids)
     WHERE t.id = p_id AND t.event = 'change';
$$;

-- ============================================================
-- fn_bank_note_on_list (READ HELPER) -- Karten-Notiz eines Bank-Punkts im Eintragen einer Vormerkung
--   Mit Vormerkung (p_hid), sichtbarem Punkt (fn_bank_todo_visible) und eingeschalteter Liste (Schalter remind_bank_todo wie
--   in fn_bank_todo_claim, plan_rollout wie in core.fn_plan_rollout_claim) die Kurz-Zeile finance.bank_note.on_list, sonst
--   p_note unveraendert (z. B. Beenden zum Termin: das erinnert fn_bank_end_due, der Punkt steht nicht auf der Liste).
--   Eingabe: p_id (bank_todos.id), p_hid (Vormerkung oder NULL), p_note. Rueckgabe: jsonb-Array der Kartenzeilen.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_note_on_list(p_id int, p_hid int, p_note jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_hid IS NULL OR NOT finance.fn_bank_todo_visible(p_id)
       OR NOT core.fn_reminder_allowed('remind_bank_todo', NULL) OR NOT core.fn_reminder_allowed('plan_rollout', NULL) THEN
        RETURN p_note;
    END IF;
    RETURN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.bank_note.on_list'));
END $$;

-- ============================================================
-- fn_bank_todo_visible (READ) -- darf dieser offene Bank-Punkt angezeigt und gemahnt werden?
--   Alles wird beim Lesen aus der Kette abgeleitet: eine gebuchte Zahlung laesst setup verschwinden, ein Void holt ihn
--   zurueck. Alle: status open und fn_bank_setup_kind nicht NULL. setup: Kette aktiv, eigene Kette ohne Buchung, noch ein
--   Termin offen. change: Kette aktiv, und kein Kontoauszug zeigt
--   den neuen Betrag (fn_bank_change_seen_at). stop: nicht von fn_bank_end_due abgedeckt (Kette mit Ende und aktiv meldet dort)
--   und event_at hoechstens 60 Tage alt. Eingabe: p_id. Rueckgabe boolean. plpgsql: spaetere R__.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_visible(p_id int)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    t finance.bank_todos%ROWTYPE;
    h finance.recurring_payments%ROWTYPE;
    v_last date;
BEGIN
    SELECT * INTO t FROM finance.bank_todos WHERE id = p_id AND status = 'open';
    IF NOT FOUND THEN RETURN false; END IF;
    IF finance.fn_bank_setup_kind(t.head_id, t.event <> 'setup') IS NULL THEN RETURN false; END IF;
    SELECT * INTO h FROM finance.recurring_payments WHERE id = t.head_id;
    IF t.event = 'setup' THEN
        v_last := finance.fn_recurring_last_due(t.head_id);
        RETURN h.status = 'active'
           AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(t.head_id)))
           AND (v_last IS NULL OR v_last >= core.fn_today());
    ELSIF t.event = 'change' THEN
        RETURN h.status = 'active' AND finance.fn_bank_change_seen_at(t.id) IS NULL;
    END IF;
    RETURN NOT (h.status = 'active' AND h.valid_to IS NOT NULL) AND t.event_at >= now() - interval '60 days';
END $$;

-- ============================================================
-- fn_bank_todo_item (READ) -- Anzeige-Zeile eines Bank-Punkts aus der Kette (Betrag, Rhythmus, Start, Ende nie gespeichert)
--   Rueckgabe: {id, head, event, source, kind, bank|null, holder_person_id|null, holder_name|null, holder_role|null, name,
--   line:[tpl...]}. Inhaber = owner_person_id des Quell-Kontos, beim Sparplan des Depots (wie fn_bank_end_due).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_item(p_id int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v jsonb;
BEGIN
    SELECT jsonb_build_object(
        'id', t.id, 'head', t.head_id, 'event', t.event, 'source', t.source, 'kind', k.kind,
        'bank', NULLIF(btrim(CASE WHEN k.kind = 'savings_plan' THEN dep.bank ELSE src.bank END), ''),
        'holder_person_id', p.person_id, 'holder_name', split_part(p.full_name, ' ', 1), 'holder_role', p.role,
        'name', COALESCE(sp.name, h.name),
        'line', jsonb_build_array(
            core.fn_ui_tpl(CASE t.event || ':' || k.kind
                WHEN 'setup:standing_order'  THEN 'finance.bank_todo.line_setup_standing_order'
                WHEN 'setup:savings_plan'    THEN 'finance.bank_todo.line_setup_savings_plan'
                WHEN 'change:standing_order' THEN 'finance.bank_todo.line_change_standing_order'
                WHEN 'change:savings_plan'   THEN 'finance.bank_todo.line_change_savings_plan'
                WHEN 'stop:standing_order'   THEN 'finance.bank_todo.line_stop_standing_order'
                ELSE 'finance.bank_todo.line_stop_savings_plan' END,
                jsonb_build_object('name', COALESCE(sp.name, h.name), 'amount', core.fn_ui_money(abs(h.amount), src.currency))),
            CASE WHEN cardinality(h.schedule_days_of_month) > 0 THEN core.fn_ui_tpl('finance.bank_todo.rhythm_days',
                     jsonb_build_object('days', array_to_string(h.schedule_days_of_month, ', ')))
                 WHEN h.schedule_unit = 'month' AND COALESCE(h.schedule_interval, 1) = 1 AND h.schedule_day_of_month > 0 THEN
                     core.fn_ui_tpl('finance.bank_todo.rhythm_month', jsonb_build_object('day', h.schedule_day_of_month::text))
                 WHEN h.schedule_unit = 'month' AND COALESCE(h.schedule_interval, 1) = 1 AND h.schedule_day_of_month = -1 THEN
                     core.fn_ui_tpl('finance.bank_todo.rhythm_month_last')
                 WHEN h.schedule_unit = 'month' AND COALESCE(h.schedule_interval, 1) = 1 AND h.schedule_day_of_month = -2 THEN
                     core.fn_ui_tpl('finance.bank_todo.rhythm_month_second_last')
                 WHEN h.schedule_unit = 'month' AND COALESCE(h.schedule_interval, 1) = 1 THEN core.fn_ui_tpl('finance.bank_todo.rhythm_monthly')
                 ELSE core.fn_ui_tpl('finance.bank_todo.rhythm_other', jsonb_build_object(
                     'n', COALESCE(h.schedule_interval, 1)::text,
                     'unit', jsonb_build_object('kind', 'enum', 'enum', 'finance.enum.schedule_unit', 'value', h.schedule_unit))) END,
            CASE WHEN t.event = 'setup' AND GREATEST(h.first_payment_date, h.valid_from) >= core.fn_today()
                 THEN core.fn_ui_tpl('finance.bank_todo.start', jsonb_build_object('date', core.fn_ui_date(GREATEST(h.first_payment_date, h.valid_from)))) END,
            CASE WHEN t.event <> 'stop' AND finance.fn_recurring_last_due(t.head_id) IS NOT NULL
                 THEN core.fn_ui_tpl('finance.bank_todo.last', jsonb_build_object('date', core.fn_ui_date(finance.fn_recurring_last_due(t.head_id)))) END,
            CASE WHEN k.kind = 'standing_order' THEN core.fn_ui_tpl('finance.bank_todo.route', jsonb_build_object(
                     'from', finance.fn_account_label(src.emoji, src.account_type, src.name),
                     'to', finance.fn_account_label(tgt.emoji, tgt.account_type, tgt.name),
                     'iban', COALESCE(' (' || NULLIF(btrim(tgt.account_number), '') || ')', ''))) END,
            CASE WHEN t.source = 'backfill' THEN core.fn_ui_tpl('finance.bank_todo.if_not_yet') END))
      INTO v
      FROM finance.bank_todos t
      JOIN finance.recurring_payments h ON h.id = finance.fn_recurring_last_terms(t.head_id)   -- Betrag/Rhythmus der letzten Ausfuehrung
      JOIN finance.accounts src ON src.id = h.account_id
      LEFT JOIN finance.accounts tgt ON tgt.id = h.target_account_id
      CROSS JOIN LATERAL (SELECT finance.fn_bank_setup_kind(t.head_id, t.event <> 'setup') AS kind) k
      LEFT JOIN LATERAL (SELECT s.name, s.depot_id FROM finance.savings_plans s
                          WHERE s.recurring_payment_id = t.head_id ORDER BY s.id LIMIT 1) sp ON true
      LEFT JOIN finance.accounts dep ON dep.id = sp.depot_id
      LEFT JOIN core.fn_household_persons() p
             ON p.person_id = CASE WHEN k.kind = 'savings_plan' THEN dep.owner_person_id ELSE src.owner_person_id END
     WHERE t.id = p_id;
    RETURN v;
END $$;

-- ============================================================
-- fn_bank_todo_group (READ) -- Gruppen je (Bank, Inhaber, Nachfassen) aus Item-Zeilen
--   Eingabe: jsonb-Array aus fn_bank_todo_item, optional mit round. Rueckgabe: [{bank, holder_person_id, holder_name,
--   nudge, first_id, max_id, items}]. first_id/max_id tragen den Knopf btodo:<first>:<max>.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_group(p_items jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(g ORDER BY g->>'bank' NULLS LAST, g->>'holder_person_id' NULLS FIRST, (g->>'nudge')::boolean), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
                 'bank', i->>'bank', 'holder_person_id', i->>'holder_person_id', 'holder_name', max(i->>'holder_name'),
                 'nudge', COALESCE((i->>'round')::int, 0) > 0,
                 'first_id', min((i->>'id')::int), 'max_id', max((i->>'id')::int),
                 'items', jsonb_agg(i ORDER BY (i->>'id')::int)) AS g
          FROM jsonb_array_elements(p_items) i
         GROUP BY i->>'bank', i->>'holder_person_id', COALESCE((i->>'round')::int, 0) > 0) x;
$$;

-- ============================================================
-- fn_bank_todo_groups (READ) -- sichtbare Punkte, die dieser Absender sehen darf, je Bank
--   Owner alles, erwachsenes Mitglied (partner) nur die eigenen, Kind oder unbekannt nichts. Eingabe: p_chat_id (Text).
--   Rueckgabe wie fn_bank_todo_group. Schreibt nichts. Tests: tests/db/finance/test_fn_bank_todos.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_groups(p_chat_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_s jsonb;
BEGIN
    IF NOT core.fn_chat_id_numeric(p_chat_id) THEN RETURN '[]'::jsonb; END IF;
    v_s := agent.fn_resolve_sender(p_chat_id::bigint);
    IF v_s->>'role' IS NULL OR v_s->>'role' NOT IN ('owner', 'partner') THEN RETURN '[]'::jsonb; END IF;
    RETURN finance.fn_bank_todo_group(COALESCE((
        SELECT jsonb_agg(i)
          FROM finance.bank_todos t
          CROSS JOIN LATERAL finance.fn_bank_todo_item(t.id) i
         WHERE t.status = 'open' AND finance.fn_bank_todo_visible(t.id)
           AND (v_s->>'role' = 'owner' OR i->>'holder_person_id' = v_s->>'person_id')), '[]'::jsonb));
END $$;

-- ============================================================
-- fn_bank_todo_backfill (WRITE) -- holt Bank-Punkte aus Uebergabe-Aufgaben von vor dem Update einmalig nach
--   Einmal-Merker in core.notification_state. Treffer: created_at des Wurzel-Glieds = closed_at einer done-Aufgabe, eigene
--   Kette lief nie, Kette hat noch keinen Punkt in irgendeinem Status. fn_recurring_never_ran bewusst nicht: Sie schaut
--   auch auf andere Ketten derselben Strecke. Rueckgabe: void.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_backfill()
RETURNS void LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    IF NOT core.fn_should_notify('finance:bank_todo', '__backfill__') THEN RETURN; END IF;
    INSERT INTO finance.bank_todos (head_id, event, source)
    SELECT h.head, 'setup', 'backfill'
      FROM (SELECT DISTINCT finance.fn_recurring_lineage_head(id) AS head FROM finance.recurring_payments) h
     WHERE NOT EXISTS (SELECT 1 FROM finance.bank_todos t WHERE t.head_id = h.head)
       AND finance.fn_bank_setup_kind(h.head) IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.head)))
       AND (SELECT min(r.created_at) FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(h.head)))
           IN (SELECT core.fn_handoff_done_stamps('finance'));
END $$;

-- ============================================================
-- fn_bank_todo_in_handoff (READ) -- stammt dieser Bank-Punkt aus einem abgeschlossenen Eintragen?
--   Ja: Vormerkung erledigt (handoff_task_id, core.fn_handoff_done_ids), nachgeholt (source backfill) oder Altbestand ohne
--   Verweis mit dem Zeitstempel einer erledigten Vormerkung (Write und Abschluss in einer Transaktion, core.fn_handoff_done_stamps).
--   Eingabe: p_id. Rueckgabe boolean. plpgsql: die core-fns liegen in einem anderen Paket.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_in_handoff(p_id int)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM finance.bank_todos t WHERE t.id = p_id AND (
        t.source = 'backfill'
        OR t.handoff_task_id IN (SELECT core.fn_handoff_done_ids('finance'))
        OR (t.handoff_task_id IS NULL AND t.created_at IN (SELECT core.fn_handoff_done_stamps('finance')))));
END $$;

-- ============================================================
-- fn_bank_todo_round (READ) -- welche Nachricht zu diesem offenen Bank-Punkt heute dran waere; NULL = keine
--   0 = die erste, 20 Stunden nach dem Anlegen (danach bis zum ersten Abstand aus finance.bank_todo_nudge_days); 1 und 2 = nachgefragt ab den
--   Tagen aus fn_bank_todo_ask_days (beide faellig -> nur die spaetere, stop nie). Ob sie schon hinausging, sagt der Merker.
--   Eingabe: p_id, p_on. Tests: tests/db/finance/test_fn_bank_todos.sql, tests/db/finance/test_fn_bank_todo_nudge.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_round(p_id int, p_on date DEFAULT core.fn_today())
RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE
    t     finance.bank_todos%ROWTYPE;
    v_ask date[] := finance.fn_bank_todo_ask_days(p_id);
BEGIN
    SELECT * INTO t FROM finance.bank_todos WHERE id = p_id;
    IF t.first_sent_at IS NULL THEN
        RETURN CASE WHEN now() - t.created_at >= interval '20 hours' THEN 0 END;
    END IF;
    RETURN CASE WHEN p_on >= v_ask[2] THEN 2 WHEN p_on >= v_ask[1] THEN 1
                WHEN p_on - core.fn_today(t.first_sent_at) < split_part(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',', 1)::int THEN 0 END;
END $$;

-- ============================================================
-- fn_bank_todo_morning (WRITE, Merker) -- Bank-Auftraege, die heute in die Morgen-Nachricht einer Person gehoeren
--   Eine Sache je sichtbarer Gruppe (fn_bank_todo_groups), sobald ein Punkt darin dran ist (fn_bank_todo_due); die uebrigen noch nie
--   gemeldeten Punkte stehen mit in der Nachricht und gelten damit als gemeldet. Ein neuer Auftrag zeigt die Gruppe sofort; nachgefragt wird
--   fruehestens nach dem ersten Abstand aus finance.bank_todo_nudge_days seit der letzten Nachricht dazu: bis dahin zurueckgehalten, nicht
--   gestrichen. Nur die erste Nachfrage wartet nicht ueber ihren spaetesten Tag kurz vor „Gilt ab“ hinaus. Wird nachgefragt, zaehlt das auch fuer die
--   mitgezeigten Punkte, deren Runde vor Ablauf dieses Abstands kaeme.
--   Schalter remind_bank_todo (Owner) bzw. remind_bank_todo_person (partner); wer heute nicht darf, verliert nichts.
--   Merker 'finance:bank_todo', Key <id>:r<runde>:owner|<person_id>, reserviert mit core.fn_morning_reserve. Setzt first_sent_at.
--   p: {person_id, chat_id, role}; p_on. Rueckgabe: [{key 'bank_todo:<first_id>', latches}]. Den Wortlaut baut fn_bank_todo_reply.
--   Tests: tests/db/finance/test_fn_bank_todos.sql, tests/db/finance/test_fn_morning_due.sql, tests/db/finance/test_fn_bank_todo_nudge.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_morning(p jsonb, p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    c_src   CONSTANT text := 'finance:bank_todo';
    v_owner boolean := COALESCE(p->>'role' = 'owner', false);
    v_out   jsonb := '[]'::jsonb;
    v_latch jsonb;
    v_ids   int[];
    v_due   int[];
    v_who   text := CASE WHEN COALESCE(p->>'role' = 'owner', false) THEN 'owner' ELSE p->>'person_id' END;
    v_gap   int := split_part(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',', 1)::int;
    v_nudge boolean;
    v_key   text;
    g       jsonb;
    r       record;
BEGIN
    PERFORM finance.fn_bank_todo_backfill();
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    IF NOT core.fn_reminder_allowed(CASE WHEN v_owner THEN 'remind_bank_todo' ELSE 'remind_bank_todo_person' END,
                                    CASE WHEN v_owner THEN NULL ELSE p->>'person_id' END) THEN
        RETURN v_out;
    END IF;
    FOR g IN SELECT e FROM jsonb_array_elements(finance.fn_bank_todo_groups(p->>'chat_id')) e LOOP
        v_ids := ARRAY(SELECT (i->>'id')::int FROM jsonb_array_elements(g->'items') i);
        v_latch := '[]'::jsonb; v_due := '{}'; v_nudge := false;
        FOR r IN SELECT d.id, d.round, d.held FROM finance.fn_bank_todo_due(v_ids, v_who, p_on) d LOOP
            v_key := r.id || ':r' || r.round || ':' || v_who;
            IF (NOT r.held OR v_latch <> '[]'::jsonb) AND core.fn_morning_reserve(c_src, v_key) THEN
                v_latch := v_latch || jsonb_build_object('source', c_src, 'key', v_key);
                v_due := v_due || r.id; v_nudge := v_nudge OR r.round > 0;
            END IF;
        END LOOP;
        CONTINUE WHEN v_latch = '[]'::jsonb;
        FOR r IN SELECT x.id, x.round FROM (SELECT b.id, CASE WHEN b.first_sent_at IS NULL THEN 0 WHEN v_nudge THEN finance.fn_bank_todo_round(b.id, p_on + v_gap - 1) END AS round
                                              FROM finance.bank_todos b WHERE b.id = ANY (v_ids) AND b.id <> ALL (v_due)) x WHERE x.round IS NOT NULL ORDER BY x.id LOOP
            v_key := r.id || ':r' || r.round || ':' || v_who;
            IF core.fn_morning_reserve(c_src, v_key) THEN
                v_latch := v_latch || jsonb_build_object('source', c_src, 'key', v_key);
            END IF;
        END LOOP;
        UPDATE finance.bank_todos SET first_sent_at = now() WHERE id = ANY (v_ids) AND first_sent_at IS NULL;
        v_out := v_out || jsonb_build_object('key', 'bank_todo:' || (g->>'first_id'), 'latches', v_latch);
    END LOOP;
    RETURN v_out;
END $$;

-- ============================================================
-- fn_bank_todo_claim (WRITE, Merker) -- die Bank-Liste am Ende des Eintragens: noch nie gemeldete Punkte aus der Uebergabe
--   (fn_bank_todo_in_handoff) oder nachgeholte, nur fuer den Owner (die Abfolge sendet in seinen Chat; das Mitglied bekommt seine in der
--   Morgen-Nachricht). Merker wie fn_bank_todo_morning (Runde 0), 30 Minuten beansprucht; fest schreibt sie der Dienst nach dem Senden (ingress/menus/rollout.ts).
--   Eingabe: p_on (default heute). Rueckgabe: {groups, latches} | NULL, wenn nichts dran ist. Setzt first_sent_at.
--   Tests: tests/db/finance/test_fn_bank_todos.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_claim(p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    c_src   CONSTANT text := 'finance:bank_todo';
    v_first int := split_part(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',', 1)::int;
    v_items jsonb := '[]'::jsonb;
    v_latch jsonb := '[]'::jsonb;
    t       finance.bank_todos%ROWTYPE;
    v_item  jsonb;
    v_key   text;
BEGIN
    PERFORM finance.fn_bank_todo_backfill();
    IF NOT core.fn_reminder_allowed('remind_bank_todo', NULL) THEN RETURN NULL; END IF;
    FOR t IN SELECT * FROM finance.bank_todos WHERE status = 'open' ORDER BY id LOOP
        CONTINUE WHEN NOT finance.fn_bank_todo_visible(t.id) OR NOT finance.fn_bank_todo_in_handoff(t.id)
                   OR p_on - t.first_sent_at::date >= v_first;
        v_key := t.id || ':r0:owner';
        IF core.fn_should_notify(c_src, v_key, interval '30 minutes') THEN
            v_item := finance.fn_bank_todo_item(t.id);
            v_items := v_items || CASE WHEN v_item->>'holder_role' = 'owner' THEN jsonb_set(v_item, '{holder_name}', 'null') ELSE v_item END;
            v_latch := v_latch || jsonb_build_object('source', c_src, 'key', v_key);
            UPDATE finance.bank_todos SET first_sent_at = now() WHERE id = t.id AND first_sent_at IS NULL;
        END IF;
    END LOOP;
    IF v_items = '[]'::jsonb THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('groups', finance.fn_bank_todo_group(v_items), 'latches', v_latch);
END $$;
