-- ============================================================
-- fn_onboarding_progress_event (WRITE)
--   Die Einmal-Ereignisse nach einem Onboarding-Schritt. Aufgerufen von jedem tool_set_onboarding_section (geteilter
--   Build-Schwanz New-OnboardingProgressCallNode) direkt nach core.fn_set_onboarding_section. Entscheidet deterministisch,
--   welche Karten der Schritt ausloest:
--     * send_all_done    — der Schritt hat den letzten fuer die Person offenen Bereich geschlossen ("alles
--                          eingerichtet"); genau einmal je Person (Latch source 'onboarding', key 'all_done:<pid>'),
--                          re-armt, sobald fuer die Person wieder etwas offen ist (z. B. neues Paket installiert).
--     * send_learn_offer — das Lern-Angebot (cron_on:learn_context ist owner-only): nur Owner, nur zusammen mit
--                          send_all_done, nur wenn core cron_enable.learn_context aus ist.
--     * members_noted    — "Es kann losgehen": der Core-Haushalt ist mit diesem Schritt fertig geworden -> jedes gepairte
--                          Mitglied erfaehrt es mit seiner naechsten Morgen-Nachricht (core.fn_morning_note), mit einer Beispielfrage
--                          fuer genau diese Person und, bei einem aktiven per_user-Paket, dem Knopf "Meine Bereiche". Genau einmal
--                          ueberhaupt (Latch 'household_ready', kein Re-Arm: erneutes Abschliessen ist fuer Mitglieder keine Neuigkeit).
--   p: { chat_id (build-fix, nie LLM), package (Default 'core'), area_completed_now (Rueckgabe von fn_set_onboarding_section), order? (Paket-Reihenfolge fuer die Beispielfrage) }
--   Ohne area_completed_now sendet die fn nie etwas (kein Ueberraschungs-Send auf Bestandsinstallationen, deren
--   Onboarding laengst fertig ist); sie re-armt dann nur den all_done-Latch, falls wieder etwas offen ist.
--   "Fuer die Person relevant" = genau die Sicht von core.fn_onboarding_overview(chat_id): Owner = alle Sektionen,
--   Mitglied = nur per_user-Sektionen (Haushalts-Bereiche richtet der Owner ein). Ohne relevante Sektion nie all_done.
--   RUECKGABE: {ok:true, all_complete, household_ready, send_all_done, send_learn_offer, members_noted (Anzahl)}
--     Unaufgeloester Sender -> {ok:true, all_complete/send_*:false, members_noted:0, household_ready wie
--     berechnet} (fail-closed: keine Karte an Unbekannte). Nie RAISE (area_completed_now ohne
--     boolean-Text zaehlt als false).
--
--   D10 / Auth: SECURITY DEFINER, gerufen nur von core.sub_onboarding_progress unter der Core-Cred (kein Paket-Grant:
--   die Paket-Tools rufen den Core-Dienst, nicht die fn). Liest agent.* (Personen, Haushalt), core.notification_state
--   (ueber die Latch-fns, fuer den all_done-Re-Arm auch direkt) und ueber fn_onboarding_overview alle
--   <pkg>.onboarding_state. search_path gepinnt, Body
--   schema-qualifiziert, kein Caller-Input in dynamischem SQL; person_id nur aus agent.fn_resolve_sender (nie LLM).
--   Tests: tests/db/core/test_fn_onboarding_progress_event.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_onboarding_progress_event(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat        text    := NULLIF(p->>'chat_id', '');
    v_pkg         text    := COALESCE(NULLIF(p->>'package', ''), 'core');
    v_now         boolean := lower(btrim(COALESCE(p->>'area_completed_now', ''))) IN ('true', 't', '1', 'yes', 'y', 'on');
    v_sender      jsonb;
    v_pid         text;
    v_owner       boolean;
    v_ov          jsonb;
    v_relevant    int;
    v_open        int;
    v_all         boolean := false;
    v_household   boolean;
    v_all_done    boolean := false;
    v_learn       boolean := false;
    v_noted       int     := 0;
    v_m           record;
BEGIN
    v_household := NOT EXISTS (SELECT 1 FROM agent.guide_onboarding_state WHERE status = 'unknown');

    IF core.fn_chat_id_numeric(v_chat) THEN
        v_sender := agent.fn_resolve_sender(v_chat::bigint);
    END IF;
    IF COALESCE((v_sender->>'found')::boolean, false) IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', true, 'all_complete', false, 'household_ready', v_household,
            'send_all_done', false, 'send_learn_offer', false, 'members_noted', 0);
    END IF;
    v_pid   := v_sender->>'person_id';
    v_owner := (v_sender->>'role') IS NOT DISTINCT FROM 'owner';

    -- Relevante Sektionen aus derselben Sicht wie das Menue (Owner alles, Mitglied nur per_user).
    v_ov := core.fn_onboarding_overview(v_chat);
    SELECT count(*), count(*) FILTER (WHERE s->>'status' = 'unknown')
      INTO v_relevant, v_open
      FROM jsonb_array_elements(COALESCE(v_ov->'sections', '[]'::jsonb)) s
     WHERE v_owner OR (s->>'per_user')::boolean;
    v_all := v_relevant > 0 AND v_open = 0;

    IF NOT v_all THEN
        PERFORM core.fn_notify_resolve('onboarding', 'all_done:' || v_pid);   -- wieder offen -> naechstes Ende meldet neu
    ELSE
        -- Ein spaeter installiertes Paket kann geoeffnet und wieder geschlossen werden, ohne dass je ein
        -- Aufruf mit offenem Stand kam (die Tools rufen nur beim Schliessen). Ein relevanter Abschnitt, der sich nach der
        -- letzten "alles eingerichtet"-Karte geaendert hat, re-armt deshalb ebenfalls.
        IF EXISTS (SELECT 1 FROM core.notification_state ns
                    WHERE ns.source = 'onboarding' AND ns.key = 'all_done:' || v_pid AND ns.state = 'fired'
                      AND EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_ov->'sections', '[]'::jsonb)) s
                                   WHERE (v_owner OR (s->>'per_user')::boolean)
                                     AND (s->>'changed_at')::timestamptz > ns.last_fired_at)) THEN
            PERFORM core.fn_notify_resolve('onboarding', 'all_done:' || v_pid);
        END IF;
    END IF;

    IF v_now THEN
        IF v_all THEN
            v_all_done := core.fn_should_notify('onboarding', 'all_done:' || v_pid);
        END IF;
        v_learn := v_all_done AND v_owner
                   AND COALESCE(core.fn_config_get('core', 'cron_enable', 'learn_context'), 'false') <> 'true';
        IF v_pkg = 'core' AND v_household AND v_owner AND core.fn_should_notify('onboarding', 'household_ready') THEN
            FOR v_m IN SELECT ap.person_id FROM agent.persons ap
                        WHERE ap.role IS DISTINCT FROM 'owner' AND agent.fn_person_chat_id(ap.person_id) IS NOT NULL ORDER BY ap.person_id LOOP
                IF core.fn_morning_note(jsonb_build_object('person_id', v_m.person_id, 'grp', 'ready', 'key', 'ready', 'emoji', '🏠',
                        'name', core.fn_ui_tpl('core.note.member_name'), 'text', core.fn_ui_tpl('core.note.ready_one'), 'button', core.fn_ui_tpl('core.note.btn_ready'),
                        'detail', core.fn_ui_tpl('core.onboarding.ready.member', jsonb_build_object('example',
                            COALESCE(to_jsonb(core.fn_get_next_step_example(v_m.person_id, COALESCE(p->'order', '[]'::jsonb))), core.fn_ui_tpl('core.next_step.example_neutral')))))
                    || CASE WHEN core.fn_has_personal_onboarding_areas() THEN jsonb_build_object('foot', core.fn_ui_tpl('core.onboarding.ready.member_areas'),
                        'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', core.fn_ui_tpl('core.onboarding.ready.btn_areas'), 'data', 'onboarding:_area:'))))
                       ELSE '{}'::jsonb END)->>'ok' = 'true' THEN
                    v_noted := v_noted + 1;
                END IF;
            END LOOP;
        END IF;
    END IF;

    RETURN jsonb_build_object('ok', true, 'all_complete', v_all, 'household_ready', v_household,
        'send_all_done', v_all_done, 'send_learn_offer', v_learn, 'members_noted', v_noted);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_onboarding_progress_event(jsonb) FROM public;
