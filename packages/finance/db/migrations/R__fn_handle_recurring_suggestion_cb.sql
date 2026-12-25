-- ============================================================
-- fn_handle_recurring_suggestion_cb (CALLBACK HANDLER) -- Registry-Handler des Callback-Prefix 'rsug' (member_permeable)
--   Knopf rsug:ok:<id>:<version> bzw. rsug:no:<id>:<version> unter einer Vorschlags-Nachricht. Der Tipp ist die
--   Bestaetigung (kein HITL-Gate): angelegt wird allein aus dem gespeicherten Payload (fn_recurring_suggestion_args), die
--   Anlege-fn bleibt das Gesetz (Dubletten, IBAN), dazu fn_recurring_known gegen inzwischen Angelegtes.
--   Nur Privatchat; Sender selbst aufgeloest: Owner alle Vorschlaege, erwachsenes Mitglied (partner) nur die aus dem
--   eigenen Chat, Kind nichts. Zeile FOR UPDATE gesperrt: fehlt oder Stapel abgelaufen (fn_recurring_suggestion_expired) -> "abgelaufen", committed -> "schon uebernommen",
--   declined -> "schon abgelehnt", andere Fassung -> "ueberholt"; jeweils edit {keep_text} (veralteter Knopf: Knoepfe weg),
--   nichts angelegt. ok: Anlage mit chat_id des Tippenden, Zeile committed (+ recurring_payment_id, Payload auf Name
--   gekuerzt), Ergebnis-Zeile unter dem Vorschlag (edit.append, Knopf-Ausgang) aus der angelegten Zeile (Name, Betrag, Rhythmus, Start, Konto) plus je Event-Fold der Anlege-fn
--   eine Zeile (cashflow_coverage -> note_cashflow, Kartenzeilen mit fold-Herkunft); Ablehnung der Anlege-fn oder schon
--   bekannt -> declined + Zeile mit Grund. no: declined + Grabstein (fn_recurring_dismiss: der Vorschlag kommt nicht wieder,
--   solange der Betrag im Band bleibt). Uebernimmt ein Mitglied, liefert owner_notice den Hinweis in
--   Owner-Sprache (Gleichstand zur Stufe owner_info der Einzelanlage), samt Cashflow-Warnung. Die fn ist schnell, deshalb kommt der Toast aus
--   ihrem Ergebnis (kein answerCallbackQuery vorab).
--   p: {data, chat_id, chat_type}. Rueckgabe {ok, toast, edit?:{append}|{keep_text:true}, declined? (no),
--   recurring_payment_id? (ok), owner_notice?} | {ok:false, reason, toast, edit?}; reason: not_allowed | unknown | expired
--   | already_committed | already_declined | outdated | already_known | create_rejected | error.
--   Nie RAISE (EXCEPTION WHEN OTHERS).
--   Tests: tests/db/finance/test_fn_handle_recurring_suggestion_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_recurring_suggestion_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data  text := COALESCE(p->>'data', '');
    v_verb  text := split_part(v_data, ':', 2);
    v_id    text := split_part(v_data, ':', 3);
    v_ver   text := split_part(v_data, ':', 4);
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_s     jsonb;
    v_lang  text;
    v_row   finance.import_staging%ROWTYPE;
    v_args  jsonb;
    v_res   jsonb;
    v_rp    record;
    v_info  jsonb;
    v_known jsonb;
    v_rpid  int;
    v_owner text;
    v_text  text;
    v_notes text;
    v_cf    jsonb;
    v_keep  jsonb := jsonb_build_object('keep_text', true);
BEGIN
    IF v_chat ~ '^[0-9]{1,18}$' THEN v_s := agent.fn_resolve_sender(v_chat::bigint); END IF;
    v_lang := agent.fn_person_lang(v_s->>'person_id')->>'lang';
    IF COALESCE(p->>'chat_type', '') <> 'private' OR v_s->>'role' IS NULL OR v_s->>'role' NOT IN ('owner', 'partner') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed',
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_not_allowed', v_lang));
    END IF;
    IF v_verb NOT IN ('ok', 'no') OR v_id !~ '^[0-9]{1,9}$' OR v_ver !~ '^[0-9]{1,9}$'
       OR v_data <> 'rsug:' || v_verb || ':' || v_id || ':' || v_ver THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown', 'edit', v_keep,
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_expired', v_lang));
    END IF;
    SELECT * INTO v_row FROM finance.import_staging
    WHERE id = v_id::int AND origin = 'recurring_suggestion' FOR UPDATE;
    IF v_row.id IS NULL OR (v_row.status = 'staged' AND finance.fn_recurring_suggestion_expired(v_row.batch_id)) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'expired', 'edit', v_keep,
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_expired', v_lang));
    END IF;
    IF v_s->>'role' <> 'owner' AND v_row.chat_id IS DISTINCT FROM v_chat THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed',
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_not_allowed', v_lang));
    END IF;
    IF v_row.status = 'committed' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'already_committed', 'edit', v_keep,
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_already_taken', v_lang));
    ELSIF v_row.status = 'declined' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'already_declined', 'edit', v_keep,
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_already_declined', v_lang));
    ELSIF v_row.version <> v_ver::int THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'outdated', 'edit', v_keep,
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_outdated', v_lang));
    END IF;

    v_info := jsonb_build_object('name', v_row.payload->>'name');
    IF v_verb = 'no' THEN
        UPDATE finance.import_staging SET status = 'declined' WHERE id = v_row.id;
        PERFORM finance.fn_recurring_dismiss(v_row.entity_type, v_row.payload);
        RETURN jsonb_build_object('ok', true, 'declined', true,
            'edit', jsonb_build_object('append', finance.fn_recurring_suggestion_text('declined', v_info, v_lang)));
    END IF;

    v_known := finance.fn_recurring_known(jsonb_build_object(
        'account_id', v_row.payload->'account_id',
        'sign', CASE WHEN v_row.payload->>'direction' = 'income' OR v_row.payload->>'to_account_id' = v_row.payload->>'account_id' THEN 1 ELSE -1 END,
        'amount', v_row.payload->'amount', 'iban', v_row.payload->>'counterparty_iban',
        'other_account_id', CASE WHEN v_row.entity_type = 'recurring_transfer' THEN
                                 COALESCE(NULLIF(v_row.payload->>'to_account_id', v_row.payload->>'account_id'), v_row.payload->>'from_account_id') END,
        'unit', v_row.payload->>'schedule_unit', 'interval', v_row.payload->'schedule_interval',
        'dom', v_row.payload->'schedule_day_of_month', 'name', v_row.payload->>'name', 'dates', v_row.payload->'occurrences',
        'mandate', CASE WHEN v_row.payload ? 'mandate_ref' THEN upper(v_row.payload->>'creditor_id') || '|' || upper(v_row.payload->>'mandate_ref') END));
    IF (v_known->>'known')::boolean THEN
        UPDATE finance.import_staging SET status = 'declined', validation_error = 'already_known' WHERE id = v_row.id;
        RETURN jsonb_build_object('ok', false, 'reason', 'already_known',
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_declined', v_lang),
            'edit', jsonb_build_object('append', finance.fn_recurring_suggestion_text('failed',
                        v_info || jsonb_build_object('reason_key', 'finance.recurring_suggest.reason_known'), v_lang)));
    END IF;

    v_args := finance.fn_recurring_suggestion_args(v_row.payload) || jsonb_build_object('chat_id', v_chat);
    BEGIN
        v_res := CASE WHEN v_row.entity_type = 'recurring_transfer' THEN finance.fn_create_recurring_transfer(v_args)
                      ELSE finance.fn_create_recurring_payment(v_args) END;
    EXCEPTION WHEN OTHERS THEN
        v_res := jsonb_build_object('ok', false, 'reason', 'error');
    END;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        UPDATE finance.import_staging SET status = 'declined', validation_error = left(COALESCE(v_res->>'reason', 'rejected'), 300)
        WHERE id = v_row.id;
        RETURN jsonb_build_object('ok', false, 'reason', 'create_rejected',
            'toast', core.fn_ui_text('finance.recurring_suggest.toast_declined', v_lang),
            'edit', jsonb_build_object('append', finance.fn_recurring_suggestion_text('failed', v_info, v_lang)));
    END IF;

    v_rpid := (v_res->>'recurring_payment_id')::int;
    -- die Anlege-fn gibt keine Eingaben zurueck (Post-State-Vertrag) -> die angelegte Zeile selbst lesen
    SELECT r.name, abs(r.amount) AS amount, r.schedule_unit::text AS unit, r.schedule_interval AS iv, r.schedule_day_of_month AS dom,
           GREATEST(r.first_payment_date, r.valid_from) AS start,
           finance.fn_account_label(a.emoji, a.account_type, a.name) AS account, a.currency,
           finance.fn_account_label(t.emoji, t.account_type, t.name) AS to_account
    INTO v_rp
    FROM finance.recurring_payments r
    JOIN finance.accounts a ON a.id = r.account_id
    LEFT JOIN finance.accounts t ON t.id = r.target_account_id
    WHERE r.id = v_rpid;
    v_info := jsonb_build_object('name', v_rp.name, 'entity_type', v_row.entity_type, 'amount', v_rp.amount, 'currency', v_rp.currency,
                                 'unit', v_rp.unit, 'interval', v_rp.iv, 'dom', v_rp.dom, 'start', v_rp.start,
                                 'account', v_rp.account, 'to_account', v_rp.to_account);
    -- uebernommen: auf Name, id und Status kuerzen (Termine und IBAN weg), bis zum Aufraeumen
    UPDATE finance.import_staging SET status = 'committed', recurring_payment_id = v_rpid,
           payload = jsonb_build_object('name', v_rp.name, 'account_id', v_row.payload->'account_id')
    WHERE id = v_row.id;
    -- Event-Folds der Anlege-fn: hier liest kein Buchhalter die englischen Notes vor, darum als Zeilen unter dem ✓-Text.
    -- Der Cashflow-Fold hat schon gelatcht und "gesagt" gemerkt; fiele die Zeile weg, kaeme die Warnung nie an.
    -- Von den Kartenzeilen nur die Fold-Zeilen: IBAN-Schluessel ("Falls falsch, abbrechen") gilt nur vor dem Tipp.
    -- Eigener Block: ein Render-Fehler kostet nur die Hinweis-Zeilen, nie den schon angelegten Dauerauftrag (der
    -- aeussere EXCEPTION-Zweig rollte ihn zurueck und meldete "abgelaufen").
    v_owner := agent.fn_person_lang(agent.fn_owner_person_id())->>'lang';
    BEGIN
        v_cf := CASE WHEN v_res ? 'cashflow_coverage' THEN
                    jsonb_build_object('deficit', core.fn_ui_money(abs((v_res->'cashflow_coverage'->>'monthly_free')::numeric), 'EUR')) END;
        v_notes := (SELECT string_agg(core.fn_ui_text(l->>'value', v_lang, COALESCE(l->'params', '{}'::jsonb)), E'\n' ORDER BY o)
                    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_res->'card_lines') = 'array' THEN v_res->'card_lines' ELSE '[]'::jsonb END)
                         WITH ORDINALITY AS x(l, o)
                    WHERE l ? 'fold');
    EXCEPTION WHEN OTHERS THEN
        v_cf := NULL; v_notes := NULL;
    END;
    v_text := concat_ws(E'\n', finance.fn_recurring_suggestion_text('accepted', v_info, v_lang),
        CASE WHEN v_cf IS NOT NULL THEN core.fn_ui_text('finance.recurring_suggest.note_cashflow', v_lang, v_cf) END, v_notes);
    IF v_s->>'role' <> 'owner' THEN
        -- die Cashflow-Warnung betrifft den ganzen Haushalt: der Owner bekommt sie mit der Info (der Latch zaehlt nur einmal)
        RETURN jsonb_build_object('ok', true, 'recurring_payment_id', v_rpid,
            'edit', jsonb_build_object('append', v_text),
            'owner_notice', concat_ws(E'\n', finance.fn_recurring_suggestion_text('owner_notice',
                                v_info || jsonb_build_object('member', v_s->>'first_name'), v_owner),
                            CASE WHEN v_cf IS NOT NULL THEN core.fn_ui_text('finance.recurring_suggest.note_cashflow', v_owner, v_cf) END));
    END IF;
    RETURN jsonb_build_object('ok', true, 'recurring_payment_id', v_rpid,
        'edit', jsonb_build_object('append', v_text));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error',
        'toast', core.fn_ui_text('finance.recurring_suggest.toast_expired', v_lang));
END;
$$;
