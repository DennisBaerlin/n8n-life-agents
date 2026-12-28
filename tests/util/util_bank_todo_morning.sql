-- tests/util/util_bank_todo_morning.sql: Bank-Nachrichten eines Morgens bzw. am Ende des Eintragens, je Empfaenger (pg_temp).
-- ein Morgen fuer alle mit Chat: [{recipient, latches, groups}], groups = die sichtbaren Gruppen, deren Schluessel dran ist
CREATE FUNCTION pg_temp.morning(p_on date DEFAULT core.fn_today()) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE h record; k jsonb; v jsonb := '[]'; g jsonb; c text;
BEGIN
  FOR h IN SELECT person_id, role FROM core.fn_household_persons() ORDER BY role <> 'owner', person_id LOOP
    c := core.fn_person_chat_id(h.person_id)::text;
    k := finance.fn_bank_todo_morning(jsonb_build_object('person_id', h.person_id, 'chat_id', c, 'role', h.role), p_on);
    CONTINUE WHEN k = '[]'::jsonb;
    SELECT jsonb_agg(e) INTO g FROM jsonb_array_elements(finance.fn_bank_todo_groups(c)) e WHERE k @> jsonb_build_array(jsonb_build_object('key', 'bank_todo:' || (e->>'first_id')));
    v := v || jsonb_build_object('recipient', CASE h.role WHEN 'owner' THEN 'owner' ELSE h.person_id END, 'groups', g,
           'latches', (SELECT jsonb_agg(l) FROM jsonb_array_elements(k) x, jsonb_array_elements(x->'latches') l));
  END LOOP;
  RETURN v;
END $$;
CREATE FUNCTION pg_temp.handoff() RETURNS jsonb LANGUAGE sql AS $$
  SELECT COALESCE(jsonb_agg(c || '{"recipient": "owner"}'), '[]') FROM finance.fn_bank_todo_claim() c WHERE c IS NOT NULL;
$$;
