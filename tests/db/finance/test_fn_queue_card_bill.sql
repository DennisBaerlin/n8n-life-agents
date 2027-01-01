-- tests/db/finance/test_fn_queue_card_bill.sql
-- Fragen und Meldung nach dem Buchen eines Auszugs mit Kreditkartenabrechnung: welche, an wen, wie oft, und was darauf steht (gerendert, deutsch).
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
CREATE FUNCTION pg_temp.missing(p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') e WHERE e->>'metric_key' = 'recurring_missing:' || p_rp)::text $$;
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

DO $$
DECLARE
  a int; b int; r int[]; q bigint; t text; j jsonb;
  two  jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]';
  twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  -- [1] Frage 1: unbekannter Absender, mit Monat; die fehlenden Zahlungen warten bis zur Antwort
  a := pg_temp.acct('Haushaltskonto');
  r := pg_temp.jan(a, 412.80, two);
  PERFORM pg_temp.soll('1 Frage', pg_temp.queue(a), 'bill 7641 jetzt');
  q := pg_temp.last();
  PERFORM pg_temp.soll('1 Karte', pg_temp.shown(q), 'Am ' || pg_temp.tag(20, 'Januar') || ' gingen 412,80 € vom 🏦 Haushaltskonto ab. Ist das deine Kreditkartenabrechnung?'
      || ' # Ist das deine Kreditkartenabrechnung? # [Ja, ist sie][Nein, etwas anderes] # Kreditkartenabrechnung: Abrechnung 412,80 € / Abgebucht am ' || pg_temp.tag(20, 'Januar'));
  PERFORM pg_temp.soll('1 Merker', (SELECT status || ' ' || ask_count || ' ' || low_asks FROM finance.card_bill_senders WHERE account_id = a), 'asked 1 0'),
          pg_temp.soll('1 Zahlungen', (SELECT count(*)::text FROM finance.card_payments WHERE account_id = a), '0');
  b := pg_temp.acct('Reisekasse');
  PERFORM pg_temp.run(b, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80, 'Kreditkartenabrechnung Dezember')));
  PERFORM pg_temp.soll('1 andere Sache', pg_temp.queue(b), 'bill 7641 bereitgelegt');   -- die erste Frage steht noch
  PERFORM pg_temp.soll('1 Monat', pg_temp.shown(pg_temp.last()), 'Am ' || pg_temp.tag(20, 'Januar') || ' gingen 412,80 € vom Konto 🏦 Reisekasse ab (Abrechnung Dezember). Ist das deine Kreditkartenabrechnung?'
      || ' # Ist das deine Kreditkartenabrechnung? # [Ja, ist sie][Nein, etwas anderes] # Kreditkartenabrechnung: Abrechnung Dezember 412,80 € / Abgebucht am ' || pg_temp.tag(20, 'Januar'));

  -- [2] Frage 2: bekannter Absender, zwei fehlende Zahlungen; eine allein; drei
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct('Familienkonto'); PERFORM pg_temp.sender(a);
  r := pg_temp.jan(a, 412.80, two);
  PERFORM pg_temp.soll('2 Frage', pg_temp.queue(a), 'payments 7641 jetzt');
  q := pg_temp.last();
  PERFORM pg_temp.soll('2 Karte', pg_temp.shown(q), 'Diese Zahlungen stehen nicht im Kontoauszug vom 🏦 Familienkonto: Beispiel-Streaming 14,99 €, Musik-Abo 10,99 €. Laufen sie über die Kreditkarte?'
      || ' # Diese Zahlungen stehen nicht im Kontoauszug. Laufen sie über die Kreditkarte? # [Ja, beide][Nein, keine][Einzeln wählen]'
      || ' # Zahlungen über die Kreditkarte: Beispiel-Streaming 14,99 € / Musik-Abo 10,99 €');
  PERFORM pg_temp.soll('2 neben Als Text zeigen', (SELECT string_agg(x->>'text', '|') FROM jsonb_array_elements(core.fn_render_prompt(q)->'picture'->'buttons_extra'->0) x), 'Einzeln wählen|Als Text zeigen');
  PERFORM pg_temp.soll('2 Merker', (SELECT string_agg(status || ' ' || ask_count, ', ') FROM finance.card_payments WHERE account_id = a), 'asked 1, asked 1');
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, '[["Beispiel-Streaming",14.99,false]]');
  PERFORM pg_temp.soll('2 eine', pg_temp.queue(a), 'payments 7641 jetzt');
  PERFORM pg_temp.soll('2 eine Karte', split_part(pg_temp.shown(pg_temp.last()), ' # ', 2) || split_part(pg_temp.shown(pg_temp.last()), ' # ', 3) || split_part(pg_temp.shown(pg_temp.last()), ' # ', 4),
      'Diese Zahlung steht nicht im Kontoauszug. Läuft sie über die Kreditkarte?[Ja, über die Karte][Nein, läuft anders]Zahlung über die Kreditkarte: Beispiel-Streaming 14,99 €');
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, two || '[["Sportkurs",60,false]]');
  PERFORM pg_temp.soll('2 drei', pg_temp.queue(a), 'payments 7641 jetzt');
  PERFORM pg_temp.soll('2 drei Knoepfe', split_part(pg_temp.shown(pg_temp.last()), ' # ', 3), '[Ja, alle][Nein, keine][Einzeln wählen]');

  -- [3] Meldung 3, allein und neben einer Frage; die Meldung ohne Knoepfe sperrt die naechste Frage nicht
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct('Gemeinschaftskonto'); PERFORM pg_temp.sender(a), pg_temp.jan(a, 398.20, twoy);
  PERFORM pg_temp.soll('3 Meldung', pg_temp.queue(a), 'erledigt 7641 jetzt');
  q := pg_temp.last('card_bill_done');
  PERFORM pg_temp.soll('3 Karte', pg_temp.shown(q), 'Kreditkartenabrechnung vom ' || pg_temp.tag(20, 'Januar') || ' über 398,20 €, 🏦 Gemeinschaftskonto. Darin enthalten: Beispiel-Streaming 14,99 €, Musik-Abo 10,99 €. Beide Zahlungen habe ich abgehakt.'
      || ' # Beide Zahlungen habe ich abgehakt. # Kreditkartenabrechnung: Abrechnung 398,20 € / Abgebucht am ' || pg_temp.tag(20, 'Januar') || ' / DARIN ENTHALTEN / Beispiel-Streaming 14,99 € / Musik-Abo 10,99 €');
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), message_id = 77 WHERE id = q;
  a := pg_temp.acct(); PERFORM pg_temp.jan(a, 412.80, '[]');
  PERFORM pg_temp.soll('3 Meldung steht noch', pg_temp.queue(a), 'bill 7641 jetzt');
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,false]]');
  PERFORM pg_temp.soll('3 und Frage 2', pg_temp.queue(a), 'erledigt 7641 jetzt, payments 7641 bereitgelegt');
  PERFORM pg_temp.soll('3 eine', split_part(pg_temp.shown(pg_temp.last('card_bill_done')), ' # ', 2), 'Die Zahlung habe ich abgehakt.');

  -- [4] Morgen und Liste „Offen“: die bereitgelegte Frage genau einmal; nach dem Storno keine mehr
  q := pg_temp.last();
  j := finance.fn_card_bill_morning('{"person_id": "__cb_o__", "chat_id": "7641", "role": "owner"}');
  PERFORM pg_temp.soll('4 Morgen', (SELECT string_agg(e->>'key', ',') FROM jsonb_array_elements(j) e), 'card_bill:' || a),
          pg_temp.soll('4 zweiter Morgen', finance.fn_card_bill_morning('{"person_id": "__cb_o__", "chat_id": "7641", "role": "owner"}')::text, '[]');
  j := finance.fn_card_bill_open_item(q, (SELECT payload FROM agent.chat_prompts WHERE id = q));
  PERFORM pg_temp.soll('4 Offen', concat_ws('|', j->>'key', j->>'emoji', j->>'prompt_id' = q::text, core.fn_ui_render_values(j->'name', 'de') #>> '{}', core.fn_ui_render_values(j->'text', 'de') #>> '{}', core.fn_ui_render_values(j->'button', 'de') #>> '{}'),
      'card_bill:' || a || '|💳|t|Kreditkartenabrechnung|Läuft Musik-Abo über die Kreditkarte?|Zahlungen ansehen');
  PERFORM finance.fn_void_bank_statement(jsonb_build_object('account_id', a));
  PERFORM pg_temp.soll('4 nach Storno', finance.fn_card_bill_open_item(q, (SELECT payload FROM agent.chat_prompts WHERE id = q))::text, NULL);
  FOR t, j IN SELECT * FROM (VALUES ('Ist die Abbuchung vom 5. Januar deine Kreditkartenabrechnung?|Abrechnung ansehen', '{"ask":"bill"}'::jsonb), ('Laufen 3 Zahlungen über die Kreditkarte?|Zahlungen ansehen', '{"ask":"payments","items":[{},{},{}]}'),
      ('Die Abrechnung vom 5. Januar ist niedriger als geplant.|Abrechnung ansehen', '{"ask":"low"}')) v(w, p) LOOP
    PERFORM pg_temp.soll('4 Satz', core.fn_ui_render_values(finance.fn_card_bill_open_text(j, make_date(extract(year FROM CURRENT_DATE)::int, 1, 5))->'text', 'de') #>> '{}' || '|'
        || (core.fn_ui_render_values(finance.fn_card_bill_open_text(j, CURRENT_DATE)->'button', 'de') #>> '{}'), t);
  END LOOP;
  RAISE NOTICE 'PASS [1-4 Karten]';
END $$;

-- [5] Nachfrage bei zu niedriger Abrechnung
DO $$
DECLARE
  a int; r int[]; i int;
  twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct('Mietkonto'); PERFORM pg_temp.sender(a);
  r := pg_temp.jan(a, 20.00, twoy);
  PERFORM pg_temp.soll('5 Frage', pg_temp.queue(a), 'low 7641 jetzt');
  PERFORM pg_temp.soll('5 Karte', pg_temp.shown(pg_temp.last()), 'Kreditkartenabrechnung vom ' || pg_temp.tag(20, 'Januar') || ' über 20,00 €, 🏦 Mietkonto. Diese Zahlungen kosten insgesamt mehr: Beispiel-Streaming 14,99 €, Musik-Abo 10,99 €. Ist trotzdem eine davon enthalten?'
      || ' # Diese Zahlungen kosten insgesamt mehr als die Abrechnung. Ist trotzdem eine davon enthalten? # [Nein, keine][Einzeln wählen]'
      || ' # Abrechnung niedriger als geplant: Abrechnung 20,00 € / Abgebucht am ' || pg_temp.tag(20, 'Januar') || ' / GEPLANTE ZAHLUNGEN / Beispiel-Streaming 14,99 € / Musik-Abo 10,99 €');
  -- gebucht ist nichts
  PERFORM pg_temp.soll('5 Alltag', pg_temp.sums(a) || '|' || pg_temp.state(r[1]), 'offen -20.00 einmalig 0.00 Rest -20.00 einzeln - Stand 980.00|');
  -- Februar wieder zu niedrig: zweite Nachfrage; Maerz: keine mehr
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 980, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 20.00)));
  PERFORM pg_temp.soll('5 zweite', pg_temp.queue(a), 'low 7641 bereitgelegt');
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 960, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 20), 20.00)));
  PERFORM pg_temp.soll('5 dritte', pg_temp.queue(a), '-');
  -- eine passende Abrechnung stellt die Nachfrage wieder frei (3 mal 25,98 = 77,94 offen, dazu der April)
  PERFORM pg_temp.run(a, pg_temp.day(4, 1), pg_temp.day(4, 30), 940, jsonb_build_array(pg_temp.bill(pg_temp.day(4, 20), 300.00)));
  DELETE FROM agent.chat_prompts;
  PERFORM pg_temp.soll('5 passend', pg_temp.queue(a), 'erledigt 7641 jetzt');
  PERFORM pg_temp.soll('5 zurueckgesetzt', (SELECT low_asks::text FROM finance.card_bill_senders WHERE account_id = a), '0');
  PERFORM pg_temp.run(a, pg_temp.day(5, 1), pg_temp.day(5, 31), 640, jsonb_build_array(pg_temp.bill(pg_temp.day(5, 20), 20.00)));
  PERFORM pg_temp.soll('5 danach', pg_temp.queue(a), 'low 7641 bereitgelegt');

  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 12.00, twoy);
  PERFORM pg_temp.soll('5 nur eine passt', pg_temp.queue(a), 'low 7641 jetzt');
  PERFORM pg_temp.soll('5 nur eine passt Karte', substr(pg_temp.shown(pg_temp.last()), strpos(pg_temp.shown(pg_temp.last()), ' # ')), ' # Diese Zahlungen kosten insgesamt mehr als die Abrechnung. Ist Musik-Abo trotzdem enthalten?'
      || ' # [Ja, ist enthalten][Nein, noch offen] # Abrechnung niedriger als geplant: Abrechnung 12,00 € / Abgebucht am ' || pg_temp.tag(20, 'Januar') || ' / GEPLANTE ZAHLUNGEN / Beispiel-Streaming 14,99 € / Musik-Abo 10,99 €');
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := pg_temp.jan(a, 10.00, '[["Beispiel-Streaming",14.99,true]]');
  PERFORM pg_temp.soll('5 keine passt', pg_temp.queue(a) || pg_temp.state(r[1]), '-');
  RAISE NOTICE 'PASS [5 Nachfrage]';
END $$;

-- [6] Erkennen: wie oft, wen, wann gar nicht
DO $$
DECLARE
  a int; r int[]; x record; v_stand numeric;
  two jsonb := '[["Beispiel-Streaming",14.99,false],["Musik-Abo",10.99,false]]';
  c_iban jsonb := '{"counterparty_iban": "DE89370400440532013000"}';
BEGIN
  -- zweimal ohne Antwort: die dritte Abrechnung fragt nicht, auch nicht nach den Zahlungen
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.jan(a, 412.80, '[]');
  PERFORM pg_temp.soll('6 erste', pg_temp.queue(a), 'bill 7641 jetzt');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('6 zweite', pg_temp.queue(a), 'bill 7641 bereitgelegt');
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 487.20, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 20), 100)));
  PERFORM pg_temp.soll('6 dritte', pg_temp.queue(a), '-');
  -- dasselbe fuer die Zahlungen
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 412.80, two);
  PERFORM pg_temp.soll('6 Zahlungen erste', pg_temp.queue(a), 'payments 7641 jetzt');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('6 Zahlungen zweite', pg_temp.queue(a), 'payments 7641 bereitgelegt');
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 487.20, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 20), 100)));
  PERFORM pg_temp.soll('6 Zahlungen dritte', pg_temp.queue(a), '-');

  -- Absender erst nur mit Namen, dann mit Namen und IBAN: dasselbe Nein, der Merker lernt die IBAN dazu
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a, 'no');
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80) || c_iban));
  PERFORM pg_temp.soll('6 Nein', pg_temp.queue(a), '-');
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80) || c_iban));
  PERFORM pg_temp.soll('6 Ja', pg_temp.queue(a), '-');
  PERFORM pg_temp.soll('6 Ja lernt', (SELECT array_to_string(keys, ',') || '|' || count(*) OVER () FROM finance.card_bill_senders WHERE account_id = a), 'iban:DE89370400440532013000,name:musterbank|1');
  PERFORM pg_temp.soll('6 Ja erkannt', pg_temp.bills(a), 'yes 20.01. 412.80 -> 412.80 0/0');

  -- zwei Abrechnungen in einem Auszug, die zweite verraet erst die IBAN der ersten: beide gelten, der Termin am 12. steckt in der zweiten (50,00 - 14,99)
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a); r := ARRAY[pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 12))]; PERFORM pg_temp.mark(r[1]);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 10), 100) || c_iban, pg_temp.bill(pg_temp.day(1, 20), 50) || c_iban || '{"counterparty": ""}'));
  PERFORM pg_temp.soll('6 zweite gelernt vorher', pg_temp.bills(a) || pg_temp.state(r[1]), 'yes 10.01. 100.00 -> 100.00 0/0, ask 20.01. 50.00 -> 50.00 0/0');
  PERFORM pg_temp.soll('6 zweite gelernt Karte', pg_temp.queue(a), 'erledigt 7641 jetzt');
  PERFORM pg_temp.soll('6 zweite gelernt', pg_temp.bills(a) || ' ' || pg_temp.state(r[1]) || ' ' || finance.fn_get_balance(a), 'yes 10.01. 100.00 -> 100.00 0/0, yes 20.01. 50.00 -> 35.01 1/0 12.01.=20.01.-14.99 850.00');

  -- der Auszug nennt weder Name noch IBAN noch Mandat: gefragt wird trotzdem, und die Antwort gilt fuer die naechste ebenso namenlose, mit anderem Zweck
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct();
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 412.80, 'Kreditkartenabrechnung Januar') || '{"counterparty": "", "counterparty_iban": "", "creditor_id": "", "mandate_ref": ""}'));
  PERFORM pg_temp.soll('6 ohne Absender', pg_temp.queue(a), 'bill 7641 jetzt');
  UPDATE finance.card_bill_senders SET status = 'yes', answered_at = now() WHERE account_id = a;
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 587.20, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100, 'KREDITKARTE Umsatz 02') || '{"counterparty": ""}', pg_temp.bill(pg_temp.day(2, 21), 50) || '{"counterparty": "Kartenbank Nord"}'));
  PERFORM pg_temp.soll('6 ohne Absender danach', pg_temp.bills(a), 'yes 20.02. 100.00 -> 100.00 0/0, ask 21.02. 50.00 -> 50.00 0/0');

  -- keine Frage: eigenes Kartenkonto ohne IBAN, Jahrespreis, Gebuehr desselben Absenders, Abrechnung als Zahlung geplant
  FOR x IN SELECT * FROM (VALUES ('Jahrespreis', 'Jahrespreis Kreditkarte', NULL, NULL), ('Gebuehr', 'Kontoführung', NULL, NULL), ('eigenes Kartenkonto', 'Kreditkartenabrechnung', 'Kreditkarte Musterbank', NULL),
                                 ('geplant', 'Kreditkartenabrechnung', NULL, 'Kreditkartenabrechnung Musterbank')) v(was, zweck, konto, plan) LOOP
    a := pg_temp.acct();
    -- der Ausgleich steht schon als Uebertrag auf das eigene Kartenkonto, dessen IBAN niemand gespeichert hat
    IF x.konto IS NOT NULL THEN
      PERFORM pg_temp.soll('6 Uebertrag', finance.fn_book_transfer(jsonb_build_object('from_account_id', a, 'to_account_id', pg_temp.acct(x.konto), 'amount', 398.20,
                'transaction_date', pg_temp.day(1, 20)))->>'ok', 'true');
    END IF;
    IF x.plan IS NOT NULL THEN PERFORM pg_temp.rp(a, x.plan, -100, pg_temp.day(1, 20)); END IF;
    PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), 398.20, x.zweck)));
    PERFORM pg_temp.soll('6 keine Frage: ' || x.was, pg_temp.queue(a) || COALESCE(pg_temp.bills(a), ''), '-');
  END LOOP;

  -- wen: Mitglied fragt es selbst, Haushalts- und Kinderkonto den Owner; geschickt hat den Auszug jeweils jemand anderes
  FOR x IN SELECT * FROM (VALUES ('__cb_p__', '7641', 'bill 7642 bereitgelegt'), (NULL, '7642', 'bill 7641 bereitgelegt'), ('__cb_k__', '7643', 'bill 7641 bereitgelegt')) v(inhaber, chat, want) LOOP
    DELETE FROM agent.chat_prompts;
    a := pg_temp.acct(NULL, x.inhaber); PERFORM pg_temp.jan(a, 412.80, '[]');
    PERFORM pg_temp.soll('6 Inhaber ' || COALESCE(x.inhaber, 'Haushalt'), pg_temp.queue(a, x.chat), x.want);
  END LOOP;

  -- gefragt wird nur nach Ausgaben dieses Kontos: kein Uebertrag, keine Einnahme
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  r := ARRAY[pg_temp.rp(a, 'Aufs Sparkonto', -50, pg_temp.day(1, 5)), pg_temp.acct()];
  UPDATE finance.recurring_payments SET target_account_id = r[2] WHERE id = r[1];
  PERFORM pg_temp.rp(a, 'Taschengeld', 30, pg_temp.day(1, 5)), pg_temp.jan(a, 412.80, '[]');
  PERFORM pg_temp.soll('6 Uebertrag und Einnahme', pg_temp.queue(a), '-');
  PERFORM pg_temp.soll('6 ohne Auszug', finance.fn_queue_card_bill('{"statement_id": -1, "chat_id": "7641"}')::text, '{"ok": true}');
  RAISE NOTICE 'PASS [6 Erkennen und Fragen]';
END $$;
-- [7] Kuendigungs-Frage zu einer Zahlung, die zweimal fehlte: Frage 2 geht vor, erst ab Tag 8 ohne Antwort kommt sie; nach „Nein“ sofort, nach „Ja“ nie
DO $$
DECLARE a int; r int[];
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  r := pg_temp.jan(a, 100, '[["Beispiel-Streaming",14.99,false]]');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 900, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('7 fehlt zweimal', pg_temp.state(r[1]), 'fehlt 05.01. 05.02.');
  PERFORM pg_temp.soll('7 vor der Frage', pg_temp.missing(r[1]), 'true');
  PERFORM pg_temp.queue(a);
  PERFORM pg_temp.soll('7 gefragt', pg_temp.missing(r[1]), 'false');
  UPDATE finance.card_payments SET asked_at = now() - interval '7 days' WHERE root_id = r[1];
  PERFORM pg_temp.soll('7 Tag 7', pg_temp.missing(r[1]), 'false');
  UPDATE finance.card_payments SET asked_at = now() - interval '8 days' WHERE root_id = r[1];
  PERFORM pg_temp.soll('7 Tag 8', pg_temp.missing(r[1]), 'true');
  UPDATE finance.card_payments SET asked_at = now(), status = 'no', answered_at = now() WHERE root_id = r[1];
  PERFORM pg_temp.soll('7 Nein', pg_temp.missing(r[1]), 'true');
  UPDATE finance.card_payments SET status = 'yes' WHERE root_id = r[1];
  PERFORM pg_temp.soll('7 Ja', pg_temp.missing(r[1]), 'false');
  RAISE NOTICE 'PASS [7 Kuendigungs-Frage]';
END $$;
-- [8] zwei Termine derselben Zahlung: der Tag steht dabei, in Liste, Bild und Meldung. Kontoname aus zwei Woertern; halb beantwortete Frage unter „Offen“
DO $$
DECLARE
  a int; w text; j jsonb; d1 text := ' (' || pg_temp.tag(5, 'Januar') || ')'; d2 text := ' (' || pg_temp.tag(5, 'Februar') || ')';
  twoy jsonb := '[["Beispiel-Streaming",14.99,true],["Musik-Abo",10.99,true]]';
BEGIN
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 20.00, twoy);
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 980, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 20.00))), pg_temp.queue(a);
  w := pg_temp.shown(pg_temp.last());
  PERFORM pg_temp.soll('8 Liste', split_part(split_part(w, 'insgesamt mehr: ', 2), '. Ist trotzdem', 1),
      format('Beispiel-Streaming%1$s 14,99 €, Musik-Abo%1$s 10,99 €, Beispiel-Streaming%2$s 14,99 €, Musik-Abo%2$s 10,99 €', d1, d2));
  PERFORM pg_temp.soll('8 Bild', split_part(w, 'GEPLANTE ZAHLUNGEN / ', 2),
      format('Beispiel-Streaming%1$s 14,99 € / Musik-Abo%1$s 10,99 € / Beispiel-Streaming%2$s 14,99 € / Musik-Abo%2$s 10,99 €', d1, d2));
  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.jan(a, 10.00, '[["Beispiel-Streaming",14.99,true]]');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 990, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 398.20))), pg_temp.queue(a);
  PERFORM pg_temp.soll('8 Meldung', split_part(pg_temp.shown(pg_temp.last('card_bill_done')), 'DARIN ENTHALTEN / ', 2), format('Beispiel-Streaming%s 14,99 € / Beispiel-Streaming%s 14,99 €', d1, d2));

  DELETE FROM agent.chat_prompts;
  a := pg_temp.acct('Gemeinsames Konto'); PERFORM pg_temp.jan(a, 412.80, '[]'), pg_temp.queue(a);
  PERFORM pg_temp.soll('8 Kontoname', split_part(pg_temp.shown(pg_temp.last()), '. Ist das', 1), 'Am ' || pg_temp.tag(20, 'Januar') || ' gingen 412,80 € vom Konto 🏦 Gemeinsames Konto ab');

  FOR w, j IN SELECT * FROM (VALUES ('Laufen Beispiel-Streaming und Musik-Abo über die Kreditkarte?', '{"step": 0}'::jsonb), ('Läuft Musik-Abo über die Kreditkarte?', '{"step": 1}')) v(x, y) LOOP
    PERFORM pg_temp.soll('8 Offen ' || (j->>'step'), core.fn_ui_render_values(finance.fn_card_bill_open_text(j || '{"ask":"payments","items":[{"name":"Beispiel-Streaming"},{"name":"Musik-Abo"}]}', CURRENT_DATE)->'text', 'de') #>> '{}', w);
  END LOOP;
  RAISE NOTICE 'PASS [8 gleiche Namen]';
END $$;
ROLLBACK;
