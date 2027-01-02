-- tests/db/finance/test_fn_balance_order_card.sql
-- finance.fn_balance_order_card: Bild, Text-Fassung und Knoepfe der Frage zum Dauerauftrag, gerendert wie beim Senden (core.fn_render_prompt).
--   Woertlich die freigegebenen Texte; Betraege von Hand: Zahlungen 1.465,98 im Monat (Miete 1.180, Strom 96, Kfz 1.020 im Jahr = 85, Sportverein 39,90,
--   Internet 39,10, Streaming 14,99, Musik 10,99) + 50 Puffer = 1.515,98, auf volle 50 sind das 1.550.
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bo', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__bo_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7711,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__bo_p__','first_name','Jonas','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7712,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__bo_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7713,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__bo_o__', 'Olli Muster', 'owner'), ('__bo_p__', 'Jonas Muster', 'partner'), ('__bo_k__', 'Kim Muster', 'child')
ON CONFLICT (person_id) DO NOTHING;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('balance_order', 'finance.fn_prompt_answer_balance_order', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
UPDATE finance.accounts SET status = 'closed';
DELETE FROM agent.chat_prompts; DELETE FROM finance.bank_todos;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.card.before', 'de', 'Vorher', 'finance'), ('finance.card.after', 'de', 'Nachher', 'finance'), ('core.list.stamp', 'de', 'Stand {date}', 'core'), ('core.list.show_text', 'de', 'Als Text zeigen', 'core'),
  ('core.list.picture_of', 'de', 'Bild {i} von {n}', 'core'), ('core.reminders.btn_off', 'de', '🔕 Solche Erinnerungen abschalten', 'core'), ('core.reminders.card_footer', 'de', 'Abschalten: /reminders', 'core'),
  ('core.fmt.on_last_day', 'de', 'am Monatsende', 'core'), ('core.fmt.day_month', 'de', '{day}. {month}', 'core'), ('core.fmt.day_month_year', 'de', '{day}. {month} {year}', 'core'),
  ('core.fmt.month_1', 'de', 'Januar', 'core'), ('core.fmt.month_2', 'de', 'Februar', 'core'), ('core.fmt.month_3', 'de', 'März', 'core'), ('core.fmt.month_4', 'de', 'April', 'core'),
  ('core.fmt.month_5', 'de', 'Mai', 'core'), ('core.fmt.month_6', 'de', 'Juni', 'core'), ('core.fmt.month_7', 'de', 'Juli', 'core'), ('core.fmt.month_8', 'de', 'August', 'core'),
  ('core.fmt.month_9', 'de', 'September', 'core'), ('core.fmt.month_10', 'de', 'Oktober', 'core'), ('core.fmt.month_11', 'de', 'November', 'core'), ('core.fmt.month_12', 'de', 'Dezember', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.balance_order.title_short', 'de', 'Dauerauftrag reicht nicht', 'finance'),
  ('finance.balance_order.title_tight', 'de', 'Dauerauftrag ist knapp', 'finance'),
  ('finance.balance_order.title_high', 'de', 'Dauerauftrag ist zu hoch', 'finance'),
  ('finance.balance_order.title_missing', 'de', 'Dauerauftrag fehlt', 'finance'),
  ('finance.balance_order.title_calc', 'de', 'Regelmäßige Zahlungen', 'finance'),
  ('finance.card.from_account', 'de', 'von {account}', 'finance'),
  ('finance.card.to_account', 'de', 'auf {account}', 'finance'),
  ('finance.card.amount', 'de', 'Betrag', 'finance'),
  ('finance.label.effective_from', 'de', 'Gilt ab', 'finance'),
  ('finance.card.when', 'de', 'Wann', 'finance'),
  ('finance.card.every_month_day', 'de', 'am {day}. jedes Monats', 'finance'),
  ('finance.balance_order.where_bank', 'de', 'bei {bank}', 'finance'),
  ('finance.balance_order.where_unknown', 'de', 'bei der Bank von „{account}“', 'finance'),
  ('finance.balance_order.out_konto', 'de', 'Vom {account}', 'finance'),
  ('finance.balance_order.out_account', 'de', 'Vom Konto {account}', 'finance'),
  ('finance.balance_order.on_konto', 'de', 'Auf dem {account}', 'finance'),
  ('finance.balance_order.on_account', 'de', 'Auf dem Konto {account}', 'finance'),
  ('finance.balance_order.onto_konto', 'de', 'auf das {account}', 'finance'),
  ('finance.balance_order.onto_account', 'de', 'auf das Konto {account}', 'finance'),
  ('finance.balance_order.hint_change', 'de', 'Ändere den Dauerauftrag {where} selbst.', 'finance'),
  ('finance.balance_order.hint_setup', 'de', 'Richte den Dauerauftrag {where} selbst ein.', 'finance'),
  ('finance.balance_order.warn', 'de', '{out} gehen dann jeden Monat {amount} mehr ab, als regelmäßig ankommen.', 'finance'),
  ('finance.balance_order.ask', 'de', '{reason} {ask}', 'finance'),
  ('finance.balance_order.reason_short', 'de', 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: {out} gehen jeden Monat {outflow} ab, das sind {gap} mehr, als ankommen.', 'finance'),
  ('finance.balance_order.reason_tight', 'de', 'Der Dauerauftrag zum Ausgleich ist knapp: {on} bleiben jeden Monat nur {left} Puffer, geplant sind {buffer}.', 'finance'),
  ('finance.balance_order.reason_short_soon', 'de', 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: Erhöht auf {amount} reicht er auf Dauer, nur am Anfang kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.reason_tight_soon', 'de', 'Der Dauerauftrag zum Ausgleich ist knapp: Erhöht auf {amount} reicht er auf Dauer, nur am Anfang kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.reason_missing_soon', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag: {amount} reichen auf Dauer, nur am Anfang kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.title_calc_from', 'de', 'Zahlungen ab {day}', 'finance'),
  ('finance.balance_order.reason_high', 'de', 'Der Dauerauftrag zum Ausgleich ist zu hoch: {out} gehen jeden Monat {outflow} ab, es kommen {inflow} an.', 'finance'),
  ('finance.balance_order.reason_high_cause', 'de', 'Der Dauerauftrag zum Ausgleich ist bald zu hoch: Ab {month} fällt „{name}“ mit {amount} im Monat weg.', 'finance'),
  ('finance.balance_order.reason_missing', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag: {out} gehen jeden Monat {outflow} ab, es kommt aber weniger an.', 'finance'),
  ('finance.balance_order.reason_missing_tight', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag: {on} bleiben jeden Monat nur {left} Puffer, geplant sind {buffer}.', 'finance'),
  ('finance.balance_order.ask_change', 'de', 'Änderst du ihn selbst {where}?', 'finance'),
  ('finance.balance_order.ask_setup', 'de', 'Richtest du ihn selbst {where} ein?', 'finance'),
  ('finance.balance_order.ask_account', 'de', 'Von welchem Konto soll das Geld kommen?', 'finance'),
  ('finance.balance_order.calc_all', 'de', 'Dazu kommen {buffer} Puffer, aufgerundet auf volle {step} sind das {amount}.', 'finance'),
  ('finance.balance_order.calc_rest', 'de', 'Davon kommen {have} schon an, für den Rest und {buffer} Puffer reichen aufgerundet {amount}.', 'finance'),
  ('finance.balance_order.calc_covered', 'de', 'Es kommen schon {have} an, davon bleiben aber nur {left} statt {buffer} Puffer: Aufgerundet reicht ein Dauerauftrag über {amount}.', 'finance'),
  ('finance.balance_order.calc_ask_change', 'de', 'Änderst du den Dauerauftrag selbst {where}?', 'finance'),
  ('finance.balance_order.calc_ask_setup', 'de', 'Richtest du den Dauerauftrag selbst {where} ein?', 'finance'),
  ('finance.balance_order.total', 'de', 'insgesamt im Monat', 'finance'),
  ('finance.balance_order.per_year', 'de', '{amount} im Jahr', 'finance'),
  ('finance.balance_order.everyday', 'de', 'Alltag', 'finance'),
  ('finance.balance_order.section_income', 'de', 'KOMMT SCHON AN', 'finance'),
  ('finance.card.line_from', 'de', 'Von: {account}', 'finance'),
  ('finance.card.line_from_bank', 'de', 'Von: {account} ({bank})', 'finance'),
  ('finance.card.line_to', 'de', 'Auf: {account}', 'finance'),
  ('finance.card.line_to_bank', 'de', 'Auf: {account} ({bank})', 'finance'),
  ('finance.card.line_amount_change', 'de', 'Betrag: vorher {before}, nachher {after}', 'finance'),
  ('finance.card.line_amount', 'de', 'Betrag: {amount}', 'finance'),
  ('finance.card.line_effective', 'de', 'Gilt ab: {date}', 'finance'),
  ('finance.card.line_when', 'de', 'Wann: {when}', 'finance'),
  ('finance.balance_order.line_row', 'de', '{name}: {month} im Monat, {year} im Jahr', 'finance'),
  ('finance.balance_order.line_total', 'de', 'Insgesamt: {amount} im Monat', 'finance'),
  ('finance.balance_order.line_income', 'de', 'Kommt schon an:', 'finance'),
  ('finance.balance_order.btn_yes', 'de', 'Ja, mache ich', 'finance'),
  ('finance.balance_order.btn_yes_done', 'de', 'Bestätigt', 'finance'),
  ('finance.balance_order.btn_keep', 'de', 'Nein, so lassen', 'finance'),
  ('finance.balance_order.btn_keep_done', 'de', 'Dauerauftrag bleibt', 'finance'),
  ('finance.balance_order.btn_none', 'de', 'Nein, keinen', 'finance'),
  ('finance.balance_order.btn_none_done', 'de', 'Kein Dauerauftrag', 'finance'),
  ('finance.balance_order.btn_calc', 'de', 'So gerechnet', 'finance'),
  ('finance.balance_order.btn_calc_done', 'de', 'Rechnung gezeigt', 'finance'),
  ('finance.balance_order.btn_other', 'de', 'Anderes Konto', 'finance'),
  ('finance.balance_order.btn_other_done', 'de', 'Kontowahl gezeigt', 'finance'),
  ('finance.balance_order.order_name', 'de', 'Ausgleich {account}', 'finance'),
  ('finance.balance_order.append_yes', 'de', 'Gut, ich rechne ab {day} mit {amount}.', 'finance'),
  ('finance.balance_order.append_tap_change', 'de', 'Tippe hier, sobald der Dauerauftrag {where} geändert ist.', 'finance'),
  ('finance.balance_order.append_tap_setup', 'de', 'Tippe hier, sobald der Dauerauftrag {where} eingerichtet ist.', 'finance'),
  ('finance.balance_order.append_keep', 'de', 'Der Dauerauftrag bleibt, wie er ist. Zu diesem Betrag frage ich nicht noch einmal.', 'finance'),
  ('finance.balance_order.append_none', 'de', 'Gut, kein Dauerauftrag. Für dieses Konto frage ich nicht noch einmal.', 'finance'),
  ('finance.balance_order.toast_outdated', 'de', 'Dieser Vorschlag ist veraltet, es ist nichts geändert. Wenn nötig, frage ich neu.', 'finance'),
  ('finance.balance_order.owner_notice', 'de', '{member} kümmert sich um den Dauerauftrag {onto}: Ab {day} rechne ich mit {amount}.', 'finance'),
  ('finance.balance_order.owner_notice_anon', 'de', 'Jemand aus dem Haushalt kümmert sich um den Dauerauftrag {onto}: Ab {day} rechne ich mit {amount}.', 'finance'),
  ('finance.open.balance_order_change', 'de', 'Dauerauftrag auf {amount} ändern?', 'finance'),
  ('finance.open.balance_order_setup', 'de', 'Dauerauftrag über {amount} einrichten?', 'finance'),
  ('finance.open.btn_balance_order', 'de', 'Dauerauftrag prüfen', 'finance'),
  ('finance.open.btn_balance_order_done', 'de', 'Die Frage zum Dauerauftrag kommt gleich.', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.acc(p_name text, p_bank text DEFAULT NULL, p_person text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id, bank) VALUES (p_name, 'cash', 'EUR', 'active', p_person, p_bank) RETURNING id $$;
CREATE FUNCTION pg_temp.pay(p_acc int, p_name text, p_amount numeric, p_dom int DEFAULT 1, p_target int DEFAULT NULL, p_n int DEFAULT 1, p_unit text DEFAULT 'month') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, p_name, p_n::smallint, p_unit::finance.schedule_unit, p_dom::smallint, make_date(2020, 1, abs(p_dom)), '2020-01-01', NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
-- Ausgabenkonto mit 1.465,98 im Monat und einem Auszug ohne Eingaenge, der nicht heute kam
CREATE FUNCTION pg_temp.haus(p_name text DEFAULT 'Haushaltskonto', p_bank text DEFAULT 'Musterbank', p_person text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE h int := pg_temp.acc(p_name, p_bank, p_person);
BEGIN
  PERFORM pg_temp.pay(h, 'Miete', -1180), pg_temp.pay(h, 'Strom', -96, 5), pg_temp.pay(h, 'Kfz-Versicherung', -1020, 10, NULL, 1, 'year'),
          pg_temp.pay(h, 'Sportverein', -39.90, 15), pg_temp.pay(h, 'Internet', -39.10, 20), pg_temp.pay(h, 'Beispiel-Streaming', -14.99, 12), pg_temp.pay(h, 'Musik-Abo', -10.99, 28);
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, created_at)
  VALUES (h, CURRENT_DATE - 40, CURRENT_DATE - 10, 0, 0, 'EUR', 1, 1, 0, 0, now() - interval '3 days');
  RETURN h;
END $$;
-- Quelle mit p_in Gehalt, 600 Zahlungen und 400 festgelegtem Alltag: von 2.800 bleiben nach 1.550 noch 250
CREATE FUNCTION pg_temp.giro(p_in numeric DEFAULT 2800, p_name text DEFAULT 'Girokonto', p_bank text DEFAULT 'Lindenbank', p_person text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE g int := pg_temp.acc(p_name, p_bank, p_person);
BEGIN
  PERFORM pg_temp.pay(g, 'Gehalt', p_in, 27), pg_temp.pay(g, 'Ausgaben', -600, 3);
  UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = g;
  RETURN g;
END $$;
-- laeuft schon: einmal gebucht, also bei der Bank eingerichtet
CREATE FUNCTION pg_temp.ord(p_from int, p_to int, p_amount numeric, p_dom int DEFAULT 1) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int := pg_temp.pay(p_from, 'Ausgleich', -p_amount, p_dom, p_to);
BEGIN
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (p_from, -p_amount, CURRENT_DATE - 40, 'transfer', v_id, CURRENT_DATE - 40, gen_random_uuid());
  RETURN v_id;
END $$;
-- naechster Monatserster ab heute + 3
CREATE FUNCTION pg_temp.first() RETURNS date LANGUAGE sql AS $$ SELECT (date_trunc('month', CURRENT_DATE + 2) + interval '1 month')::date $$;
-- „1. Februar“ wie auf der Karte
CREATE FUNCTION pg_temp.day(p_day date) RETURNS text LANGUAGE sql AS $$
  SELECT extract(day FROM p_day)::int || '. ' || (ARRAY['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'])[extract(month FROM p_day)::int]
         || CASE WHEN extract(year FROM p_day) <> extract(year FROM CURRENT_DATE) THEN ' ' || extract(year FROM p_day)::int ELSE '' END $$;
CREATE FUNCTION pg_temp.item(p_acc int, p_source int DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE f jsonb := finance.fn_balance_order_findings(CURRENT_DATE, p_acc)->'items'->0; n int;
BEGIN
  INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id)
  VALUES (p_acc, f->>'direction', (f->>'new_amount')::numeric, COALESCE(p_source, (f->>'source_account_id')::int), '__bo_o__') RETURNING id INTO n;
  RETURN finance.fn_balance_order_item(n);
END $$;
-- gerendert: Titel | Konten | Inhalt | blau | gelb
CREATE FUNCTION pg_temp.render(p_payload jsonb, p_footer text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE m jsonb := finance.fn_balance_order_card(p_payload, p_footer); v_id bigint;
BEGIN
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options) VALUES ('7711', '__bo_o__', 'agent.finance', 'balance_order', 'queued', m->'card', m->'options') RETURNING id INTO v_id;
  RETURN replace(core.fn_render_prompt(v_id)::text, chr(160), ' ')::jsonb;
END $$;
CREATE FUNCTION pg_temp.pic(r jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' | ', d->>'title', (SELECT string_agg(concat_ws(' / ', a->>'name', a->>'detail'), ', ' ORDER BY o) FROM jsonb_array_elements(d->'accounts') WITH ORDINALITY x(a, o)),
    concat_ws(' ', d->'total'->>'value', d->'total'->>'note'),
    (SELECT string_agg(CASE WHEN b ? 'change' THEN format('%s %s > %s %s', b->'change'->'before'->>'label', b->'change'->'before'->>'value', b->'change'->'after'->>'label', b->'change'->'after'->>'value')
                            WHEN b ? 'single' THEN format('%s %s', b->'single'->>'label', b->'single'->>'value') WHEN b ? 'fact' THEN format('%s %s', b->'fact'->>'name', b->'fact'->>'value')
                            WHEN b ? 'section' THEN b->'section'->>'label' ELSE format('%s %s (%s)', b->'row'->>'name', b->'row'->>'value', b->'row'->>'note') END, '; ' ORDER BY o)
       FROM jsonb_array_elements(d->'body') WITH ORDINALITY x(b, o)), 'blau: ' || (d->>'hint'), 'gelb: ' || (d->>'warn'))
    FROM (SELECT r->'picture'->'data' AS d) q $$;
CREATE FUNCTION pg_temp.keys(p_rows jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg((SELECT string_agg(b->>'text', ' / ' ORDER BY j) FROM jsonb_array_elements(w) WITH ORDINALITY y(b, j)), ' // ' ORDER BY i) FROM jsonb_array_elements(p_rows) WITH ORDINALITY x(w, i) $$;
CREATE FUNCTION pg_temp.lines(r jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg((l->>'kind') || ': ' || (l->>'text'), E'\n' ORDER BY o) FROM jsonb_array_elements(r->'card'->'lines') WITH ORDINALITY x(l, o) $$;
CREATE FUNCTION pg_temp.eq(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: % statt %', p_what, replace(p_got, E'\n', ' ¶ '), replace(p_want, E'\n', ' ¶ '); END IF; END $$;
CREATE FUNCTION pg_temp.back() RETURNS void LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback'; END $$;

DO $$
DECLARE
  d text := pg_temp.day(pg_temp.first()); h int; g int; x int; o int; r jsonb; i jsonb; v_last date; v_has boolean; c record;
  f_de CONSTANT text := 'von Girokonto / Lindenbank, auf Haushaltskonto / Musterbank';
BEGIN
  -- (1) reicht nicht: 1.465,98 - 1.400 = 65,98; Bild, Knoepfe und Text-Fassung
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
    i := pg_temp.item(h);
    r := pg_temp.render(jsonb_build_object('item', i));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag reicht nicht | ' || f_de || ' |  | Vorher 1.400,00 € > Nachher 1.550,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: Ändere den Dauerauftrag bei Lindenbank selbst.', '1 Bild');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: Vom Haushaltskonto gehen jeden Monat 1.465,98 € ab, das sind 65,98 € mehr, als ankommen. Änderst du ihn selbst bei Lindenbank?', '1 Satz');
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Ja, mache ich / Nein, so lassen // So gerechnet / Als Text zeigen', '1 Knoepfe');
    PERFORM pg_temp.eq(pg_temp.keys(r->'buttons'), 'Ja, mache ich / Nein, so lassen // So gerechnet // 🔕 Solche Erinnerungen abschalten', '1 Knoepfe am Text');
    PERFORM pg_temp.eq(pg_temp.lines(r), 'text: ' || (r->'picture'->>'caption') || E'\nrow: Von: Girokonto (Lindenbank)\nrow: Auf: Haushaltskonto (Musterbank)\nrow: Betrag: vorher 1.400,00 €, nachher 1.550,00 €\nrow: Gilt ab: ' || d || E'\nrow: Wann: am 1. jedes Monats', '1 Text');
    PERFORM pg_temp.eq(pg_temp.lines(pg_temp.render(jsonb_build_object('item', i), 'core.reminders.card_footer')), pg_temp.lines(r) || E'\nhint: Abschalten: /reminders', '1 Fusszeile');

    -- So gerechnet: groesste zuerst, Monat und Jahr; darunter, wie aus der Summe der Betrag wird
    r := pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Regelmäßige Zahlungen | Haushaltskonto / Musterbank | 1.465,98 € insgesamt im Monat | Miete 1.180,00 € (14.160,00 € im Jahr); Strom 96,00 € (1.152,00 € im Jahr); Kfz-Versicherung 85,00 € (1.020,00 € im Jahr); '
      || 'Sportverein 39,90 € (478,80 € im Jahr); Internet 39,10 € (469,20 € im Jahr); Beispiel-Streaming 14,99 € (179,88 € im Jahr); Musik-Abo 10,99 € (131,88 € im Jahr)', '1 Rechnung');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Dazu kommen 50,00 € Puffer, aufgerundet auf volle 50 € sind das 1.550,00 €. Änderst du den Dauerauftrag selbst bei Lindenbank?', '1 Rechnung, Satz');
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Ja, mache ich / Nein, so lassen // Als Text zeigen', '1 Rechnung, Knoepfe');
    PERFORM pg_temp.eq(pg_temp.lines(r), E'row: Miete: 1.180,00 € im Monat, 14.160,00 € im Jahr\nrow: Strom: 96,00 € im Monat, 1.152,00 € im Jahr\nrow: Kfz-Versicherung: 85,00 € im Monat, 1.020,00 € im Jahr\n'
      || E'row: Sportverein: 39,90 € im Monat, 478,80 € im Jahr\nrow: Internet: 39,10 € im Monat, 469,20 € im Jahr\nrow: Beispiel-Streaming: 14,99 € im Monat, 179,88 € im Jahr\nrow: Musik-Abo: 10,99 € im Monat, 131,88 € im Jahr\n'
      || E'row: Insgesamt: 1.465,98 € im Monat\ntext: ' || (r->'picture'->>'caption'), '1 Rechnung, Text');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (1b) der Bedarf sinkt gleich wieder: kein Betrag und kein Datum fuer die Zeit bis dahin, die Rechnung zeigt die Zahlungen ab dann, ohne den Ratenkauf
  FOREACH v_has IN ARRAY '{true,false}'::boolean[] LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro();
      IF v_has THEN o := pg_temp.ord(g, h, 1400); END IF;
      x := pg_temp.pay(h, 'Ratenkauf', -300);
      UPDATE finance.recurring_payments SET valid_to = (pg_temp.first() + interval '1 month')::date + 1 WHERE id = x;
      i := pg_temp.item(h);
      r := pg_temp.render(jsonb_build_object('item', i));
      PERFORM pg_temp.eq(pg_temp.pic(r), CASE WHEN v_has THEN 'Dauerauftrag reicht nicht | ' || f_de || ' |  | Vorher 1.400,00 € > Nachher 1.550,00 €' ELSE 'Dauerauftrag fehlt | ' || f_de || ' |  | Betrag 1.550,00 €' END
        || '; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: ' || CASE WHEN v_has THEN 'Ändere den Dauerauftrag bei Lindenbank selbst.' ELSE 'Richte den Dauerauftrag bei Lindenbank selbst ein.' END, '1b Bild');
      PERFORM pg_temp.eq(r->'picture'->>'caption', CASE WHEN v_has THEN 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: Erhöht auf 1.550,00 € reicht er' ELSE 'Zum Ausgleich fehlt ein Dauerauftrag: 1.550,00 € reichen' END
        || ' auf Dauer, nur am Anfang kann noch Geld fehlen. '
        || CASE WHEN v_has THEN 'Änderst du den Dauerauftrag selbst bei Lindenbank?' ELSE 'Richtest du den Dauerauftrag selbst bei Lindenbank ein?' END, '1b Satz');
      PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 1), 'text: ' || (r->'picture'->>'caption'), '1b Text');
      r := pg_temp.render(jsonb_build_object('item', i, 'view', 'accounts'));
      PERFORM pg_temp.eq((r->'picture'->>'caption' LIKE '%nur am Anfang kann noch Geld fehlen. Von welchem Konto soll das Geld kommen?')::text, 'true', '1b Kontowahl');
      r := pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'));
      PERFORM pg_temp.eq(split_part(pg_temp.pic(r), ';', 1), 'Zahlungen ab ' || pg_temp.day((pg_temp.first() + interval '2 months')::date)
        || ' | Haushaltskonto / Musterbank | 1.465,98 € insgesamt im Monat | Miete 1.180,00 € (14.160,00 € im Jahr)', '1b Rechnung');
      PERFORM pg_temp.eq((pg_temp.lines(r) LIKE '%Insgesamt: 1.465,98 € im Monat%' AND pg_temp.lines(r) NOT LIKE '%Ratenkauf%')::text, 'true', '1b Rechnung, Text');
      PERFORM pg_temp.eq(r->'picture'->>'caption', 'Dazu kommen 50,00 € Puffer, aufgerundet auf volle 50 € sind das 1.550,00 €. '
        || CASE WHEN v_has THEN 'Änderst du den Dauerauftrag selbst bei Lindenbank?' ELSE 'Richtest du den Dauerauftrag selbst bei Lindenbank ein?' END, '1b Rechnung, Satz');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  -- der Auftrag deckt alles bis auf den Puffer: 1.465,98 + 40 = 1.505,98 von 1.510
  BEGIN
    h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(), h, 1510); x := pg_temp.pay(h, 'Ratenkauf', -40);
    UPDATE finance.recurring_payments SET valid_to = (pg_temp.first() + interval '1 month')::date + 1 WHERE id = x;
    r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
    PERFORM pg_temp.eq(split_part(pg_temp.pic(r), ' | ', 1) || ': ' || (r->'picture'->>'caption'), 'Dauerauftrag ist knapp: Der Dauerauftrag zum Ausgleich ist knapp: Erhöht auf 1.550,00 € reicht er auf Dauer, '
      || 'nur am Anfang kann noch Geld fehlen. Änderst du den Dauerauftrag selbst bei Lindenbank?', '1b knapp');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (2) nur der Puffer fehlt: 1.500 - 1.465,98 = 34,02; genau gedeckt zaehlt auch dazu
  FOR c IN SELECT * FROM (VALUES (1500, '34,02 €', '1.500,00 €'), (1465.98, '0,00 €', '1.465,98 €')) v(amount, rest, old) LOOP
    BEGIN
      h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(), h, c.amount);
      r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
      PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag ist knapp | ' || f_de || ' |  | Vorher ' || c.old || ' > Nachher 1.550,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: Ändere den Dauerauftrag bei Lindenbank selbst.', '2 Bild');
      PERFORM pg_temp.eq(r->'picture'->>'caption', 'Der Dauerauftrag zum Ausgleich ist knapp: Auf dem Haushaltskonto bleiben jeden Monat nur ' || c.rest || ' Puffer, geplant sind 50,00 €. Änderst du ihn selbst bei Lindenbank?', '2 Satz');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (3) zu hoch, am Monatsende; mit einer Ursache nennt der Satz sie
  BEGIN
    h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(3500), h, 1700, -1);
    UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = h;
    v_last := (date_trunc('month', CURRENT_DATE + 3) + interval '1 month')::date - 1;
    r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag ist zu hoch | ' || f_de || ' |  | Vorher 1.700,00 € > Nachher 1.550,00 €; Gilt ab ' || pg_temp.day(v_last) || '; Wann am Monatsende | blau: Ändere den Dauerauftrag bei Lindenbank selbst.', '3 Bild');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Der Dauerauftrag zum Ausgleich ist zu hoch: Vom Haushaltskonto gehen jeden Monat 1.465,98 € ab, es kommen 1.700,00 € an. Änderst du ihn selbst bei Lindenbank?', '3 Satz');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  -- ohne festen Monatstag zaehlt der Anker: der 31. ist der Monatsletzte, der 15. bleibt der 15.
  FOR c IN SELECT * FROM (VALUES ('2020-01-31', 'am Monatsende'), ('2020-01-15', 'am 15. jedes Monats')) v(anchor, want) LOOP
    BEGIN
      h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(), h, 1400);
      UPDATE finance.recurring_payments SET schedule_day_of_month = NULL, first_payment_date = c.anchor::date WHERE id = o;
      r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
      PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 6), 'row: Wann: ' || c.want, '3 Anker ' || c.anchor);
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  BEGIN
    h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(3500), h, 1700);
    UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = h;
    x := pg_temp.pay(h, 'Ratenkauf Waschmaschine', -150, -1);
    UPDATE finance.recurring_payments SET valid_to = pg_temp.first() WHERE id = x;
    r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Der Dauerauftrag zum Ausgleich ist bald zu hoch: Ab ' || split_part(d, ' ', 2) || ' fällt „Ratenkauf Waschmaschine“ mit 150,00 € im Monat weg. Änderst du ihn selbst bei Lindenbank?', '3 Ursache');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (4) fehlt: ohne zweites Konto kein „Anderes Konto“; gewaehltes Konto, das nicht reicht: 600 + 400 + 1.550 - 2.500 = 50
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro();
    r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag fehlt | ' || f_de || ' |  | Betrag 1.550,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: Richte den Dauerauftrag bei Lindenbank selbst ein.', '4 Bild');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Zum Ausgleich fehlt ein Dauerauftrag: Vom Haushaltskonto gehen jeden Monat 1.465,98 € ab, es kommt aber weniger an. Richtest du ihn selbst bei Lindenbank ein?', '4 Satz');
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Ja, mache ich / Nein, keinen // So gerechnet / Als Text zeigen', '4 Knoepfe');
    PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 4), 'row: Betrag: 1.550,00 €', '4 Text');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(2500); x := pg_temp.giro(2800, 'Gehaltskonto');
    i := pg_temp.item(h, g);
    r := pg_temp.render(jsonb_build_object('item', i));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag fehlt | ' || f_de || ' |  | Betrag 1.550,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: Richte den Dauerauftrag bei Lindenbank selbst ein.'
      || ' | gelb: Vom Girokonto gehen dann jeden Monat 50,00 € mehr ab, als regelmäßig ankommen.', '4 reicht nicht');
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Ja, mache ich / Nein, keinen // Anderes Konto / So gerechnet / Als Text zeigen', '4 Anderes Konto');
    PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 7), 'warning: Vom Girokonto gehen dann jeden Monat 50,00 € mehr ab, als regelmäßig ankommen.', '4 gelb im Text');
    -- die Wahl laesst das eben gezeigte Konto weg
    r := pg_temp.render(jsonb_build_object('item', i, 'view', 'accounts', 'not_source', g));
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Gehaltskonto // Nein, keinen / Als Text zeigen', '4 ohne das gezeigte');
    -- „fehlt“ unter der Rechnung
    r := pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'));
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Dazu kommen 50,00 € Puffer, aufgerundet auf volle 50 € sind das 1.550,00 €. Richtest du den Dauerauftrag selbst bei Lindenbank ein?', '4 Rechnung');
    PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), 'Ja, mache ich / Nein, keinen // Als Text zeigen', '4 Rechnung, Knoepfe');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (5) fehlt, nur der Puffer (1.480 - 1.465,98 = 14,02), Quelle ohne Bank, Name ohne „konto“
  BEGIN
    h := pg_temp.haus('Reisekasse'); PERFORM pg_temp.pay(h, 'Nebenjob', 1480, 27); g := pg_temp.giro(2800, 'Girokonto', NULL);
    i := pg_temp.item(h); r := pg_temp.render(jsonb_build_object('item', i));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag fehlt | von Girokonto, auf Reisekasse / Musterbank |  | Betrag 50,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats | blau: Richte den Dauerauftrag bei der Bank von „Girokonto“ selbst ein.', '5 Bild');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Zum Ausgleich fehlt ein Dauerauftrag: Auf dem Konto Reisekasse bleiben jeden Monat nur 14,02 € Puffer, geplant sind 50,00 €. Richtest du ihn selbst bei der Bank von „Girokonto“ ein?', '5 Satz');
    PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 2), 'row: Von: Girokonto', '5 Text ohne Bank');
    PERFORM pg_temp.eq(pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'))->'picture'->>'caption',
      'Es kommen schon 1.480,00 € an, davon bleiben aber nur 14,02 € statt 50,00 € Puffer: Aufgerundet reicht ein Dauerauftrag über 50,00 €. Richtest du den Dauerauftrag selbst bei der Bank von „Girokonto“ ein?', '5 Rechnung, schon gedeckt');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  BEGIN
    h := pg_temp.haus('Reisekasse'); o := pg_temp.ord(pg_temp.giro(), h, 1400);
    PERFORM pg_temp.eq(substr(pg_temp.render(jsonb_build_object('item', pg_temp.item(h)))->'picture'->>'caption', 1, 88), 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: Vom Konto Reisekasse gehen jeden Monat', '5 Vom Konto');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (6) Kontowahl: 1, 4 und 7 Konten, das mit dem meisten Rest zuerst; hoechstens sechs, „Nein, keinen“ bleibt
  FOR c IN SELECT * FROM (VALUES (1, 'K1 // Nein, keinen / Als Text zeigen'), (4, 'K4 / K3 // K2 / K1 // Nein, keinen / Als Text zeigen'), (7, 'K7 / K6 // K5 / K4 // K3 / K2 // Nein, keinen / Als Text zeigen')) v(n, want) LOOP
    BEGIN
      h := pg_temp.haus(); PERFORM pg_temp.giro(2000 + k * 10, 'K' || k) FROM generate_series(1, c.n) k;
      r := pg_temp.render(jsonb_build_object('item', pg_temp.item(h)));
      PERFORM pg_temp.eq(pg_temp.keys(r->'picture'->'rows'), c.want, '6 mit ' || c.n);
      PERFORM pg_temp.eq(pg_temp.pic(r), 'Dauerauftrag fehlt | auf Haushaltskonto / Musterbank |  | Betrag 1.550,00 €; Gilt ab ' || d || '; Wann am 1. jedes Monats', '6 Bild ohne von-Zeile und Streifen');
      PERFORM pg_temp.eq(r->'picture'->>'caption', 'Zum Ausgleich fehlt ein Dauerauftrag: Vom Haushaltskonto gehen jeden Monat 1.465,98 € ab, es kommt aber weniger an. Von welchem Konto soll das Geld kommen?', '6 Satz');
      PERFORM pg_temp.eq(split_part(pg_temp.lines(r), E'\n', 2), 'row: Auf: Haushaltskonto (Musterbank)', '6 Text');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (7) zwei Auftraege von 700, Zahlungen 1.300, fester Alltag 150: Kopf 1.450, 700 kommen schon an, 1.500 - 700 = 800
  BEGIN
    h := pg_temp.acc('Haushaltskonto', 'Musterbank'); g := pg_temp.giro(); PERFORM pg_temp.pay(h, 'Miete', -1300), pg_temp.ord(g, h, 700), pg_temp.ord(g, h, 700, 5);
    UPDATE finance.accounts SET everyday_monthly = 150 WHERE id = h;
    i := pg_temp.item(h);
    PERFORM pg_temp.eq(i->>'new_amount', '800', '7 Karte');
    r := pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'));
    PERFORM pg_temp.eq(pg_temp.pic(r), 'Regelmäßige Zahlungen | Haushaltskonto / Musterbank | 1.450,00 € insgesamt im Monat | Miete 1.300,00 € (15.600,00 € im Jahr); Alltag 150,00 € (1.800,00 € im Jahr); KOMMT SCHON AN; Ausgleich 700,00 € (8.400,00 € im Jahr)', '7 Rechnung');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Davon kommen 700,00 € schon an, für den Rest und 50,00 € Puffer reichen aufgerundet 800,00 €. Änderst du den Dauerauftrag selbst bei Lindenbank?', '7 Satz');
    PERFORM pg_temp.eq(pg_temp.lines(r), E'row: Miete: 1.300,00 € im Monat, 15.600,00 € im Jahr\nrow: Alltag: 150,00 € im Monat, 1.800,00 € im Jahr\nrow: Insgesamt: 1.450,00 € im Monat\nrow: Kommt schon an:\nrow: Ausgleich: 700,00 € im Monat, 8.400,00 € im Jahr\ntext: '
      || (r->'picture'->>'caption'), '7 Text');
    IF (SELECT array_agg(b->'row'->>'symbol' ORDER BY n) FROM jsonb_array_elements(r->'picture'->'data'->'body') WITH ORDINALITY y(b, n) WHERE b ? 'row') IS DISTINCT FROM ARRAY[finance.fn_list_symbol('recurring', 'expense'), '🛒', '💶'] THEN
      RAISE EXCEPTION 'FAIL [7 Zeichen]: %', r->'picture'->'data'->'body'; END IF;
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (8) Uebergang: Der Nebenjob steigt erst noch auf 500, belegt sind 300: 1.450 + 50 - 300 = 1.200. Die Rechnung zeigt dieselben 300
  BEGIN
    h := pg_temp.haus(); DELETE FROM finance.recurring_payments WHERE account_id = h; g := pg_temp.giro(); PERFORM pg_temp.pay(h, 'Miete', -1300), pg_temp.ord(g, h, 1700);
    UPDATE finance.accounts SET everyday_monthly = 150 WHERE id = h;
    o := pg_temp.pay(h, 'Nebenjob', 300); UPDATE finance.recurring_payments SET valid_to = pg_temp.first() WHERE id = o;
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, predecessor_id)
    SELECT name, account_id, 500, 1, 'month', 1, first_payment_date, valid_to, id FROM finance.recurring_payments WHERE id = o;
    i := pg_temp.item(h);
    PERFORM pg_temp.eq(format('%s %s', i->>'direction', i->>'new_amount'), 'down 1200', '8');
    r := pg_temp.render(jsonb_build_object('item', i, 'view', 'calc'));
    PERFORM pg_temp.eq(split_part(pg_temp.pic(r), 'KOMMT SCHON AN; ', 2), 'Nebenjob 300,00 € (3.600,00 € im Jahr)', '8, Rechnung');
    PERFORM pg_temp.eq(r->'picture'->>'caption', 'Davon kommen 300,00 € schon an, für den Rest und 50,00 € Puffer reichen aufgerundet 1.200,00 €. Änderst du den Dauerauftrag selbst bei Lindenbank?', '8, Satz');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  RAISE NOTICE 'PASS fn_balance_order_card [reicht nicht, knapp, zu hoch, Ursache, fehlt, gelb, Kontowahl, Rechnung, Uebergang]';
END $$;
ROLLBACK;
