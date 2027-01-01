-- ============================================================
-- fn_bank_todo_ask_days (READ) -- an welchen Tagen zu einem gemeldeten Bank-Punkt nachgefragt wird
--   Erste Nachfrage nach finance.bank_todo_nudge_days ab der Meldung, nicht frueher als 7 Tage vor „Gilt ab“ (Kopf der Kette: der spaetere von
--   first_payment_date und valid_from), aber spaetestens finance.bank_todo_lead_days davor und fruehestens am Tag nach der Meldung. Galt der
--   Auftrag bei der Meldung schon, gibt es kein „spaetestens“. Zweite Nachfrage nach dem zweiten Abstand; liegen beide auf demselben Tag, gibt es nur eine.
--   Eingabe: p_id (bank_todos.id). Rueckgabe: date[3] = {erste, zweite, spaetester Tag der ersten|NULL}; NULL bei stop, noch nie gemeldet, unbekannt.
--   Familie: fn_bank_todo_told_on(p_id, p_who, p_round) = Tag der letzten gesendeten Nachricht dazu (Merker ohne Frist; p_round NULL = irgendeine) |
--   NULL; p_who 'owner' oder person_id. fn_bank_todo_due(p_ids, p_who, p_on) = noch nicht gemeldete Runden des Tages (fn_bank_todo_round);
--   held = wartet, weil in der Gruppe vor weniger als dem ersten Abstand etwas kam. Wurde noch nie nachgefragt, wartet der spaeteste Tag nicht, auch wenn bis
--   dahin schon die zweite Runde laeuft.
--   fn_bank_todo_next_ask(p_ids, p_who, p_on) = der naechste Tag nach p_on, an dem fn_bank_todo_morning zu dieser Gruppe etwas schickt, NULL = keiner.
--   Tests: tests/db/finance/test_fn_bank_todo_nudge.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_ask_days(p_id int)
RETURNS date[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_gap int[] := string_to_array(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',')::int[];
    v_told date; v_from date; v_last date;
BEGIN
    SELECT core.fn_today(t.first_sent_at), GREATEST(h.first_payment_date, h.valid_from) INTO v_told, v_from
      FROM finance.bank_todos t JOIN finance.recurring_payments h ON h.id = t.head_id
     WHERE t.id = p_id AND t.event <> 'stop' AND t.first_sent_at IS NOT NULL;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF v_told < v_from THEN
        v_last := GREATEST(v_from - core.fn_config_require('finance', 'finance', 'bank_todo_lead_days')::int, v_told + 1);
    END IF;
    RETURN ARRAY[LEAST(GREATEST(v_told + v_gap[1], v_from - 7), v_last), GREATEST(v_told + v_gap[2], v_from - 7), v_last];
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_ask_days(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_bank_todo_told_on(p_id int, p_who text, p_round int DEFAULT NULL)
RETURNS date
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT core.fn_today(max(s.last_fired_at)) FROM core.notification_state s
     WHERE s.source = 'finance:bank_todo' AND s.state = 'fired' AND s.expires_at IS NULL
       AND s.key IN (SELECT p_id || ':r' || r || ':' || p_who FROM generate_series(COALESCE(p_round, 0), COALESCE(p_round, 2)) r);
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_told_on(int, text, int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_bank_todo_due(p_ids int[], p_who text, p_on date)
RETURNS TABLE (id int, round int, held boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_gap  int := split_part(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',', 1)::int;
    v_wait boolean := EXISTS (SELECT 1 FROM unnest(p_ids) i WHERE finance.fn_bank_todo_told_on(i, p_who) > p_on - v_gap);
BEGIN
    RETURN QUERY
    SELECT x.i, x.r, x.r > 0 AND v_wait AND NOT COALESCE(p_on >= x.d[3] AND finance.fn_bank_todo_told_on(x.i, p_who, 1) IS NULL, false) AS h
      FROM (SELECT i, finance.fn_bank_todo_round(i, p_on) AS r, finance.fn_bank_todo_ask_days(i) AS d FROM unnest(p_ids) i) x
     WHERE x.r IS NOT NULL AND finance.fn_bank_todo_told_on(x.i, p_who, x.r) IS NULL
     ORDER BY h, x.r, x.i;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_due(int[], text, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_bank_todo_next_ask(p_ids int[], p_who text, p_on date DEFAULT core.fn_today())
RETURNS date
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_gap int := split_part(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ',', 1)::int;
BEGIN
    -- Ob etwas dran ist, aendert sich nur an diesen Tagen; gefragt wird dieselbe Regel, die auch den Morgen entscheidet.
    RETURN (SELECT min(c.d)
              FROM (SELECT p_on + 1 AS d
                    UNION SELECT unnest(finance.fn_bank_todo_ask_days(i)) FROM unnest(p_ids) i
                    UNION SELECT finance.fn_bank_todo_told_on(i, p_who) + v_gap FROM unnest(p_ids) i) c
             WHERE c.d > p_on AND EXISTS (SELECT 1 FROM finance.fn_bank_todo_due(p_ids, p_who, c.d) x WHERE NOT x.held));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_next_ask(int[], text, date) FROM public;
