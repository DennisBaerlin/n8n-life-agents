-- ============================================================
-- finance.fn_prompt_answer_subscription_list(p) (ANSWER-FN der Prompt-Art subscription_list, WRITE) — Knopf „Spar-Tipps zeigen“
--   help -> feste Nachricht als reply (Gebuehren-Punkt nur bei payload.has_fees), help_at am Merker (erster Tipp), keep_open: die
--   Frage bleibt offen, damit „Als Text zeigen“ danach noch geht; der Knopf-Ausgang nimmt die Knoepfe am Bild weg
--   (core.sub_mark_tapped), darum traegt die Nachricht den Knopf q:<id>:text, nur wenn payload.photo und noch
--   kein text_shown_at.
--   Eingabe p: {prompt (Pflicht, payload mit offer_id/has_fees/photo), key (Pflicht, nur 'help'), lang (optional, Standard de)}
--   Rueckgabe {ok:true, append, then:'none', keep_open:true, reply} | {ok:false, reason unknown_option}.
--   Tests: tests/db/finance/test_fn_prompt_answer_subscription.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_subscription_list(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang text  := COALESCE(p->>'lang', 'de');
    v_pl   jsonb := COALESCE(p->'prompt'->'payload', '{}'::jsonb);
BEGIN
    IF p->>'key' IS DISTINCT FROM 'help' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    UPDATE finance.subscription_offers SET help_at = now()
     WHERE id = (v_pl->>'offer_id')::int AND answer = 'yes' AND help_at IS NULL;
    RETURN jsonb_build_object('ok', true, 'then', 'none', 'keep_open', true,
        'append', core.fn_ui_text('finance.subscriptions.btn_help_done', v_lang),
        'reply', jsonb_strip_nulls(jsonb_build_object(
            'text', core.fn_ui_text(CASE WHEN COALESCE((v_pl->>'has_fees')::boolean, false) THEN 'finance.subscriptions.help_fees'
                                         ELSE 'finance.subscriptions.help' END, v_lang),
            'buttons', CASE WHEN v_pl->>'photo' = 'true' AND NOT v_pl ? 'text_shown_at'
                            THEN jsonb_build_array(jsonb_build_array(jsonb_build_object(
                                     'text', core.fn_ui_text('core.list.show_text', v_lang),
                                     'data', format('q:%s:text', p->'prompt'->>'id')))) END)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_subscription_list(jsonb) FROM public;
