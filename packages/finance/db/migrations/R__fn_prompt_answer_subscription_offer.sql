-- ============================================================
-- finance.fn_prompt_answer_subscription_offer(p) (ANSWER-FN der Prompt-Art subscription_offer, WRITE) — Tipp auf das Angebot
--   Gerufen von core.fn_answer_chat_prompt (Prefix q); Chat und Stand der Frage sind dort geprueft. Eingabe p: {prompt, key, chat_id, lang}.
--     yes -> Ueberblick neu rechnen (finance.fn_subscription_overview); 0 Eintraege -> Satz empty unter dem Angebot, then none;
--            sonst zweite Frage der Art subscription_list (finance.fn_subscription_card) ueber core.fn_queue_package_prompt: das
--            offene Angebot selbst zaehlt nicht als busy, die neue Zeile wartet dahinter und geht mit then next sofort hinaus. Lehnt die
--            Frage ab (busy: andere Frage wartet, Denk-Schalter, Berater-Entwurf frisch) -> ok:false busy mit Toast, das Angebot
--            bleibt offen, nichts gemerkt.
--     no  -> nur die Antwort merken, then none.
--   Merker finance.subscription_offers (payload.offer_id) answer + answered_at; fehlt er (Finanzen zurueckgesetzt), laeuft die
--   Antwort ohne Merker.
--   Rueckgabe {ok:true, append, then} | {ok:false, reason (busy|unknown_option), toast}. VOLATILE, INVOKER unter der Host-Cred des
--   Dispatchers.
-- finance.fn_subscription_offer_stats() (READ, STABLE) — Messpunkt: wie oft das Angebot angenommen wird
--   Rueckgabe {offered, yes, no, no_answer, help} (help = Spar-Tipps getippt). Lesen: scripts/live_read.ps1.
--   Tests: tests/db/finance/test_fn_prompt_answer_subscription.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_subscription_offer(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_key  text := p->>'key';
    v_lang text := COALESCE(p->>'lang', 'de');
    v_oid  int  := (p->'prompt'->'payload'->>'offer_id')::int;
    v_ov   jsonb;
    v_card jsonb;
    v_q    jsonb;
BEGIN
    IF v_key = 'no' THEN
        UPDATE finance.subscription_offers SET answer = 'no', answered_at = now() WHERE id = v_oid AND answer IS NULL;
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.subscriptions.btn_no_done', v_lang));
    END IF;
    IF v_key IS DISTINCT FROM 'yes' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    v_ov := finance.fn_subscription_overview();
    IF (v_ov->>'count')::int = 0 THEN
        UPDATE finance.subscription_offers SET answer = 'yes', answered_at = now() WHERE id = v_oid AND answer IS NULL;
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.subscriptions.empty', v_lang));
    END IF;
    v_card := finance.fn_subscription_card(v_ov);
    v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'subscription_list', 'chat_id', p->>'chat_id',
               'agent', 'agent.finance', 'card', v_card->'card', 'options', v_card->'options',
               'payload', jsonb_build_object('offer_id', v_oid, 'has_fees', v_card->'has_fees', 'label', 'subscription overview')));
    IF (v_q->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'busy', 'toast', core.fn_ui_text('finance.subscriptions.toast_busy', v_lang));
    END IF;
    UPDATE finance.subscription_offers SET answer = 'yes', answered_at = now() WHERE id = v_oid AND answer IS NULL;
    RETURN jsonb_build_object('ok', true, 'then', 'next', 'append', core.fn_ui_text('finance.subscriptions.btn_yes_done', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_subscription_offer(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_subscription_offer_stats()
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('offered', count(*), 'yes', count(*) FILTER (WHERE answer = 'yes'),
                              'no', count(*) FILTER (WHERE answer = 'no'), 'no_answer', count(*) FILTER (WHERE answer IS NULL),
                              'help', count(*) FILTER (WHERE help_at IS NOT NULL))
      FROM finance.subscription_offers;
$$;
REVOKE ALL ON FUNCTION finance.fn_subscription_offer_stats() FROM public;
