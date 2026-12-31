-- tests/db/core/test_fn_merge_ingress_updates.sql
-- agent.fn_merge_ingress_updates: mehrere Telegram-Updates eines Absenders werden eines (Aufrufer: agent.fn_claim_update, core.fn_handle_llm_cb).
-- Invarianten:
--   * Datei + Text: die frueheste Datei ist primaer, die Texte werden caption in der Reihenfolge der Eingabe, text faellt weg
--   * mehrere Dateien: weitere als message.extra_files in Reihenfolge, Foto in der groessten Aufloesung, Dokument mit Dateinamen
--   * nur Texte: text verbunden, kein caption, ohne entities (ihre Offsets passten nicht mehr)
--   * ein einzelnes Update bleibt unveraendert
-- Welche Nachrichten zusammengehoeren, prueft test_fn_tg_updates.sql. BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

-- Testhelfer (pg_temp, mit dem ROLLBACK weg)
CREATE FUNCTION pg_temp.upd(p_uid bigint, p_msg bigint, p_kind text, p_content text)
RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('update_id', p_uid, 'message',
    jsonb_build_object('message_id', p_msg, 'date', 1761200000, 'chat', jsonb_build_object('id', 900201, 'type', 'private'),
                       'from', jsonb_build_object('id', 900201, 'is_bot', false, 'first_name', 'T'))
    || CASE p_kind
         WHEN 'text'  THEN jsonb_build_object('text', p_content)
         WHEN 'doc'   THEN jsonb_strip_nulls(jsonb_build_object('document', jsonb_build_object('file_id', 'F' || p_msg), 'caption', p_content))
         WHEN 'photo' THEN jsonb_strip_nulls(jsonb_build_object('photo', jsonb_build_array(jsonb_build_object('file_id', 'small'), jsonb_build_object('file_id', 'P' || p_msg)), 'caption', p_content))
       END)
$f$;

DO $$
DECLARE r jsonb; m jsonb; u jsonb;
BEGIN
  -- ---------- Weiterleiten mit Kommentar: Datei zuerst ----------
  r := agent.fn_merge_ingress_updates(jsonb_build_array(pg_temp.upd(1001, 284, 'doc', NULL), pg_temp.upd(1002, 285, 'text', 'Kommentar')));
  m := r->'message';
  IF (r->>'update_id')::bigint IS DISTINCT FROM 1001
     OR m->'document'->>'file_id' IS DISTINCT FROM 'F284' OR m->>'caption' IS DISTINCT FROM 'Kommentar' OR m ? 'text' THEN
    RAISE EXCEPTION 'FAIL burst [Datei + Kommentar nicht zusammengefuehrt: %]', r; END IF;
  RAISE NOTICE 'PASS burst [Datei + Kommentar -> ein Update, caption = Kommentar]';

  -- ---------- umgekehrte Reihenfolge: Kommentar zuerst ----------
  r := agent.fn_merge_ingress_updates(jsonb_build_array(pg_temp.upd(1101, 300, 'text', 'Erst Text'), pg_temp.upd(1102, 301, 'photo', 'Bild')));
  m := r->'message';
  IF (r->>'update_id')::bigint IS DISTINCT FROM 1102
     OR m->'photo'->1->>'file_id' IS DISTINCT FROM 'P301' OR m->>'caption' IS DISTINCT FROM E'Erst Text\n\nBild' OR m ? 'text' THEN
    RAISE EXCEPTION 'FAIL reverse [Foto nicht primaer bzw. caption falsch: %]', r; END IF;
  RAISE NOTICE 'PASS reverse [Kommentar zuerst -> Datei primaer, Texte in Reihenfolge]';

  -- ---------- mehrere Dateien + Kommentar ----------
  r := agent.fn_merge_ingress_updates(jsonb_build_array(pg_temp.upd(1201, 400, 'doc', NULL), pg_temp.upd(1202, 401, 'doc', NULL), pg_temp.upd(1203, 402, 'text', 'Zu beiden')));
  m := r->'message';
  IF (r->>'update_id')::bigint IS DISTINCT FROM 1201
     OR m->'document'->>'file_id' IS DISTINCT FROM 'F400' OR m->>'caption' IS DISTINCT FROM 'Zu beiden'
     OR m->'extra_files' IS DISTINCT FROM '[{"file_id": "F401", "type": "document"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL files [nicht das ganze Buendel: %]', r; END IF;
  -- Album ohne Text: Fotos, groesste Aufloesung, kein caption
  r := agent.fn_merge_ingress_updates(jsonb_build_array(pg_temp.upd(1312, 510, 'photo', NULL), pg_temp.upd(1313, 511, 'photo', NULL), pg_temp.upd(1311, 512, 'photo', NULL)));
  m := r->'message';
  IF m->'photo'->1->>'file_id' IS DISTINCT FROM 'P510' OR m ? 'caption'
     OR m->'extra_files' IS DISTINCT FROM '[{"file_id": "P511", "type": "photo"}, {"file_id": "P512", "type": "photo"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL album [Fotos falsch zusammengefuehrt: %]', r; END IF;
  -- Mischung Foto + Dokument: Dateiname kommt mit (die Endung liest der Eingang), Bildunterschriften verbunden
  u := jsonb_set(pg_temp.upd(1322, 521, 'doc', 'Liste'), '{message,document,file_name}', '"Umsaetze.CSV"');
  r := agent.fn_merge_ingress_updates(jsonb_build_array(pg_temp.upd(1321, 520, 'photo', 'Bild'), u));
  m := r->'message';
  IF m->'photo'->1->>'file_id' IS DISTINCT FROM 'P520' OR m->>'caption' IS DISTINCT FROM E'Bild\n\nListe'
     OR m->'extra_files' IS DISTINCT FROM '[{"file_id": "F521", "type": "document", "file_name": "Umsaetze.CSV"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL mixed [Foto + Dokument: %]', r; END IF;
  RAISE NOTICE 'PASS files [mehrere Dateien: frueheste primaer, extra_files in Reihenfolge, Dateiname]';

  -- ---------- eine einzelne Datei bleibt unveraendert ----------
  u := pg_temp.upd(1331, 530, 'doc', NULL);
  r := agent.fn_merge_ingress_updates(jsonb_build_array(u));
  IF r IS DISTINCT FROM u THEN RAISE EXCEPTION 'FAIL single [einzelne Datei veraendert: %]', r; END IF;
  RAISE NOTICE 'PASS single [ein Update unveraendert]';

  -- ---------- nur Texte ----------
  u := jsonb_set(pg_temp.upd(1501, 700, 'text', 'eins'), '{message,entities}', '[{"type":"bold","offset":0,"length":4}]');
  r := agent.fn_merge_ingress_updates(jsonb_build_array(u, pg_temp.upd(1502, 701, 'text', 'zwei')));
  m := r->'message';
  IF m->>'text' IS DISTINCT FROM E'eins\n\nzwei' OR m ? 'caption' OR m ? 'entities' THEN
    RAISE EXCEPTION 'FAIL texts [Texte nicht verbunden bzw. alte entities: %]', r; END IF;
  RAISE NOTICE 'PASS texts [text verbunden, entities weg]';
END $$;

ROLLBACK;
