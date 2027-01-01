-- tests/db/finance/test_fn_prompt_answer_card_bill.sql
-- Antworten auf die Fragen zur Kreditkarte ueber den echten Tipp-Weg (core.fn_answer_chat_prompt): Merker, Buchung, Folgefrage, Zeile darunter.
--   Werte erfunden, Sollwerte von Hand: Beispiel-Streaming 14,99, Musik-Abo 10,99, Startstand 1.000,00.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'cb', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__cb_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7641,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__cb_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7642,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__cb_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7643,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__cb_o__', 'Olli Muster', 'owner'), ('__cb_p__', 'Petra Muster', 'partner'), ('__cb_k__', 'Kim Muster', 'child')
ON CONFLICT (person_id) DO NOTHING;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('card_bill', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede'),
  ('card_bill_done', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;
DELETE FROM agent.chat_prompts;
-- Kopie der deutschen Texte aus packages/*/locales/de.json (die Test-Datenbank hat keine); geprueft wird, was daraus zusammengesetzt auf der Karte steht
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT k, 'de', t, split_part(k, '.', 1) FROM (VALUES
  ('finance.card_bill.title', 'Kreditkartenabrechnung'),
  ('finance.card_bill.title_payments', 'Zahlungen über die Kreditkarte'),
  ('finance.card_bill.title_payments_one', 'Zahlung über die Kreditkarte'),
  ('finance.card_bill.title_low', 'Abrechnung niedriger als geplant'),
  ('finance.card_bill.bill', 'Abrechnung'),
  ('finance.card_bill.bill_month', 'Abrechnung {month}'),
  ('finance.card_bill.debited_on', 'Abgebucht am'),
  ('finance.card_bill.section_contains', 'DARIN ENTHALTEN'),
  ('finance.card_bill.section_planned', 'GEPLANTE ZAHLUNGEN'),
  ('finance.card_bill.from_konto', 'vom {account}'),
  ('finance.card_bill.from_account', 'vom Konto {account}'),
  ('finance.card_bill.list_item', '{name} {amount}'),
  ('finance.advisor.list_join', '{a}, {b}'),
  ('core.list.pair', '{a} und {b}'),
  ('finance.card_bill.ask_bill', 'Ist das deine Kreditkartenabrechnung?'),
  ('finance.card_bill.text_bill', 'Am {day} gingen {amount} {from} ab. Ist das deine Kreditkartenabrechnung?'),
  ('finance.card_bill.text_bill_month', 'Am {day} gingen {amount} {from} ab ({bill}). Ist das deine Kreditkartenabrechnung?'),
  ('finance.card_bill.btn_bill_yes', 'Ja, ist sie'),
  ('finance.card_bill.btn_bill_no', 'Nein, etwas anderes'),
  ('finance.card_bill.append_bill_yes', 'Gemerkt. Ich erkenne sie beim nächsten Mal wieder.'),
  ('finance.card_bill.append_bill_no', 'Gut, zu dieser Abbuchung frage ich nicht mehr.'),
  ('finance.card_bill.ask_payments', 'Diese Zahlungen stehen nicht im Kontoauszug. Laufen sie über die Kreditkarte?'),
  ('finance.card_bill.ask_payments_one', 'Diese Zahlung steht nicht im Kontoauszug. Läuft sie über die Kreditkarte?'),
  ('finance.card_bill.text_payments', 'Diese Zahlungen stehen nicht im Kontoauszug {from}: {list}. Laufen sie über die Kreditkarte?'),
  ('finance.card_bill.text_payments_one', 'Diese Zahlung steht nicht im Kontoauszug {from}: {list}. Läuft sie über die Kreditkarte?'),
  ('finance.card_bill.step_payments', 'Zahlung {i} von {n}: Läuft {name} über die Kreditkarte?'),
  ('finance.card_bill.btn_both', 'Ja, beide'),
  ('finance.card_bill.btn_all', 'Ja, alle'),
  ('finance.card_bill.btn_none', 'Nein, keine'),
  ('finance.card_bill.btn_each', 'Einzeln wählen'),
  ('finance.card_bill.btn_card_yes', 'Ja, über die Karte'),
  ('finance.card_bill.btn_card_no', 'Nein, läuft anders'),
  ('finance.card_bill.append_marked_one', 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich {name} ab.'),
  ('finance.card_bill.append_marked_both', 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich beide ab.'),
  ('finance.card_bill.append_marked_all', 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich alle ab.'),
  ('finance.card_bill.append_unmarked_one', 'Gut, {name} läuft nicht über die Kreditkarte.'),
  ('finance.card_bill.append_unmarked', 'Gut, diese Zahlungen laufen nicht über die Kreditkarte.'),
  ('finance.card_bill.text_ticked', 'Kreditkartenabrechnung vom {day} über {amount}, {account}. Darin enthalten: {list}. {done}'),
  ('finance.card_bill.done_one', 'Die Zahlung habe ich abgehakt.'),
  ('finance.card_bill.done_both', 'Beide Zahlungen habe ich abgehakt.'),
  ('finance.card_bill.done_all', 'Alle {n} Zahlungen habe ich abgehakt.'),
  ('finance.card_bill.ask_low', 'Diese Zahlungen kosten insgesamt mehr als die Abrechnung. Ist trotzdem eine davon enthalten?'),
  ('finance.card_bill.ask_low_one', 'Diese Zahlungen kosten insgesamt mehr als die Abrechnung. Ist {name} trotzdem enthalten?'),
  ('finance.card_bill.text_low', 'Kreditkartenabrechnung vom {day} über {amount}, {account}. Diese Zahlungen kosten insgesamt mehr: {list}. Ist trotzdem eine davon enthalten?'),
  ('finance.card_bill.text_low_one', 'Kreditkartenabrechnung vom {day} über {amount}, {account}. Diese Zahlungen kosten insgesamt mehr: {list}. Ist {name} trotzdem enthalten?'),
  ('finance.card_bill.step_low', 'Zahlung {i} von {n}: Ist {name} enthalten?'),
  ('finance.card_bill.btn_low_yes', 'Ja, ist enthalten'),
  ('finance.card_bill.btn_low_no', 'Nein, noch offen'),
  ('finance.card_bill.append_low_yes', '{name} habe ich abgehakt.'),
  ('finance.card_bill.append_low_no', '{name} bleibt offen bis zur nächsten Kreditkartenabrechnung.'),
  ('finance.card_bill.append_low_none', 'Gut, die Zahlungen bleiben offen bis zur nächsten Kreditkartenabrechnung.'),
  ('finance.card_bill.owner_notice', '{member} hat bestätigt, was über die Kreditkarte läuft: {names} ({account}). Du musst nichts tun.'),
  ('finance.card_bill.owner_notice_anon', 'Jemand aus dem Haushalt hat bestätigt, was über die Kreditkarte läuft: {names} ({account}). Du musst nichts tun.'),
  ('finance.card_bill.toast_gone', 'Diese Frage hat sich erledigt: Den Kontoauszug gibt es nicht mehr.'),
  ('finance.open.card_bill', 'Ist die Abbuchung vom {day} deine Kreditkartenabrechnung?'),
  ('finance.open.card_payments', 'Laufen {n} Zahlungen über die Kreditkarte?'),
  ('finance.open.card_payments_both', 'Laufen {names} über die Kreditkarte?'),
  ('finance.open.card_payments_one', 'Läuft {name} über die Kreditkarte?'),
  ('finance.open.card_low', 'Die Abrechnung vom {day} ist niedriger als geplant.'),
  ('finance.open.btn_card_bill', 'Abrechnung ansehen'),
  ('finance.open.btn_card_payments', 'Zahlungen ansehen'),
  ('finance.card_bill.name_day', '{name} ({day})'),
  ('core.fmt.month_1', 'Januar'),
  ('core.fmt.month_2', 'Februar'),
  ('core.fmt.month_12', 'Dezember'),
  ('core.fmt.day_month', '{day}. {month}'),
  ('core.fmt.day_month_year', '{day}. {month} {year}'),
  ('core.list.show_text', 'Als Text zeigen')) v(k, t)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
CREATE FUNCTION pg_temp.y() RETURNS int LANGUAGE sql AS $$ SELECT extract(year FROM CURRENT_DATE - 130)::int $$;
CREATE FUNCTION pg_temp.day(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$ SELECT make_date(pg_temp.y(), p_m, p_d) $$;
CREATE FUNCTION pg_temp.feb() RETURNS date LANGUAGE sql AS $$ SELECT pg_temp.day(3, 1) - 1 $$;   -- letzter Februartag
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_amt numeric, p_first date, p_unit text DEFAULT 'month') RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, p_amt, p_name, 1::smallint, p_unit::finance.schedule_unit,
           extract(day FROM p_first)::smallint, p_first, p_first, NULL, NULL, NULL) $$;
CREATE FUNCTION pg_temp.mark(p_rp int, p_status text DEFAULT 'yes', p_at timestamptz DEFAULT '2020-01-01') RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) SELECT id, account_id, p_status, p_at FROM finance.recurring_payments WHERE id = p_rp
  ON CONFLICT (root_id) DO UPDATE SET status = excluded.status, answered_at = excluded.answered_at $$;
CREATE FUNCTION pg_temp.sender(p_acct int, p_status text DEFAULT 'yes', p_keys text[] DEFAULT '{name:musterbank}') RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (p_acct, p_keys, p_status, CASE WHEN p_status <> 'asked' THEN now() END) $$;
CREATE FUNCTION pg_temp.bill(p_d date, p_amt numeric, p_text text DEFAULT 'Kreditkartenabrechnung') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', -p_amt, 'counterparty', 'Musterbank', 'purpose', p_text) $$;
CREATE FUNCTION pg_temp.line(p_d date, p_amt numeric, p_name text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_name) $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_open numeric, p_lines jsonb DEFAULT '[]') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_stmt jsonb; v_prep jsonb; v_app jsonb;
BEGIN
  v_stmt := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end,
    'opening_balance', p_open, 'closing_balance', p_open + COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_lines) x), 0), 'lines', p_lines);
  v_prep := finance.fn_statement_prepare(v_stmt);
  v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Auszug nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN v_prep;
END $$;
-- gebucht als "Termin=Buchungstag Betrag", dazu uebersprungene Termine
CREATE FUNCTION pg_temp.state(p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' | ', (SELECT string_agg(to_char(recurring_due_date, 'DD.MM.') || '=' || to_char(transaction_date, 'DD.MM.') || amount, ' ' ORDER BY recurring_due_date)
                           FROM finance.transactions WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp))),
                          (SELECT 'fehlt ' || string_agg(to_char(due_date, 'DD.MM.'), ' ' ORDER BY due_date) FROM finance.recurring_payment_skips
                           WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp)))) $$;
-- juengster Auszug: offene Ausgaben, davon einmalig, Rest-Buchung, Einzelausgaben, Kontostand
CREATE FUNCTION pg_temp.sums(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT 'offen ' || s.unmatched_out || ' einmalig ' || s.oneoff_out
      || ' Rest ' || COALESCE((SELECT sum(t.amount) FROM finance.transactions t WHERE t.bank_statement_id = s.id AND t.recurring_payment_id IS NULL), 0.00)
      || ' einzeln ' || COALESCE((SELECT string_agg(e.amount::text, ' ' ORDER BY e.id) FROM finance.statement_expenses e WHERE e.statement_id = s.id), '-')
      || ' Stand ' || finance.fn_get_balance(p_acct)
  FROM finance.bank_statements s WHERE s.account_id = p_acct ORDER BY s.period_end DESC LIMIT 1 $$;
-- Merker der Abrechnungen des juengsten Auszugs: "status Tag Betrag->Rest abgehakt/zu niedrig"
CREATE FUNCTION pg_temp.bills(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(' ', b->>'status', to_char((b->>'booked_on')::date, 'DD.MM.'), b->>'amount', '->', b->>'rest',
                              jsonb_array_length(b->'payments') || '/' || jsonb_array_length(b->'low')), ', ' ORDER BY o)
  FROM (SELECT card_bills FROM finance.bank_statements WHERE account_id = p_acct ORDER BY period_end DESC LIMIT 1) s, jsonb_array_elements(s.card_bills) WITH ORDINALITY x(b, o) $$;
CREATE FUNCTION pg_temp.soll(p_case text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: ist "%", soll "%"', p_case, p_got, p_want; END IF; END $$;
CREATE FUNCTION pg_temp.acct(p_name text DEFAULT NULL, p_owner text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_strip_nulls(jsonb_build_object('name', COALESCE(p_name, '__cb_' || gen_random_uuid() || '__'), 'account_type', 'cash', 'currency', 'EUR',
           'owner_person_id', p_owner, 'opening_balance', 1000, 'opening_balance_date', (pg_temp.day(1, 1) - 1)::text)))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.stmt(p_acct int) RETURNS int LANGUAGE sql AS $$
  SELECT id FROM finance.bank_statements WHERE account_id = p_acct ORDER BY period_end DESC LIMIT 1 $$;
-- Januar-Auszug mit Terminen am 5.1. und einer Abrechnung am 20.1.; p_rps [[Name, Betrag, markiert]]
CREATE FUNCTION pg_temp.jan(p_acct int, p_bill numeric, p_rps jsonb, p_more jsonb DEFAULT '[]') RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE e jsonb; v int; r int[] := '{}';
BEGIN
  FOR e IN SELECT x FROM jsonb_array_elements(p_rps) x LOOP
    v := pg_temp.rp(p_acct, e->>0, -(e->>1)::numeric, pg_temp.day(1, 5));
    IF (e->>2)::boolean THEN PERFORM pg_temp.mark(v); END IF;
    r := r || v;
  END LOOP;
  PERFORM pg_temp.run(p_acct, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), p_bill)) || p_more);
  RETURN r;
END $$;
-- Frage legen wie nach dem Buchen; alle Zeilen als "art[:frage] chat bereitgelegt|laufend"
CREATE FUNCTION pg_temp.queue(p_acct int, p_chat text DEFAULT '7641') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_max bigint := (SELECT COALESCE(max(id), 0) FROM agent.chat_prompts); r jsonb;
BEGIN
  r := finance.fn_queue_card_bill(jsonb_build_object('statement_id', pg_temp.stmt(p_acct), 'chat_id', p_chat));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [Frage legen]: %', r; END IF;
  RETURN COALESCE((SELECT string_agg(concat_ws(' ', CASE kind WHEN 'card_bill_done' THEN 'erledigt' ELSE payload->>'ask' END, chat_id,
                                     CASE WHEN payload ? 'prepared' THEN 'bereitgelegt' ELSE 'jetzt' END), ', ' ORDER BY id) FROM agent.chat_prompts WHERE id > v_max), '-');
END $$;
CREATE FUNCTION pg_temp.last(p_kind text DEFAULT 'card_bill') RETURNS bigint LANGUAGE sql AS $$ SELECT max(id) FROM agent.chat_prompts WHERE kind = p_kind $$;
-- Tag wie auf der Karte: das Jahr nur, wenn es nicht das laufende ist
CREATE FUNCTION pg_temp.tag(p_d int, p_month text) RETURNS text LANGUAGE sql AS $$
  SELECT p_d || '. ' || p_month || CASE WHEN pg_temp.y() <> extract(year FROM CURRENT_DATE) THEN ' ' || pg_temp.y() ELSE '' END $$;
-- gerenderte Frage: Text | Zeile unter dem Bild | Knoepfe am Text | Titel und Inhalt des Bilds
CREATE FUNCTION pg_temp.shown(p_id bigint) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' # ', (SELECT string_agg(l->>'text', ' ' ORDER BY o) FROM jsonb_array_elements(r->'card'->'lines') WITH ORDINALITY x(l, o)), r->'picture'->>'caption',
    (SELECT string_agg('[' || (b->>'text') || ']', '' ORDER BY i, j) FROM jsonb_array_elements(r->'buttons') WITH ORDINALITY w(z, i), jsonb_array_elements(z) WITH ORDINALITY y(b, j)),
    r->'picture'->'data'->>'title' || ': ' || (SELECT string_agg(COALESCE(e->'row'->>'name' || ' ' || (e->'row'->>'value'), e->'fact'->>'name' || ' ' || (e->'fact'->>'value'), e->'section'->>'label'), ' / ' ORDER BY o)
                                       FROM jsonb_array_elements(r->'picture'->'data'->'body') WITH ORDINALITY x(e, o)))
  FROM (SELECT core.fn_render_prompt(p_id) AS r) q $$;

-- Frage senden und antippen: "Zeile unter der Frage | wie weiter", danach die lebende Frage
CREATE FUNCTION pg_temp.tap(p_key text, p_chat text DEFAULT '7641', p_id bigint DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_id bigint := COALESCE(p_id, pg_temp.last()); r jsonb;
BEGIN
  IF p_id IS NULL THEN UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), message_id = 1000 + id WHERE id = v_id AND status = 'queued'; END IF;
  r := core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || v_id || ':' || p_key, 'chat_id', p_chat, 'chat_type', 'private'));
  IF (r->>'ok')::boolean THEN RETURN concat_ws(' | ', r->'edit'->>'append', r->>'then'); END IF;
  RETURN 'nein: ' || COALESCE(r->>'toast', r->>'reason');
END $$;
CREATE FUNCTION pg_temp.alive() RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT pg_temp.shown(id) FROM agent.chat_prompts WHERE kind = 'card_bill' AND status IN ('open', 'queued') ORDER BY id DESC LIMIT 1), '-') $$;
CREATE FUNCTION pg_temp.marks(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT string_agg(r.name || ' ' || c.status, ', ' ORDER BY r.id) FROM finance.card_payments c JOIN finance.recurring_payments r ON r.id = c.root_id WHERE c.account_id = p_acct), '-') $$;
CREATE FUNCTION pg_temp.void(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT finance.fn_void_bank_statement(jsonb_build_object('account_id', p_acct))->>'ok' $$;

-- [1] Frage 1, danach Frage 2 in derselben Unterhaltung
DO $$
DECLARE a int; r int[]; two jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]';
BEGIN
  a := pg_temp.acct(); PERFORM pg_temp.jan(a, 412.80, '[]'), pg_temp.queue(a);
  PERFORM pg_temp.soll('1 Ja', pg_temp.tap('bill_yes'), 'Gemerkt. Ich erkenne sie beim nächsten Mal wieder. | none');
  PERFORM pg_temp.soll('1 Ja gemerkt', (SELECT status || ' ' || (answered_at IS NOT NULL) FROM finance.card_bill_senders WHERE account_id = a), 'yes true');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('1 naechster Auszug', pg_temp.queue(a), '-');
  a := pg_temp.acct(); PERFORM pg_temp.jan(a, 412.80, two), pg_temp.queue(a);
  PERFORM pg_temp.soll('1 Nein', pg_temp.tap('bill_no'), 'Gut, zu dieser Abbuchung frage ich nicht mehr. | none');
  PERFORM pg_temp.soll('1 Nein fragt nichts', pg_temp.alive() || pg_temp.queue(a) || pg_temp.marks(a), '---');

  a := pg_temp.acct(); r := pg_temp.jan(a, 412.80, two); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('1 weiter zu 2', pg_temp.tap('bill_yes'), 'next');
  PERFORM pg_temp.soll('1 Frage 2', split_part(pg_temp.alive(), ' # ', 3), '[Ja, beide][Nein, keine][Einzeln wählen]');
  PERFORM pg_temp.soll('1 geht gleich hinaus', core.fn_next_chat_prompt('{"chat_id": "7641"}')->>'prompt_id', pg_temp.last()::text);
  PERFORM pg_temp.soll('1 Frage 2 Ja', pg_temp.tap('both'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich beide ab. | none');
  PERFORM pg_temp.soll('1 gebucht bleibt gebucht', pg_temp.state(r[1]) || ' ' || pg_temp.state(r[2]) || ' ' || pg_temp.sums(a) || ' ' || pg_temp.marks(a),
      'fehlt 05.01. fehlt 05.01. offen -412.80 einmalig -412.80 Rest -412.80 einzeln -412.80 Stand 587.20 Beispiel-Streaming yes, Musik-Abo yes');
  RAISE NOTICE 'PASS [1 Frage 1 und 2]';
END $$;

-- [2] Ja zu Karte 2 gilt ab der naechsten Abrechnung: in der gebuchten bleibt das Geld im Rest, je Hoehe der Abrechnung
DO $$
DECLARE a int; r int[]; x record; two jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]';
BEGIN
  FOR x IN SELECT * FROM (VALUES (200.00, 'offen -200.00 einmalig 0.00 Rest -200.00 einzeln -200.00 Stand 800.00', 'fehlt 05.01.'),
                                 (260.00, 'offen -260.00 einmalig -260.00 Rest -260.00 einzeln -260.00 Stand 740.00', 'fehlt 05.01.'),
                                 (20.00, 'offen -20.00 einmalig 0.00 Rest -20.00 einzeln - Stand 980.00', 'fehlt 05.01.')) v(bill, sums, state) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, x.bill, two); PERFORM pg_temp.queue(a);
    PERFORM pg_temp.soll('2 Ja ' || x.bill, pg_temp.tap('both'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich beide ab. | none');
    PERFORM pg_temp.soll('2 Stand ' || x.bill, pg_temp.sums(a) || '|' || pg_temp.state(r[1]), x.sums || '|' || x.state);
  END LOOP;

  -- Termin nach dem Buchungstag (Abrechnung am 3.1., Termin am 5.1.): wieder offen, die naechste hakt Januar und Februar ab: 2 mal 14,99
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5))];
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 3), 100))), pg_temp.queue(a);
  PERFORM pg_temp.soll('2 danach uebersprungen', pg_temp.state(r[1]), 'fehlt 05.01.');
  PERFORM pg_temp.soll('2 danach Ja', pg_temp.tap('card_yes'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich Beispiel-Streaming ab. | none');
  PERFORM pg_temp.soll('2 danach offen', pg_temp.state(r[1]) || pg_temp.sums(a), 'offen -100.00 einmalig 0.00 Rest -100.00 einzeln -100.00 Stand 900.00');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('2 naechste hakt ab', pg_temp.state(r[1]), '05.01.=20.02.-14.99 05.02.=20.02.-14.99');

  -- 300,00 mit schon abgehakten 250,00: 60,00 passt nicht in den Rest 50,00
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 300.00, '[["Jahreskarte",250,true],["Sportkurs",60,false]]'); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('2 Rest', pg_temp.tap('card_yes'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich Sportkurs ab. | none');
  PERFORM pg_temp.soll('2 Rest Stand', pg_temp.sums(a) || '|' || pg_temp.state(r[2]), 'offen -50.00 einmalig 0.00 Rest -50.00 einzeln - Stand 700.00|fehlt 05.01.');

  -- drei auf einmal, keine, eine allein nein
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, two || '[["Sportkurs",60,false]]'), pg_temp.queue(a);
  PERFORM pg_temp.soll('2 alle', pg_temp.tap('all'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich alle ab. | none');
  PERFORM pg_temp.soll('2 alle Rest', pg_temp.sums(a), 'offen -412.80 einmalig -412.80 Rest -412.80 einzeln -412.80 Stand 587.20');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 412.80, two); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('2 keine', pg_temp.tap('none'), 'Gut, diese Zahlungen laufen nicht über die Kreditkarte. | none');
  PERFORM pg_temp.soll('2 keine Stand', pg_temp.marks(a) || '|' || pg_temp.state(r[1]) || '|' || pg_temp.queue(a), 'Beispiel-Streaming no, Musik-Abo no|fehlt 05.01.|-');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, '[["Musik-Abo",10.99,false]]'), pg_temp.queue(a);
  PERFORM pg_temp.soll('2 eine nein', pg_temp.tap('card_no'), 'Gut, Musik-Abo läuft nicht über die Kreditkarte. | none');

  -- einzeln: nur Streaming laeuft ueber die Karte
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 412.80, two); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('2 einzeln', pg_temp.tap('each'), 'next');
  PERFORM pg_temp.soll('2 Schritt 1', pg_temp.alive(), 'Zahlung 1 von 2: Läuft Beispiel-Streaming über die Kreditkarte? # [Ja, über die Karte][Nein, läuft anders]');
  PERFORM pg_temp.soll('2 Schritt 1 Ja', pg_temp.tap('card_yes'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich Beispiel-Streaming ab. | next');
  PERFORM pg_temp.soll('2 Schritt 2', pg_temp.alive(), 'Zahlung 2 von 2: Läuft Musik-Abo über die Kreditkarte? # [Ja, über die Karte][Nein, läuft anders]');
  PERFORM pg_temp.soll('2 Schritt 2 Nein', pg_temp.tap('card_no'), 'Gut, Musik-Abo läuft nicht über die Kreditkarte. | none');
  PERFORM pg_temp.soll('2 einzeln Stand', pg_temp.alive() || '|' || pg_temp.marks(a) || '|' || pg_temp.state(r[1]) || '|' || pg_temp.state(r[2]) || '|' || pg_temp.sums(a),
      '-|Beispiel-Streaming yes, Musik-Abo no|fehlt 05.01.|fehlt 05.01.|offen -412.80 einmalig -412.80 Rest -412.80 einzeln -412.80 Stand 587.20');
  -- neun Zahlungen: sieben auf einmal, die zwei uebrigen gleich danach
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, (SELECT jsonb_agg(jsonb_build_array('Abo ' || i, 10, false)) FROM generate_series(1, 9) i)), pg_temp.queue(a);
  PERFORM pg_temp.soll('2 neun', pg_temp.tap('all'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich alle ab. | next');
  PERFORM pg_temp.soll('2 neun Rest', split_part(pg_temp.alive(), ' # ', 4), 'Zahlungen über die Kreditkarte: Abo 8 10,00 € / Abo 9 10,00 €');
  PERFORM pg_temp.soll('2 neun fertig', pg_temp.tap('both'), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich beide ab. | none');
  PERFORM pg_temp.soll('2 neun Stand', split_part(pg_temp.sums(a), ' ', 2), '-412.80');
  RAISE NOTICE 'PASS [2 Ja zu Karte 2]';
END $$;

-- [3] Nachfrage
DO $$
DECLARE a int; r int[]; twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 20.00, twoy); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('3 einzeln', pg_temp.tap('each'), 'next');
  PERFORM pg_temp.soll('3 Schritt 1', pg_temp.alive(), 'Zahlung 1 von 2: Ist Beispiel-Streaming enthalten? # [Ja, ist enthalten][Nein, noch offen]');
  -- danach passt Musik-Abo nicht mehr (10,99 in 5,01): keine zweite Frage
  PERFORM pg_temp.soll('3 enthalten', pg_temp.tap('low_yes'), 'Beispiel-Streaming habe ich abgehakt. | none');
  PERFORM pg_temp.soll('3 enthalten Stand', pg_temp.alive() || '|' || pg_temp.state(r[1]) || '|' || pg_temp.state(r[2]) || '|' || pg_temp.sums(a), '-|05.01.=20.01.-14.99||offen -5.01 einmalig 0.00 Rest -5.01 einzeln - Stand 980.00');
  PERFORM pg_temp.soll('3 Zaehler', (SELECT low_asks::text FROM finance.card_bill_senders WHERE account_id = a), '0');

  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 20.00, twoy); PERFORM pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.soll('3 offen', pg_temp.tap('low_no'), 'Beispiel-Streaming bleibt offen bis zur nächsten Kreditkartenabrechnung. | next');
  PERFORM pg_temp.soll('3 Schritt 2', pg_temp.alive(), 'Zahlung 2 von 2: Ist Musik-Abo enthalten? # [Ja, ist enthalten][Nein, noch offen]');
  PERFORM pg_temp.soll('3 zweite', pg_temp.tap('low_yes'), 'Musik-Abo habe ich abgehakt. | none');
  PERFORM pg_temp.soll('3 zweite Stand', pg_temp.state(r[1]) || '|' || pg_temp.state(r[2]) || '|' || split_part(pg_temp.sums(a), ' ', 2), '|05.01.=20.01.-10.99|-9.01');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 20.00, twoy); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('3 keine', pg_temp.tap('none'), 'Gut, die Zahlungen bleiben offen bis zur nächsten Kreditkartenabrechnung. | none');
  PERFORM pg_temp.soll('3 keine Stand', pg_temp.alive() || pg_temp.state(r[1]) || pg_temp.state(r[2]) || split_part(pg_temp.sums(a), ' ', 2), '--20.00');

  -- nur Musik-Abo passt; 250,00 und 60,00 in 300,00
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 12.00, twoy); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('3 eine', pg_temp.tap('low_yes'), 'Musik-Abo habe ich abgehakt. | none');
  PERFORM pg_temp.soll('3 eine Alltag', split_part(pg_temp.sums(a), ' ', 2) || '|' || pg_temp.state(r[1]), '-1.01|');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 12.00, twoy), pg_temp.queue(a);
  PERFORM pg_temp.soll('3 eine nein', pg_temp.tap('low_no'), 'Musik-Abo bleibt offen bis zur nächsten Kreditkartenabrechnung. | none');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 300.00, '[["Jahreskarte",250,true],["Sportkurs",60,true]]'); PERFORM pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.soll('3 Jahreskarte nicht', pg_temp.tap('low_no'), 'Jahreskarte bleibt offen bis zur nächsten Kreditkartenabrechnung. | next');
  PERFORM pg_temp.soll('3 Sportkurs', pg_temp.tap('low_yes'), 'Sportkurs habe ich abgehakt. | none');
  PERFORM pg_temp.soll('3 Sportkurs Stand', pg_temp.sums(a), 'offen -240.00 einmalig 0.00 Rest -240.00 einzeln -240.00 Stand 700.00');
  -- der Preis aenderte sich rueckwirkend, waehrend die Einzelfrage offen war: Der Termin gehoert jetzt der Folge-Zahlung, die alte Frage bucht ihn nicht.
  -- Februar: 15,99 + 10,99 je Monat = 53,96, Rest 46,04
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  r := ARRAY[finance.fn_add_recurring_payment(a, -14.99, 'Beispiel-Streaming', 1::smallint, 'month', 5::smallint, pg_temp.day(1, 5), pg_temp.day(1, 1), NULL, NULL, NULL), pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 5))];
  PERFORM pg_temp.mark(r[1]), pg_temp.mark(r[2]);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 20)));
  PERFORM pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.soll('3 Preis SETUP', ((finance.fn_split_recurring_payment(r[1], pg_temp.day(1, 3), -15.99, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int > r[2])::text, 'true');
  PERFORM pg_temp.soll('3 Preis geaendert', pg_temp.tap('low_yes') || '|' || COALESCE(pg_temp.state(r[1]), '') || '|' || split_part(pg_temp.sums(a), ' ', 2), 'nein: core.toast.prompt_outdated||-20.00');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 980, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('3 Preis geaendert Februar', pg_temp.bills(a), 'yes 20.02. 100.00 -> 46.04 4/0');
  RAISE NOTICE 'PASS [3 Nachfrage]';
END $$;

-- [4] Storno nach jeder Antwort, alte Frage, Rechte
DO $$
DECLARE a int; r int[]; x record; q bigint; c_gone text := 'nein: Diese Frage hat sich erledigt: Den Kontoauszug gibt es nicht mehr.';
BEGIN
  FOR x IN SELECT * FROM (VALUES ('enthalten', true, 20.00, ARRAY['each', 'low_yes']), ('Ja zu 2', false, 412.80, ARRAY['both']), ('Einzelzeile', true, 412.80, NULL)) v(was, marked, bill, keys) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(); PERFORM pg_temp.sender(a);
    r := pg_temp.jan(a, x.bill, jsonb_build_array(jsonb_build_array('Beispiel-Streaming', 14.99, x.marked), jsonb_build_array('Musik-Abo', 10.99, x.marked)),
                     CASE WHEN x.keys IS NULL THEN jsonb_build_array(pg_temp.line(pg_temp.day(1, 5), -14.99, 'Beispiel-Streaming')) ELSE '[]' END);
    FOR i IN 1..COALESCE(cardinality(x.keys), 0) LOOP
      PERFORM pg_temp.queue(a) WHERE i = 1;
      PERFORM pg_temp.tap(x.keys[i]);
    END LOOP;
    PERFORM pg_temp.soll('4 davor ' || x.was, pg_temp.state(r[1]), CASE x.was WHEN 'Einzelzeile' THEN '05.01.=05.01.-14.99' WHEN 'Ja zu 2' THEN 'fehlt 05.01.' ELSE '05.01.=20.01.-14.99' END);
    PERFORM pg_temp.soll('4 Storno ' || x.was, pg_temp.void(a), 'true');
    PERFORM pg_temp.soll('4 danach ' || x.was, finance.fn_get_balance(a) || '|' || pg_temp.state(r[1]) || pg_temp.state(r[2]) || '|' || pg_temp.marks(a), '1000.00||Beispiel-Streaming yes, Musik-Abo yes');
    -- derselbe Auszug noch einmal: die Marken gelten, keine zweite Karte 2
    PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80)));
    PERFORM pg_temp.soll('4 noch einmal ' || x.was, pg_temp.state(r[1]), '05.01.=20.01.-14.99');
    DELETE FROM agent.chat_prompts;
    PERFORM pg_temp.soll('4 keine zweite ' || x.was, pg_temp.queue(a), 'erledigt 7641 jetzt');
  END LOOP;

  FOR x IN SELECT * FROM (VALUES ('bill', NULL, 412.80, false, 'bill_yes'), ('payments', 'yes', 412.80, false, 'both'), ('low', 'yes', 20.00, true, 'none')) v(was, sender, bill, marked, key) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(); IF x.sender IS NOT NULL THEN PERFORM pg_temp.sender(a); END IF;
    r := pg_temp.jan(a, x.bill, jsonb_build_array(jsonb_build_array('Beispiel-Streaming', 14.99, x.marked), jsonb_build_array('Musik-Abo', 10.99, x.marked)));
    PERFORM pg_temp.queue(a);
    q := pg_temp.last();
    PERFORM pg_temp.void(a);
    PERFORM pg_temp.soll('4 alte Frage ' || x.was, pg_temp.tap(x.key), c_gone);
    PERFORM pg_temp.soll('4 alte Frage aendert nichts ' || x.was, finance.fn_get_balance(a) || '|' || pg_temp.state(r[1]) || '|' || (SELECT status FROM agent.chat_prompts WHERE id = q), '1000.00||superseded');
  END LOOP;

  -- anderswo schon entschieden
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.jan(a, 412.80, '[]'), pg_temp.queue(a);
  UPDATE finance.card_bill_senders SET status = 'no', answered_at = now() WHERE account_id = a;
  PERFORM pg_temp.soll('4 schon beantwortet', pg_temp.tap('bill_yes'), 'nein: core.toast.prompt_outdated');
  PERFORM pg_temp.soll('4 bleibt Nein', (SELECT status FROM finance.card_bill_senders WHERE account_id = a), 'no');

  -- Rechte: das Mitglied antwortet fuer sein Konto, nicht fuer den Haushalt; ein Kind nie, auch nicht am eigenen
  FOR x IN SELECT * FROM (VALUES ('__cb_p__', '7642', 'Gemerkt. Ich erkenne sie beim nächsten Mal wieder. | none'), (NULL, '7642', 'nein: core.toast.owner_only'),
                                 ('__cb_k__', '7643', 'nein: core.toast.owner_only'), ('__cb_k__', '7641', 'Gemerkt. Ich erkenne sie beim nächsten Mal wieder. | none')) v(inhaber, chat, want) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(NULL, x.inhaber); PERFORM pg_temp.jan(a, 412.80, '[]'), pg_temp.queue(a);
    UPDATE agent.chat_prompts SET chat_id = x.chat;
    PERFORM pg_temp.soll('4 Rechte ' || x.chat || COALESCE(x.inhaber, ''), pg_temp.tap('bill_yes', x.chat), x.want);
  END LOOP;
  RAISE NOTICE 'PASS [4 Storno und Rechte]';
END $$;

-- [5] Abrechnung von einem neuen Absender, Zahlungen laufen schon ueber die Karte: nach dem Ja gilt fuer sie dasselbe wie beim Einlesen
DO $$
DECLARE a int; r int[]; twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]'; c_nord jsonb := '{"counterparty": "Kartenbank Nord"}';
  c_ja text := 'Gemerkt. Ich erkenne sie beim nächsten Mal wieder.';
BEGIN
  -- 412,80 - 25,98 = 386,82, im Januar wie im Februar
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)), pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 5))];
  PERFORM pg_temp.mark(r[1]), pg_temp.mark(r[2]);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80) || c_nord)), pg_temp.queue(a);
  PERFORM pg_temp.soll('5 Ja', pg_temp.tap('bill_yes'), c_ja || ' Beispiel-Streaming und Musik-Abo habe ich abgehakt. | none');
  PERFORM pg_temp.soll('5 Januar', pg_temp.bills(a) || '|' || pg_temp.sums(a), 'yes 20.01. 412.80 -> 386.82 2/0|offen -386.82 einmalig -386.82 Rest -386.82 einzeln -386.82 Stand 587.20');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 412.80) || c_nord));
  PERFORM pg_temp.soll('5 Februar', pg_temp.bills(a) || '|' || pg_temp.state(r[1]), 'yes 20.02. 412.80 -> 386.82 2/0|05.01.=20.01.-14.99 05.02.=20.02.-14.99');

  -- erst die zweite Frage beantwortet: jede Abrechnung bekommt ihren Monat
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); r := pg_temp.jan(a, 412.80, twoy); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 412.80))), pg_temp.queue(a);
  PERFORM pg_temp.soll('5 zwei Monate', pg_temp.tap('bill_yes'), c_ja || format(' Beispiel-Streaming (%1$s), Musik-Abo (%1$s), Beispiel-Streaming (%2$s) und Musik-Abo (%2$s) habe ich abgehakt. | none', pg_temp.tag(5, 'Januar'), pg_temp.tag(5, 'Februar')));
  PERFORM pg_temp.soll('5 zwei Monate Reste', (SELECT string_agg(card_bills->0->>'rest', ' ' ORDER BY period_end) FROM finance.bank_statements WHERE account_id = a), '386.82 386.82'),
          pg_temp.soll('5 zwei Monate Termine', pg_temp.state(r[2]), '05.01.=20.01.-10.99 05.02.=20.02.-10.99');

  -- zu niedrig: nichts abgehakt, die Nachfrage folgt gleich
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); r := pg_temp.jan(a, 20.00, twoy); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('5 niedrig', pg_temp.tap('bill_yes'), 'next');
  PERFORM pg_temp.soll('5 niedrig Frage', split_part(pg_temp.alive(), ' # ', 2) || pg_temp.bills(a) || pg_temp.state(r[1]),
      'Diese Zahlungen kosten insgesamt mehr als die Abrechnung. Ist trotzdem eine davon enthalten?yes 20.01. 20.00 -> 20.00 0/2');
  PERFORM pg_temp.soll('5 niedrig Zaehler', (SELECT low_asks::text FROM finance.card_bill_senders WHERE account_id = a), '1'), pg_temp.tap('each');
  PERFORM pg_temp.soll('5 niedrig enthalten', pg_temp.tap('low_yes') || split_part(pg_temp.sums(a), ' ', 2), 'Beispiel-Streaming habe ich abgehakt. | none-5.01');

  -- dazu eine fehlende Zahlung ohne Antwort: abgehakt wird gleich, gefragt danach
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); r := pg_temp.jan(a, 412.80, '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,false]]'); PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('5 gemischt', pg_temp.tap('bill_yes'), 'Beispiel-Streaming habe ich abgehakt. | next');
  PERFORM pg_temp.soll('5 gemischt Frage 2', pg_temp.tap('card_yes') || split_part(pg_temp.sums(a), ' ', 2), 'Gemerkt. Mit der nächsten Kreditkartenabrechnung hake ich Musik-Abo ab. | none-397.81');
  PERFORM pg_temp.void(a);
  PERFORM pg_temp.soll('5 Storno', finance.fn_get_balance(a) || pg_temp.state(r[1]) || pg_temp.state(r[2]), '1000.00');
  RAISE NOTICE 'PASS [5 neuer Absender]';
END $$;

-- [6] Ja zu Karte 2: welche Termine auf die naechste Abrechnung warten
DO $$
DECLARE a int; c int; r int[]; x record; q bigint; res jsonb; two jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]';
BEGIN
  -- Luecke vor dem ersten Auszug: alles vor der Abrechnung bleibt, wie es ist
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5))];
  PERFORM pg_temp.run(a, pg_temp.day(4, 1), pg_temp.day(4, 30), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(4, 20), 412.80))), pg_temp.queue(a), pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 Luecke', pg_temp.state(r[1]) || '|' || pg_temp.bills(a), 'fehlt 05.01. 05.02. 05.03. 05.04.|yes 20.04. 412.80 -> 412.80 0/0');

  -- die Abrechnung vom 10.1. steht schon von Hand in den Buchungen und enthielt den Termin
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  res := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 300, 'direction', 'outflow', 'category', 'other', 'transaction_date', pg_temp.day(1, 10)::text, 'description', 'Kreditkarte'));
  r := pg_temp.jan(a, 200.00, '[["Beispiel-Streaming",14.99,false]]', jsonb_build_array(pg_temp.bill(pg_temp.day(1, 10), 300))); PERFORM pg_temp.queue(a), pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 von Hand', pg_temp.state(r[1]) || '|' || pg_temp.bills(a), 'fehlt 05.01.|booked 10.01. 300.00 -> 300.00 0/0, yes 20.01. 200.00 -> 200.00 0/0');

  -- spaetes Ja: der naechste Auszug ist gebucht, das Geld steckt im Rest seiner Abrechnung; nach einem Chat-Stand bleibt der Termin, wie er ist
  FOR i IN 1..2 LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Jahresbeitrag', -240, pg_temp.day(1, 5), 'year')];
    PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 3), 100))), pg_temp.queue(a);
    IF i = 1 THEN
      PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 3), 398.20)));
      PERFORM pg_temp.soll('6 spaet keine neue', pg_temp.queue(a), '-');
    ELSE
      res := finance.fn_reconcile_account(jsonb_build_object('account_id', a, 'confirmed_balance', 501.80, 'reconciliation_date', pg_temp.day(2, 20)::text));
      PERFORM pg_temp.soll('6 SETUP Chat-Stand', res->>'ok', 'true');
    END IF;
    PERFORM pg_temp.tap('card_yes');
    PERFORM pg_temp.soll('6 spaet ' || i, pg_temp.state(r[1]) || '|' || finance.fn_get_balance(a), 'fehlt 05.01.|501.80');
    IF i = 1 THEN
      PERFORM pg_temp.soll('6 spaet Summen', pg_temp.sums(a), 'offen -398.20 einmalig -398.20 Rest -398.20 einzeln -398.20 Stand 501.80');
      PERFORM pg_temp.void(a);
      PERFORM pg_temp.soll('6 spaet Storno', finance.fn_get_balance(a) || pg_temp.state(r[1]), '900.00fehlt 05.01.');
    END IF;
  END LOOP;

  -- einzeln, die zweite Antwort bleibt aus: das erste Ja gilt trotzdem, 100,00 - 14,99
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)), pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 5))];
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 3), 100))), pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 einzeln gleich offen', pg_temp.state(r[1]) || '|' || pg_temp.state(r[2]), '|fehlt 05.01.');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 3), 100)));
  PERFORM pg_temp.soll('6 einzeln naechste', pg_temp.state(r[1]) || '|' || pg_temp.bills(a), '05.01.=03.02.-14.99|yes 03.02. 100.00 -> 85.01 1/0');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 412.80, two); DELETE FROM agent.chat_prompts; PERFORM pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 einzeln schon abgebucht', pg_temp.state(r[1]), 'fehlt 05.01.');
  -- auch beide
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 20.00, two); DELETE FROM agent.chat_prompts; PERFORM pg_temp.queue(a), pg_temp.tap('each');
  PERFORM pg_temp.tap('card_yes'); PERFORM pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 einzeln beide zu viel', pg_temp.state(r[1]) || '|' || pg_temp.state(r[2]) || '|' || pg_temp.bills(a), 'fehlt 05.01.|fehlt 05.01.|yes 20.01. 20.00 -> 20.00 0/0');

  -- zwei Abrechnungen in einem Auszug, 50,00 und 400,00: keine aendert sich
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 400.00, '[["Sportkurs",60,false]]', jsonb_build_array(pg_temp.bill(pg_temp.day(1, 10), 50))); PERFORM pg_temp.queue(a), pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 zweite Abrechnung', pg_temp.state(r[1]) || '|' || pg_temp.sums(a), 'fehlt 05.01.|offen -450.00 einmalig -400.00 Rest -450.00 einzeln -400.00 Stand 550.00');

  -- Termin am 25., Abrechnung danach, Auszug bis Monatsende: der juengste Termin ist noch offen, sein Geld steckt aber schon in der Abrechnung. Die naechste haelt nur noch den Maerz: 100,00 - 14,99
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 25))];
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 28), 100)));
  PERFORM pg_temp.soll('6 Monatsende Januar', pg_temp.queue(a) || pg_temp.state(r[1]), '-');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 27), 100)));
  PERFORM pg_temp.soll('6 Monatsende Februar', pg_temp.queue(a) || ' ' || pg_temp.state(r[1]), 'payments 7641 jetzt fehlt 25.01.'), pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 Monatsende Ja', pg_temp.state(r[1]) || '|' || pg_temp.bills(a), 'fehlt 25.01.|yes 27.02. 100.00 -> 100.00 0/0');
  PERFORM pg_temp.soll('6 Monatsende wartet', (SELECT count(*)::text FROM finance.fn_card_payment_open(a, pg_temp.day(1, 1), pg_temp.feb())), '0');
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 800, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 28), 100)));
  PERFORM pg_temp.soll('6 Monatsende Maerz', pg_temp.bills(a), 'yes 28.03. 100.00 -> 85.01 1/0');

  -- der Maerz-Termin ging direkt ab und kam zurueck: die Bank holt ihn nach, er bleibt offen
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 24))];
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000), pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 1000, jsonb_build_array(
    pg_temp.line(pg_temp.day(3, 24), -14.99, 'Beispiel-Streaming'), pg_temp.line(pg_temp.day(3, 26), 14.99, 'Beispiel-Streaming'), pg_temp.bill(pg_temp.day(3, 28), 100)));
  PERFORM pg_temp.soll('6 SETUP Rueckgabe', (SELECT jsonb_array_length(s.returned)::text FROM finance.bank_statements s WHERE s.id = pg_temp.stmt(a)), '1');
  PERFORM pg_temp.queue(a), pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('6 Rueckgabe', pg_temp.state(r[1]) || '|' || EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(pg_temp.day(3, 24), pg_temp.day(3, 24)) o WHERE o.recurring_payment_id = r[1]), 'fehlt 24.01. 24.02.|true');

  -- die Zahlung ist auf ein anderes Konto umgezogen: dort eine andere Karte, also eine neue Frage und eine neue Antwort
  FOR x IN SELECT * FROM (VALUES ('asked'), ('yes'), ('no')) v(was) LOOP
    DELETE FROM agent.chat_prompts;
    c := pg_temp.acct(); a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(c, 'Beispiel-Streaming', -14.99, pg_temp.day(2, 5))];
    INSERT INTO finance.card_payments (root_id, account_id, status, ask_count, answered_at) VALUES (r[1], c, x.was, 2, CASE WHEN x.was <> 'asked' THEN now() END);
    UPDATE finance.recurring_payments SET account_id = a WHERE id = r[1];
    PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
    PERFORM pg_temp.soll('6 Umzug fragt ' || x.was, pg_temp.queue(a), 'payments 7641 jetzt');
    PERFORM pg_temp.soll('6 Umzug Zaehler ' || x.was, (SELECT status || ' ' || ask_count FROM finance.card_payments WHERE account_id = a), 'asked 1'), pg_temp.tap('card_yes');
    PERFORM pg_temp.soll('6 Umzug ' || x.was, finance.fn_card_payment_marked(r[1]) || ' ' || pg_temp.state(r[1]) || ' ' || pg_temp.bills(a), 'true fehlt 05.02. yes 20.02. 100.00 -> 100.00 0/0');
  END LOOP;
  RAISE NOTICE 'PASS [6 welche Abrechnung]';
END $$;

-- [7] zwei Nachfragen offen: was die erste abgehakt hat, steht in der zweiten nicht mehr. 45,00 - 14,99 = 30,01
DO $$
DECLARE a int; r int[]; q1 bigint; q2 bigint; twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 20.00, twoy); PERFORM pg_temp.queue(a); q1 := pg_temp.last();
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 980, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 45.00))), pg_temp.queue(a); q2 := pg_temp.last();
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), message_id = 1000 + id WHERE id = q1;
  PERFORM pg_temp.tap('each', '7641', q1);
  PERFORM pg_temp.soll('7 erste', pg_temp.tap('low_yes') || '|' || pg_temp.state(r[1]), 'Beispiel-Streaming habe ich abgehakt. | none|05.01.=20.01.-14.99');
  PERFORM pg_temp.soll('7 zweite Karte', split_part(pg_temp.shown(q2), 'GEPLANTE ZAHLUNGEN / ', 2), format('Musik-Abo (%s) 10,99 € / Beispiel-Streaming 14,99 € / Musik-Abo (%s) 10,99 €', pg_temp.tag(5, 'Januar'), pg_temp.tag(5, 'Februar')));
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), message_id = 1000 + id WHERE id = q2;
  PERFORM pg_temp.tap('each', '7641', q2);
  PERFORM pg_temp.soll('7 Schritt 1', split_part(pg_temp.alive(), ' # ', 1), 'Zahlung 1 von 3: Ist Musik-Abo (' || pg_temp.tag(5, 'Januar') || ') enthalten?');
  PERFORM pg_temp.soll('7 Schritt 1 Nein', pg_temp.tap('low_no'), 'Musik-Abo (' || pg_temp.tag(5, 'Januar') || ') bleibt offen bis zur nächsten Kreditkartenabrechnung. | next');
  PERFORM pg_temp.soll('7 Schritt 2', split_part(pg_temp.alive(), ' # ', 1), 'Zahlung 2 von 3: Ist Beispiel-Streaming enthalten?');
  PERFORM pg_temp.soll('7 Schritt 2 Ja', pg_temp.tap('low_yes') || '|' || split_part(pg_temp.sums(a), ' ', 2), 'Beispiel-Streaming habe ich abgehakt. | next|-30.01');
  RAISE NOTICE 'PASS [7 zwei Nachfragen]';
END $$;
-- [8] antwortet ein Mitglied, erfaehrt der Owner, was sich geaendert hat; nach einem Nein und bei eigenen Antworten nichts
DO $$
DECLARE a int; r jsonb; x record; two jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]'; twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  FOR x IN SELECT * FROM (VALUES ('7642', 'yes', 412.80, two, 'both', ' hat bestätigt, was über die Kreditkarte läuft: Beispiel-Streaming und Musik-Abo (🏦 Mietkonto). Du musst nichts tun.'),
                                 ('7642', 'yes', 12.00, twoy, 'low_yes', ' hat bestätigt, was über die Kreditkarte läuft: Musik-Abo (🏦 Mietkonto). Du musst nichts tun.'),
                                 ('7642', NULL, 412.80, twoy, 'bill_yes', ' hat bestätigt, was über die Kreditkarte läuft: Beispiel-Streaming und Musik-Abo (🏦 Mietkonto). Du musst nichts tun.'),
                                 ('7642', NULL, 412.80, '[]', 'bill_yes', NULL), ('7642', 'yes', 412.80, two, 'none', NULL), ('7641', 'yes', 412.80, two, 'both', NULL)) v(chat, sender, bill, rps, key, want) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct('Mietkonto', '__cb_p__'); IF x.sender IS NOT NULL THEN PERFORM pg_temp.sender(a); END IF;
    PERFORM pg_temp.jan(a, x.bill, x.rps), pg_temp.queue(a, '7642');
    r := finance.fn_prompt_answer_card_bill(jsonb_build_object('prompt', (SELECT to_jsonb(c) FROM agent.chat_prompts c WHERE c.id = pg_temp.last()), 'key', x.key, 'chat_id', x.chat, 'lang', 'de'));
    PERFORM pg_temp.soll('8 Hinweis ' || concat_ws(' ', x.chat, x.key, x.bill), (r->>'ok') || COALESCE(r->>'owner_notice', '-'), 'true' || COALESCE('Petra' || x.want, '-'));
    UPDATE finance.accounts SET name = '__cb_weg_' || a || '__' WHERE id = a;
  END LOOP;
  RAISE NOTICE 'PASS [8 Hinweis an den Owner]';
END $$;

-- [9] die Folgefrage einer bereitgelegten Frage ist keine neue Meldung am naechsten Morgen
DO $$
DECLARE a int;
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]');
  PERFORM pg_temp.soll('9 bereit', pg_temp.queue(a, '7642'), 'payments 7641 bereitgelegt');
  PERFORM finance.fn_card_bill_morning('{"person_id": "__cb_o__", "chat_id": "7641", "role": "owner"}'), pg_temp.tap('each');
  PERFORM pg_temp.tap('card_yes');
  PERFORM pg_temp.soll('9 naechster Morgen', split_part(pg_temp.alive(), ':', 1) || finance.fn_card_bill_morning('{"person_id": "__cb_o__", "chat_id": "7641", "role": "owner"}')::text, 'Zahlung 2 von 2[]');
  RAISE NOTICE 'PASS [9 Folgefrage]';
END $$;
-- [10] das Ja aendert an gebuchten Auszuegen nichts; danach rechnet jede Abrechnung so, als haette die Zahlung am Tag nach der letzten Abrechnung begonnen (Vergleichskonto). Das Storno fuehrt zurueck.
--      Von Hand: 60,00 am 25., Abrechnungen je 100,00 -> Maerz 40,00. Am 28.: der 28.2. und der 28.3. warten beide, 120,00 passen nicht in 100,00
DO $$
DECLARE a int; c int; f int; r int; q int; x record; v0 text; v1 text; w0 text; w1 text; d date; n int := 0;
BEGIN
  FOR x IN SELECT d.due, m.amt, m.unit, b.jan, b.feb, b.bill FROM (VALUES (3), (10), (22), (25), (28)) d(due)
             CROSS JOIN (VALUES (60.00, 'month'), (240.00, 'year')) m(amt, unit) CROSS JOIN (VALUES (28, 27, 100.00), (5, 5, 398.20), (20, 24, 130.00)) b(jan, feb, bill) LOOP BEGIN   -- je Runde zurueckgerollt, sonst waechst der Bestand mit
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.rp(a, 'Beispiel-Streaming', -x.amt, pg_temp.day(1, x.due), x.unit);
    c := pg_temp.acct(); PERFORM pg_temp.sender(c);
    PERFORM pg_temp.run(k, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, x.jan), x.bill))) FROM unnest(ARRAY[a, c]) k;
    w0 := pg_temp.state(r) || pg_temp.sums(a);
    PERFORM pg_temp.run(k, pg_temp.day(2, 1), pg_temp.feb(), 1000 - x.bill, jsonb_build_array(pg_temp.bill(pg_temp.day(2, x.feb), x.bill))) FROM unnest(ARRAY[a, c]) k;
    v0 := pg_temp.sums(a) || pg_temp.bills(a);
    PERFORM pg_temp.mark(r, 'yes', now()), finance.fn_card_payment_begin(a, ARRAY[r]);
    PERFORM pg_temp.soll(format('10 Auszug bleibt %s %s', x.due, x), pg_temp.sums(a) || pg_temp.bills(a), v0);
    d := CASE x.unit WHEN 'year' THEN pg_temp.day(1, x.due) + interval '1 year' WHEN 'month' THEN CASE WHEN x.due > x.feb THEN pg_temp.day(2, x.due) ELSE pg_temp.day(3, x.due) END END;
    q := pg_temp.rp(c, 'Beispiel-Streaming', -x.amt, d, x.unit); PERFORM pg_temp.mark(q);
    PERFORM pg_temp.soll(format('10 wartet %s', x), (SELECT string_agg(o.due_date::text, ',' ORDER BY 1) FROM finance.fn_card_payment_open(a, pg_temp.day(1, 1), pg_temp.day(4, 30)) o),
                                                 (SELECT string_agg(o.due_date::text, ',' ORDER BY 1) FROM finance.fn_card_payment_open(c, pg_temp.day(1, 1), pg_temp.day(4, 30)) o));
    PERFORM pg_temp.run(k, pg_temp.day(3, 1), pg_temp.day(3, 31), 1000 - 2 * x.bill, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 28), 100))) FROM unnest(ARRAY[a, c]) k;
    v1 := pg_temp.sums(a) || ' ' || pg_temp.bills(a);
    PERFORM pg_temp.soll(format('10 Maerz %s', x), v1, pg_temp.sums(c) || ' ' || pg_temp.bills(c));
    IF x.unit = 'month' AND x.bill = 100 AND x.due IN (25, 28) THEN n := n + 1;
      PERFORM pg_temp.soll('10 von Hand ' || x.due, pg_temp.bills(a), CASE x.due WHEN 25 THEN 'yes 28.03. 100.00 -> 40.00 1/0' ELSE 'yes 28.03. 100.00 -> 100.00 0/2' END); END IF;
    PERFORM pg_temp.void(a), pg_temp.void(a);
    w1 := pg_temp.state(r) || pg_temp.sums(a);
    PERFORM pg_temp.soll(format('10 Storno %s', x), w1, w0);
    -- Februar noch einmal eingelesen: was im Januar steckt, kommt nicht in den Februar. Was der Januar-Auszug selbst uebersprang (bis zum 21.),
    -- bleibt es auch: Das Ja oeffnet nur Termine des juengsten Auszugs, sonst fuehrte dessen Storno nicht zurueck
    f := pg_temp.acct(); PERFORM pg_temp.sender(f); PERFORM pg_temp.run(f, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, x.jan), x.bill)));
    d := CASE WHEN x.due > x.jan AND x.due > 21 THEN pg_temp.day(1, x.due) WHEN x.unit = 'year' THEN pg_temp.day(1, x.due) + interval '1 year' ELSE pg_temp.day(2, x.due) END;
    PERFORM pg_temp.mark(pg_temp.rp(f, 'Beispiel-Streaming', -x.amt, d, x.unit));
    PERFORM pg_temp.run(k, pg_temp.day(2, 1), pg_temp.feb(), 1000 - x.bill, jsonb_build_array(pg_temp.bill(pg_temp.day(2, x.feb), x.bill))) FROM unnest(ARRAY[a, f]) k;
    PERFORM pg_temp.soll(format('10 Februar neu %s', x), pg_temp.bills(a), pg_temp.bills(f));
    IF x.unit = 'month' AND x.bill = 100 AND x.due = 25 THEN n := n + 1; PERFORM pg_temp.soll('10 Februar neu von Hand', pg_temp.bills(a), 'yes 27.02. 100.00 -> 40.00 1/0'); END IF;
    RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  PERFORM pg_temp.soll('10 Faelle von Hand', n::text, '3');
  -- Abrechnung 27.2., Termin 25.2.; der Kontostand aus dem Chat uebersprang ihn und wird nach dem Ja zurueckgenommen: im Maerz steckt nur der 25.3., 100,00 - 14,99
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(2, 25));
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 27), 100)));
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', a, 'confirmed_balance', 900, 'reconciliation_date', pg_temp.day(3, 10)::text));
  PERFORM pg_temp.soll('10 Chat uebersprang', pg_temp.state(r), 'fehlt 25.02.');
  PERFORM pg_temp.mark(r, 'yes', now()), finance.fn_card_payment_begin(a, ARRAY[r]);
  PERFORM pg_temp.soll('10 Chat bleibt', pg_temp.state(r), 'fehlt 25.02.'), pg_temp.void(a);
  PERFORM pg_temp.soll('10 Chat zurueck', pg_temp.state(r) || (SELECT count(*) FROM finance.fn_card_payment_open(a, pg_temp.day(1, 1), pg_temp.day(3, 10))), '0');
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 28), 100)));
  PERFORM pg_temp.soll('10 Chat Maerz', pg_temp.bills(a), 'yes 28.03. 100.00 -> 85.01 1/0');
  RAISE NOTICE 'PASS [10 ab der naechsten Abrechnung]';
END $$;
ROLLBACK;
