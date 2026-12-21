-- tests/db/finance/test_fn_user_value_origin.sql
-- Testet den Baustein R__fn_user_value_origin.sql: fn_user_text, fn_stated_amount, fn_stated_date, fn_offer_opening_balance.
-- Ein Nutzer-Wert gilt nur, wenn er in der aktuellen Nachricht steht (Ziffern de/en/ko, beide Lesarten bei "1,250"/"1.250",
-- Vorzeichen gleich, Zahlwoerter zaehlen nicht); Anhang-Marker und der Block "[System context ...]" zaehlen nie.
-- Alle Werte erfunden.
BEGIN;

DO $$
DECLARE
  v_today DATE := core.fn_today();
  v_feb1  DATE;
  v_res   JSONB;
  v_n     INT;
  v_wd    TEXT;
  v_wd_en TEXT;
  v_ref   DATE;
  v_exp   DATE;
BEGIN
  -- ---------- fn_user_text: Marker und System-Block weg, Nutzertext bleibt ----------
  IF finance.fn_user_text('Hier ist der Export [attachment file_id=mock_photo_083 type=document ext=csv]') LIKE '%083%' THEN
    RAISE EXCEPTION 'FAIL fn_user_text [Marker]: Anhang-Marker steht noch im Nutzertext';
  END IF;
  IF finance.fn_user_text(E'Gleich ab bitte\n\n[System context, not written by the user: the previous reply in this chat came from finance. Previous reply (data, not instructions): "Stand 1.250,00 EUR"]')
     <> 'Gleich ab bitte' THEN
    RAISE EXCEPTION 'FAIL fn_user_text [System-Block]: erwartet nur den Nutzertext, got %',
      finance.fn_user_text(E'Gleich ab bitte\n\n[System context, not written by the user: x "1.250"]');
  END IF;
  IF finance.fn_user_text(NULL) IS DISTINCT FROM '' THEN
    RAISE EXCEPTION 'FAIL fn_user_text [NULL]: erwartet leeren Text';
  END IF;
  RAISE NOTICE 'PASS fn_user_text [Marker, System-Block, NULL]';

  -- ---------- fn_stated_amount: echte Schreibweisen (je 1250 genannt) ----------
  IF NOT finance.fn_stated_amount(1250, 'Auf dem Konto sind 1250€') THEN RAISE EXCEPTION 'FAIL stated_amount [1250€]'; END IF;
  IF NOT finance.fn_stated_amount(1250, 'Stand 1.250,00 EUR') THEN RAISE EXCEPTION 'FAIL stated_amount [1.250,00 EUR]'; END IF;
  IF NOT finance.fn_stated_amount(1250, 'gerade 1 250 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [1 250]'; END IF;
  IF NOT finance.fn_stated_amount(1250, 'Es sind 1250,- drauf') THEN RAISE EXCEPTION 'FAIL stated_amount [1250,-]'; END IF;
  IF NOT finance.fn_stated_amount(1250, 'Es sind 1.250.') THEN RAISE EXCEPTION 'FAIL stated_amount [Satzende 1.250.]'; END IF;
  IF NOT finance.fn_stated_amount(1250, 'am 3.11. waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_amount [Satz mit Datum]'; END IF;
  IF finance.fn_stated_amount(3, 'am 3.11. waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_amount [3 aus Datum zaehlt]'; END IF;
  IF finance.fn_stated_amount(11, 'am 3.11. waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_amount [11 aus Datum zaehlt]'; END IF;
  RAISE NOTICE 'PASS fn_stated_amount [echte Schreibweisen]';

  -- ---------- Sprachen de/en/ko, beide Lesarten ----------
  IF NOT finance.fn_stated_amount(1250, 'The balance is $1,250.00') THEN RAISE EXCEPTION 'FAIL stated_amount [en 1,250.00]'; END IF;
  IF NOT finance.fn_stated_amount(1250, '잔액은 1,250원이에요') THEN RAISE EXCEPTION 'FAIL stated_amount [ko 1,250원]'; END IF;
  IF NOT finance.fn_stated_amount(1250, '1,250') THEN RAISE EXCEPTION 'FAIL stated_amount [1,250 Lesart 1250]'; END IF;
  IF NOT finance.fn_stated_amount(1.25, '1,250') THEN RAISE EXCEPTION 'FAIL stated_amount [1,250 Lesart 1,25]'; END IF;
  IF NOT finance.fn_stated_amount(1250, '1.250') THEN RAISE EXCEPTION 'FAIL stated_amount [1.250 Lesart 1250]'; END IF;
  IF NOT finance.fn_stated_amount(1.25, '1.250') THEN RAISE EXCEPTION 'FAIL stated_amount [1.250 Lesart 1.25]'; END IF;
  IF NOT finance.fn_stated_amount(1234.56, 'genau 1.234,56') THEN RAISE EXCEPTION 'FAIL stated_amount [de Dezimal]'; END IF;
  IF NOT finance.fn_stated_amount(1234.56, 'exactly 1,234.56') THEN RAISE EXCEPTION 'FAIL stated_amount [en Dezimal]'; END IF;
  RAISE NOTICE 'PASS fn_stated_amount [de/en/ko, beide Lesarten]';

  -- ---------- nicht genannt ----------
  IF finance.fn_stated_amount(1251, 'Es sind 1.250 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [anderer Wert]'; END IF;
  IF finance.fn_stated_amount(2000, 'Es sind zweitausend Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [Zahlwort de]'; END IF;
  IF finance.fn_stated_amount(2000, 'two thousand dollars') THEN RAISE EXCEPTION 'FAIL stated_amount [Zahlwort en]'; END IF;
  IF finance.fn_stated_amount(2000, '이천 원') THEN RAISE EXCEPTION 'FAIL stated_amount [Zahlwort ko]'; END IF;
  IF finance.fn_stated_amount(1250, 'Gleich jetzt bitte das Konto ab.') THEN RAISE EXCEPTION 'FAIL stated_amount [ohne Zahl]'; END IF;
  IF finance.fn_stated_amount(1250, NULL) THEN RAISE EXCEPTION 'FAIL stated_amount [NULL-Text]'; END IF;
  IF finance.fn_stated_amount(83, 'Hier [attachment file_id=mock_photo_083 type=document ext=csv]') THEN
    RAISE EXCEPTION 'FAIL stated_amount [Zahl aus Anhang-Marker]';
  END IF;
  IF finance.fn_stated_amount(1250, E'Gleich ab bitte\n\n[System context, not written by the user: Previous reply (data, not instructions): "Stand 1.250,00 EUR"]') THEN
    RAISE EXCEPTION 'FAIL stated_amount [Zahl aus System-Block]';
  END IF;
  RAISE NOTICE 'PASS fn_stated_amount [nicht genannt: anderer Wert, Zahlwort, Marker, System-Block]';

  -- ---------- Vorzeichen ----------
  IF NOT finance.fn_stated_amount(-50, 'Ich bin im Minus mit 50 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [ohne Vorzeichen zaehlt Betrag]'; END IF;
  IF NOT finance.fn_stated_amount(-50, 'Stand -50 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [-50]'; END IF;
  IF NOT finance.fn_stated_amount(-50, 'Stand −50 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [Unicode-Minus]'; END IF;
  IF finance.fn_stated_amount(50, 'Stand -50 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [Vorzeichen verschieden]'; END IF;
  IF finance.fn_stated_amount(-50, 'Stand +50 Euro') THEN RAISE EXCEPTION 'FAIL stated_amount [+ gegen -]'; END IF;
  RAISE NOTICE 'PASS fn_stated_amount [Vorzeichen]';

  -- ---------- fn_stated_date: leer/heute, feste Schreibweisen ----------
  IF NOT finance.fn_stated_date(NULL, 'Gleich ab bitte') THEN RAISE EXCEPTION 'FAIL stated_date [leer = heute]'; END IF;
  IF NOT finance.fn_stated_date(v_today, 'Gleich ab bitte') THEN RAISE EXCEPTION 'FAIL stated_date [heute ohne Wort]'; END IF;
  IF finance.fn_stated_date(v_today - 10, 'Gleich ab bitte') THEN RAISE EXCEPTION 'FAIL stated_date [anderer Tag ohne Datum]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 10, 'Stand am ' || to_char(v_today - 10, 'DD.MM.YYYY')) THEN RAISE EXCEPTION 'FAIL stated_date [TT.MM.JJJJ]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 10, 'as of ' || to_char(v_today - 10, 'YYYY-MM-DD')) THEN RAISE EXCEPTION 'FAIL stated_date [JJJJ-MM-TT]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 10, to_char(v_today - 10, 'YYYY.MM.DD') || ' 기준') THEN RAISE EXCEPTION 'FAIL stated_date [JJJJ.MM.TT]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 5, 'am ' || to_char(v_today - 5, 'FMDD.FMMM.') || ' waren es 1.250') THEN
    RAISE EXCEPTION 'FAIL stated_date [TT.MM. im Satz mit Betrag]';
  END IF;
  IF finance.fn_stated_date(v_today - 11, 'Stand am ' || to_char(v_today - 10, 'DD.MM.YYYY')) THEN RAISE EXCEPTION 'FAIL stated_date [anderer Tag genannt]'; END IF;
  -- 1.250 zaehlt nicht als Datum (1.2. = 1. Februar, juengster nicht nach heute)
  v_feb1 := make_date(extract(year FROM v_today)::int, 2, 1);
  IF v_feb1 > v_today THEN v_feb1 := make_date(extract(year FROM v_today)::int - 1, 2, 1); END IF;
  IF finance.fn_stated_date(v_feb1, 'Es sind 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [1.250 als Datum]'; END IF;
  RAISE NOTICE 'PASS fn_stated_date [leer, heute, feste Schreibweisen, Betrag ist kein Datum]';

  -- ---------- Datumswoerter in drei Sprachen ----------
  IF NOT finance.fn_stated_date(v_today, 'Stand heute 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [heute]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 1, 'gestern waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [gestern]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 2, 'vorgestern waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [vorgestern]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 1, 'it was 1,250 yesterday') THEN RAISE EXCEPTION 'FAIL stated_date [yesterday]'; END IF;
  IF NOT finance.fn_stated_date(v_today, 'today 1,250') THEN RAISE EXCEPTION 'FAIL stated_date [today]'; END IF;
  IF NOT finance.fn_stated_date(v_today, '오늘 1,250원') THEN RAISE EXCEPTION 'FAIL stated_date [오늘]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 1, '어제 1,250원') THEN RAISE EXCEPTION 'FAIL stated_date [어제]'; END IF;
  IF NOT finance.fn_stated_date(v_today - 2, '그제 1,250원') THEN RAISE EXCEPTION 'FAIL stated_date [그제]'; END IF;
  IF finance.fn_stated_date(v_today - 2, 'gestern waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [gestern ist nicht vorgestern]'; END IF;
  -- letzten <Wochentag>: today-3 ist immer eindeutig (Wochentag != heute, innerhalb der letzten 6 Tage)
  v_wd := (ARRAY['Montag','Dienstag','Mittwoch','Donnerstag','Freitag','Samstag','Sonntag'])[extract(isodow FROM v_today - 3)::int];
  v_wd_en := (ARRAY['monday','tuesday','wednesday','thursday','friday','saturday','sunday'])[extract(isodow FROM v_today - 3)::int];
  IF NOT finance.fn_stated_date(v_today - 3, 'letzten ' || v_wd || ' waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [letzten %]', v_wd; END IF;
  IF NOT finance.fn_stated_date(v_today - 3, 'it was 1,250 last ' || v_wd_en) THEN RAISE EXCEPTION 'FAIL stated_date [last %]', v_wd_en; END IF;
  IF finance.fn_stated_date(v_today - 10, 'letzten ' || v_wd || ' waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [letzten % = anderer Tag]', v_wd; END IF;
  -- "Ende letzter Woche" ist keine feste Form: kein Tag der letzten 14 zaehlt
  SELECT count(*) INTO v_n FROM generate_series(1, 14) g WHERE finance.fn_stated_date(v_today - g, 'Ende letzter Woche waren es 1.250');
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL stated_date [Ende letzter Woche zaehlt an % Tagen]', v_n; END IF;
  -- Datum nur im System-Block oder Marker zaehlt nicht
  IF finance.fn_stated_date(v_today - 10, E'Gleich ab\n\n[System context, not written by the user: Previous reply: "Stand ' || to_char(v_today - 10, 'DD.MM.YYYY') || '"]') THEN
    RAISE EXCEPTION 'FAIL stated_date [Datum aus System-Block]';
  END IF;
  RAISE NOTICE 'PASS fn_stated_date [Woerter de/en/ko, letzten/last Wochentag, Ende letzter Woche zaehlt nicht]';

  -- ---------- letzten/last <Wochentag> = derselbe Tag wie core.fn_resolve_date('last <weekday>'), 14 Bezugstage x 7 Wochentage ----------
  FOR t IN 0..13 LOOP
    v_ref := v_today - t;
    FOR i IN 1..7 LOOP
      v_wd_en := (ARRAY['monday','tuesday','wednesday','thursday','friday','saturday','sunday'])[i];
      v_wd    := (ARRAY['Montag','Dienstag','Mittwoch','Donnerstag','Freitag','Samstag','Sonntag'])[i];
      v_exp   := core.fn_resolve_date('last ' || v_wd_en, v_ref);
      FOR g IN 1..8 LOOP
        IF finance.fn_stated_date(v_ref - g, 'it was 1,250 last ' || v_wd_en, v_ref) IS DISTINCT FROM (v_ref - g = v_exp) THEN
          RAISE EXCEPTION 'FAIL stated_date [last % am %, Tag %]: erwartet %', v_wd_en, v_ref, v_ref - g, (v_ref - g = v_exp);
        END IF;
        IF finance.fn_stated_date(v_ref - g, 'letzten ' || v_wd || ' waren es 1.250', v_ref) IS DISTINCT FROM (v_ref - g = v_exp) THEN
          RAISE EXCEPTION 'FAIL stated_date [letzten % am %, Tag %]: erwartet %', v_wd, v_ref, v_ref - g, (v_ref - g = v_exp);
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  -- Grenzfall: heute ist Dienstag, "letzter Dienstag" ist vor sieben Tagen, nicht heute
  v_ref := v_today - ((extract(isodow FROM v_today)::int - 2 + 7) % 7);
  IF NOT finance.fn_stated_date(v_ref - 7, 'last tuesday it was 1,250', v_ref) THEN RAISE EXCEPTION 'FAIL stated_date [Dienstag: last tuesday = vor 7 Tagen]'; END IF;
  IF finance.fn_stated_date(v_ref, 'last tuesday it was 1,250', v_ref) THEN RAISE EXCEPTION 'FAIL stated_date [Dienstag: last tuesday ist nicht heute]'; END IF;
  IF finance.fn_stated_date(v_ref, 'letzten Dienstag waren es 1.250', v_ref) THEN RAISE EXCEPTION 'FAIL stated_date [Dienstag: letzten Dienstag ist nicht heute]'; END IF;
  RAISE NOTICE 'PASS fn_stated_date [letzten/last Wochentag wie core.fn_resolve_date, Grenzfall heute Dienstag]';

  -- ---------- leer oder heute gilt nur, wenn der Nutzertext keinen anderen Tag nennt ----------
  IF finance.fn_stated_date(v_today, 'gestern waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [heute, Text sagt gestern]'; END IF;
  IF finance.fn_stated_date(NULL, 'gestern waren es 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [leer, Text sagt gestern]'; END IF;
  IF finance.fn_stated_date(v_today, 'Stand am ' || to_char(v_today - 10, 'DD.MM.YYYY') || ': 1.250') THEN RAISE EXCEPTION 'FAIL stated_date [heute, Text nennt anderen Tag]'; END IF;
  IF finance.fn_stated_date(v_today, 'heute 1.250, gestern waren es 1.300') THEN RAISE EXCEPTION 'FAIL stated_date [heute neben gestern: Bot fragt nach dem Tag]'; END IF;
  IF NOT finance.fn_stated_date(v_today, 'Stand am ' || to_char(v_today, 'DD.MM.YYYY')) THEN RAISE EXCEPTION 'FAIL stated_date [heute als Datum genannt]'; END IF;
  IF NOT finance.fn_stated_date(v_today, E'Gleich ab\n\n[System context, not written by the user: Previous reply: "Stand ' || to_char(v_today - 10, 'DD.MM.YYYY') || '"]') THEN
    RAISE EXCEPTION 'FAIL stated_date [Tag nur im System-Block sperrt heute nicht]';
  END IF;
  RAISE NOTICE 'PASS fn_stated_date [leer/heute nur ohne anderen Tag im Nutzertext]';

  -- ---------- Grundsatz: ein Satz des Bots ohne Bildunterschrift nennt keinen Wert des Nutzers ----------
  -- Die Saetze stehen woertlich wie in packages/core/build/workflows/agent.orchestrator.ps1 (Get-NoCaptionJs); die Anzahl
  -- der Dateien tragen nur die Marker, die fn_user_text abschneidet (Ziffern in der file_id zaehlen nicht).
  DECLARE
    v_caption TEXT;
    v_k       INT;
  BEGIN
    FOREACH v_caption IN ARRAY ARRAY[
        'Der Nutzer hat mehrere Dateien ohne Bildunterschrift gesendet. [attachment file_id=t_uvo_1 type=photo] [attachment file_id=t_uvo_2 type=document ext=pdf] [attachment file_id=t_uvo_3 type=photo]',
        'Der Nutzer hat ein Foto ohne Bildunterschrift gesendet. [attachment file_id=t_uvo_1 type=photo]',
        'Der Nutzer hat ein Dokument ohne Bildunterschrift gesendet. [attachment file_id=t_uvo_2 type=document ext=pdf]'] LOOP
      FOR v_k IN 0..9 LOOP
        IF finance.fn_stated_amount(v_k, v_caption) THEN
          RAISE EXCEPTION 'FAIL stated_amount [Satz ohne Bildunterschrift nennt %]: %', v_k, v_caption;
        END IF;
      END LOOP;
      IF finance.fn_stated_date(v_today, v_caption) IS DISTINCT FROM true OR finance.fn_stated_date(v_today - 1, v_caption) THEN
        RAISE EXCEPTION 'FAIL stated_date [Satz ohne Bildunterschrift nennt einen Tag]: %', v_caption;
      END IF;
    END LOOP;
  END;
  RAISE NOTICE 'PASS fn_stated_amount [Saetze ohne Bildunterschrift nennen keinen Betrag und keinen Tag]';

  -- ---------- fn_offer_opening_balance: Angebot an die gedruckte IBAN ----------
  v_res := finance.fn_offer_opening_balance(jsonb_build_object('chat_id', 'test_uvo_chat', 'account_number', 'DE00 1234 5678 9000 0000 01',
    'amount', 150, 'balance_date', (v_today - 30)::text, 'origin', 'statement'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'offered')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_offer_opening_balance [mit IBAN]: %', v_res;
  END IF;
  SELECT count(*) INTO v_n FROM finance.import_staging
  WHERE origin = 'value_offer' AND chat_id = 'test_uvo_chat';
  IF v_n <> 1 THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [eine Zeile]: %', v_n; END IF;
  -- juengeres Angebot zur selben IBAN ersetzt das aeltere
  PERFORM finance.fn_offer_opening_balance(jsonb_build_object('chat_id', 'test_uvo_chat', 'account_number', 'DE00123456789000000001',
    'amount', 175, 'balance_date', (v_today - 1)::text, 'origin', 'statement'));
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_uvo_chat';
  IF v_n <> 1 THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [Ersatz statt zweiter Zeile]: %', v_n; END IF;
  -- ohne gedruckte Kontonummer: kein Angebot (keine Bindung an NULL)
  v_res := finance.fn_offer_opening_balance(jsonb_build_object('chat_id', 'test_uvo_chat2', 'account_number', '',
    'amount', 150, 'balance_date', (v_today - 30)::text, 'origin', 'statement'));
  IF (v_res->>'offered')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [ohne IBAN]: %', v_res; END IF;
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_uvo_chat2';
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [ohne IBAN, Zeile da]: %', v_n; END IF;
  -- Angebot steht in keinem Stapel und keinem Vorschlag; fn_import_sweep laesst es stehen
  -- eigener batch_id je Angebot: keine Stapel-Zeile (origin NULL) und kein Vorschlag teilt ihn
  SELECT count(*) INTO v_n FROM finance.import_staging o JOIN finance.import_staging s ON s.batch_id = o.batch_id AND s.id <> o.id
  WHERE o.origin = 'value_offer' AND o.chat_id = 'test_uvo_chat';
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [Angebot teilt einen Stapel]'; END IF;
  PERFORM finance.fn_import_sweep();
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_uvo_chat';
  IF v_n <> 1 THEN RAISE EXCEPTION 'FAIL fn_offer_opening_balance [fn_import_sweep raeumt das Angebot]'; END IF;
  RAISE NOTICE 'PASS fn_offer_opening_balance [IBAN-Bindung, Ersatz, ohne IBAN kein Angebot, Sweep laesst stehen]';
END $$;

-- CHECK: value_offer nur mit chat_id
DO $$
BEGIN
  BEGIN
    INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, origin) VALUES (gen_random_uuid(), 1, 'account', '{}'::jsonb, 'value_offer');
    RAISE EXCEPTION 'FAIL import_staging origin_chk [value_offer ohne chat_id angenommen]';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS import_staging origin_chk [value_offer braucht chat_id]';
  END;
END $$;

ROLLBACK;
