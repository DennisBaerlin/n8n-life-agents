-- ============================================================
-- finance.fn_account_short_due(p) (WRITE, VOLATILE) -- „Konto wird knapp“ als eigene Meldung an den Owner (Cron remind_account_short)
--   Quelle sind die Kontohinweise des Beraters (finance.fn_advisor_hints): ein Konto mit Auszug, das unter den Puffer faellt, oder jeder
--   Hinweis der Klasse urgent. Ein veralteter Auszug zaehlt nicht. Je Lauf hoechstens eine Meldung, das frueheste Datum zuerst.
--   Merker core.notification_state Quelle 'finance:account_short', je Konto beide Keys (account_coverage:<id>, savings_funding:<id>): einmal
--   je Lage und Konto, nach der Entwarnung wieder. Dritter Key below_zero:<id>: Nach einer Warnung, die nur den Puffer nannte, kommt genau eine weitere, sobald das Konto
--   ins Minus liefe; er wird nur verlaengert, solange das gilt. Solange die Lage dringend ist, verlaengert ihn jeder Lauf um finance.account_short_quiet_days; ist die Erinnerung laenger abgeschaltet,
--   verfaellt er, sonst schwiege er zu einer neuen Lage und mit ihm der Plan-Waechter (told_keys). Still nur, wenn der eigene Merker
--   steht (auch aus der Antwort an den Owner nach dem Kontoauszug, finance.fn_apply_bank_statement) oder „spaeter“ gesagt wurde
--   ('advisor_hint'): zur Kontowarnung gilt es fuer das ganze Konto, zur Sparplan-Sicht nur fuer sie (Dringenderes deckt Milderes ab); die eine
--   Warnung vor dem Minus nach einer nur zum Puffer haelt es nicht auf. Den Merker des Plan-Waechters liest sie bewusst nicht: seine fruehe, milde Meldung darf die
--   dringende nicht unterdruecken (Richtung wie Alertmanager-Inhibition), umgekehrt schweigt er ueber told_keys.
--   Nie am selben Tag wie die Frage zum Dauerauftrag desselben Kontos (finance.fn_balance_order_told), sie kommt dann morgen.
--   Abgeschaltet (core.fn_reminder_allowed remind_account_short) oder Owner ohne Chat -> nichts. Chat beschaeftigt -> kein Merker, der
--   naechste Lauf versucht es wieder; eine nie bestaetigte Meldung wird mit den heutigen Zahlen neu gebaut oder entfaellt. Budget Slot
--   account_short deadline: weder Tagesgrenze noch Pause halten sie auf.
--   Eingabe p: footer_key (optional; Katalog-Key der Fusszeile der Text-Fassung, vom Zeitplan).
--   Rueckgabe {ok:true, items:[{chat_id, prompt_id}]}.
--   Familie: finance.fn_account_short_card(p_hint, p_footer) = {card, options, payload}: Bild, Text-Fassung aus denselben Saetzen (Warnung,
--   Alltagsausgaben), Knoepfe Lösungen zeigen, Alltagsausgaben aendern (nicht beim Sparkonto), Abschalten.
--   Familie: finance.fn_account_short_hits(p_all) = die Hinweise daraus, die warnen: je Konto einer mit acc und below_zero (tiefster Stand unter 0).
--   Familie: finance.fn_account_short_pending(p_all) (READ) = was als Warnung noch hinausgehen kann: davon die, die in ihrer Stufe noch nicht gemeldet und
--   nicht auf „spaeter“ gestellt sind; leer ohne Chat oder bei abgeschalteter Erinnerung. p_all = schon gerechnete finance.fn_advisor_hints('finance') (teuer), NULL = selbst rechnen.
--   Familie: finance.fn_account_short_told(p_account, p_below_zero) setzt den Merker, mit p_below_zero auch den fuer das Minus (WRITE).
--   Tests: tests/db/finance/test_fn_account_short_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_short_card(p_hint jsonb, p_footer text DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'card', jsonb_build_object(
            'lines', CASE WHEN c.cap->>'key' = 'finance.account_short.with_everyday'
                          THEN jsonb_build_array(
                              jsonb_build_object('kind', 'warning', 'key', c.cap->'params'->'main'->>'value', 'params', c.cap->'params'->'main'->'params'),
                              jsonb_build_object('kind', 'text', 'key', c.cap->'params'->'everyday'->>'value', 'params', c.cap->'params'->'everyday'->'params'))
                          ELSE jsonb_build_array(jsonb_build_object('kind', 'warning', 'key', c.cap->>'key', 'params', c.cap->'params')) END
                     || CASE WHEN p_footer IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) END,
            'picture', p_hint->'picture',
            'extra_first', true,
            'extra_buttons', jsonb_build_array(
                jsonb_build_object('label_key', 'finance.account_short.btn_what', 'data', format('plan:ask:finance:%s:%s', c.topic, c.acc)),
                jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_account_short'))),
        'options', CASE WHEN c.topic = 'account_short'
                        THEN jsonb_build_array(jsonb_build_object('key', 'everyday', 'label_key', 'finance.account_short.btn_everyday'
                            || CASE WHEN c.cap->'params'->'everyday'->>'value' IN ('finance.account_short.everyday_missing', 'finance.account_short.everyday_none') THEN '_add' ELSE '' END)) ELSE '[]'::jsonb END,
        'payload', jsonb_build_object('subject', p_hint->>'key', 'account_id', c.acc, 'label', 'account short ' || c.acc))
      FROM (SELECT p_hint->'picture'->'caption' AS cap, split_part(p_hint->>'key', ':', 2)::int AS acc,
                   CASE p_hint->>'kind' WHEN 'savings_funding' THEN 'savings_funding' ELSE 'account_short' END AS topic) c;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_card(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_hits(p_all jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    -- ein Konto, eine Meldung: account_coverage geht vor, nur sie nennt die Alltagsausgaben
    SELECT COALESCE(jsonb_agg(d.e || jsonb_build_object('acc', d.acc, 'below_zero', COALESCE((d.e->>'lowest_balance')::numeric < 0, false)) ORDER BY d.acc), '[]'::jsonb)
      FROM (SELECT DISTINCT ON (split_part(e->>'key', ':', 2)::int) e, split_part(e->>'key', ':', 2)::int AS acc
              FROM jsonb_array_elements(p_all) e
             WHERE e->>'class' = 'urgent' OR (e->>'kind' = 'account_coverage' AND (e->>'has_history')::boolean)
             ORDER BY split_part(e->>'key', ':', 2)::int, e->>'kind' <> 'account_coverage') d;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_hits(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_pending(p_all jsonb DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF finance.fn_owner_reminder_chat('remind_account_short') IS NULL THEN RETURN '[]'::jsonb; END IF;
    RETURN (SELECT COALESCE(jsonb_agg(e ORDER BY (e->>'acc')::int), '[]'::jsonb)
              FROM jsonb_array_elements(finance.fn_account_short_hits(COALESCE(p_all, finance.fn_advisor_hints('finance')))) e
             WHERE (NOT core.fn_notify_told('finance:account_short', 'account_coverage:' || (e->>'acc')) AND NOT core.fn_notify_told('finance:account_short', 'savings_funding:' || (e->>'acc'))
                    AND NOT core.fn_notify_told('advisor_hint', 'finance:' || (e->>'key')))
                OR ((e->>'below_zero')::boolean AND core.fn_notify_told('finance:account_short', 'account_coverage:' || (e->>'acc'))
                    AND NOT core.fn_notify_told('finance:account_short', 'below_zero:' || (e->>'acc'))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_pending(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_due(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src   CONSTANT text := 'finance:account_short';
    v_chat  text := finance.fn_owner_reminder_chat('remind_account_short')::text;
    v_base  jsonb;
    v_all   jsonb;
    v_hits  jsonb;
    v_told  int[];
    v_zero  int[];      -- davon schon als Minus gemeldet und noch im Minus
    v_lost  int[];
    h       record;
    v_card  jsonb;
    v_q     jsonb;
BEGIN
    IF v_chat IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'items', '[]'::jsonb);
    END IF;
    v_base := jsonb_build_object('kind', 'account_short', 'chat_id', v_chat, 'agent', 'agent.finance_advisor', 'options', '[]'::jsonb);
    v_all := finance.fn_advisor_hints('finance');
    v_hits := finance.fn_account_short_hits(v_all);

    -- Der Merker faellt, sobald die Lage aus den Daten verschwunden ist, und laeuft neu an, solange sie dringend ist. Ist sie nur
    -- milder, laeuft er aus: Pendeln um die Grenze warnt nicht doppelt, eine spaetere dringende Lage schon
    SELECT array_agg(DISTINCT a.id) INTO v_told FROM finance.accounts a
     WHERE core.fn_notify_told(c_src, 'account_coverage:' || a.id) OR core.fn_notify_told(c_src, 'savings_funding:' || a.id);
    SELECT array_agg(a.acc) INTO v_zero FROM unnest(v_told) AS a(acc)
     WHERE v_hits @> jsonb_build_array(jsonb_build_object('acc', a.acc, 'below_zero', true)) AND core.fn_notify_told(c_src, 'below_zero:' || a.acc);
    PERFORM core.fn_notify_resolve(c_src, x.kind || ':' || a.acc)
       FROM unnest(v_told) AS a(acc) CROSS JOIN (VALUES ('account_coverage'), ('savings_funding'), ('below_zero')) AS x(kind)
      WHERE (v_hits @> jsonb_build_array(jsonb_build_object('acc', a.acc)) AND (x.kind <> 'below_zero' OR a.acc = ANY (v_zero)))
         OR NOT (v_all @> jsonb_build_array(jsonb_build_object('key', 'account_coverage:' || a.acc)) OR v_all @> jsonb_build_array(jsonb_build_object('key', 'savings_funding:' || a.acc)));
    PERFORM finance.fn_account_short_told(a.acc, COALESCE(a.acc = ANY (v_zero), false)) FROM unnest(v_told) AS a(acc)
      WHERE v_hits @> jsonb_build_array(jsonb_build_object('acc', a.acc));
    PERFORM core.fn_notify_resolve('advisor_hint', 'finance:' || k.key)
       FROM (SELECT x.kind || ':' || a.id AS key FROM finance.accounts a CROSS JOIN (VALUES ('account_coverage'), ('savings_funding')) AS x(kind)) k
      WHERE NOT v_all @> jsonb_build_array(jsonb_build_object('key', k.key)) AND core.fn_notify_told('advisor_hint', 'finance:' || k.key);

    -- eine nie bestaetigte Warnung nie mit alten Zahlen nachholen: abloesen und, falls es noch knapp ist, unten frisch bauen
    v_q := core.fn_queue_package_prompt(v_base || '{"drop_lost":true}'::jsonb);
    SELECT array_agg((d->>'account_id')::int) INTO v_lost FROM jsonb_array_elements(v_q->'dropped') d WHERE d ? 'account_id';
    PERFORM core.fn_notify_resolve(c_src, x.kind || ':' || a.acc)
       FROM unnest(v_lost) AS a(acc) CROSS JOIN (VALUES ('account_coverage'), ('savings_funding'), ('below_zero')) AS x(kind);

    -- Gescheiterte zuletzt, damit eine, die Telegram immer ablehnt, die anderen nicht aufhaelt
    FOR h IN SELECT d.e, d.acc
               FROM (SELECT e, (e->>'acc')::int AS acc FROM jsonb_array_elements(finance.fn_account_short_pending(v_all)) e) d
              ORDER BY d.acc = ANY (COALESCE(v_lost, '{}'::int[])), (d.e->>'runs_out_on')::date NULLS LAST, d.e->>'key' LOOP
        CONTINUE WHEN finance.fn_balance_order_told(h.acc) IS NOT NULL;
        v_card := finance.fn_account_short_card(h.e, NULLIF(p->>'footer_key', ''));
        v_q := core.fn_queue_package_prompt(v_base || v_card);
        EXIT WHEN (v_q->>'ok')::boolean IS NOT TRUE;
        PERFORM finance.fn_account_short_told(h.acc, (h.e->>'below_zero')::boolean);
        PERFORM core.fn_proactive_claim(NULL, 'account_short', 'deadline');
        RETURN jsonb_build_object('ok', true, 'items', jsonb_build_array(jsonb_build_object('chat_id', v_chat, 'prompt_id', v_q->'prompt_id')));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_due(jsonb) FROM public;

DROP FUNCTION IF EXISTS finance.fn_account_short_told(int);
CREATE OR REPLACE FUNCTION finance.fn_account_short_told(p_account int, p_below_zero boolean)
RETURNS void
LANGUAGE sql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT core.fn_should_notify('finance:account_short', x.kind || ':' || p_account,
               make_interval(days => core.fn_config_require('finance', 'finance', 'account_short_quiet_days')::int))
      FROM (VALUES ('account_coverage'), ('savings_funding'), ('below_zero')) AS x(kind) WHERE x.kind <> 'below_zero' OR p_below_zero;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_told(int, boolean) FROM public;
