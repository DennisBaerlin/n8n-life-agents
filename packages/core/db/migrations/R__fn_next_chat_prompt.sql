-- ============================================================
-- core.fn_next_chat_prompt(p) — welche offene Frage der Orchestrator jetzt senden soll (WRITE: Status, Sweep)
--   Der Orchestrator ruft sie am Ende jedes Laufs eines Privatchats und beim Tipp auf einen Knopf nach then:'next' (im eigenen Gespraech
--   steht die offene Frage unten im Chat; Senden haengt am Orchestrator). Unter Advisory-Lock je Chat:
--     1. Sweep: erledigte Zeilen (answered/superseded) des Chats, die aelter als 30 Tage sind, werden geloescht.
--     2. Offene Zeile, die vor run_started_at gesendet wurde, und replied=true (der Lauf hat geantwortet):
--          Core-Art mit on_reply supersede (core.prompt_kinds, z. B. choice) -> superseded (der Text war die Antwort; die Knoepfe
--          der alten Nachricht sind veraltet); Paket-Meldung -> tritt zurueck (Pause), bleibt aber oben tippbar; Core-Art mit on_reply resend -> sie bleibt oben stehen und tippbar. Unter einer Antwort steht
--          nur, was zu ihr gehoert: nie eine aeltere Frage, auch nicht beim selben Berater. Ein Hinweis, der nicht mehr gilt, wird
--          dabei zurueckgezogen (core.fn_advisor_hint_refresh).
--          Hat ein anderer Agent geantwortet, macht ihr ganzes Gespraech Pause (core.fn_chat_prompt_pause), ebenso jedes andere, dessen
--          Karten nur noch warten.
--        replied=false mit agent: der Berater hat geschwiegen („weiter“, oder eine Karte spricht fuer ihn). Hat der Lauf keine Zeile
--          angelegt, kommt seine wartende Frage neu (core.fn_chat_prompt_recall); [Weiter] und der Plan-Knopf rufen das direkt.
--        Eine offene resend-Zeile, deren Senden nie bestaetigt wurde (sent_at NULL), wird erneut geliefert, nach einer Antwort, die sie
--        nicht angelegt hat, macht sie Pause; eine supersede-Zeile ohne bestaetigtes Senden, die mehr als 10 Minuten vor
--        run_started_at angelegt wurde -> bei einer Paket-Art (core.prompt_kinds.package <> core) Pause, bis ihr Zeitplan sie
--        nachholt (core.fn_queue_package_prompt resume), bei einer Core-Art (choice) superseded (ihre Knoepfe hat niemand gesehen).
--        Eine offene Karte tritt auch zurueck fuer eine Karte, die dieser Lauf angelegt hat (auch vom selben Agenten), und
--        nach core.fn_advisor_hot_since fuer eine Paket-Meldung ihres Zeitplans.
--     notice (nur der Zeitplan eines Pakets): sendet genau die wartende Paket-Meldung, nie etwas anderes. Eine Paket-Meldung geht sonst
--        nur hinaus, wenn dieser Lauf sie selbst angelegt hat; nie unter eine andere Antwort, nie nach einem Tipp.
--        Eine vorbereitete Meldung (payload.prepared, core.fn_queue_package_prompt) nimmt kein Zeitplan mit: sie wartet auf den Tipp oder die Morgen-Nachricht.
--     3. Keine offene Zeile -> die erste faellige Zeile (core.fn_chat_prompt_due) des juengsten Stapels wird open und gesendet: ein
--        neuer Vorschlag mitten in einem Stapel (Anmerkung zu einem Prüfpunkt) kommt zuerst, danach geht der alte Stapel weiter.
--        Innerhalb eines Stapels ueberholt keine Karte eine fruehere. Ein Stapel, dessen Uebersicht mit pause beantwortet wurde, wartet,
--        bis die Person weitermacht (core.fn_chat_prompt_recall, Tipp auf eine seiner Karten) oder ein neuer Pruef-Durchgang ihn ersetzt.
--        Ein spaeterer Lauf desselben Beraters stempelt nur payload.resumed_at; unter seine Antwort kommt der Stapel nicht.
--     Eine Hinweis-Zeile (offen oder aus der Schlange) wird vor dem Senden aufgefrischt (core.fn_advisor_hint_refresh): heutige Werte,
--     oder zurueckgezogen und die naechste Zeile ist dran.
--     Eine Kontowarnung kommt nie hier, sondern als eigene Meldung ihres Zeitplans (finance.fn_account_short_due).
--     text_only (Knopf „Als Text zeigen“ einer Frage mit Bild, core.fn_answer_chat_prompt then:'text'): nur die offene Zeile wird
--     ohne Bild erneut geliefert; ihr Foto meldet sie nicht als veraltet (das markiert der Knopf-Ausgang), keine wartende Zeile.
--   stale_message_ids = Nachrichten, deren Knoepfe der Orchestrator entfernen soll: die fruehere Nachricht der eben gesendeten Zeile und alle
--   Zeilen des Chats, die seit run_started_at superseded wurden und eine message_id tragen; stale = dieselben Nachrichten als
--   [{message_id, card, photo, caption, own?}] (own = die eigene fruehere Nachricht; sie verliert ihre Knoepfe erst, wenn Telegram die neue
--   angenommen hat; Karte ohne Knoepfe, Form wie core.fn_render_prompt; bei einem Foto (payload.photo) die
--   gerenderte Bildunterschrift) zum Neuzeichnen bzw. Unterschrift-Ersetzen.
--   Eingabe p: {chat_id (Pflicht), run_started_at (timestamptz; fehlt -> jetzt), replied (bool), agent (optional: der Agent,
--   der den Lauf beantwortet hat), text_only (bool), notice (bool)}.
--   Rueckgabe {ok:true, send:false, stale_message_ids, stale} | {ok:true, send:true, prompt_id, kind, resend, card, buttons, fixed_rows?,
--   picture?, stale_message_ids, stale} (card/buttons/fixed_rows/picture aus core.fn_render_prompt; picture nie bei text_only) |
--   {ok:false, reason} bei ungueltiger chat_id. Nie RAISE.
--   Nach dem Senden: core.fn_chat_prompt_sent({prompt_id, message_id, photo}) (Familie dieser Datei).
--   Familie:
--     core.fn_chat_prompt_talk(id) -> ids: das Gespraech, zu dem die Zeile gehoert: alle lebenden Berater-Karten (Core-Arten mit on_reply
--       resend) desselben Agenten im Chat, gleich aus welchem Stapel; bei einer Meldung oder Antwort-Knoepfen nur sie selbst.
--     core.fn_chat_prompt_pause(id): die Person ist bei etwas anderem. Das ganze Gespraech tritt zurueck (queued, payload.parked_at):
--       Gezeigtes bleibt im Chat stehen und tippbar (core.fn_answer_chat_prompt), nichts davon zieht Antworten an sich
--       (core.fn_advisor_pins) oder haelt Meldungen auf (core.fn_queue_package_prompt).
--     core.fn_chat_prompt_resume(id): das ganze Gespraech ist wieder dran (gesendet oder angetippt).
--     core.fn_chat_prompt_waiting(chat_id, agent) -> id | NULL: die unbeantwortete Frage dieses Beraters, die als naechste dran ist (ohne
--       Hinweise); auch fuer den Kontext-Kopf des Beraters (waiting_card).
--     core.fn_chat_prompt_recall(chat_id, agent) -> boolean: macht sie zur offenen, noch zu sendenden Frage und beendet eine Pause der
--       Schlussprüfung; false = keine da.
--     payload.recall_due (core.fn_chat_prompt_recall_id, eigene Datei): genau diese Zeile geht beim naechsten Aufruf hinaus, nicht bei dem
--       eines Zeitplans; die Marke zaehlt nur 5 Minuten, sonst kaeme nach einem Abbruch spaeter ungefragt eine Karte.
--     core.fn_chat_prompt_lost(row, since) -> boolean: ihr Senden hat Telegram nie bestaetigt und es laeuft auch nicht mehr.
--     core.fn_chat_prompt_due(row, replied, since, notice) -> boolean: darf diese wartende Zeile jetzt hinaus?
--     core.fn_chat_prompt_sent(p) -> {ok}: message_id, sent_at und payload.photo (als Foto gesendet, steuert spaeter den Weg
--       Bildunterschrift statt Text) der offenen oder waehrend des Sendens zurueckgetretenen Zeile. Ohne message_id hat Telegram
--       abgelehnt: ok false, nur payload.recalled_at faellt weg (ein neuer Tipp auf die wartende Sache darf gleich wieder senden).
--     core.fn_open_chat_prompt(chat_id) -> {id, kind, agent, label} | NULL (Kontext-Kopf des Agenten: open_prompt).
--   VOLATILE, INVOKER (Host-Rolle), search_path gepinnt.
--   Tests: tests/db/core/test_chat_prompts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_chat_prompt_talk(p_id bigint)
RETURNS SETOF bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT o.id FROM agent.chat_prompts o WHERE o.id = p_id AND o.status IN ('open', 'queued')
    UNION
    SELECT c.id FROM agent.chat_prompts o
      JOIN core.prompt_kinds ko ON ko.kind = o.kind AND ko.package = 'core' AND ko.on_reply = 'resend'
      JOIN agent.chat_prompts c ON c.chat_id = o.chat_id AND c.agent = o.agent AND c.status IN ('open', 'queued')
      JOIN core.prompt_kinds kc ON kc.kind = c.kind AND kc.package = 'core' AND kc.on_reply = 'resend'
     WHERE o.id = p_id;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_talk(bigint) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_pause(p_id bigint)
RETURNS void
LANGUAGE sql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
    UPDATE agent.chat_prompts c SET status = 'queued', payload = c.payload || jsonb_build_object('parked_at', clock_timestamp())
     WHERE c.id IN (SELECT core.fn_chat_prompt_talk(p_id));
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_pause(bigint) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_resume(p_id bigint)
RETURNS void
LANGUAGE sql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
    UPDATE agent.chat_prompts c SET payload = c.payload - 'parked_at'
     WHERE c.payload ? 'parked_at' AND (c.id = p_id OR (c.id IN (SELECT core.fn_chat_prompt_talk(p_id))
           -- ein Hinweis steht fuer sich: er weckt kein pausiertes Plan-Gespraech
           AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts h WHERE h.id = p_id AND h.kind = 'hint')));
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_resume(bigint) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_waiting(p_chat_id text, p_agent text)
RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT q.id FROM agent.chat_prompts q
      JOIN core.prompt_kinds k ON k.kind = q.kind AND k.package = 'core' AND k.on_reply = 'resend'
     WHERE q.chat_id = p_chat_id AND q.agent = p_agent AND q.status IN ('open', 'queued') AND q.kind <> 'hint'
       AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts e
                        WHERE e.batch_id = q.batch_id AND e.status IN ('open', 'queued') AND (e.ord, e.id) < (q.ord, q.id))
     ORDER BY (SELECT max(b.id) FROM agent.chat_prompts b WHERE b.batch_id = q.batch_id) DESC, q.ord, q.id
     LIMIT 1;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_waiting(text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_recall(p_chat_id text, p_agent text)
RETURNS boolean
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || p_chat_id));
    v_id := core.fn_chat_prompt_waiting(p_chat_id, p_agent);
    IF v_id IS NULL THEN
        RETURN false;
    END IF;
    UPDATE agent.chat_prompts o SET payload = o.payload || jsonb_build_object('resumed_at', clock_timestamp())
     WHERE o.chat_id = p_chat_id AND o.agent = p_agent AND o.status = 'answered' AND o.answer_key = 'pause'
       AND o.payload->>'role' = 'overview' AND NOT o.payload ? 'resumed_at';
    PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c WHERE c.chat_id = p_chat_id AND c.status = 'open';
    PERFORM core.fn_chat_prompt_resume(v_id);
    -- ohne sent_at gilt sie als noch zu senden; die message_id bleibt, damit die alte Nachricht danach ihre Knoepfe verliert
    UPDATE agent.chat_prompts SET status = 'open', sent_at = NULL WHERE id = v_id;
    RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_recall(text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_lost(q agent.chat_prompts, p_since timestamptz)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    -- Abstand: ein haengender Telegram-Send (bis ~5 Min) eines noch laufenden Laufs gilt nicht als verloren
    SELECT q.status IN ('open', 'queued') AND q.sent_at IS NULL AND q.created_at < p_since - interval '10 minutes';
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_lost(agent.chat_prompts, timestamptz) FROM public;

DROP FUNCTION IF EXISTS core.fn_chat_prompt_due(agent.chat_prompts, boolean, timestamptz);
CREATE OR REPLACE FUNCTION core.fn_chat_prompt_due(q agent.chat_prompts, p_replied boolean, p_since timestamptz, p_notice boolean)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE
        -- Meldungen und Antwort-Knoepfe stehen nach dem ersten Zeigen im Chat; ein zweites Mal kaemen sie doppelt
        WHEN k.on_reply = 'supersede' AND q.message_id IS NOT NULL THEN false
        WHEN p_notice THEN k.package <> 'core' AND NOT q.payload ? 'prepared'
        WHEN k.package <> 'core' THEN q.created_at >= p_since AND NOT q.payload ? 'parked_at'
        WHEN q.message_id IS NULL AND q.created_at >= p_since THEN true
        ELSE NOT p_replied AND NOT q.payload ? 'parked_at' END
      FROM core.prompt_kinds k WHERE k.kind = q.kind;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_due(agent.chat_prompts, boolean, timestamptz, boolean) FROM public;

CREATE OR REPLACE FUNCTION core.fn_next_chat_prompt(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_since  timestamptz;
    v_reply  boolean;
    v_open   agent.chat_prompts%ROWTYPE;
    v_id     bigint;
    v_resend boolean := false;
    v_stale  jsonb;
    v_staleo jsonb;
    v_r      jsonb;
    v_agent  text := NULLIF(btrim(COALESCE(p->>'agent', '')), '');
    v_supersede boolean;
    v_pkg    boolean;   -- die offene Zeile ist eine Paket-Meldung
    v_notice boolean := COALESCE(p->>'notice', '') = 'true';
    v_text   boolean := COALESCE(p->>'text_only', '') = 'true';
    v_old    jsonb;     -- fruehere Nachricht der Zeile, wie sie im Chat steht (vor dem Auffrischen)
BEGIN
    IF NOT core.fn_chat_id_ok(v_chat) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_chat_id');
    END IF;
    BEGIN
        v_since := COALESCE(NULLIF(p->>'run_started_at', '')::timestamptz, clock_timestamp());
        v_reply := COALESCE(NULLIF(p->>'replied', '')::boolean, false);
    EXCEPTION WHEN OTHERS THEN
        v_since := clock_timestamp();
        v_reply := false;
    END;
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || v_chat));

    DELETE FROM agent.chat_prompts
     WHERE chat_id = v_chat AND (CASE WHEN status IN ('answered', 'superseded') THEN decided_at
           -- eine nie beantwortete Paket-Meldung bleibt so lange tippbar wie eine erledigte Zeile aufgehoben wird
           WHEN status = 'queued' AND payload ? 'parked_at'
                AND EXISTS (SELECT 1 FROM core.prompt_kinds k WHERE k.kind = chat_prompts.kind AND k.package <> 'core')
           THEN COALESCE(sent_at, created_at) END) < now() - interval '30 days';

    -- Pause: ein Lauf desselben Beraters nach dem Tipp nimmt das Plan-Gespraech wieder auf und gibt den Stapel frei
    IF v_agent IS NOT NULL THEN
        UPDATE agent.chat_prompts o SET payload = o.payload || jsonb_build_object('resumed_at', clock_timestamp())
         WHERE o.chat_id = v_chat AND o.status = 'answered' AND o.answer_key = 'pause' AND o.payload->>'role' = 'overview'
           AND NOT o.payload ? 'resumed_at' AND o.agent = v_agent AND o.decided_at < v_since;
    END IF;

    IF v_reply THEN
        UPDATE agent.chat_prompts c SET status = 'superseded', decided_at = clock_timestamp()
         WHERE c.chat_id = v_chat AND c.status = 'queued' AND (c.kind = 'choice' OR c.sent_at < v_since)
           AND EXISTS (SELECT 1 FROM core.prompt_kinds k WHERE k.kind = c.kind AND k.package = 'core' AND k.on_reply = 'supersede');
    END IF;
    -- Wer antwortet, bestimmt, wessen Karten dran sind: jedes andere Berater-Gespraech macht Pause, auch wenn keine seiner Karten offen ist.
    -- Was dieser Lauf angelegt hat, kommt trotzdem (core.fn_chat_prompt_due).
    IF v_reply AND v_agent IS NOT NULL THEN
        PERFORM core.fn_chat_prompt_pause(x.id) FROM (
            SELECT max(c.id) AS id FROM agent.chat_prompts c JOIN core.prompt_kinds k ON k.kind = c.kind
             WHERE c.chat_id = v_chat AND c.agent <> v_agent AND k.package = 'core' AND k.on_reply = 'resend'
               AND ((c.status = 'open' AND COALESCE(c.sent_at, '-infinity') < v_since)
                    OR (c.status = 'queued' AND NOT c.payload ? 'parked_at' AND c.created_at < v_since))
             GROUP BY c.agent) x;
    END IF;
    IF NOT v_reply AND v_agent IS NOT NULL AND NOT v_text
       AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts n WHERE n.chat_id = v_chat AND n.status IN ('open', 'queued') AND n.created_at >= v_since) THEN
        PERFORM core.fn_chat_prompt_recall(v_chat, v_agent);
    END IF;
    SELECT * INTO v_open FROM agent.chat_prompts WHERE chat_id = v_chat AND status = 'open' FOR UPDATE;
    IF FOUND AND v_text THEN
        v_id := v_open.id;
    ELSIF FOUND AND NOT v_notice AND v_open.payload ? 'recall_due'
          AND (v_open.payload->>'recalled_at')::timestamptz > clock_timestamp() - interval '5 minutes' THEN
        v_id := v_open.id;
        UPDATE agent.chat_prompts SET payload = payload - 'recall_due' WHERE id = v_id;
    ELSIF FOUND THEN
        SELECT k.package = 'core' AND k.on_reply = 'supersede', k.package <> 'core' INTO v_supersede, v_pkg
          FROM core.prompt_kinds k WHERE k.kind = v_open.kind;
        IF v_reply AND v_open.sent_at IS NOT NULL AND v_open.sent_at < v_since THEN
            IF v_supersede THEN
                UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = v_open.id;
            ELSIF v_pkg THEN
                PERFORM core.fn_chat_prompt_pause(v_open.id);
            ELSIF v_agent IS NOT NULL THEN
                PERFORM core.fn_advisor_hint_refresh(v_open.id, 'check');
            END IF;
        ELSIF v_open.sent_at IS NULL AND NOT v_supersede AND NOT v_pkg THEN
            IF v_notice OR v_reply AND v_open.created_at < v_since THEN
                PERFORM core.fn_chat_prompt_pause(v_open.id);
            ELSE
                v_id := v_open.id;
            END IF;
        ELSIF core.fn_chat_prompt_lost(v_open, v_since) THEN
            -- supersede-Art, deren Senden nie ankam: ohne diesen Zweig bliebe sie fuer immer offen und hielte die Schlange an.
            IF v_pkg AND v_notice THEN
                v_id := v_open.id;
            ELSIF v_pkg THEN
                PERFORM core.fn_chat_prompt_pause(v_open.id);
            ELSE
                UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = v_open.id;
            END IF;
        END IF;
    END IF;

    IF v_id IS NOT NULL THEN
        IF NOT v_text AND v_open.message_id IS NOT NULL THEN
            v_old := core.fn_render_prompt(v_id);
            v_resend := true;
        END IF;
        IF NOT core.fn_advisor_hint_refresh(v_id, CASE WHEN v_text THEN 'text' ELSE 'show' END) THEN
            v_id := NULL;
            v_resend := false;
            v_old := NULL;
        END IF;
    END IF;

    IF v_id IS NULL AND NOT v_text THEN
        PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c
         WHERE c.chat_id = v_chat AND c.status = 'open' AND c.message_id IS NOT NULL
           AND (v_notice OR EXISTS (SELECT 1 FROM core.prompt_kinds k WHERE k.kind = c.kind AND k.package = 'core' AND k.on_reply = 'resend'))
           AND EXISTS (SELECT 1 FROM agent.chat_prompts q JOIN core.prompt_kinds k ON k.kind = q.kind
                        WHERE q.chat_id = v_chat AND q.status = 'queued' AND core.fn_chat_prompt_due(q, v_reply, v_since, v_notice)
                          AND CASE WHEN v_notice THEN c.sent_at <= core.fn_advisor_hot_since()
                                   ELSE q.batch_id <> c.batch_id AND q.message_id IS NULL AND q.created_at >= v_since END);
    END IF;

    IF v_id IS NULL AND NOT v_text AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts WHERE chat_id = v_chat AND status = 'open') THEN
        LOOP
            SELECT q.* INTO v_open
              FROM agent.chat_prompts q
             WHERE q.chat_id = v_chat AND q.status = 'queued'
               AND core.fn_chat_prompt_due(q, v_reply, v_since, v_notice)
               AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts e
                                WHERE e.batch_id = q.batch_id AND e.status = 'queued' AND (e.ord, e.id) < (q.ord, q.id))
               AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts o
                                WHERE o.batch_id = q.batch_id AND o.status = 'answered' AND o.answer_key = 'pause'
                                  AND o.payload->>'role' = 'overview' AND NOT o.payload ? 'resumed_at')
             ORDER BY (SELECT max(b.id) FROM agent.chat_prompts b WHERE b.batch_id = q.batch_id) DESC, q.ord, q.id
             LIMIT 1;
            v_id := v_open.id;
            EXIT WHEN v_id IS NULL;
            v_old := CASE WHEN v_open.message_id IS NOT NULL THEN core.fn_render_prompt(v_id) END;
            v_resend := v_old IS NOT NULL;
            EXIT WHEN core.fn_advisor_hint_refresh(v_id);
            v_id := NULL;
            v_old := NULL;
            v_resend := false;
        END LOOP;
        IF v_id IS NOT NULL THEN
            UPDATE agent.chat_prompts SET status = 'open' WHERE id = v_id;
        END IF;
    END IF;
    PERFORM core.fn_chat_prompt_resume(v_id);

    -- Knoepfe entfernt der Dienst nur mit Text (editMessageText): darum je Nachricht auch die Karte ohne Knoepfe; ein
    -- Foto verliert sie ueber seine Bildunterschrift (editMessageCaption).
    SELECT COALESCE(jsonb_agg(DISTINCT s.m), '[]'::jsonb),
           COALESCE(jsonb_agg(jsonb_build_object('message_id', s.m, 'card', s.r->'card',
                                                 'photo', s.photo, 'caption', s.r->'picture'->>'caption')
                              || CASE WHEN s.own THEN '{"own": true}'::jsonb ELSE '{}'::jsonb END ORDER BY s.m), '[]'::jsonb)
      INTO v_stale, v_staleo FROM (
        SELECT u.m, COALESCE(u.id = v_id, false) AS own, CASE WHEN u.id = v_id THEN v_old ELSE core.fn_render_prompt(u.id) END AS r,
               COALESCE((SELECT c2.payload->>'photo' = 'true' FROM agent.chat_prompts c2 WHERE c2.id = u.id), false) AS photo FROM (
            SELECT DISTINCT ON (c.message_id) c.message_id AS m, c.id FROM agent.chat_prompts c
             WHERE c.chat_id = v_chat AND c.status = 'superseded' AND c.decided_at >= v_since AND c.message_id IS NOT NULL
            UNION
            SELECT v_open.message_id, v_id WHERE v_old IS NOT NULL) u) s;

    IF v_id IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'send', false, 'stale_message_ids', v_stale, 'stale', v_staleo);
    END IF;
    v_r := core.fn_render_prompt(v_id);
    RETURN jsonb_build_object('ok', true, 'send', true, 'prompt_id', v_id,
        'kind', (SELECT kind FROM agent.chat_prompts WHERE id = v_id), 'resend', v_resend,
        'card', v_r->'card', 'buttons', v_r->'buttons', 'stale_message_ids', v_stale, 'stale', v_staleo)
        || CASE WHEN v_r ? 'fixed_rows' THEN jsonb_build_object('fixed_rows', v_r->'fixed_rows') ELSE '{}'::jsonb END
        -- einmal als Text gezeigt (payload.text_shown_at) -> bleibt Text, auch bei einem spaeteren Neusenden (resend)
        || CASE WHEN v_r ? 'picture' AND NOT v_text
                     AND NOT COALESCE((SELECT c.payload ? 'text_shown_at' FROM agent.chat_prompts c WHERE c.id = v_id), false)
                THEN jsonb_build_object('picture', v_r->'picture') ELSE '{}'::jsonb END;
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error', 'send', false);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_next_chat_prompt(jsonb) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_sent(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id bigint;
BEGIN
    IF NULLIF(p->>'message_id', '') IS NULL THEN   -- nicht angekommen: ein neuer Tipp auf die wartende Sache darf sofort senden
        UPDATE agent.chat_prompts SET payload = payload - 'recalled_at' WHERE id = NULLIF(p->>'prompt_id', '')::bigint AND payload ? 'recalled_at';
        RETURN jsonb_build_object('ok', false, 'prompt_id', NULL);
    END IF;
    UPDATE agent.chat_prompts
       SET message_id = (p->>'message_id')::bigint, sent_at = clock_timestamp(),
           payload = payload || jsonb_build_object('photo', COALESCE(p->>'photo', '') = 'true')
     WHERE id = NULLIF(p->>'prompt_id', '')::bigint
       AND (status = 'open' OR (status = 'queued' AND payload ? 'parked_at' AND sent_at IS NULL))
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('ok', v_id IS NOT NULL, 'prompt_id', v_id);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error');
END;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_sent(jsonb) FROM public;

CREATE OR REPLACE FUNCTION core.fn_open_chat_prompt(p_chat_id text)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('id', c.id, 'kind', c.kind, 'agent', c.agent, 'label', c.payload->>'label')
      FROM agent.chat_prompts c
     WHERE c.chat_id = p_chat_id AND c.status = 'open';
$$;
REVOKE ALL ON FUNCTION core.fn_open_chat_prompt(text) FROM public;
