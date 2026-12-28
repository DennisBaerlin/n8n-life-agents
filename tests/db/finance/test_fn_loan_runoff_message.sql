-- tests/db/finance/test_fn_loan_runoff_message.sql
-- finance.fn_loan_runoff_message: die Nachricht „Kredit bald abbezahlt“ als fertiger Text (eine Adresse fuer Cron und
-- „Als Text zeigen“). Erwartet wird jeweils der ganze Wortlaut.
--   [1] Volltilgung, 2 offene Raten, letzte kleiner, Kreditgeber, Kaestchen (de) + Knopf Wohin mit dem Geld? + Abschalt-Knopf.
--   [2] Gegenprobe gegen die bisherige Workflow-Ausgabe (Intl, ko): Geld €200.00, Datum YYYY. MM. DD., Monat <Jahr>년 <M>월.
--   [3] eine offene Rate ohne Kreditgeber, letzte nicht kleiner; mehr als 8 offen -> ohne Kaestchen.
--   [4] groessere letzte Rate: Geld reicht (Knopf Wohin mit dem Geld?) / fehlt / alles verplant (Knopf Letzte Rate planen) /
--       fehlender Kurs -> ohne Geld-Zeile.
--   [5] Gedaechtnis-Struktur: Name ueber 80 Zeichen -> leer; unbekannter Kredit -> not_found, pausierter -> not_ending;
--       Knopf-Reihen (buttons) gleich ask_label/ask_data und Abschalt-Knopf.
--   [6] finance.fn_loan_runoff_picture: dieselben Zahlen als fertige Bild-Daten (Vorlage progress), Sollwerte von Hand.
-- Texte aus den Katalogen self-seeded (db_test hat kein seed_data). Werte erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
CREATE FUNCTION pg_temp.de_month(d date) RETURNS text LANGUAGE sql AS $$
    SELECT (ARRAY['Januar','Februar','März','April','Mai','Juni','Juli','August','September','Oktober','November','Dezember'])[extract(month FROM d)::int]
           || ' ' || to_char(d, 'YYYY');
$$;
DO $$
DECLARE
  t date := core.fn_today();
  v_giro int; v_id int; r jsonb; m jsonb; v_exp text; v_snap jsonb;
BEGIN
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('finance.dialog.loan_end_title_full', 'de', '🎉 Dein Kredit „{name}“{lender} ist bald abbezahlt.', 'finance'),
    ('finance.dialog.loan_end_title_final', 'de', '📅 Dein Kredit „{name}“{lender} ist bald abbezahlt. Die letzte Rate am {date} ist größer als die übrigen Raten: {amount}.', 'finance'),
    ('finance.dialog.loan_end_lender', 'de', ' bei {lender}', 'finance'),
    ('finance.dialog.loan_end_rates', 'de', 'Noch {count} Raten, die letzte am {date}{last}.', 'finance'),
    ('finance.dialog.loan_end_rate_one', 'de', 'Nur noch eine Rate, am {date}{last}.', 'finance'),
    ('finance.dialog.loan_end_last_amount', 'de', ' (voraussichtlich {amount})', 'finance'),
    ('finance.dialog.loan_end_free', 'de', 'Ab {month} fällt die Rate weg: Du hast dann jeden Monat {amount} mehr zur Verfügung.', 'finance'),
    ('finance.dialog.loan_end_free_after', 'de', 'Danach fällt die Rate weg: Du hast dann jeden Monat {amount} mehr zur Verfügung.', 'finance'),
    ('finance.dialog.loan_end_final_covered', 'de', 'Stand heute liegen auf deinen Konten {free}, die nicht für Sparziele oder den Notgroschen verplant sind – das reicht für die letzte Rate.', 'finance'),
    ('finance.dialog.loan_end_final_missing', 'de', 'Stand heute liegen auf deinen Konten {free}, die nicht für Sparziele oder den Notgroschen verplant sind. Für die letzte Rate fehlen noch {missing}. Tippe auf „Letzte Rate planen“, dann zeige ich dir, was möglich ist.', 'finance'),
    ('finance.dialog.loan_end_final_none', 'de', 'Stand heute ist das Geld auf deinen Konten schon für Sparziele oder den Notgroschen verplant. Für die letzte Rate fehlen noch {missing}. Tippe auf „Letzte Rate planen“, dann zeige ich dir, was möglich ist.', 'finance'),
    ('finance.dialog.loan_end_btn_full', 'de', 'Wohin mit dem Geld?', 'finance'),
    ('finance.dialog.loan_end_btn_final', 'de', 'Letzte Rate planen', 'finance'),
    ('core.reminders.btn_off', 'de', '🔕 Solche Erinnerungen ausschalten', 'core'),
    ('core.fmt.month_year', 'de', '{month} {year}', 'core'),
    ('core.fmt.month_1', 'de', 'Januar', 'core'),
    ('core.fmt.month_2', 'de', 'Februar', 'core'),
    ('core.fmt.month_3', 'de', 'März', 'core'),
    ('core.fmt.month_4', 'de', 'April', 'core'),
    ('core.fmt.month_5', 'de', 'Mai', 'core'),
    ('core.fmt.month_6', 'de', 'Juni', 'core'),
    ('core.fmt.month_7', 'de', 'Juli', 'core'),
    ('core.fmt.month_8', 'de', 'August', 'core'),
    ('core.fmt.month_9', 'de', 'September', 'core'),
    ('core.fmt.month_10', 'de', 'Oktober', 'core'),
    ('core.fmt.month_11', 'de', 'November', 'core'),
    ('core.fmt.month_12', 'de', 'Dezember', 'core'),
    ('finance.dialog.loan_end_title_full', 'ko', '🎉 대출 „{name}“{lender} 상환이 곧 끝나요.', 'finance'),
    ('finance.dialog.loan_end_title_final', 'ko', '📅 대출 „{name}“{lender} 상환이 곧 끝나요. {date}의 마지막 상환금은 다른 회차보다 커요: {amount}.', 'finance'),
    ('finance.dialog.loan_end_lender', 'ko', ' ({lender})', 'finance'),
    ('finance.dialog.loan_end_rates', 'ko', '남은 상환 {count}회, 마지막 상환은 {date}{last}.', 'finance'),
    ('finance.dialog.loan_end_rate_one', 'ko', '마지막 상환 한 번만 남았어요: {date}{last}.', 'finance'),
    ('finance.dialog.loan_end_last_amount', 'ko', ' (예상 {amount})', 'finance'),
    ('finance.dialog.loan_end_free', 'ko', '{month}부터 상환금이 없어져요. 그러면 매월 {amount}을(를) 더 쓸 수 있어요.', 'finance'),
    ('finance.dialog.loan_end_free_after', 'ko', '그 후에는 상환금이 없어져요. 그러면 매월 {amount}을(를) 더 쓸 수 있어요.', 'finance'),
    ('finance.dialog.loan_end_final_covered', 'ko', '오늘 기준으로 계좌에 저축 목표나 비상금으로 정해 두지 않은 돈이 {free} 있어요. 마지막 상환금을 내기에 충분해요.', 'finance'),
    ('finance.dialog.loan_end_final_missing', 'ko', '오늘 기준으로 계좌에 저축 목표나 비상금으로 정해 두지 않은 돈이 {free} 있어요. 마지막 상환금을 내려면 {missing}이(가) 더 필요해요. „마지막 상환 계획하기“를 누르면 가능한 방법을 보여 드릴게요.', 'finance'),
    ('finance.dialog.loan_end_final_none', 'ko', '오늘 기준으로 계좌의 돈은 이미 저축 목표나 비상금으로 정해져 있어요. 마지막 상환금을 내려면 {missing}이(가) 더 필요해요. „마지막 상환 계획하기“를 누르면 가능한 방법을 보여 드릴게요.', 'finance'),
    ('finance.dialog.loan_end_btn_full', 'ko', '이 돈은 어디에 둘까요?', 'finance'),
    ('finance.dialog.loan_end_btn_final', 'ko', '마지막 상환 계획하기', 'finance'),
    ('core.reminders.btn_off', 'ko', '🔕 이런 알림 끄기', 'core'),
    ('core.fmt.month_year', 'ko', '{year}년 {month}', 'core'),
    ('core.fmt.month_1', 'ko', '1월', 'core'),
    ('core.fmt.month_2', 'ko', '2월', 'core'),
    ('core.fmt.month_3', 'ko', '3월', 'core'),
    ('core.fmt.month_4', 'ko', '4월', 'core'),
    ('core.fmt.month_5', 'ko', '5월', 'core'),
    ('core.fmt.month_6', 'ko', '6월', 'core'),
    ('core.fmt.month_7', 'ko', '7월', 'core'),
    ('core.fmt.month_8', 'ko', '8월', 'core'),
    ('core.fmt.month_9', 'ko', '9월', 'core'),
    ('core.fmt.month_10', 'ko', '10월', 'core'),
    ('core.fmt.month_11', 'ko', '11월', 'core'),
    ('core.fmt.month_12', 'ko', '12월', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES
    ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1), ('en', 'English', 'en-GB', 'DD/MM/YYYY', 2), ('ko', '한국어', 'ko-KR', 'YYYY. MM. DD.', 3)
  ON CONFLICT (code) DO UPDATE SET date_pattern = EXCLUDED.date_pattern, locale = EXCLUDED.locale;
  v_giro := (finance.fn_create_account('{"name":"__lrm_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  -- [1] Volltilgung (0 %: Rest 500, Rate 300 -> 300 + 200)
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrm_auto__', 'lender', 'Beispielbank', 'current_balance', 500,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  v_exp := '🎉 Dein Kredit „🧾 __lrm_auto__“ bei Beispielbank ist bald abbezahlt.' || E'\n'
        || 'Noch 2 Raten, die letzte am ' || to_char((r->>'last_due')::date, 'DD.MM.YYYY') || ' (voraussichtlich 200,00 €).' || E'\n'
        || '⬜⬜' || E'\n'
        || 'Ab ' || pg_temp.de_month((date_trunc('month', (r->>'last_due')::date) + interval '1 month')::date) || ' fällt die Rate weg: Du hast dann jeden Monat 300,00 € mehr zur Verfügung.';
  IF m->>'text' IS DISTINCT FROM v_exp OR m->>'ask_key' <> 'finance.dialog.loan_end_btn_full' OR m->>'ask_label' <> 'Wohin mit dem Geld?'
     OR m->>'ask_data' <> 'plan:ask:finance:loan_end:' || v_id OR m->>'off_label' <> '🔕 Solche Erinnerungen ausschalten' THEN
    RAISE EXCEPTION E'FAIL [1] Volltilgung:\n%\n--- erwartet ---\n%\n%', m->>'text', v_exp, m; END IF;
  RAISE NOTICE 'PASS [1] Volltilgung de';

  -- [2] Gegenprobe ko (Form der bisherigen Workflow-Ausgabe)
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'ko', 'on', t));
  v_exp := '🎉 대출 „🧾 __lrm_auto__“ (Beispielbank) 상환이 곧 끝나요.' || E'\n'
        || '남은 상환 2회, 마지막 상환은 ' || to_char((r->>'last_due')::date, 'YYYY. MM. DD.') || ' (예상 €200.00).' || E'\n'
        || '⬜⬜' || E'\n'
        || to_char((date_trunc('month', (r->>'last_due')::date) + interval '1 month')::date, 'YYYY') || '년 ' || extract(month FROM (date_trunc('month', (r->>'last_due')::date) + interval '1 month')::date)::int
        || '월부터 상환금이 없어져요. 그러면 매월 €300.00을(를) 더 쓸 수 있어요.';
  IF m->>'text' IS DISTINCT FROM v_exp THEN
    RAISE EXCEPTION E'FAIL [2] ko:\n%\n--- erwartet ---\n%', m->>'text', v_exp; END IF;
  RAISE NOTICE 'PASS [2] Gegenprobe ko';

  -- [3] eine Rate, ohne Kreditgeber, nicht kleiner; mehr als 8 offen
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrm_eins__', 'current_balance', 300,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  v_exp := '🎉 Dein Kredit „🧾 __lrm_eins__“ ist bald abbezahlt.' || E'\n'
        || 'Nur noch eine Rate, am ' || to_char(t + 5, 'DD.MM.YYYY') || '.' || E'\n'
        || '⬜' || E'\n'
        || 'Ab ' || pg_temp.de_month((date_trunc('month', t + 5) + interval '1 month')::date) || ' fällt die Rate weg: Du hast dann jeden Monat 300,00 € mehr zur Verfügung.';
  IF m->>'text' IS DISTINCT FROM v_exp THEN
    RAISE EXCEPTION E'FAIL [3a] eine Rate:\n%\n--- erwartet ---\n%', m->>'text', v_exp; END IF;
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrm_lang__', 'current_balance', 3000,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m->>'text' LIKE '%⬜%' OR m->>'text' NOT LIKE '%Noch 10 Raten, die letzte am%' THEN
    RAISE EXCEPTION 'FAIL [3b] mehr als 8 offen: %', m->>'text'; END IF;
  RAISE NOTICE 'PASS [3] eine Rate / mehr als 8';

  -- [4] groessere letzte Rate (Rest 8.300, Rate 100, Laufzeitende = einzige Rate -> letzte Rate 8.200)
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrm_schluss__', 'lender', 'Musterbank', 'current_balance', 8300,
            'interest_rate', 0, 'monthly_annuity', 100, 'first_payment_date', (t + 10)::text, 'term_end_date', (t + 10)::text,
            'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  v_exp := '📅 Dein Kredit „🧾 __lrm_schluss__“ bei Musterbank ist bald abbezahlt. Die letzte Rate am ' || to_char(t + 10, 'DD.MM.YYYY')
        || ' ist größer als die übrigen Raten: ' || core.fn_fmt_money((r->>'last_amount')::numeric, 'EUR', 'de') || '.' || E'\n'
        || CASE WHEN (r->>'final_missing_eur')::numeric <= 0
                THEN 'Stand heute liegen auf deinen Konten ' || core.fn_fmt_money((r->>'free_eur')::numeric, 'EUR', 'de')
                     || ', die nicht für Sparziele oder den Notgroschen verplant sind – das reicht für die letzte Rate.'
                WHEN (r->>'free_eur')::numeric > 0
                THEN 'Stand heute liegen auf deinen Konten ' || core.fn_fmt_money((r->>'free_eur')::numeric, 'EUR', 'de')
                     || ', die nicht für Sparziele oder den Notgroschen verplant sind. Für die letzte Rate fehlen noch '
                     || core.fn_fmt_money((r->>'final_missing_eur')::numeric, 'EUR', 'de') || '. Tippe auf „Letzte Rate planen“, dann zeige ich dir, was möglich ist.'
                ELSE 'Stand heute ist das Geld auf deinen Konten schon für Sparziele oder den Notgroschen verplant. Für die letzte Rate fehlen noch '
                     || core.fn_fmt_money((r->>'final_missing_eur')::numeric, 'EUR', 'de') || '. Tippe auf „Letzte Rate planen“, dann zeige ich dir, was möglich ist.' END || E'\n'
        || 'Danach fällt die Rate weg: Du hast dann jeden Monat 100,00 € mehr zur Verfügung.';
  IF m->>'text' IS DISTINCT FROM v_exp
     OR m->>'ask_key' IS DISTINCT FROM (CASE WHEN (r->>'final_missing_eur')::numeric <= 0 THEN 'finance.dialog.loan_end_btn_full' ELSE 'finance.dialog.loan_end_btn_final' END) THEN
    RAISE EXCEPTION E'FAIL [4a] groessere letzte Rate:\n%\n--- erwartet ---\n%\n%', m->>'text', v_exp, m->>'ask_key'; END IF;
  -- genug Geld: Konto mit grossem Bestand -> reicht, Knopf Wohin mit dem Geld?
  PERFORM finance.fn_create_account('{"name":"__lrm_tagesgeld__","account_type":"cash","currency":"EUR","opening_balance":500000}'::jsonb);
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m->>'text' NOT LIKE '%das reicht für die letzte Rate.%' OR m->>'ask_key' <> 'finance.dialog.loan_end_btn_full' THEN
    RAISE EXCEPTION 'FAIL [4b] reicht: %', m; END IF;
  -- fehlender Kurs -> keine Geld-Zeile, Knopf Letzte Rate planen
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF' OR base_currency = 'CHF';
  PERFORM finance.fn_create_account('{"name":"__lrm_chf__","account_type":"cash","currency":"CHF","opening_balance":500}'::jsonb);
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m->>'text' LIKE '%Stand heute%' OR array_length(string_to_array(m->>'text', E'\n'), 1) <> 2
     OR m->>'ask_key' <> 'finance.dialog.loan_end_btn_final' OR m->>'ask_label' <> 'Letzte Rate planen' THEN
    RAISE EXCEPTION 'FAIL [4c] ohne Kurs: %', m; END IF;
  -- Kredit selbst in fremder Waehrung ohne Kurs (Owner-Entscheid): keine Geld-Zeile, Knopf Letzte Rate planen
  UPDATE finance.accounts SET currency = 'CHF' WHERE id = (SELECT loan_account_id FROM finance.loans WHERE id = v_id);
  UPDATE finance.accounts SET currency = 'EUR' WHERE name = '__lrm_chf__';   -- Luecke nur noch am Kredit selbst
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m->>'text' LIKE '%Stand heute%' OR m->>'ask_key' <> 'finance.dialog.loan_end_btn_final'
     OR m->'buttons'->0->0->>'text' <> 'Letzte Rate planen' THEN
    RAISE EXCEPTION 'FAIL [4d] Kredit in fremder Waehrung: %', m; END IF;
  RAISE NOTICE 'PASS [4] groessere letzte Rate';

  -- [5] Gedaechtnis-Struktur und unbekannter Kredit
  v_id := (finance.fn_create_loan(jsonb_build_object('name', repeat('x', 90), 'current_balance', 500,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m->'note_msg'->0->'params'->>'name' <> '' OR m->>'text' NOT LIKE '%' || repeat('x', 90) || '%'
     OR jsonb_array_length(m->'note_msg') <> 3 THEN
    RAISE EXCEPTION 'FAIL [5a] Gedaechtnis: %', m->'note_msg'; END IF;
  IF m->'buttons' IS DISTINCT FROM jsonb_build_array(
       jsonb_build_array(jsonb_build_object('text', 'Wohin mit dem Geld?', 'data', 'plan:ask:finance:loan_end:' || v_id)),
       jsonb_build_array(jsonb_build_object('text', '🔕 Solche Erinnerungen ausschalten', 'data', 'cron_off:remind_loan_end'))) THEN
    RAISE EXCEPTION 'FAIL [5b] Knopf-Reihen: %', m->'buttons'; END IF;
  UPDATE finance.loans SET status = 'paused' WHERE id = v_id;
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', t));
  IF m IS DISTINCT FROM '{"ok": false, "reason": "not_ending"}'::jsonb THEN RAISE EXCEPTION 'FAIL [5c] pausiert: %', m; END IF;
  m := finance.fn_loan_runoff_message('{"loan_id": 999999, "lang": "de"}');
  IF m IS DISTINCT FROM '{"ok": false, "reason": "not_found"}'::jsonb THEN RAISE EXCEPTION 'FAIL [5d] unbekannt: %', m; END IF;
  m := finance.fn_loan_runoff_message('{"loan_id": 999999, "lang": "de", "on": "kein Datum"}');
  IF m->>'ok' <> 'false' OR m->>'code' IS DISTINCT FROM 'invalid_date' THEN RAISE EXCEPTION 'FAIL [5e] Stichtag unlesbar: %', m; END IF;
  RAISE NOTICE 'PASS [5] Gedaechtnis, Knopf-Reihen, pausiert, unbekannt, Stichtag unlesbar';
END $$;
-- [6] Bild-Daten. Sollwerte von Hand: Rest 500, Rate 300, 0 % -> 300 + 200, zwei offen; letzte Rate am 15.01.2031 -> frei ab Februar 2031.
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.dialog.loan_end_pic_title', 'de', '{name}{lender} ist bald abbezahlt', 'finance'), ('finance.dialog.loan_end_pic_more', 'de', 'mehr im Monat ab {month}', 'finance'),
  ('finance.dialog.loan_end_pic_rates', 'de', 'Noch {count} Raten, die letzte am {date}', 'finance'), ('finance.dialog.loan_end_pic_rate_one', 'de', 'Nur noch eine Rate, am {date}', 'finance'),
  ('finance.dialog.loan_end_pic_rates_short', 'de', 'Noch {count} Raten', 'finance'), ('finance.dialog.loan_end_pic_rate_one_short', 'de', 'Nur noch eine Rate', 'finance'),
  ('finance.dialog.loan_end_pic_final', 'de', 'Letzte Rate am {date}', 'finance'), ('finance.dialog.loan_end_pic_covered', 'de', 'das Geld reicht', 'finance'),
  ('finance.dialog.loan_end_pic_missing', 'de', 'es fehlen noch {missing}', 'finance'), ('finance.dialog.loan_end_pic_flag_missing', 'de', 'fehlt Geld', 'finance'),
  ('finance.dialog.loan_end_cap_full', 'de', '{name} bald abbezahlt: ab {month} hast du jeden Monat {amount} mehr.', 'finance'),
  ('finance.dialog.loan_end_cap_final', 'de', '{name} bald abbezahlt: letzte Rate {amount} am {date}, größer als die übrigen Raten.', 'finance'),
  ('finance.dialog.loan_end_cap_final_covered', 'de', '{name} bald abbezahlt: letzte Rate {amount} am {date}, das Geld reicht.', 'finance'),
  ('finance.dialog.loan_end_cap_final_missing', 'de', '{name} bald abbezahlt: letzte Rate {amount} am {date}, es fehlen noch {missing}.', 'finance'),
  ('core.list.stamp', 'de', 'Stand {date}', 'core'), ('core.list.show_text', 'de', 'Als Text zeigen', 'core'),
  ('core.fmt.month_short_1', 'de', 'Jan', 'core'), ('core.fmt.month_short_12', 'de', 'Dez', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
DO $$
DECLARE v_giro int; v_id int; p jsonb; r jsonb;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__lrp_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrp_auto__', 'lender', 'Beispielbank', 'current_balance', 500, 'interest_rate', 0,
            'monthly_annuity', 300, 'first_payment_date', '2030-12-15', 'debit_account_id', v_giro))->>'loan_id')::int;
  p := finance.fn_loan_runoff_picture(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', '2030-12-01'));
  IF p->>'template' IS DISTINCT FROM 'progress' OR p->>'lang' <> 'de'
     OR p->>'caption' <> '🧾 Kredit __lrp_auto__ bald abbezahlt: ab Februar 2031 hast du jeden Monat 300,00 € mehr.'
     OR p->'data'->>'title' <> '🧾 Kredit __lrp_auto__ bei Beispielbank ist bald abbezahlt' OR p->'data'->>'headline' <> '300,00 €'
     OR p->'data'->>'headline_note' <> 'mehr im Monat ab Februar 2031' OR p->'data'->>'bar_note' <> 'Noch 2 Raten, die letzte am 15.01.2031'
     OR (p->'data'->>'cells')::int <> 2 OR (p->'data'->>'filled')::int <> 0 OR p->'data'->'cell_labels' IS DISTINCT FROM '["Dez", "Jan"]'::jsonb
     OR p->'data'->'rows' <> '[]'::jsonb OR p->'data'->>'stamp' <> 'Stand 01.12.2030' THEN RAISE EXCEPTION 'FAIL [6a] normale Raten: %', p; END IF;
  IF p->'buttons' IS DISTINCT FROM jsonb_build_array(
       jsonb_build_array(jsonb_build_object('text', 'Wohin mit dem Geld?', 'data', 'plan:ask:finance:loan_end:' || v_id)),
       jsonb_build_array(jsonb_build_object('text', 'Als Text zeigen', 'data', 'loan:text:' || v_id)),
       jsonb_build_array(jsonb_build_object('text', '🔕 Solche Erinnerungen ausschalten', 'data', 'cron_off:remind_loan_end'))) THEN
    RAISE EXCEPTION 'FAIL [6b] Knoepfe: %', p->'buttons'; END IF;
  -- groessere letzte Rate: 8.300 Rest, Rate 100, eine Rate -> 8.300 am 15.12.2030; ohne Geld auf den Konten fehlt alles
  UPDATE finance.accounts SET status = 'closed' WHERE status = 'active' AND account_type = 'cash';
  v_giro := (finance.fn_create_account('{"name":"__lrp_leer__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lrp_schluss__', 'current_balance', 8300, 'interest_rate', 0, 'monthly_annuity', 100,
            'first_payment_date', '2030-12-15', 'term_end_date', '2030-12-15', 'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, DATE '2030-12-01');
  p := finance.fn_loan_runoff_picture(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', '2030-12-01'));
  IF p->'data'->>'bar_note' <> 'Nur noch eine Rate' OR p->'data'->'rows'->0->>'name' <> 'Letzte Rate am 15.12.2030'
     OR p->'data'->'rows'->0->>'value' <> core.fn_fmt_money((r->>'last_amount')::numeric, 'EUR', 'de') THEN RAISE EXCEPTION 'FAIL [6c] letzte Rate: % %', p, r; END IF;
  IF (r->>'final_missing_eur')::numeric > 0 AND (p->'data'->'rows'->0->'flag' IS DISTINCT FROM '{"text":"fehlt Geld","tone":"alert"}'::jsonb
     OR p->'data'->'rows'->0->>'detail' <> 'es fehlen noch ' || core.fn_fmt_money((r->>'final_missing_eur')::numeric, 'EUR', 'de') OR p->>'caption' NOT LIKE '%, es fehlen noch %') THEN
    RAISE EXCEPTION 'FAIL [6d] Geld fehlt: %', p; END IF;
  IF (r->>'final_missing_eur')::numeric IS NOT DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [6d] Fixture: es fehlt kein Geld: %', r; END IF;
  PERFORM finance.fn_create_account('{"name":"__lrp_viel__","account_type":"cash","currency":"EUR","opening_balance":500000}'::jsonb);
  p := finance.fn_loan_runoff_picture(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', '2030-12-01'));
  IF p->'data'->'rows'->0->>'detail' <> 'das Geld reicht' OR jsonb_typeof(p->'data'->'rows'->0->'flag') <> 'null' OR p->>'caption' NOT LIKE '%, das Geld reicht.' THEN
    RAISE EXCEPTION 'FAIL [6e] reicht: %', p; END IF;
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF' OR base_currency = 'CHF';
  PERFORM finance.fn_create_account('{"name":"__lrp_chf__","account_type":"cash","currency":"CHF","opening_balance":500}'::jsonb);
  p := finance.fn_loan_runoff_picture(jsonb_build_object('loan_id', v_id, 'lang', 'de', 'on', '2030-12-01'));
  IF p->'data'->'rows'->0->>'detail' <> '' OR jsonb_typeof(p->'data'->'rows'->0->'flag') <> 'null' OR p->>'caption' NOT LIKE '%, größer als die übrigen Raten.' THEN
    RAISE EXCEPTION 'FAIL [6f] ohne Kurs: %', p; END IF;
  IF finance.fn_loan_runoff_picture('{"loan_id": 999999, "lang": "de"}') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [6g] unbekannt'; END IF;
  RAISE NOTICE 'PASS [6] Bild-Daten';
END $$;
ROLLBACK;
