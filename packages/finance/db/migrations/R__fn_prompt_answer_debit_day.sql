-- ============================================================
-- fn_prompt_answer_debit_day (ANSWER-FN der Prompt-Art debit_day, WRITE) -- Tipp auf die Frage zum neuen Abbuchungstag
--   Gerufen von core.fn_answer_chat_prompt (Prefix q, Vertrag der answer_fns); Aufbau wie finance.fn_prompt_answer_price_up. Zwei Knoepfe:
--     take -> neuer Tag ab fn_debit_day_effective ueber fn_change_owned_recurring (jeder Monat behaelt genau einen Termin), debit_day_notices taken.
--             Steht der Tag schon so im Plan: kein Write, nur die Zeile dazu, taken. Gelten die Belege nicht mehr (Storno): gone.
--             Der Merker bekommt den juengsten Termin der Belege: Kam nach der Frage noch ein Auszug, gilt das Ja auch fuer ihn.
--     keep -> nichts aendern, zu diesem Tag nie wieder fragen (kept); die Zeile nennt den Tag, der jetzt im Plan steht.
--             Zahlung beendet, pausiert oder ohne festen Monatstag: kept und gone.
--   Keine Bank-Aufgabe: Den Tag hat der Anbieter geaendert, bei der Bank ist nichts zu tun.
--   Rechte bei take: Owner, oder ein Mitglied am eigenen Konto (owner_notice an den Owner, ohne Vornamen der Schluessel _anon; contract_lint 35 koppelt
--   das an die Stufe von tool_set_recurring_payment). Ein Kind aendert nichts, auch nicht am eigenen Konto: Die Frage dazu bekommt der Owner.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, append, then:'none', owner_notice?} | {ok:false, reason, toast}; reasons gone, answered, not_allowed, set_failed, unknown_option.
--   Bei gone und answered schliesst die Frage selbst (fn_price_up_close_prompt).
--   VOLATILE, INVOKER unter der Host-Rolle des Dispatchers.
--   Familie: fn_debit_day_effective(p_head int, p_today date) (READ) = ab wann der neue Tag gilt: nach dem letzten erledigten Termin, nie vor dem Beginn des
--   Kopfs (ein schon geplanter neuer Betrag behaelt seinen Start). Ist danach ein alter Termin vor p_today verstrichen und offen, erst ab dem Folgemonat des
--   letzten davon: Er bleibt so offen, wie er war, statt rueckwirkend auf den neuen Tag zu rutschen.
--   Tests: tests/db/finance/test_fn_prompt_answer_debit_day.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_debit_day_effective(p_head int, p_today date)
RETURNS date
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN (SELECT GREATEST(finance.fn_recurring_last_done(h.id) + 1, h.valid_from,
                    (SELECT (date_trunc('month', max(o.due_date)) + interval '1 month')::date
                       FROM finance.fn_recurring_due_open(finance.fn_recurring_last_done(h.id) + 1, p_today - 1) o
                      WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.id))))
      FROM finance.recurring_payments h WHERE h.id = p_head);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_effective(int, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_debit_day(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_key    text  := p->>'key';
    v_lang   text  := COALESCE(p->>'lang', 'de');
    v_who    jsonb := core.fn_chat_person(p->>'chat_id');
    v_n      finance.debit_day_notices%ROWTYPE;
    v_rp     finance.recurring_payments%ROWTYPE;
    v_params jsonb;
    v_member text;
    v_res    jsonb;
    v_line   text;
    v_due    date;   -- juengster Termin der Belege, gelesen vor der Aenderung (danach passt der Plan nicht mehr zu ihnen)
    v_day    int;    -- Plantag des Kopfs, 31 ist der Monatsletzte (-1)
BEGIN
    SELECT * INTO v_n FROM finance.debit_day_notices WHERE id = (p->'prompt'->'payload'->>'notice_id')::int FOR UPDATE;
    IF FOUND AND v_n.status <> 'asked' THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('answered', 'core.toast.prompt_outdated', v_lang);
    END IF;
    IF v_key NOT IN ('take', 'keep') THEN
        RETURN finance.fn_prompt_refusal('unknown_option', 'core.toast.prompt_outdated', v_lang);
    END IF;
    SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = COALESCE(finance.fn_recurring_lineage_head(v_n.root_id), v_n.root_id);
    v_day := CASE WHEN v_rp.schedule_unit = 'month' AND v_rp.schedule_days_of_month IS NULL THEN COALESCE(v_rp.schedule_day_of_month, extract(day FROM v_rp.first_payment_date)) END;
    v_day := CASE v_day WHEN 31 THEN -1 ELSE v_day END;
    IF v_key = 'keep' THEN   -- vor gone: Das Nein gilt auch, wenn die Zahlung gerade pausiert
        UPDATE finance.debit_day_notices SET status = 'kept', answered_at = now(), answered_by = v_who->>'person_id' WHERE id = v_n.id;
    END IF;
    IF v_rp.id IS NULL OR v_rp.status <> 'active' OR v_rp.valid_to <= core.fn_today() OR (v_key = 'keep' AND v_day IS NULL) THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('gone', 'finance.debit_day.toast_gone', v_lang);
    END IF;
    v_params := finance.fn_debit_day_days(jsonb_build_object('name', v_rp.name, 'new_day', v_n.new_day,
        'old_day', CASE v_key WHEN 'keep' THEN v_day ELSE v_n.old_day END));   -- bei Nein gilt der Tag von heute, nicht der der Frage
    v_line := CASE WHEN v_day IS NOT DISTINCT FROM v_n.new_day THEN 'finance.debit_day.append_already' ELSE 'finance.debit_day.append_keep' END;
    IF v_key = 'keep' THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text(v_line, v_lang, v_params));
    END IF;
    IF v_who->>'role' IS DISTINCT FROM 'owner'
       AND (v_who->>'role' = 'child' OR (SELECT a.owner_person_id FROM finance.accounts a WHERE a.id = v_rp.account_id) IS DISTINCT FROM v_who->>'person_id') THEN
        RETURN finance.fn_prompt_refusal('not_allowed', 'core.toast.owner_only', v_lang);
    END IF;

    IF v_day IS DISTINCT FROM v_n.new_day THEN
        v_due := (SELECT e.due_date FROM finance.fn_debit_day_evidence() e WHERE e.root_id = v_n.root_id AND e.new_day = v_n.new_day);
        IF v_due IS NULL THEN
            PERFORM finance.fn_price_up_close_prompt(p);
            RETURN finance.fn_prompt_refusal('gone', 'finance.debit_day.toast_gone', v_lang);
        END IF;
        BEGIN
            v_res := finance.fn_change_owned_recurring(v_rp.id, finance.fn_debit_day_effective(v_rp.id, core.fn_today()), NULL, NULL, NULL, v_n.new_day);
        EXCEPTION WHEN OTHERS THEN
            v_res := jsonb_build_object('ok', false);
        END;
        IF (v_res->>'ok')::boolean IS NOT TRUE THEN
            RETURN finance.fn_prompt_refusal('set_failed', 'core.toast.prompt_save_failed', v_lang);
        END IF;
        v_line := 'finance.debit_day.append_taken';
    END IF;
    UPDATE finance.debit_day_notices SET status = 'taken', answered_at = now(), answered_by = v_who->>'person_id', due_date = COALESCE(v_due, due_date) WHERE id = v_n.id;
    v_member := COALESCE((SELECT split_part(pp.full_name, ' ', 1) FROM agent.persons pp WHERE pp.person_id = v_who->>'person_id'), '');
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text(v_line, v_lang, v_params),
        'owner_notice', CASE WHEN v_res IS NOT NULL AND v_who->>'role' IS DISTINCT FROM 'owner' THEN
            core.fn_ui_text(CASE WHEN v_member = '' THEN 'finance.debit_day.owner_notice_taken_anon' ELSE 'finance.debit_day.owner_notice_taken' END,
                agent.fn_person_lang(agent.fn_owner_person_id())->>'lang', v_params || jsonb_build_object('member', v_member)) END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_debit_day(jsonb) FROM public;
