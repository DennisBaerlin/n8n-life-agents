-- ============================================================
-- fn_balance_order_changes (READ, STABLE) -- faellige Fragen "Passt der Dauerauftrag zum Ausgleich?"
--   Funde aus finance.fn_balance_order_findings ohne die, zu denen der Merker finance.balance_order_notices schweigt: kept sperrt Richtung und Betrag fuer immer,
--   bei new das ganze Konto; taken nur denselben Auftrag und nur, solange es die juengste Antwort zum Konto ist, bei new gar nicht: Fehlt er wieder, gibt es den
--   damals angelegten nicht mehr. asked kommt wie beim Preis nach spending_price_reask_days wieder,
--   hoechstens spending_price_max_asks Mal; ein Kontowechsel zaehlt nicht neu.
--   Rueckgabe {ok:true, items:[Fund + recipient_person_id]} nach account_id.
--   Familie: fn_balance_order_recipient(source_id, target_id) (READ) = Person, die gefragt wird: der Partner, dem das Quellkonto gehoert, wenn auch das Ziel seines
--     oder ein Haushaltskonto ist („So gerechnet“ zeigt dessen Zahlungen) und er einen Chat hat, sonst der Owner: Ohne Chat erfuehre es niemand.
--   Familie: fn_balance_order_item(notice_id) (READ) = die Meldung, neu gerechnet: Fund + gewaehlte source_account_id und was dort fehlt (source_short). sources nur, was
--     die gefragte Person waehlen darf; faellt das gewaehlte Konto weg, ist die Quelle wieder offen. NULL: beantwortet, oder Richtung oder Betrag stimmen heute
--     nicht mehr.
--   Familie: fn_balance_order_wait(account_id) (READ) = heute nicht fragen, denn zum Konto ist eine andere Frage offen (Abbuchungstag, Kreditkarte; in jedem Chat,
--     hoechstens balance_order_wait_days alt), „Geld wird knapp“ kam heute, oder heute kam ein Auszug (seine Antwort nennt den Engpass). Ob „Geld wird knapp“ noch
--     kommen kann, prueft der Aufrufer (fn_account_short_pending, teuer). Liest agent.chat_prompts, darum nur unter der Host-Rolle.
--   Familie: fn_balance_order_told(account_id) (READ) = Merker-Key <meldung>:<ask_count> der Frage, die heute hinausging, sonst NULL. told_on allein genuegt nicht: Es
--     steht schon beim Reservieren, ein gescheitertes Senden loest nur den Merker.
--   Tests: tests/db/finance/test_fn_balance_order_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_recipient(p_source_id int, p_target_id int)
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE((SELECT hp.person_id FROM finance.accounts s JOIN core.fn_household_persons() hp ON hp.person_id = s.owner_person_id AND hp.role = 'partner'
                       JOIN finance.accounts t ON t.id = p_target_id AND (t.owner_person_id IS NULL OR t.owner_person_id = s.owner_person_id) WHERE s.id = p_source_id AND core.fn_person_chat_id(hp.person_id) IS NOT NULL LIMIT 1),
                    (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' LIMIT 1));
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_recipient(int, int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_item(p_notice_id int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    n     finance.balance_order_notices%ROWTYPE;
    f     jsonb;
    v_all boolean;
    v_src jsonb;
BEGIN
    SELECT * INTO n FROM finance.balance_order_notices x WHERE x.id = p_notice_id AND x.status = 'asked';
    IF NOT FOUND THEN RETURN NULL; END IF;
    f := finance.fn_balance_order_findings(core.fn_today(), n.account_id)->'items'->0;
    IF f->>'direction' IS DISTINCT FROM n.direction OR (f->>'new_amount')::numeric IS DISTINCT FROM n.new_amount THEN RETURN NULL; END IF;
    IF n.direction <> 'new' THEN RETURN f; END IF;
    v_all := EXISTS (SELECT 1 FROM core.fn_household_persons() hp WHERE hp.person_id = n.person_id AND hp.role = 'owner');
    f := jsonb_set(f, '{sources}', (SELECT COALESCE(jsonb_agg(s ORDER BY o), '[]'::jsonb)
                                      FROM jsonb_array_elements(f->'sources') WITH ORDINALITY x(s, o) JOIN finance.accounts a ON a.id = (s->>'account_id')::int
                                     WHERE v_all OR a.owner_person_id IS NULL OR a.owner_person_id = n.person_id));
    v_src := (SELECT s FROM jsonb_array_elements(f->'sources') s WHERE (s->>'account_id')::int = n.source_account_id);
    RETURN f || jsonb_build_object('source_account_id', v_src->'account_id', 'source_short', v_src->'short');
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_item(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_wait(p_account_id int)
RETURNS boolean
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_today date := core.fn_today();
    v_since date := core.fn_today() - core.fn_config_require('finance', 'finance', 'balance_order_wait_days')::int;
BEGIN
    RETURN EXISTS (SELECT 1 FROM finance.bank_statements s WHERE s.account_id = p_account_id AND core.fn_today(s.created_at) = v_today)
        OR EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.kind = 'account_short' AND c.payload->>'account_id' = p_account_id::text AND core.fn_today(c.created_at) = v_today)
        OR EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.kind = 'card_bill' AND c.payload->>'account_id' = p_account_id::text AND c.status IN ('open', 'queued')
                      AND core.fn_today(c.created_at) >= v_since AND finance.fn_card_bill_live(c.payload))
        OR EXISTS (SELECT 1 FROM finance.debit_day_notices d
                     JOIN finance.recurring_payments r ON r.id = COALESCE(finance.fn_recurring_lineage_head(d.root_id), d.root_id) AND r.account_id = p_account_id
                    WHERE d.status = 'asked' AND core.fn_today(d.asked_at) >= v_since AND finance.fn_debit_day_open(d.id));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_wait(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_told(p_account_id int)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r record;
BEGIN
    -- Schleife statt WHERE: der Merker wird nur zu einer Frage von heute gelesen
    FOR r IN SELECT n.id || ':' || n.ask_count AS key FROM finance.balance_order_notices n WHERE n.account_id = p_account_id AND n.told_on = core.fn_today() ORDER BY n.id DESC LOOP
        IF core.fn_notify_told('finance:balance_order', r.key) THEN RETURN r.key; END IF;
    END LOOP;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_told(int) FROM public;

-- clone-lint: ok Kopf und Nachfrage-Takt wie fn_debit_day_changes; Fund, Empfaenger und Sperre je Antwort sind eigene
CREATE OR REPLACE FUNCTION finance.fn_balance_order_changes(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_reask int := core.fn_config_require('finance', 'finance', 'spending_price_reask_days')::int;
    v_asks  int := core.fn_config_require('finance', 'finance', 'spending_price_max_asks')::int;
BEGIN
    RETURN jsonb_build_object('ok', true, 'items', COALESCE((
        SELECT jsonb_agg(f || jsonb_build_object('recipient_person_id', finance.fn_balance_order_recipient((f->>'source_account_id')::int, (f->>'account_id')::int)) ORDER BY o)
          FROM jsonb_array_elements(finance.fn_balance_order_findings()->'items') WITH ORDINALITY x(f, o)
         WHERE NOT EXISTS (SELECT 1 FROM finance.balance_order_notices n
                            WHERE n.account_id = (f->>'account_id')::int AND n.direction = f->>'direction'
                              AND (n.new_amount = (f->>'new_amount')::numeric OR (n.direction = 'new' AND n.status = 'kept'))
                              AND CASE n.status WHEN 'kept' THEN true
                                                WHEN 'taken' THEN n.direction <> 'new' AND n.order_root_id IS NOT DISTINCT FROM (f->>'order_root_id')::int
                                                                  AND NOT EXISTS (SELECT 1 FROM finance.balance_order_notices y WHERE y.account_id = n.account_id AND y.answered_at > n.answered_at)
                                                ELSE n.ask_count >= v_asks OR n.asked_at >= now() - make_interval(days => v_reask) END)), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_changes(jsonb) FROM public;
