-- ============================================================
-- fn_notice_ask (WRITE, VOLATILE) -- Bausteine der Morgen-Fragen mit Merker-Zeile je Meldung (price_up, debit_day, balance_order)
--   Jede Art hat ihre eigene Tabelle (Zeile mit id, ask_count, person_id, status) und fuehrt sie selbst; was danach gleich laeuft, steht hier.
--   Ablauf in finance.fn_<art>_morning: fn_notice_items -> Zeile anlegen (ask_count aus fn_notice_next_count) -> fn_notice_prompt (gibt es die Frage schon?) -> fn_notice_ask
--   -> am Ende fn_notice_due ueber alle noch offenen Meldungen. p_kind = Prompt-Art, zugleich Vorsatz der Schluessel und Merker.
--   fn_notice_ask(p_chat, p_kind, p_notice_id, p_item, p_card, p_label): legt die vorbereitete Frage an (core.fn_queue_package_prompt, prepared:
--     sie wartet, bis die Person sie antippt oder die Morgen-Nachricht genau sie sendet). p_card = {card, options} der Art,
--     p_item = die Meldung, wie Antwort und Offen-Liste sie aus payload.item lesen; p_label nur fuers Protokoll (Englisch).
--   Familie: fn_notice_items(p_items jsonb, p_person_id text) (READ) = die Meldungen dieser Person, Reihenfolge wie geliefert.
--   Familie: fn_notice_next_count(p_kind, p_notice_id, p_ask_count) (READ) = Zaehlerstand beim erneuten Anlass: einer mehr, wenn der bisherige gemeldet
--     ist; ging die vorige Frage nie hinaus, bleibt er.
--   Familie: fn_notice_prompt(p_chat, p_kind, p_notice_id) (READ) = lebende Frage zu dieser Meldung im Chat, id | NULL.
--   Familie: fn_notice_due(p_chat, p_kind, p_open jsonb) (WRITE) = was heute dran ist: je offener Meldung [{id, ask_count}] mit lebender Frage, deren
--     Zaehlerstand noch nicht gemeldet ist, [{key '<art>:<meldung>', latches}]. Merker 'finance:<art>', Key <meldung>:<ask_count>,
--     reserviert mit core.fn_morning_reserve.
--   Familie: fn_notice_follow(p, p_card, p_payload) (WRITE) = Folgefrage derselben Art im selben Chat, aus einer answer_fn (p = deren Eingabe {prompt, chat_id}); sie geht mit then:'next'
--     hinaus. Die Marken der getippten Frage erbt sie nicht: mit prepared gaelte sie am naechsten Morgen als neue Meldung.
--   INVOKER unter der Host-Rolle (agent.chat_prompts).
--   Tests: tests/db/finance/test_fn_notice_ask.sql, dazu die Tests der Arten (test_fn_price_up_morning, test_fn_debit_day_morning)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_notice_items(p_items jsonb, p_person_id text)
RETURNS SETOF jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT e FROM jsonb_array_elements(p_items) WITH ORDINALITY x(e, o) WHERE e->>'recipient_person_id' = p_person_id ORDER BY o;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_items(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_notice_next_count(p_kind text, p_notice_id int, p_ask_count int)
RETURNS int
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT p_ask_count + CASE WHEN core.fn_notify_told('finance:' || p_kind, p_notice_id || ':' || p_ask_count) THEN 1 ELSE 0 END;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_next_count(text, int, int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_notice_prompt(p_chat text, p_kind text, p_notice_id int)
RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT max(c.id) FROM agent.chat_prompts c
     WHERE c.chat_id = p_chat AND c.kind = p_kind AND c.status IN ('open', 'queued') AND c.payload->>'subject' = p_notice_id::text;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_prompt(text, text, int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_notice_ask(p_chat text, p_kind text, p_notice_id int, p_item jsonb, p_card jsonb, p_label text)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM core.fn_queue_package_prompt(jsonb_build_object('kind', p_kind, 'chat_id', p_chat, 'prepared', true,
               'agent', 'agent.finance', 'card', p_card->'card', 'options', p_card->'options',
               'payload', jsonb_build_object('notice_id', p_notice_id, 'subject', p_notice_id::text, 'item', p_item, 'label', p_label)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_ask(text, text, int, jsonb, jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_notice_follow(p jsonb, p_card jsonb, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    -- recall_due: core.fn_next_chat_prompt schickt eine schon offene Paket-Frage nur mit diesem Vermerk
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, card, options, payload)
    VALUES (p->>'chat_id', p->'prompt'->>'person_id', 'agent.finance', p->'prompt'->>'kind', p_card->'card', p_card->'options',
            (p_payload - ARRAY['prepared', 'parked_at', 'photo', 'text_shown_at']) || jsonb_build_object('asked_from', p->'prompt'->>'id', 'recall_due', true, 'recalled_at', clock_timestamp()));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_follow(jsonb, jsonb, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_notice_due(p_chat text, p_kind text, p_open jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_src text  := 'finance:' || p_kind;
    v_out jsonb := '[]'::jsonb;
    v_key text;
    r     record;
BEGIN
    FOR r IN SELECT (e->>'id')::int AS id, (e->>'ask_count')::int AS ask_count
               FROM jsonb_array_elements(COALESCE(p_open, '[]'::jsonb)) WITH ORDINALITY x(e, o) ORDER BY o LOOP
        v_key := r.id || ':' || r.ask_count;
        IF finance.fn_notice_prompt(p_chat, p_kind, r.id) IS NOT NULL AND core.fn_morning_reserve(v_src, v_key) THEN
            v_out := v_out || jsonb_build_object('key', p_kind || ':' || r.id,
                'latches', jsonb_build_array(jsonb_build_object('source', v_src, 'key', v_key)));
        END IF;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_notice_due(text, text, jsonb) FROM public;
