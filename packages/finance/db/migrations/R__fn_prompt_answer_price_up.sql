-- ============================================================
-- fn_prompt_answer_price_up (ANSWER-FN der Prompt-Art price_up, WRITE) -- Tipp auf eine Meldung "Preis gestiegen"
--   Gerufen von core.fn_answer_chat_prompt (Prefix q, Vertrag der answer_fns); Chat und Stand der Frage sind dort geprueft.
--   Zwei Knoepfe:
--     take  -> neuen Betrag in die regelmaessige Zahlung uebernehmen, derselbe Weg wie die Plan-Anpassung des Monats-Checks
--              (fn_adjust_recurring_amount); Stichtag = Tag nach dem letzten erledigten Termin (fn_recurring_last_done + 1; ohne
--              erledigten Termin heute), mindestens Tag nach valid_from, Vorzeichen aus der Kette. Steht der neue Betrag schon in der Kette (der
--              Monats-Check hat beim zweiten gleichen Betrag angepasst) -> kein Write, nur die Zeile "steht schon so drin".
--              price_up_notices taken.
--     wrong -> nichts uebernehmen, diese Erhoehung nie wieder (price_up_notices wrong), Hinweis: beim Anbieter nachfragen.
--   Rechte bei take: Owner, oder ein Mitglied am eigenen Konto (nur Betrag, nur eigenes Konto, Info an den Owner ueber
--   owner_notice (ohne Vornamen des Mitglieds der Schluessel owner_notice_taken_anon); contract_lint 35 koppelt das an die
--   Stufe von tool_set_recurring_payment); sonst Ablehnung ohne Write. Kein KI-Aufruf, alle Werte aus der DB.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, append, then:'none', owner_notice?} | {ok:false, reason, toast}; reasons gone, answered, not_allowed,
--   set_failed, unknown_option. Schreibfehler faengt ein eigener Block (Status bleibt asked). Bei gone und answered schliesst die
--   Frage selbst (agent.chat_prompts superseded, fn_price_up_close_prompt).
--   VOLATILE, INVOKER unter der Host-Cred des Dispatchers.
--   Tests: tests/db/finance/test_fn_prompt_answer_price_up.sql
-- ============================================================
-- Endgueltige Ablehnung (gone, answered): die Frage schliesst selbst, sonst bliebe sie offen und finge weiter Freitext
-- (core.fn_advisor_pins); core.fn_answer_chat_prompt schliesst nur bei ok:true. Analog fn_advisor_propose_topics (superseded).
CREATE OR REPLACE FUNCTION finance.fn_price_up_close_prompt(p jsonb)
RETURNS void
LANGUAGE sql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp()
     WHERE id = (p->'prompt'->>'id')::bigint AND status = 'open';
$$;
REVOKE ALL ON FUNCTION finance.fn_price_up_close_prompt(jsonb) FROM public;
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_price_up(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pl    jsonb := COALESCE(p->'prompt'->'payload', '{}'::jsonb);
    v_item  jsonb := COALESCE(p->'prompt'->'payload'->'item', '{}'::jsonb);
    v_key   text  := p->>'key';
    v_lang  text  := COALESCE(p->>'lang', 'de');
    v_n     finance.price_up_notices%ROWTYPE;
    v_who   jsonb := core.fn_chat_person(p->>'chat_id');   -- {person_id, role}; auch fuer Test-Chats
    v_head  int;
    v_rp    finance.recurring_payments%ROWTYPE;
    v_new   numeric;
    v_eff   date;
    v_res   jsonb;
    v_per   text;
    v_owner text := agent.fn_owner_person_id();
    v_params jsonb;
    v_member text;
BEGIN
    SELECT * INTO v_n FROM finance.price_up_notices WHERE id = (v_pl->>'notice_id')::int FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('finance.price_up.toast_gone', v_lang));
    END IF;
    IF v_n.status <> 'asked' THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN jsonb_build_object('ok', false, 'reason', 'answered', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    v_per := finance.fn_price_up_per_key(v_item->>'per');

    v_new := v_n.amount_cents / 100.0;

    IF v_key = 'wrong' THEN
        UPDATE finance.price_up_notices SET status = 'wrong', answered_at = now(), answered_by = v_who->>'person_id'
         WHERE id = v_n.id;
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.price_up.append_wrong', v_lang, jsonb_build_object('name', v_item->'name')));
    END IF;
    IF v_key <> 'take' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;

    -- take: aktueller Kopf der Kette, Rechte am Konto
    v_head := COALESCE(finance.fn_recurring_lineage_head(v_n.root_id), v_n.root_id);
    SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = v_head;
    IF NOT FOUND OR v_rp.status <> 'active' OR (v_rp.valid_to IS NOT NULL AND v_rp.valid_to <= current_date) THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('finance.price_up.toast_gone', v_lang));
    END IF;
    IF v_who->>'role' IS DISTINCT FROM 'owner'
       AND (SELECT a.owner_person_id FROM finance.accounts a WHERE a.id = v_rp.account_id) IS DISTINCT FROM v_who->>'person_id' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('core.toast.owner_only', v_lang));
    END IF;
    v_params := jsonb_build_object('name', finance.fn_recurring_label_value(v_head), 'per', core.fn_ui_tpl(v_per, '{}'::jsonb),
                    'new', core.fn_ui_money(v_new, (SELECT a.currency FROM finance.accounts a WHERE a.id = v_rp.account_id)));

    v_member := COALESCE((SELECT split_part(pp.full_name, ' ', 1) FROM agent.persons pp WHERE pp.person_id = v_who->>'person_id'), '');

    IF abs(v_rp.amount) = v_new THEN
        UPDATE finance.price_up_notices SET status = 'taken', answered_at = now(), answered_by = v_who->>'person_id'
         WHERE id = v_n.id;
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.price_up.append_already', v_lang, v_params));
    END IF;

    v_eff := GREATEST(COALESCE(finance.fn_recurring_last_done(v_rp.id) + 1, current_date), v_rp.valid_from + 1);
    BEGIN
        v_res := finance.fn_adjust_recurring_amount(v_rp.id, v_eff, sign(v_rp.amount) * v_new);
    EXCEPTION WHEN OTHERS THEN
        v_res := jsonb_build_object('ok', false);
    END;
    IF (v_res->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'set_failed', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
    END IF;
    UPDATE finance.price_up_notices SET status = 'taken', answered_at = now(), answered_by = v_who->>'person_id'
     WHERE id = v_n.id;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', 'none',
        'append', core.fn_ui_text('finance.price_up.append_taken', v_lang, v_params),
        'owner_notice', CASE WHEN v_who->>'role' IS DISTINCT FROM 'owner' THEN
            core.fn_ui_text(CASE WHEN v_member = '' THEN 'finance.price_up.owner_notice_taken_anon' ELSE 'finance.price_up.owner_notice_taken' END,
                agent.fn_person_lang(v_owner)->>'lang', v_params || jsonb_build_object('member', v_member)) END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_price_up(jsonb) FROM public;
