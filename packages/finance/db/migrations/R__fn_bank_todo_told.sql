-- ============================================================
-- fn_bank_todo_told (WRITE, Merker) -- der Nutzer hat gerade im Chat Ja gesagt: Der Bank-Auftrag dieser Kette gilt damit als gemeldet
--   Gerufen von einer answer_fn nach dem Schreiben, im selben Ausnahmeblock. Die Nachfragen (fn_bank_todo_round) zaehlen ab jetzt neu, auch
--   bei einem schon gemeldeten Punkt: first_sent_at = now(), Merker <id>:r0 dauerhaft, r1 und r2 geloest, beides fuer Owner und Inhaber.
--   r0 bekommt der Inhaber nur, wenn er selbst getippt hat (p_person_id): Hat der Owner fuer ihn zugesagt, weiss er noch nichts, und der
--   Bank-Auftrag steht in seiner naechsten Morgen-Nachricht.
--   Eingabe: p_rp_id (beliebiges Glied der Kette), p_lang (Sprache des Tippenden, NULL = Sprache des Owners; der Knopftext geht fertig an den Dienst),
--   p_person_id (wer getippt hat, NULL = unbekannt, dann zaehlt es wie der Owner).
--   Rueckgabe: {id, event setup|change|stop, bank|null, buttons [[{text, data 'btodo:<id>:<id>'}]]}, buttons in der Form, die
--   core.fn_answer_chat_prompt an dieselbe Nachricht haengt. NULL ohne offenen sichtbaren Punkt (fn_bank_todo_visible): Der Knopf faende nichts.
--   event haelt fest, ob geaendert oder eingerichtet wird, auch wenn die Frage es anders nannte (fn_bank_note_recorded).
--   Tests: tests/db/finance/test_fn_bank_todo_told.sql, tests/db/finance/test_prop_bank_todos_told_vs_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_todo_told(p_rp_id int, p_lang text DEFAULT NULL, p_person_id text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src  CONSTANT text := 'finance:bank_todo';
    v_id   int;
    v_item jsonb;
    v_bank text;
    v_who  text;
    v_lang text := COALESCE(p_lang, agent.fn_person_lang(NULL)->>'lang');
BEGIN
    UPDATE finance.bank_todos t SET first_sent_at = now()
     WHERE t.head_id = finance.fn_recurring_lineage_head(p_rp_id) AND t.status = 'open' AND finance.fn_bank_todo_visible(t.id)
    RETURNING t.id INTO v_id;
    IF v_id IS NULL THEN RETURN NULL; END IF;
    v_item := finance.fn_bank_todo_item(v_id);
    v_bank := v_item->>'bank';
    FOREACH v_who IN ARRAY array_remove(ARRAY['owner', v_item->>'holder_person_id'], NULL) LOOP
        PERFORM core.fn_notify_resolve(c_src, v_id || ':r' || r || ':' || v_who) FROM generate_series(0, 2) r;
        -- Erst loesen, dann setzen: So faellt auch die Frist eines gerade laufenden Morgens weg, und der Abstand zur naechsten Nachricht zaehlt ab jetzt.
        IF v_who IN ('owner', p_person_id) THEN PERFORM core.fn_should_notify(c_src, v_id || ':r0:' || v_who); END IF;
    END LOOP;
    RETURN jsonb_build_object('id', v_id, 'event', v_item->>'event', 'bank', v_bank,
        'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object(
            'text', CASE WHEN v_bank IS NULL THEN core.fn_ui_text('finance.bank_todo.btn_done_generic', v_lang)
                         ELSE core.fn_ui_text('finance.bank_todo.btn_done', v_lang, jsonb_build_object('bank', v_bank)) END,
            'data', 'btodo:' || v_id || ':' || v_id))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_bank_todo_told(int, text, text) FROM public;
