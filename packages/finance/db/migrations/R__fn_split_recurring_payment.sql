-- ============================================================
-- fn_split_recurring_payment (INTERNAL HELPER — not tool-facing)
--   Der eine history-erhaltende Validity-Split einer recurring_payment. Gerufen von
--   fn_set_recurring_payment, fn_set_savings_plan, fn_change_owned_recurring und fn_apply_bank_statement (Plan-Anpassung).
--   Alte Zeile endet zum Stichtag (valid_to = p_eff_from, exklusiv); neue Zeile gilt ab p_eff_from und erbt
--   von der alten: account_id, target_account_id (Transfer bleibt Transfer), status (pausiert bleibt
--   pausiert), das bisherige Ende (wenn kein neues), den Rhythmus-Anker first_payment_date (bei gleicher
--   Kadenz; sonst Neu-Anker = erster Termin ab Stichtag, fn_schedule_first_occurrence). Vorkommen vor valid_from blendet fn_recurring_due_open aus ->
--   am Stichtag ist nie alte und neue Rate faellig.
--   Positionale Args (fn-intern): p_amount signed (NULL = alter Betrag), p_interval/p_unit/p_dom/p_name/p_notes
--   (NULL = alter Wert), p_valid_to = neues Ende exklusiv gespeichert (Aufrufer rechnet die inklusive
--   Nutzer-Eingabe +1 Tag um; NULL = altes Ende).
--   Vorgaenger-Kette: die neue Zeile traegt predecessor_id = alte Zeile; alle Besitzer
--   (Kredit/Sparplan/Sparziel/Versicherung/Vorsorge) zeigen danach auf die neue Zeile (fn_repoint_recurring_owners,
--   Kopf-Regel). Alte Vorkommen vor dem Stichtag bleiben auf der alten Zeile und werden ueber
--   fn_recurring_lineage weiter ihrem Besitzer zugeordnet.
--   Korrigierbar (kein Write) -> {ok:false, reason, ...}: Stichtag nicht nach valid_from (current_valid_from); alte Zeile
--   vor dem Stichtag schon beendet (last_valid_day); Stichtag nicht nach der letzten gebuchten/uebersprungenen Rate
--   (last_booked; sonst gaelten Vorkommen doppelt; "gebucht" keyt auf die Faelligkeit recurring_due_date, nicht aufs
--   Buchungsdatum); neues Ende nicht nach dem Stichtag; neuer Buchungstag laege vor dem Start der Zeile (code
--   day_before_start, current_valid_from); neuer Buchungstag, aber bis zum Ende der Zeile kein alter Termin mehr offen (code
--   no_payment_left, last_valid_day): die Rate dieses Monats kaeme sonst ein zweites Mal. Mit spaeterem Ende p_valid_to beginnt die
--   neue Zeile dann erst im Folgemonat (fn_recurring_day_start), die alte reicht bis dahin. RAISE nur bei unbekannter p_rp_id.
--   executed_by (Nutzerangabe: Dauerauftrag bei der Bank oder selbst ueberwiesen, NULL = nicht angegeben) und paused_since
--   (Pausenbeginn) erbt die neue Zeile.
--   Feste Monatstage p_days (optional, letzter Parameter): NULL = von der alten Zeile erben, solange die Einheit
--   'month' bleibt und kein neuer Einzeltag p_dom kommt; '{}' = leeren; sonst die neuen Tage (der Einzeltag wird
--   dann NULL, CHECK finance_rp_schedule_days_chk). Andere Tage = Kadenzwechsel -> Neu-Anker am Stichtag.
--   Neuer Buchungstag p_dom (Monats-Rhythmus): Stichtag und Ende kommen aus fn_recurring_day_shift ab p_eff_from (jeder Monat
--   behaelt genau einen Termin), ein neues Ende p_valid_to gilt woertlich.
--   RUECKGABE: {ok:true, recurring_payment_id} (neue Zeile).
-- ============================================================

-- ============================================================
-- fn_recurring_day_shift (READ HELPER, STABLE) -- Grenzen einer reinen Buchungstag-Verschiebung
--   Der Termin jedes Monats wandert auf den neuen Tag p_dom, keiner faellt weg, keiner kommt dazu. Nur Monats-Rhythmus ohne feste
--   Monatstage und mit geaendertem Tag (gespeichert NULL = Tag des Ankers); sonst keine Zeile (Aufrufer bleibt beim alten Weg).
--   n_old = erster alter Termin >= p_from (und >= valid_from/Anker, < valid_to); n_new = neuer Tag im selben Monat.
--   start_date = LEAST(n_old, n_new): der eine Tag, an dem die alten Termine enden und die neuen beginnen koennen (der Vormonat
--   liegt auf beiden Tagen davor). new_anchor = n_new (Rhythmus-Anker der Zeile mit dem neuen Tag; liegt im Raster der Kadenz).
--   valid_to (exklusiv): letzter alter Termin e_old vor dem Ende -> neuer Tag im selben Monat e_new; e_new + 1, wenn e_new sonst
--   hinter dem Ende laege oder der naechste neue Termin noch davor (Rate fiele weg / kaeme dazu); sonst das alte Ende. NULL = offen.
--   Ein Glied mit Nachfolger behaelt sein Ende (die Grenze gehoert der Kette).
--   Eingabe: p_rp_id, p_from, p_dom. Rueckgabe: TABLE(start_date, new_anchor, valid_to); keine Zeile ohne Verschiebung oder Termin.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_day_shift(p_rp_id int, p_from date, p_dom smallint)
RETURNS TABLE(start_date date, new_anchor date, valid_to date) LANGUAGE sql STABLE AS $$
    WITH r AS (
        SELECT rp.*, GREATEST(COALESCE(p_from, rp.valid_from), rp.valid_from) AS s,
               GREATEST(COALESCE(rp.schedule_interval, 1), 1) AS n,
               EXISTS (SELECT 1 FROM finance.recurring_payments sx WHERE sx.predecessor_id = rp.id) AS has_successor
        FROM finance.recurring_payments rp
        WHERE rp.id = p_rp_id AND rp.schedule_unit = 'month' AND rp.schedule_days_of_month IS NULL
          AND p_dom IS NOT NULL
          AND p_dom IS DISTINCT FROM COALESCE(rp.schedule_day_of_month, extract(day FROM rp.first_payment_date)::smallint)
    ), o AS (
        SELECT r.*,
               (SELECT min(x.d) FROM finance.fn_schedule_occurrences(r.first_payment_date, r.n, 'month',
                    r.schedule_day_of_month, NULL, r.s,
                    LEAST(COALESCE(r.valid_to - 1, 'infinity'::date), GREATEST(r.s, r.first_payment_date) + (r.n * 31 + 31))) x(d)) AS n_old,
               (SELECT max(x.d) FROM finance.fn_schedule_occurrences(r.first_payment_date, r.n, 'month',
                    r.schedule_day_of_month, NULL, r.s, r.valid_to - 1) x(d)) AS e_old
        FROM r
    ), m AS (
        SELECT o.*,
               finance.fn_schedule_first_occurrence(date_trunc('month', o.n_old)::date, 1, 'month', p_dom, NULL) AS n_new,
               finance.fn_schedule_first_occurrence(date_trunc('month', o.e_old)::date, 1, 'month', p_dom, NULL) AS e_new,
               finance.fn_schedule_first_occurrence((date_trunc('month', o.e_old) + make_interval(months => o.n))::date,
                                                    1, 'month', p_dom, NULL) AS e_next
        FROM o WHERE o.n_old IS NOT NULL
    )
    SELECT LEAST(m.n_old, m.n_new), m.n_new,
           CASE WHEN m.valid_to IS NULL OR m.e_old IS NULL OR m.has_successor THEN m.valid_to
                WHEN m.e_new >= m.valid_to OR m.e_next < m.valid_to THEN m.e_new + 1
                ELSE m.valid_to END
    FROM m;
$$;

-- ============================================================
-- fn_recurring_day_start (READ HELPER, STABLE) -- fruehester Beginn eines Glieds, dessen Termine nicht an die alten anschliessen
--   Fuer Neustart, Fortsetzen mit neuem Tag und ein verlaengertes Ende mit neuem Tag: Jeder Monat bekommt hoechstens eine Rate, also
--   GREATEST(p_from, Erster des Monats nach der letzten Rate); ausserhalb des Monats-Rhythmus der Tag nach ihr. Letzte Rate = letzter
--   erledigter Termin der Kette oder letzter Termin vor p_from, der schon faellig war. Termine aus der Pause (ab paused_since; ohne
--   Angabe alle nach dem letzten erledigten) zaehlen nicht, sie werden nie gezahlt. Vor dem Fortsetzen rufen: danach stehen sie in
--   recurring_payment_skips und zaehlten als erledigt.
--   Eingabe: p_rp_id (beliebiges Glied), p_from. Rueckgabe: date.
--   Tests: tests/db/finance/test_prop_reactivate_vs_preview.sql (A5), test_fn_set_recurring_payment_day_shift.sql (TEST 23)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_day_start(p_rp_id int, p_from date)
RETURNS date LANGUAGE sql STABLE AS $$
    WITH done AS (SELECT finance.fn_recurring_last_done(p_rp_id) AS d),
    last_due AS (
        SELECT GREATEST((SELECT done.d FROM done), max(o.d)) AS d
          FROM finance.recurring_payments r
          CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month,
              r.schedule_days_of_month, r.valid_from, LEAST(p_from, r.valid_to) - 1) o(d)
         WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
           AND (r.status = 'active' OR o.d < COALESCE(r.paused_since, (SELECT done.d FROM done) + 1))
    )
    SELECT GREATEST(p_from, CASE WHEN r.schedule_unit = 'month' AND r.schedule_days_of_month IS NULL
                                 THEN (date_trunc('month', l.d) + interval '1 month')::date ELSE l.d + 1 END)
      FROM last_due l CROSS JOIN finance.recurring_payments r WHERE r.id = p_rp_id;
$$;

-- ============================================================
-- fn_recurring_first_due (READ HELPER, STABLE) -- erster noch nicht erledigter Termin einer Zeile
--   Erster Rasterpunkt dieser Zeile (nicht des Ketten-Kopfs, anders als fn_recurring_next_due) mit
--   d >= max(valid_from, juengster erledigter Termin der Kette + 1) und d < valid_to; ohne Heute-Grenze (ein ueberfaelliger
--   offener Termin ist der erste). Post-State der Aenderungs-fns: ab welchem Termin die neuen Bedingungen gelten.
--   Eingabe: p_rp_id. Rueckgabe: date; NULL bei nicht aktiver Zeile (pausiert: nichts faellig) oder wenn im Suchfenster
--   (zwei Perioden + ein Monat) kein Termin liegt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_first_due(p_rp_id int)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT min(o.d)
      FROM finance.recurring_payments r
     CROSS JOIN LATERAL finance.fn_recurring_link_dates(r.id, GREATEST(r.first_payment_date, finance.fn_recurring_last_done(r.id) + 1)) o(d)
     WHERE r.id = p_rp_id AND r.status = 'active';
$$;

-- ============================================================
-- fn_recurring_reanchor_day (INTERNAL HELPER, WRITE) -- Buchungstag in place, solange noch nichts erledigt/faellig war
--   Fuer fn_set_recurring_payment und fn_change_owned_recurring (In-place-Zweig): setzt first_payment_date = new_anchor und
--   valid_from = LEAST(valid_from, start_date) aus fn_recurring_day_shift, Ende abgebildet. Untergrenzen des Starts:
--   Eroeffnungssaldo beider Konten (ein Termin davor steckt schon im Saldo, fn_recurring_valid_from) und der letzte Termin eines
--   Vorgaenger-Glieds; dessen Ende folgt einem frueheren Start (Kette ohne Ueberlappung). schedule_day_of_month setzt der Aufrufer.
--   Eingabe: p_rp_id, p_dom. Rueckgabe: true, wenn verschoben (sonst nichts geschrieben).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_reanchor_day(p_rp_id int, p_dom smallint)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    v_row   finance.recurring_payments%ROWTYPE;
    v_shift RECORD;
    v_vf    DATE;
BEGIN
    SELECT * INTO v_row FROM finance.recurring_payments WHERE id = p_rp_id FOR UPDATE;
    SELECT * INTO v_shift FROM finance.fn_recurring_day_shift(p_rp_id, v_row.valid_from, p_dom);
    IF v_shift.start_date IS NULL THEN
        RETURN false;
    END IF;
    v_vf := LEAST(v_row.valid_from, v_shift.start_date);
    v_vf := GREATEST(finance.fn_recurring_valid_from(v_row.account_id, v_vf),
                     finance.fn_recurring_valid_from(v_row.target_account_id, v_vf));   -- NULL-Konto -> v_vf
    SELECT GREATEST(v_vf, max(o.d) + 1) INTO v_vf   -- Aggregat: auch ohne Vorgaenger genau eine Zeile, GREATEST ignoriert NULL
    FROM finance.recurring_payments pr
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(pr.first_payment_date, pr.schedule_interval, pr.schedule_unit,
        pr.schedule_day_of_month, pr.schedule_days_of_month, pr.valid_from, pr.valid_to - 1) o(d)
    WHERE pr.id = v_row.predecessor_id;
    UPDATE finance.recurring_payments SET valid_to = v_vf
     WHERE id = v_row.predecessor_id AND valid_to = v_row.valid_from AND v_vf < v_row.valid_from;
    UPDATE finance.recurring_payments
       SET valid_from = v_vf, first_payment_date = v_shift.new_anchor, valid_to = v_shift.valid_to
     WHERE id = p_rp_id;
    RETURN true;
END;
$$;

-- ============================================================
-- fn_schedule_first_from (READ HELPER, IMMUTABLE) -- erster Termin eines Rhythmus ab p_from (und ab dem Anker), ohne Blick auf ein Ende
--   Fuer die Ablehnung „Ende vor dem ersten Termin“ beim Anlegen und Aendern. Suchfenster zwei Perioden und ein Monat.
--   Eingabe wie fn_schedule_occurrences. Rueckgabe: date.
--   Tests: tests/db/finance/test_fn_create_recurring_payment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_schedule_first_from(
    p_anchor date, p_interval int, p_unit finance.schedule_unit, p_dom smallint, p_days smallint[], p_from date
) RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT min(o.d) FROM finance.fn_schedule_occurrences(p_anchor, p_interval, p_unit, p_dom, p_days, p_from,
        GREATEST(p_from, p_anchor) + (ceil(finance.fn_period_months(p_interval, p_unit) * 2 * 31)::int + 31)) o(d);
$$;

-- ============================================================
-- fn_recurring_end_reject (READ HELPER, IMMUTABLE) -- Ablehnung „Ende vor dem ersten Termin“: die Zahlung waere nie faellig
--   Eingabe: p_first (erster Termin), p_to (Ende exklusiv, NULL = offen). Rueckgabe: {ok:false, code:'end_before_first_payment',
--   reason, first_payment} oder NULL. Gerufen von fn_create_recurring_payment, fn_create_recurring_transfer, fn_set_recurring_payment.
--   Tests: tests/db/finance/test_fn_create_recurring_payment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_end_reject(p_first date, p_to date)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_to <= p_first THEN jsonb_build_object('ok', false, 'code', 'end_before_first_payment', 'first_payment', p_first,
        'reason', 'The first payment is on ' || p_first || ', so with the last valid day ' || (p_to - 1) || ' nothing would ever be paid. '
               || 'Ask for a later end date or an earlier first payment. If an existing payment is called off before it starts, delete it instead.') END;
$$;

-- ============================================================
-- fn_recurring_day_reject (READ HELPER, STABLE) -- Ablehnung „neuer Tag ohne Monats-Rhythmus“: das Raster liest ihn nur bei month
--   Derselbe Tag geht durch (gespeicherter Tag, sonst Tag des Ankers).
--   Eingabe: p_rp_id, p_dom. Rueckgabe: {ok:false, code:'day_not_monthly', reason} oder NULL.
--   Gerufen von fn_set_recurring_payment und fn_change_owned_recurring (dort nur bei gleichem Rhythmus).
--   Tests: tests/db/finance/test_fn_set_recurring_payment_day_shift.sql, test_fn_change_owned_recurring_day_shift.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_day_reject(p_rp_id int, p_dom smallint)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('ok', false, 'code', 'day_not_monthly',
        'reason', 'A debit day can only be changed for a monthly payment; this one runs every '
               || CASE WHEN r.schedule_interval > 1 THEN r.schedule_interval || ' ' || r.schedule_unit || 's' ELSE r.schedule_unit::text END
               || ' and keeps the rhythm of its first payment (' || r.first_payment_date || '). Nothing was changed.')
      FROM finance.recurring_payments r
     WHERE r.id = p_rp_id AND r.schedule_unit <> 'month'
       AND p_dom IS DISTINCT FROM COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date)::smallint) AND p_dom IS NOT NULL;
$$;

DROP FUNCTION IF EXISTS finance.fn_split_recurring_payment(int, date, numeric, smallint, finance.schedule_unit, smallint, text, text, date);
CREATE OR REPLACE FUNCTION finance.fn_split_recurring_payment(
    p_rp_id     int,
    p_eff_from  date,
    p_amount    numeric,
    p_interval  smallint,
    p_unit      finance.schedule_unit,
    p_dom       smallint,
    p_name      text,
    p_notes     text,
    p_valid_to  date,
    p_days      smallint[] DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_old      finance.recurring_payments%ROWTYPE;
    v_last     DATE;
    v_interval SMALLINT;
    v_unit     finance.schedule_unit;
    v_days     SMALLINT[];
    v_dom      SMALLINT;
    v_new_id   INT;
    v_shift    RECORD;
    v_moves    BOOLEAN := false;   -- der neue Tag verlegt mindestens einen Termin
    v_anchor   DATE;      -- Anker der neuen Zeile bei reiner Tag-Verschiebung (fn_recurring_day_shift)
BEGIN
    SELECT * INTO v_old FROM finance.recurring_payments WHERE id = p_rp_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Recurring payment % not found.', p_rp_id;
    END IF;
    -- Neuer Buchungstag ohne Kadenzwechsel: Stichtag/Ende so, dass jeder Monat genau einen Termin behaelt (vor den Guards)
    -- Nicht bei p_days ('{}' inklusive: Kadenzwechsel mit Depot-Kalender, der Aufrufer nennt den Stichtag selbst); die reine
    -- Tag-Verlegung eines Sparplans uebergibt NULL und laeuft so ueber diesen Helfer (test_fn_set_savings_plan_day_shift_later)
    IF p_days IS NULL
       AND (p_unit IS NULL OR p_unit = v_old.schedule_unit)
       AND (p_interval IS NULL OR p_interval = v_old.schedule_interval) THEN
        SELECT * INTO v_shift FROM finance.fn_recurring_day_shift(p_rp_id, p_eff_from, p_dom);
        IF v_shift.start_date IS NOT NULL THEN
            -- Der neue Tag laege im ersten Monat vor dem Beginn dieser Zeile: dann gibt es noch keinen alten Termin zu
            -- trennen -> erst den Tag allein (in place), dann den Rest
            IF v_shift.start_date <= v_old.valid_from THEN
                RETURN jsonb_build_object('ok', false, 'code', 'day_before_start',
                    'reason', 'With the new debit day the first payment would be on ' || v_shift.new_anchor
                           || ', before this entry starts (' || v_old.valid_from || '). Change the debit day alone first, '
                           || 'then the other terms.',
                    'current_valid_from', v_old.valid_from);
            END IF;
            p_eff_from := v_shift.start_date;
            p_valid_to := COALESCE(p_valid_to, v_shift.valid_to);
            v_anchor   := v_shift.new_anchor;
            v_moves    := true;
        END IF;
    END IF;

    IF p_eff_from <= v_old.valid_from THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Effective date (' || p_eff_from || ') must be after the current entry valid_from (' || v_old.valid_from || ').',
            'current_valid_from', v_old.valid_from);
    END IF;
    IF v_old.valid_to IS NOT NULL AND v_old.valid_to <= p_eff_from THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This payment already ended (last valid day ' || (v_old.valid_to - 1)
                   || ') before the effective date ' || p_eff_from || '; create a new payment instead.',
            'last_valid_day', v_old.valid_to - 1);
    END IF;
    IF p_days IS NULL AND p_dom IS NOT NULL AND NOT v_moves AND v_old.valid_to IS NOT NULL
       AND v_old.schedule_unit = 'month' AND v_old.schedule_days_of_month IS NULL
       AND COALESCE(p_unit, v_old.schedule_unit) = v_old.schedule_unit AND COALESCE(p_interval, v_old.schedule_interval) = v_old.schedule_interval
       AND p_dom IS DISTINCT FROM COALESCE(v_old.schedule_day_of_month, extract(day FROM v_old.first_payment_date)::smallint) THEN
        IF COALESCE(p_valid_to <= v_old.valid_to, true) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'no_payment_left',
                'reason', 'No payment is left on or after ' || p_eff_from || ' before this payment ends (last valid day ' || (v_old.valid_to - 1)
                       || '), so a new debit day would only add a second payment in the same month. Nothing was changed.',
                'last_valid_day', v_old.valid_to - 1);
        END IF;
        p_eff_from := finance.fn_recurring_day_start(p_rp_id, p_eff_from);
    END IF;

    SELECT max(d) INTO v_last FROM (
        SELECT max(recurring_due_date) AS d FROM finance.transactions WHERE recurring_payment_id = p_rp_id
        UNION ALL
        SELECT max(due_date) FROM finance.recurring_payment_skips WHERE recurring_payment_id = p_rp_id
    ) x;
    IF v_last IS NOT NULL AND p_eff_from <= v_last THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The payment due on ' || v_last || ' is already booked or skipped at the old terms; '
                   || 'choose an effective date after ' || v_last || '.',
            'last_booked', v_last);
    END IF;

    IF p_valid_to IS NOT NULL AND p_valid_to <= p_eff_from THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The end date (last valid day ' || (p_valid_to - 1) || ') must not be before the effective date '
                   || p_eff_from || '.');
    END IF;

    v_interval := COALESCE(p_interval, v_old.schedule_interval);
    v_unit     := COALESCE(p_unit, v_old.schedule_unit);
    -- Feste Monatstage: neue Liste > geerbte (nur bei month ohne neuen Einzeltag) ; Tage und Einzeltag schliessen sich aus
    v_days := CASE WHEN v_unit <> 'month' THEN NULL
                   WHEN p_days IS NOT NULL THEN NULLIF(p_days, '{}')
                   WHEN p_dom IS NOT NULL THEN NULL
                   ELSE v_old.schedule_days_of_month END;
    v_dom  := CASE WHEN v_days IS NOT NULL THEN NULL ELSE COALESCE(p_dom, v_old.schedule_day_of_month) END;

    UPDATE finance.recurring_payments SET valid_to = p_eff_from WHERE id = p_rp_id;

    v_new_id := finance.fn_add_recurring_payment(
        v_old.account_id,
        COALESCE(p_amount, v_old.amount),
        COALESCE(NULLIF(p_name, ''), v_old.name),
        v_interval,
        v_unit,
        v_dom,
        CASE WHEN v_interval = v_old.schedule_interval AND v_unit = v_old.schedule_unit
                  AND v_days IS NOT DISTINCT FROM v_old.schedule_days_of_month
             THEN COALESCE(v_anchor, v_old.first_payment_date)
             ELSE finance.fn_schedule_first_occurrence(p_eff_from, v_interval, v_unit, v_dom, v_days) END,
        p_eff_from,
        COALESCE(p_valid_to, v_old.valid_to),
        v_old.status,
        COALESCE(NULLIF(p_notes, ''), v_old.notes));

    -- Transfer bleibt Transfer + Vorgaenger-Link + feste Monatstage (fn_add_recurring_payment-Signatur bewusst
    -- unveraendert; No-Self-Transfer- und Tage-CHECK sind zeilenweise und durch die geerbten Werte erfuellt).
    UPDATE finance.recurring_payments
    SET target_account_id = v_old.target_account_id, predecessor_id = p_rp_id, schedule_days_of_month = v_days,
        executed_by = v_old.executed_by,   -- Nutzerangabe zum Uebertrag erben (CHECK: nur mit Ziel-Konto, oben mitgesetzt)
        paused_since = v_old.paused_since
    WHERE id = v_new_id;
    PERFORM finance.fn_repoint_recurring_owners(p_rp_id, v_new_id);

    RETURN jsonb_build_object('ok', true, 'recurring_payment_id', v_new_id);
END;
$$;

-- ============================================================
-- fn_recurring_day_past (READ HELPER, STABLE) -- Sperre: neuer Tag vor der ersten Zahlung, der in ihrem Monat schon vorbei ist
--   An Ort und Stelle verlegt waere die erste Zahlung sofort ueberfaellig. Es gibt noch nichts Gebuchtes, darum reicht neu anlegen.
--   Gilt nicht, wenn ein Tag nach dem Beginn genannt ist: Dann bleibt die erste Zahlung, wie sie ist.
--   Eingabe: p_rp_id, p_dom, p_from (genannter Tag, NULL = keiner). Rueckgabe: {ok:false, code:'day_in_past', reason, next_possible_date} | NULL.
--   Gerufen von fn_set_recurring_payment. Tests: tests/db/finance/test_fn_set_recurring_payment_before_start.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_day_past(p_rp_id int, p_dom smallint, p_from date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_next DATE := finance.fn_schedule_first_occurrence(core.fn_today(), 1, 'month', p_dom, NULL);
BEGIN
    RETURN (SELECT jsonb_build_object('ok', false, 'code', 'day_in_past', 'next_possible_date', v_next,
                'reason', 'Nothing was changed: the first payment is planned for ' || r.first_payment_date || ', and the new day of that month is already over. '
                       || 'Nothing is booked yet, so offer to delete this payment and create it again with the first payment on ' || v_next || '.')
              FROM finance.recurring_payments r
             WHERE r.id = p_rp_id AND r.predecessor_id IS NULL AND COALESCE(p_from <= r.valid_from, true) AND r.schedule_unit = 'month' AND r.valid_from >= core.fn_today() AND finance.fn_recurring_last_done(r.id) IS NULL
               AND (SELECT s.new_anchor FROM finance.fn_recurring_day_shift(r.id, r.valid_from, p_dom) s) < core.fn_today());
END;
$$;

-- ============================================================
-- fn_recurring_day_from (READ HELPER, STABLE) -- ab wann ein neuer Tag geteilt wird, ohne rueckwirkend faellig zu werden
--   Liegt der neue Tag im Monat des naechsten alten Termins schon vor heute, behaelt dieser Monat den alten Termin und der neue Tag gilt ab
--   dem Folgemonat. Sonst p_from unveraendert (auch ohne neuen Tag).
--   Eingabe: p_rp_id, p_from, p_dom (NULL = kein neuer Tag). Rueckgabe: date.
--   Gerufen von fn_set_recurring_payment. Tests: tests/db/finance/test_fn_set_recurring_payment_before_start.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_day_from(p_rp_id int, p_from date, p_dom smallint)
RETURNS date LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_new DATE;
BEGIN
    SELECT s.new_anchor INTO v_new FROM finance.fn_recurring_day_shift(p_rp_id, p_from, p_dom) s;
    RETURN CASE WHEN v_new < core.fn_today() THEN GREATEST(p_from, (date_trunc('month', v_new) + interval '1 month')::date) ELSE p_from END;
END;
$$;

-- ============================================================
-- fn_recurring_same_terms (READ HELPER, STABLE) -- haben zwei Glieder einer Kette denselben Betrag und dieselben Termine?
--   Verglichen werden Betrag, Rhythmus und die Termine der naechsten drei Perioden ab dem Beginn des ersten Glieds.
--   Eingabe: p_rp_id (Glied, dessen Beginn zaehlt), p_other_id. Rueckgabe: boolean.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_same_terms(p_rp_id int, p_other_id int)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT a.amount = b.amount AND a.schedule_interval = b.schedule_interval AND a.schedule_unit = b.schedule_unit
                   AND ARRAY(SELECT finance.fn_schedule_occurrences(a.first_payment_date, a.schedule_interval, a.schedule_unit, a.schedule_day_of_month, a.schedule_days_of_month, a.valid_from, w.until))
                       = ARRAY(SELECT finance.fn_schedule_occurrences(b.first_payment_date, b.schedule_interval, b.schedule_unit, b.schedule_day_of_month, b.schedule_days_of_month, a.valid_from, w.until))
              FROM finance.recurring_payments a, finance.recurring_payments b,
                   LATERAL (SELECT (a.valid_from + 3 * a.schedule_interval * ('1 ' || a.schedule_unit)::interval)::date AS until) w
             WHERE a.id = p_rp_id AND b.id = p_other_id);
END;
$$;
