-- ============================================================
-- fn_advisor_publish_plan (ATOMIC WRITE — Draft publizieren + Context-Doc upserten)
--   In einer Transaktion: (0) Draft sperren und auffuellen (agent.fn_advisor_fill_draft), (1) bisheriger active-Plan der Domain ->
--   'superseded' (Versions-Audit, nie geloescht), (2) Draft -> 'active' + plan_md persistiert, (2b) vereinbarte Eintraege tauschen:
--   planned -> open/deferred, vom Entwurf ersetzte des bisherigen Plans loeschen bzw. schliessen (cancelled, dropped),
--   (3) Domaenen-Plan-Doc in agent.core_contexts upserted (lazy, agent_name=NULL=global, managed_by='agent',
--   package=Domain als Uninstall-Purge-Key). Der Seeder seed_data.sh fasst managed_by='agent'-Zeilen nie an,
--   sonst wuerde ein Re-Seed den agent-publizierten Plan still ueberschreiben.
--   Aufgerufen vom HITL-gegateten Tool agent.tool_publish_plan (domain = fixer
--   Binding-Input). plan_md setzt die DB aus den Themen des Entwurfs zusammen (agent.fn_advisor_compose_plan_md);
--   Status + Versionen = DB-Zustand.
--   Person-Scope (Paritaet fn_advisor_save_section): Plan-Schluessel = (domain, person_id) + der
--   Context-Name aus core.advisors.plan_context. household (finance/financial_planning) -> person_id NULL, Doc am
--   Basis-Namen; per_user (career/career_planning, core.context_scopes) -> person_id = Sender (own_user_only)
--   aus der chat_id (nie LLM), Doc suffigiert '<base>__<pid>'; unaufgeloester Sender bei per_user -> {ok:false}.
--   Permission via fn_check_write_permission.
--   Eingabe jsonb: domain (Pflicht), chat_id (Identitaet), plan_md (wird ignoriert: die DB setzt den Text zusammen),
--     plan_name (optional, Umbenennung beim Publish),
--     context_description (optional; sonst generischer EN-Default mit Scope-Pointer),
--     change_summary (wird ignoriert: die Aenderungs-Zusammenfassung der Version bildet die DB aus dem Themen-Unterschied,
--       agent.fn_advisor_plan_changes, in der Owner-Sprache; gespeichert fuer Plan teilen, erste Kartenzeile core.label.changes),
--     check_findings (Array ODER JSON-String, leerer String = nicht angegeben; '[]' = ausdruecklich keine Funde) je
--       {text 1..300, outcome resolved|deferred|accepted} + check_passes (int >= 1, Pflicht mit check_findings): der
--       Gesamtcheck vor dem Veroeffentlichen, gespeichert an der Version. Gibt es Prüfpunkte der Schlusspruefung am Entwurf
--       (agent.chat_prompts, Art finding, agent.fn_advisor_record_check_findings), kommen beide allein aus diesen Zeilen (je Text
--       der juengste Ausgang, hoechster Durchgang); offene Zeile oder ein ausstehender weiterer Durchgang (ein Punkt hat Themen
--       geaendert oder der Entwurf danach, agent.fn_advisor_late_changes; advisor.check_max_passes nicht erreicht) -> final_check_open. Pflicht, wenn core.config
--       <paket>.advisor.final_check_required = 'true' (Paket der Domain aus core.advisors, E2E-Domain -> echte Domain).
--     reminders, declined, retire, watch_candidates, accepted, unaccept (Plan-Durchlauf core.fn_plan_sync vor Schritt 1, alles eine Transaktion; Pflicht reminders
--       bei <paket>.advisor.plan_sync_required = 'true', code plan_sync_missing; dessen ok:false geht unveraendert zurueck, kein Write).
--   Naht-Backstop: vor jedem Write komponiert die fn die section_data block-weise und prueft
--     deterministisch, dass jeder Top-Block (goal/risk_profile/target_allocation/glidepath)
--     von genau einer Sektion kommt (der jsonb_each-Merge ist storage-order/nicht-deterministisch -> zwei
--     Sektionen mit demselben Block verloeren still eine Haelfte). Doppelung -> {ok:false, reason}.
--   "## Gelernt" = system-verwalteter Block (core.fn_split_learned_block): owner-bestaetigte
--     Lern-Notizen (core.fn_append_context_note) leben im Plan-Doc. Ein Publish erhaelt den gespeicherten Block
--     unveraendert (angehaengt ans neue plan_md) und verwirft einen im plan_md mitgeschickten (auch im Versions-
--     Audit advisor_plans.plan_md); sonst loeschte content = plan_md still jede Notiz.
--   Rueckgabe-Vertrag: Erfolg -> {ok:true, plan_id, version, superseded_plan_id,
--     context_name, section_count, card_lines, sync?, effective?} (Post-State der Publish-Kette; sync = Listen aus core.fn_plan_sync; card_lines = zuerst
--     {label core.label.changes, kind text, value Aenderungs-Text}, mit Gesamtcheck die Zeile
--     core.label.final_check {n, passes, resolved, open} bzw. core.tpl.final_check_clean {passes} und je nicht geklaertem
--     Fund (deferred, accepted) eine raw-Zeile mit seinem Text).
--   Korrigierbar (fehlendes domain, kein Draft, leeres plan_md, Block-Kollision, ungueltige Plan-Fakten laut Core-
--   Form oder Paket-Validator des Basis-Namens, code final_check_missing | final_check_open {index} | final_check_invalid, Vormerkung
--   inzwischen eingetragen: code replaced_entry_done {entries}, agent.fn_advisor_replaced_done)
--   -> {ok:false, reason [, code]} OHNE Write.
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_publish_plan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_domain   TEXT := NULLIF(trim(COALESCE(p->>'domain', '')), '');   -- Pflicht, kein Default
    v_plan_md  TEXT;
    v_ctx_name TEXT;                    -- BASIS-Context-Name der Domain (Registry/Fallback); im Result zurueck
    v_physical TEXT;                    -- physischer Speicher: per_user -> '<base>__<pid>', sonst Basis
    v_ctx_desc TEXT;
    v_plan_id  INT;
    v_version  INT;
    v_state    JSONB;
    v_old_id   INT;
    v_sections INT;
    v_new_facts JSONB := '{}'::jsonb;   -- generisch aus interview_state.<section>.data komponiert
    v_old_facts JSONB;                  -- bestehender Sidecar (Migration/frueherer Publish) — bewahren
    v_merged    JSONB;
    v_sec       JSONB;
    v_blk_key   TEXT;
    v_seen_blocks TEXT[] := '{}';       -- Naht-Backstop: schon belegte Top-Block-Keys (Kollisions-Guard)
    -- Person-Scope (Paritaet fn_set_context_facts / fn_advisor_save_section)
    v_scope    TEXT;
    v_perm     TEXT;
    v_pid      TEXT;
    v_err      TEXT;
    v_old_content TEXT;                 -- gespeichertes Plan-Doc (Quelle des verwalteten "## Gelernt"-Blocks)
    v_learned  TEXT;
    v_split    RECORD;
    v_doc_md   TEXT;                    -- content des Plan-Docs = plan_md (ohne Fremd-Block) + gespeicherter Block
    v_pkg      TEXT;
    v_findings JSONB;                   -- Gesamtcheck: NULL = nicht angegeben ('' zaehlt so), '[]' = ausdruecklich keine Funde
    v_passes   INT;
    v_bad      TEXT;
    v_idx      INT;
    v_lines    JSONB := '[]'::jsonb;
    v_sync_given BOOLEAN;               -- Plan-Durchlauf (reminders/declined/retire/watch_candidates/accepted/unaccept) angegeben?
    v_sync     JSONB;
    v_rows_plan INT;                    -- Entwurf, dessen Prüfpunkte (agent.chat_prompts) den Gesamtcheck stellen
    v_rows_pass INT;
    v_late     JSONB;                   -- nach dem Durchgang Geaendertes (agent.fn_advisor_late_changes)
    v_lang     TEXT := agent.fn_person_lang(agent.fn_owner_person_id())->>'lang';   -- Plan-Writes sind owner_only
    v_changes  JSONB;
    v_done     JSONB;
BEGIN
    IF v_domain IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'domain is required (the advisor tool binding passes it as a fixed input)');
    END IF;
    -- Plan-Context der Domain (Domain->Context-Map aus core.advisors; Fallback v_domain||'_planning' fuer
    -- E2E-Sentinel-Domains ohne advisors-Zeile). Dessen scope/write_permission steuert household vs per_user.
    v_ctx_name := COALESCE((SELECT plan_context FROM core.advisors WHERE domain = v_domain), v_domain || '_planning');
    SELECT cs.scope, cs.write_permission INTO v_scope, v_perm
    FROM core.context_scopes cs WHERE cs.context_name = v_ctx_name;
    v_scope := COALESCE(v_scope, 'household');
    v_perm  := COALESCE(v_perm, 'owner_only');

    -- per_user -> Ziel-Person == Sender (own_user_only), aus der chat_id (Numerik-Guard, nie LLM).
    IF v_scope = 'per_user' AND core.fn_chat_id_numeric(p->>'chat_id') THEN
        v_pid := agent.fn_resolve_sender((p->>'chat_id')::bigint) ->> 'person_id';
    END IF;
    -- per_user fail-closed (das echte Gate fuer unaufgeloeste Sender, vor Permission und Write).
    IF v_scope = 'per_user' AND v_pid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'cannot resolve person for per-user plan');
    END IF;

    -- Schreib-Permission generisch aus der Registry (financial_planning->owner_only, career_planning->own_user_only).
    -- Zuerst (vor plan_md-/Draft-Check), damit ein Mitglied nicht einmal die Existenz eines Drafts erfaehrt.
    v_err := agent.fn_check_write_permission(v_perm, p->>'chat_id', v_pid);
    IF v_err IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_err);
    END IF;

    -- plan_md setzt die DB aus den gespeicherten Themen zusammen; ein mitgeschicktes plan_md zaehlt nicht (ein ganzer Plan passt
    -- nicht in eine Modell-Antwort).
    -- Sperren und auffuellen vor dem ersten Lesen: compose, Pruefpunkte und Zahlen lesen denselben ganzen Stand aus der Tabelle.
    SELECT ap.id INTO v_rows_plan FROM agent.advisor_plans ap
     WHERE ap.domain = v_domain AND ap.person_id IS NOT DISTINCT FROM v_pid AND ap.status = 'draft' FOR UPDATE;
    PERFORM agent.fn_advisor_fill_draft(v_rows_plan);
    IF v_rows_plan IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'no draft plan exists for domain ' || v_domain || ' — save at least one section first');
    END IF;
    BEGIN
        v_plan_md := COALESCE(agent.fn_advisor_compose_plan_md(v_rows_plan, core.fn_jsonb_list(p->'reminders')), '');
    EXCEPTION WHEN invalid_text_representation OR raise_exception THEN
        v_plan_md := COALESCE(agent.fn_advisor_compose_plan_md(v_rows_plan), '');   -- kaputte reminders lehnt core.fn_plan_sync ab
    END;

    -- Verwalteter "## Gelernt"-Block: jeden im neuen plan_md mitgeschickten verwerfen (das Modell sieht den Block
    -- via load_context und koennte ihn wiedergeben) — vor dem Leer-Check und vor dem Audit-Write (Schritt 2).
    LOOP
        v_split := core.fn_split_learned_block(v_plan_md);
        EXIT WHEN v_split.block IS NULL;
        v_plan_md := COALESCE(v_split.body, '');
    END LOOP;

    IF trim(v_plan_md) = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'plan_md must be non-empty');
    END IF;

    v_done := agent.fn_advisor_replaced_done(v_rows_plan);
    IF v_done IS NOT NULL THEN
        RETURN v_done;
    END IF;

    -- Prüfpunkt-Zeilen ersetzen ein mitgeschicktes check_findings/check_passes des Modells.
    IF EXISTS (SELECT 1 FROM agent.chat_prompts c
                                            WHERE c.plan_id = v_rows_plan AND c.kind = 'finding' AND c.status <> 'superseded') THEN
        SELECT max((c.payload->>'pass')::int) INTO v_rows_pass FROM agent.chat_prompts c
         WHERE c.plan_id = v_rows_plan AND c.kind = 'finding' AND c.status <> 'superseded';
        IF EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.plan_id = v_rows_plan AND c.kind = 'finding' AND c.status IN ('queued', 'open'))
           OR (v_rows_pass < core.fn_advisor_check_max_passes()
               AND EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.plan_id = v_rows_plan AND c.kind = 'finding' AND c.status = 'answered'
                              AND (c.payload->>'pass')::int = v_rows_pass AND COALESCE((c.payload->>'changed')::boolean, false))) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'final_check_open',
                'reason', 'the final check is not finished: open check points or a pending second pass (the check cards lead through it)');
        END IF;
        -- Danach Geaendertes hat niemand geprueft: vor dem letzten Durchgang folgt ein weiterer, nach ihm sagt es die Karte.
        v_late := agent.fn_advisor_late_changes(v_rows_plan, v_rows_pass, v_domain, v_lang);
        IF v_late ? 'refuse' THEN RETURN v_late->'refuse'; END IF;
        p := p || jsonb_build_object('check_passes', v_rows_pass, 'check_findings', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('text', d.txt, 'outcome', d.outcome) ORDER BY d.first_id)
              FROM (SELECT DISTINCT ON (c.payload->>'text') c.payload->>'text' AS txt, c.payload->>'outcome' AS outcome,
                           min(c.id) OVER (PARTITION BY c.payload->>'text') AS first_id
                      FROM agent.chat_prompts c
                     WHERE c.plan_id = v_rows_plan AND c.kind = 'finding' AND c.status = 'answered'
                       AND c.payload->>'role' IS DISTINCT FROM 'overview'
                     ORDER BY c.payload->>'text', (c.payload->>'pass')::int DESC, c.id DESC) d), '[]'::jsonb));
    END IF;

    -- Gesamtcheck (check_findings/check_passes): Array oder JSON-String, leerer String = nicht angegeben. Pflicht, wenn das
    -- Paket der Domain advisor.final_check_required = 'true' setzt (E2E-Domain -> echte Domain); angegeben wird er immer geprueft.
    IF p ? 'check_findings' AND jsonb_typeof(p->'check_findings') IS DISTINCT FROM 'null'
       AND btrim(COALESCE(p->>'check_findings', '')) <> '' THEN
        IF jsonb_typeof(p->'check_findings') = 'string' THEN
            BEGIN
                v_findings := (p->>'check_findings')::jsonb;
            EXCEPTION WHEN OTHERS THEN
                RETURN jsonb_build_object('ok', false, 'code', 'final_check_invalid',
                    'reason', 'check_findings is not valid JSON: ' || left(p->>'check_findings', 120));
            END;
        ELSE
            v_findings := p->'check_findings';
        END IF;
    END IF;
    v_pkg := COALESCE((SELECT a.package FROM core.advisors a WHERE a.domain = regexp_replace(v_domain, '^__e2e_(.+)__$', '\1')), 'core');
    IF v_findings IS NULL AND COALESCE(core.fn_config_get(v_pkg, 'advisor', 'final_check_required'), 'false') = 'true' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'final_check_missing',
            'reason', 'final check missing: before publishing, review the whole draft against the current figures, clear every '
                   || 'finding with the user one by one, then send check_findings (all findings with their outcome, [] when none) and check_passes');
    END IF;
    IF v_findings IS NOT NULL THEN
        IF jsonb_typeof(v_findings) IS DISTINCT FROM 'array' THEN
            RETURN jsonb_build_object('ok', false, 'code', 'final_check_invalid',
                'reason', 'check_findings must be a JSON array of {text, outcome}');
        END IF;
        SELECT i::int INTO v_idx FROM jsonb_array_elements(v_findings) WITH ORDINALITY AS x(f, i)
         WHERE COALESCE(f->>'outcome', '') NOT IN ('resolved', 'deferred', 'accepted') ORDER BY i LIMIT 1;
        IF v_idx IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'final_check_open', 'index', v_idx,
                'reason', format('finding #%s has no outcome: clear it with the user first (resolved | deferred | accepted)', v_idx));
        END IF;
        SELECT string_agg(format('#%s', i), ', ') INTO v_bad FROM jsonb_array_elements(v_findings) WITH ORDINALITY AS x(f, i)
         WHERE btrim(COALESCE(f->>'text', '')) = '' OR length(f->>'text') > 300;
        IF v_bad IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'final_check_invalid',
                'reason', 'check_findings text must be 1-300 characters: ' || v_bad);
        END IF;
        v_passes := NULLIF(substring(COALESCE(p->>'check_passes', '') FROM '^\s*(\d{1,9})\s*$'), '')::int;
        IF v_passes IS NULL OR v_passes < 1 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'final_check_invalid',
                'reason', 'check_passes (number of review passes, at least 1) is required with check_findings');
        END IF;
        v_findings := (SELECT COALESCE(jsonb_agg(jsonb_build_object('text', btrim(f->>'text'), 'outcome', f->>'outcome') ORDER BY i), '[]'::jsonb)
                         FROM jsonb_array_elements(v_findings) WITH ORDINALITY AS x(f, i));
        -- Karte: Zahlen rechnet die DB; alles nicht Geklaerte (deferred, accepted) steht einzeln darunter.
        v_lines := jsonb_build_array(CASE WHEN jsonb_array_length(v_findings) = 0
            THEN jsonb_build_object('label', 'core.label.final_check', 'kind', 'tpl', 'value', 'core.tpl.final_check_clean',
                                    'params', jsonb_build_object('passes', v_passes))
            ELSE jsonb_build_object('label', 'core.label.final_check', 'kind', 'tpl', 'value', 'core.tpl.final_check_counts',
                                    'params', jsonb_build_object('n', jsonb_array_length(v_findings), 'passes', v_passes,
                                        'resolved', (SELECT count(*) FROM jsonb_array_elements(v_findings) f WHERE f->>'outcome' = 'resolved'),
                                        'open', (SELECT count(*) FROM jsonb_array_elements(v_findings) f WHERE f->>'outcome' <> 'resolved')))
            END)
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value', f->>'text') ORDER BY i)
                           FROM jsonb_array_elements(v_findings) WITH ORDINALITY AS x(f, i) WHERE f->>'outcome' <> 'resolved'), '[]'::jsonb) || COALESCE(v_late->'card_lines', '[]'::jsonb);
    END IF;

    -- Plan-Durchlauf: Pflicht, wenn das Paket advisor.plan_sync_required = 'true' setzt; '[]' heisst "ausdruecklich keine".
    v_sync_given := EXISTS (SELECT 1 FROM unnest(ARRAY['reminders', 'declined', 'retire', 'watch_candidates', 'accepted', 'unaccept']) k
                             WHERE jsonb_typeof(p->k) IS DISTINCT FROM 'null' AND btrim(COALESCE(p->>k, '')) <> '');
    IF btrim(COALESCE(p->>'reminders', '')) = '' AND jsonb_typeof(p->'reminders') IS DISTINCT FROM 'array'
       AND COALESCE(core.fn_config_get(v_pkg, 'advisor', 'plan_sync_required'), 'false') = 'true' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'plan_sync_missing',
            'reason', 'plan sync missing: before publishing, collect dates and deadlines from all sections and send reminders ([] when there are none)');
    END IF;

    -- Draft der (Domain, Person) sperren (genau einer moeglich — Partial-UNIQUE (domain, person_id)).
    -- person_id IS NOT DISTINCT FROM v_pid: household (NULL) trifft NULL-Zeilen, per_user die Person.
    SELECT id, version, interview_state INTO v_plan_id, v_version, v_state
    FROM agent.advisor_plans
    WHERE domain = v_domain AND person_id IS NOT DISTINCT FROM v_pid AND status = 'draft'
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'no draft plan exists for domain ' || v_domain ||
                      ' — save at least one section first');
    END IF;

    -- Naht-Backstop (vor jedem Write): Compose-on-Publish + Block-Kollisions-Guard (Grund und Vertrag im Kopf).
    -- Eine Sektion mit mehreren Bloecken (wealth_building -> target_allocation+glidepath) bleibt erlaubt.
    FOR v_sec IN SELECT value FROM jsonb_each(COALESCE(v_state, '{}'::jsonb)) LOOP
        IF jsonb_typeof(v_sec->'data') = 'object' THEN
            FOR v_blk_key IN SELECT jsonb_object_keys(v_sec->'data') LOOP
                IF v_blk_key = ANY (v_seen_blocks) THEN
                    RETURN jsonb_build_object('ok', false,
                        'reason', format('facts block "%s" emitted by multiple sections — '
                          || 'each plan figure block (goal/risk_profile/target_allocation/glidepath) '
                          || 'must come from exactly one section', v_blk_key));
                END IF;
                v_seen_blocks := v_seen_blocks || v_blk_key;
            END LOOP;
            v_new_facts := v_new_facts || (v_sec->'data');
        END IF;
    END LOOP;

    -- Compose-on-Publish + Merge auf den bestehenden Sidecar vor jedem Write: die freundliche Vorpruefung unten
    -- braucht den Merge-Stand und muss vor Schritt 1 laufen, sonst hinterliesse ein {ok:false} einen halb
    -- umgestellten Plan. v_new_facts traegt bereits den block-weise gemergten, kollisionsgeprueften Sidecar.
    -- Facts-Key-Merge auf den bestehenden Sidecar (Migration-Seed/frueherer Publish bleibt erhalten): nur die im
    -- aktuellen Interview beruehrten Bloecke werden ersetzt. v_new_facts ist '{}' (nie NULL) -> leeres Compose
    -- laesst geseedete facts unberuehrt und frischt nur den _meta-Stempel. v_merged geht vor-gemergt in EXCLUDED,
    -- daher bleibt der Top-Level-`||` (Audit-Keys) korrekt (kein Datenverlust am facts-Key).
    -- Physischer Name: per_user -> '<base>__<pid>' (Suffix, wie fn_set_context_facts/fn_fetch_context),
    -- sonst der Basis-Name. Speicher-I/O laeuft auf v_physical, das Result meldet den Basis-Namen v_ctx_name.
    -- v_ctx_name (oben aus core.advisors.plan_context, Fallback v_domain||'_planning') = der Basis-Name:
    -- finance -> 'financial_planning' (loeschgeschuetzt), career -> 'career_planning', Sentinel
    -- '__e2e_finance__' -> '__e2e_finance___planning' (enthaelt 'e2e' -> fn_clear_e2e_data raeumt es).
    -- FOR UPDATE: ein waehrend des Publish bestaetigter Notiz-Append (fn_append_context_note sperrt dieselbe Zeile)
    -- darf nicht zwischen Lesen und Schreiben verloren gehen. Sperr-Reihenfolge: Draft, Plan-Doc, dann der aktive
    -- Plan (Schritt 1); fn_append_context_note sperrt nur das Doc.
    v_physical := CASE WHEN v_scope = 'per_user' THEN v_ctx_name || '__' || v_pid ELSE v_ctx_name END;
    SELECT metadata->'facts', content INTO v_old_facts, v_old_content
    FROM agent.core_contexts WHERE name = v_physical FOR UPDATE;
    v_learned := (core.fn_split_learned_block(v_old_content)).block;
    v_doc_md  := rtrim(v_plan_md, E'\n ') || CASE WHEN v_learned IS NOT NULL THEN E'\n\n' || v_learned ELSE '' END;
    -- Ein Block, den der gueltige Plan trug und den im Entwurf kein Thema mehr traegt, ist gestrichen; geseedete stehen in keinem Plan.
    v_merged := (COALESCE(v_old_facts, '{}'::jsonb)
                 - ARRAY(SELECT jsonb_object_keys(s.value->'data') FROM agent.advisor_plans ap, jsonb_each(ap.interview_state) s
                          WHERE ap.domain = v_domain AND ap.person_id IS NOT DISTINCT FROM v_pid AND ap.status = 'active'
                            AND jsonb_typeof(ap.interview_state) = 'object' AND jsonb_typeof(s.value->'data') = 'object'))
                || v_new_facts;
    v_merged := v_merged || jsonb_build_object('_meta',
        COALESCE(v_merged->'_meta', '{}'::jsonb)
        || jsonb_build_object('last_confirmed_at', to_char(CURRENT_DATE, 'YYYY-MM-DD')));

    -- Freundliche Vorpruefung (Paritaet fn_set_context_facts, "Korrigierbare Ablehnung"): Core-Form + der Paket-
    -- Validator des Basis-Namens (context_validators oder advisors.plan_validate_fn). Der Trigger auf agent.core_contexts bleibt das Netz dahinter, wuerde aber RAISEn
    -- (Owner-Alarm, undurchsichtiger Tool-Fehler) — hier bekommt der Advisor {ok:false, reason} zum Korrigieren.
    v_err := agent.fn_validate_context_facts(v_merged, v_physical);
    IF v_err IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'plan facts invalid: ' || v_err);
    END IF;

    -- Plan-Durchlauf in derselben Transaktion; ok:false laesst den Draft stehen und geht unveraendert zurueck.
    IF v_sync_given THEN
        v_sync := core.fn_plan_sync(p || jsonb_build_object('plan_id', v_plan_id));
        IF NOT COALESCE((v_sync->>'ok')::boolean, false) THEN
            RETURN v_sync;
        END IF;
        v_lines := v_lines || COALESCE(v_sync->'card_lines', '[]'::jsonb);
    END IF;
    -- Vor Schritt 1: der Vergleich braucht den noch aktiven Vorgaenger.
    v_changes := agent.fn_advisor_plan_changes(v_plan_id, v_lang);
    v_lines := jsonb_build_array(jsonb_build_object('label', 'core.label.changes', 'kind', 'text', 'value', v_changes->>'text')) || v_lines;

    -- 1. Vorgaenger abloesen (vor dem Aktivieren — Partial-UNIQUE erlaubt nur einen active je (domain, person_id))
    UPDATE agent.advisor_plans SET status = 'superseded'
    WHERE domain = v_domain AND person_id IS NOT DISTINCT FROM v_pid AND status = 'active'
    RETURNING id INTO v_old_id;

    -- 2. Draft aktivieren + Voll-Plan persistieren; nicht getippte Themen-Karten gelten nicht mehr (sonst kaemen sie mit "weiter" wieder)
    UPDATE agent.advisor_plans
    SET status = 'active', plan_md = v_plan_md,
        plan_name = COALESCE(NULLIF(trim(p->>'plan_name'), ''), plan_name),
        -- Provenienz der Version: Aenderungs-Zusammenfassung + ihre Sprache; die Mitglieder-Nachricht zeigt sie nur bei gleicher Sprache.
        change_summary      = v_changes->>'text',
        change_summary_lang = v_lang,
        check_findings = v_findings,
        check_passes   = v_passes, draft_steps = NULL
    WHERE id = v_plan_id;
    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE plan_id = v_plan_id AND kind = 'topic' AND status IN ('open', 'queued');

    -- 2b. Vereinbarte Eintraege tauschen: ersetzte des bisherigen Plans gehen (beanspruchte schliessen, damit ein Abbruch oder
    --     abgelaufener Claim sie nicht wieder oeffnet), umbenannte ziehen in einer Anweisung um (A -> C und B -> A zugleich), geplante gelten.
    DELETE FROM agent.handoff_tasks
     WHERE replaced_by_plan_id = v_plan_id AND (status = 'open' OR (status = 'deferred' AND claimed_at IS NULL));
    UPDATE agent.handoff_tasks SET status = 'cancelled', blocked_code = NULL, closed_at = now(), close_reason = 'dropped'
     WHERE replaced_by_plan_id = v_plan_id AND status IN ('working', 'deferred');
    UPDATE agent.handoff_tasks h SET topic = m.topic
      FROM (SELECT s.key AS section_key, t->>'was' AS was, t->>'topic' AS topic
              FROM jsonb_each(CASE WHEN jsonb_typeof(v_state) = 'object' THEN v_state ELSE '{}'::jsonb END) s,
                   jsonb_array_elements(CASE WHEN jsonb_typeof(s.value->'topics') = 'array' THEN s.value->'topics' ELSE '[]'::jsonb END) t
             WHERE t ? 'was' AND t->>'was' <> t->>'topic') m
     WHERE h.domain = v_domain AND (v_pid IS NULL OR h.person_id = v_pid) AND h.section_key = m.section_key
       AND h.status IN ('open', 'working', 'deferred') AND lower(COALESCE(h.topic, '')) = lower(m.was);
    UPDATE agent.handoff_tasks SET status = CASE WHEN blocked_code IS NULL THEN 'open' ELSE 'deferred' END
     WHERE domain = v_domain AND (v_pid IS NULL OR person_id = v_pid) AND status = 'planned';

    -- 3. Context-Doc upserten: das publizierte Plan-Dokument ist das cross-agent Interface
    --    (lazy/global -> Manifest jedes Agenten; Inhalt = plan_md)
    v_ctx_desc := COALESCE(NULLIF(trim(p->>'context_description'), ''),
        'Current published ' || v_domain || ' plan (v' || v_version || ') — the household master plan '
        || 'created and maintained by the advisor agent: situation, goals, recommendations, action items '
        || 'and triggers. Load BEFORE giving any ' || v_domain || ' recommendation. '
        || 'Managed by the agent (managed_by=agent) — never edit via mirror files.');

    -- managed_by='agent' (Laufzeit-Schreiber -> Seeder fasst es nie an; der Backup-Filter sichert managed_by='agent');
    -- package = die Domain (das Plan-Doc gehoert dem Domaenen-Paket; finance-Domain -> Paket 'finance').
    INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
    VALUES (
        v_physical, v_ctx_desc, NULL, 'lazy', v_doc_md, 'agent', v_domain,
        jsonb_build_object(
            'domain', v_domain,
            'plan_id', v_plan_id,
            'version', v_version,
            'published_at', now(),
            'facts', v_merged       -- VOR-gemergt (alt || neu + _meta) -> Top-Level-`||` unten verliert nichts
        )
    )
    ON CONFLICT (name) DO UPDATE SET
        description = EXCLUDED.description,
        content     = EXCLUDED.content,
        managed_by  = EXCLUDED.managed_by,   -- der Advisor ist autoritativ ueber die Provenienz dieses Plan-Docs:
        package     = EXCLUDED.package,      -- ein per Bundle restauriertes package='core' wuerde sonst stehen bleiben -> Uninstall-Purge verfehlt 'financial_planning'
        metadata    = agent.core_contexts.metadata || EXCLUDED.metadata;

    SELECT count(*)::int INTO v_sections FROM jsonb_object_keys(v_state) AS k;

    RETURN jsonb_strip_nulls(jsonb_build_object(
        'ok', true,
        'plan_id', v_plan_id,
        'version', v_version,
        'superseded_plan_id', v_old_id,
        'context_name', v_ctx_name,
        'section_count', v_sections,
        'card_lines', v_lines,
        'sync', v_sync - 'card_lines' - 'ok' - 'effective',
        'effective', v_sync->'effective'
    ));
END;
$$;
