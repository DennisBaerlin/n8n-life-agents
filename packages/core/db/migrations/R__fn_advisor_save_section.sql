-- ============================================================
-- fn_advisor_save_section (ATOMIC WRITE — Interview-Sektion in den Draft-Plan)
--   Upsertet eine Interview-Sektion in interview_state des Draft-Plans der Domain; existiert kein Draft, wird er angelegt (version = MAX(version)+1
--     der Domain — die DB zaehlt, nicht das LLM), nach allen Pruefungen und mit dem ganzen Inhalt des gueltigen Plans: was die Ueberarbeitung nicht
--     anspricht, gilt weiter (Auffuellen und Marken carried/was: agent.fn_advisor_fill_draft). Aufgerufen vom HITL-gegateten Tool
--     agent.tool_save_plan_section (domain ist dort fixer Binding-Input, nie vom Modell).
--   Person-Scope (Paritaet fn_set_context_facts): Plan-Schluessel = (domain, person_id). household-Domains (finance/financial_planning) -> person_id
--     NULL (ein Haushalts-Plan); per_user (career/career_planning, core.context_scopes) -> person_id = der Sender selbst (own_user_only), aus der
--     chat_id via fn_resolve_sender (nie LLM); unaufgeloester Sender bei per_user -> {ok:false}. Permission via fn_check_write_permission (owner_only
--     delegiert an fn_sender_is_member).
--   Eingabe jsonb: domain (Pflicht, kein Default; ein leeres domain landete sonst still im Finanzplan), chat_id (Identitaet),
--     section_key (Pflicht; gegen den Textkatalog des Pakets geprueft, s. u.),
--     section_content (Pflicht ausser beim Streichen, Klartext der Sektion bzw. des Themas in der Sprache der Antwort des Beraters; die Karte zeigt ihn ganz),
--     topic (optional, 1..60 Zeichen nach btrim): Thema innerhalb des Abschnitts. Gesetzt -> Upsert in interview_state[key].topics[] als {topic,
--       content, data, saved_at} (Reihenfolge der ersten Speicherung; gleiche Bezeichnung ohne Gross-/Kleinschreibung ersetzt das Thema mitsamt
--       data). Abschnitts-data = legacy_data || Themen-data (derselbe Top-Block in zwei Themen -> code block_in_two_topics; aus einem nur
--       uebernommenen Thema zieht er um). Uebernommener Alt-content eines Abschnitts wird beim ersten Themen-Save ein eigenes Thema; ohne gueltigen
--       Plan wandert er dabei nach legacy_content (Alt-data nach legacy_data), Kartennotiz core.hitl.plan_legacy_replaced.
--       Ohne topic gilt der Save dem Abschnitt; hat er Themen -> code topic_required {topics} (der Text stuende sonst nirgends im Plan).
--     remove (optional, true oder 'true'; nur mit topic): streicht das Thema samt Bloecken und vereinbarten Eintraegen, section_content ist der Grund
--       fuer die Karte (nicht gespeichert). Unbekannt -> unknown_topic, das einzige Thema des Abschnitts -> last_topic. Danach doch
--       gespeichert kommt es mit allem aus dem gueltigen Plan zurueck (agent.fn_advisor_restore_topic).
--     Laengen-Gesetz: core.config <paket>.advisor.topic_max_chars (Paket der Domain aus core.advisors, E2E-Domain -> echte Domain). Gesetzt -> ohne
--       topic code topic_required, Text laenger -> code topic_too_long {max, length}; ohne Wert keine Regel.
--     section_data (optional, leerer String = nicht angegeben; jsonb-Objekt ODER JSON-String — String wird geparst; relative Zeitangaben in
--       *_date/since loest core.fn_resolve_fact_dates auf, jedes Top-Level-Objekt bekommt as_of = heute von der fn). Nicht angegeben -> die Bloecke
--       des Themas (Abschnitts) bleiben; angegeben ersetzt es sie, bei einem Thema aus dem gueltigen Plan nur die gesendeten (ein nicht genannter
--       faellt dort nie still weg); {} nimmt alle heraus, {"<block>": null} einen),
--     plan_name (optional, nur bei Draft-Neuanlage),
--     why (optional, <= 400 Zeichen): Hintergrund mit Quelle, am Thema (ohne topic am Abschnitt); reason (optional, Laenge: agent.fn_advisor_propose_topics): warum eine kleine Aenderung es mitnimmt, als change_reason (remove: gone_at); jeder Save setzt beide neu.
--     open_points (optional, Array ODER JSON-String, je Text oder {text}, 1..200 Zeichen): was das Thema bewusst offen laesst; die DB vergibt Ids
--       (hoechste Id des Entwurfs + 1) und haengt sie an die offenen Punkte des Themas an (ein erneuter Save ohne open_points behaelt sie). resolves
--       (optional, [id]): schliesst offene Punkte beliebiger Themen des Entwurfs (resolved_at, resolved_by '<abschnitt>/<thema>').
--     replaces_topic (optional, nur mit topic): Bezeichnung des Themas dieses Abschnitts, das unter topic ersetzt wird (seine Stelle, seine offenen
--       Punkte; seine Aufgaben ziehen auf die neue Bezeichnung um, die des gueltigen Plans erst beim Publish).
--     Schriftzeichen-Gesetz: ein Wort aus lateinischen und anderen Buchstaben (core.fn_mixed_script_word) in content, why, reason, open_points oder einem
--       Aufgaben-Text -> code mixed_script {word}.
--     handoff_tasks (optional, Array ODER JSON-String, leerer String = keine): im Abschnitt vereinbarte Eintraege fuer den Buchhalter, je {kind:
--       savings_goal|savings_plan|recurring_payment|recurring_transfer|other, payload (Objekt, rohe Nutzerwerte, optional), text (Alltags-Satz,
--       1..300 Zeichen), why (optional, 1..160: warum vereinbart, Kartenzeile beim Eintragen), rest (optional, 1..120: was beim Eintragen bewusst
--       offen bleibt -> offener Punkt des Themas, open_point_id; derselbe Text wie ein offener Punkt des Themas = dieser Punkt), option (optional:
--       Schluessel der vom Nutzer gewaehlten Option der Vorpruefung)}. Vorpruefung: hat die Domain core.advisors.handoff_check_fn, laeuft sie je
--       Eintrag (mode agree, Vertrag docs/package-contract.md) vor jedem Write: Aufruf (call|calls) -> wanted; unsupported + blocked_code (Code aus
--       core.fn_handoff_blocked_codes) -> die Aufgabe entsteht als deferred (ein mitgelieferter Aufruf wird trotzdem wanted); ok:false
--       (handoff_ref_ambiguous, handoff_not_enterable, handoff_choice_needed ...) -> ganzer Save abgelehnt, die Ablehnung kommt mit task_index
--       (1-basiert) zurueck, Kandidaten bzw. Optionen auch als Satz im reason (core.fn_handoff_check_hint); wirft die Paket-fn, gilt der Eintrag als
--       ungeprueft (ohne wanted). Angegeben (auch '[]') ersetzt es die OFFENEN Aufgaben und die beim Vereinbaren zurueckgestellten (deferred ohne
--       claimed_at): mit topic die des Themas plus die themenlosen des Abschnitts, ohne topic alle des Abschnitts; weggelassen bleiben sie
--       unveraendert; beanspruchte, beim Eintragen zurueckgestellte, abgeschlossene und Korrektur-Aufgaben (follows_task_id) bleiben immer.
--       Neben einem gueltigen Plan entstehen sie als planned (agent.fn_advisor_save_tasks). Person = Sender (core.fn_handoff_person), package = Paket
--         der Plan-Domain (core.advisors, E2E-Domain -> echte Domain).
--   Rueckgabe-Vertrag: Erfolg -> {ok:true, plan_id, version, status:'draft', draft_created, sections, section_count, topics, topic_replaced,
--     open_points [{id, text}] (ungeschlossene des gespeicherten Themas), handoff_task_count, handoff_task_ids, handoffs_deferred, deferred [{text,
--     blocked_code}] (zurueckgestellte Eintraege in Eingabe-Reihenfolge), card_lines} (Post-State: welche Sektionen der Draft JETZT hat; topics =
--     Themen-Bezeichnungen des Abschnitts in Reihenfolge; topic_replaced und draft_created = DB-entschieden; card_lines = Notiz
--     core.hitl.plan_legacy_replaced beim Abloesen eines Alt-Texts und je Aufgabe eine Kartenzeile core.hitl.handoff_planned {text}, bei
--     zurueckgestellten core.hitl.handoff_planned_deferred {text}).
--     section_key gegen den Textkatalog: fuehrt das Paket der Domain Abschnitts-Keys (core.ui_texts <paket>.plan_section.<key>), ist nur einer davon
--       erlaubt, sonst code unknown_section_key + valid_keys (Tippfehler legte sonst einen Phantom-Abschnitt an). Fuehrt der Katalog keine (Test-DB
--       ohne Seed, Paket ohne Plan), bleibt der Key frei. Keys mit Praefix annex_ (Anbauten, ^annex_[a-z0-9_]{1,40}$) sind immer erlaubt.
--   Korrigierbar (fehlendes domain, leerer section_key/-content, unknown_section_key, topic ueber 60 Zeichen (code topic_label_too_long), topic_required,
--     topic_too_long, block_in_two_topics, why_too_long, open_point_too_long, handoff_why_too_long, handoff_rest_too_long, unknown_blocked_code, Ablehnungen
--     der Vorpruefung, unknown_open_point {open}, unknown_topic {topics}, topic_exists, last_topic, mixed_script {word}, invalides section_data-JSON, ungueltige
--     handoff_tasks, Person nicht aufloesbar, kein Schreibrecht (agent.fn_check_write_permission)) -> {ok:false, reason [, code]} ohne Write (kein RAISE).
--   Familie: agent.fn_advisor_save_step(p, p_step) traegt den Body. p_step NULL = neuer Aufruf: neben einem gueltigen Plan kommt er als Schritt nach
--     advisor_plans.draft_steps (Form dort). Gesetzt = agent.fn_advisor_undo_topics wiederholt ihn: Zahlen, Vorpruefung, Person und Zeitpunkt
--     kommen aus dem Schritt; trifft er ein anderes Thema als darin vermerkt -> code target_changed.
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_save_section(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    RETURN agent.fn_advisor_save_step(p, NULL);
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_save_step(p jsonb, p_step jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_domain  TEXT := NULLIF(trim(COALESCE(p->>'domain', '')), '');
    v_key     TEXT := trim(COALESCE(p->>'section_key', ''));
    v_content TEXT := COALESCE(p->>'section_content', '');
    v_data    JSONB;
    v_plan_id INT;
    v_version INT;
    v_created BOOLEAN := false;
    v_state   JSONB;
    v_keys    JSONB;
    -- Person-Scope (Paritaet fn_set_context_facts): v_ctx = Plan-Context der Domain (core.advisors),
    -- v_scope/v_perm aus core.context_scopes; per_user -> v_pid (Sender selbst) aus der nicht-spoofbaren chat_id.
    v_ctx     TEXT;
    v_scope   TEXT;
    v_perm    TEXT;
    v_pid     TEXT;
    v_err     TEXT;
    v_tasks   JSONB := '[]'::jsonb;
    v_given   BOOLEAN := false;   -- handoff_tasks angegeben (auch leer '[]') -> ersetzt; weggelassen -> offene bleiben
    v_hpid    TEXT;
    v_pkg     TEXT;
    v_bad     TEXT;
    v_valid   JSONB;               -- gueltige Abschnitts-Keys der Domaene aus dem Textkatalog, NULL = Katalog fuehrt keine
    v_topic  TEXT := NULLIF(btrim(COALESCE(p->>'topic', '')), '');
    v_max     INT;
    v_sec     JSONB;               -- bisheriges Abschnitts-Objekt
    v_topics  JSONB;
    v_idx     INT;                 -- 0-basierter Index des ersetzten Themas, NULL = neues Thema
    v_legacy  BOOLEAN := false;    -- dieser Save loest einen Alt-content ab -> Kartennotiz
    v_why     TEXT := NULLIF(btrim(COALESCE(p->>'why', '')), '');
    v_replace TEXT := NULLIF(btrim(COALESCE(p->>'replaces_topic', '')), '');
    v_ops     JSONB := '[]'::jsonb;   -- neue offene Punkte als Texte
    v_res     JSONB := '[]'::jsonb;   -- zu schliessende Ids
    v_old     JSONB;                  -- bisheriges Ziel-Objekt (Thema bzw. Abschnitt): traegt seine offenen Punkte weiter
    v_next    INT;
    v_word    TEXT;
    v_rep_idx INT;
    v_checked JSONB := '[]'::jsonb;   -- je Aufgabe {wanted, blocked_code} aus der Vorpruefung, in Reihenfolge
    v_refs    JSONB;                  -- die geschlossenen Punkte ohne Nummer (agent.fn_advisor_point_refs)
    v_step    JSONB;
    v_ids     JSONB := '[]'::jsonb;
    v_ti      INT;
    v_remove  BOOLEAN := lower(btrim(COALESCE(p->>'remove', ''))) = 'true';
    v_base    INT;                    -- gueltiger Plan, auf dem der Entwurf beruht; NULL = erster Plan
    v_exists  BOOLEAN;
    v_back    JSONB;                  -- Stand mit dem zurueckgeholten Thema (im Entwurf gestrichen, jetzt doch gespeichert), sonst NULL
    v_was     TEXT;                   -- Bezeichnung des Ziel-Themas im gueltigen Plan ('' = dessen Alt-Text), NULL = neu
BEGIN
    -- Streichen traegt nur Thema und Grund: alles Uebrige einer solchen Eingabe zaehlt nicht.
    IF v_remove THEN
        p := (p - 'section_data' - 'open_points') || '{"handoff_tasks": []}'::jsonb;
        v_why := NULL; v_replace := NULL;
    END IF;
    IF v_domain IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'domain is required (the advisor tool binding passes it as a fixed input)');
    END IF;
    -- Plan-Context der Domain (Domain->Context-Map aus der Registry; Fallback v_domain||'_planning' fuer
    -- E2E-Sentinel-Domains ohne advisors-Zeile) -> dessen scope/write_permission steuert household vs per_user.
    v_ctx := COALESCE((SELECT plan_context FROM core.advisors WHERE domain = v_domain), v_domain || '_planning');
    SELECT cs.scope, cs.write_permission INTO v_scope, v_perm
    FROM core.context_scopes cs WHERE cs.context_name = v_ctx;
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

    -- Schreib-Permission aus der Registry; Identitaet aus der chat_id, nie LLM; {ok:false} vor jedem Write (kein RAISE -> kein Owner-Alert).
    v_err := agent.fn_check_write_permission(v_perm, p->>'chat_id', v_pid);
    IF v_err IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_err);
    END IF;

    IF v_key = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'section_key must be non-empty');
    END IF;
    IF trim(v_content) = '' AND NOT v_remove THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'section_content must be non-empty');
    END IF;
    IF length(v_topic) > 60 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'topic_label_too_long',
            'reason', 'topic must be a short label of at most 60 characters');
    END IF;

    -- Paket der Plan-Domain (E2E-Domain -> echte Domain): Lifecycle-Owner der Aufgaben und Quelle des Laengen-Gesetzes.
    v_pkg := COALESCE((SELECT a.package FROM core.advisors a WHERE a.domain = regexp_replace(v_domain, '^__e2e_(.+)__$', '\1')), 'core');
    -- Abschnitts-Keys der Domaene = Katalog-Keys <paket>.plan_section.<key> (dieselben, die die Karte beschriftet).
    -- Fuehrt das Paket keine (Test-/E2E-Domain ohne Katalog, Paket ohne Plan), bleibt der Key frei.
    SELECT jsonb_agg(sk ORDER BY sk) INTO v_valid FROM (
        SELECT DISTINCT substr(t.key, length(v_pkg) + 15) AS sk FROM core.ui_texts t
         WHERE t.package = v_pkg AND t.key ~ ('^' || v_pkg || '\.plan_section\.[a-z0-9_]+$')) k;
    -- Anbauten (Abschnitts-Keys mit Praefix annex_) stehen nicht im festen Katalog.
    IF v_valid IS NOT NULL AND NOT (v_valid ? v_key) AND v_key !~ '^annex_[a-z0-9_]{1,40}$' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_section_key', 'valid_keys', v_valid,
            'reason', format('unknown section_key "%s": use exactly one of the plan section keys of this plan', v_key));
    END IF;
    v_max := NULLIF(substring(core.fn_config_get(v_pkg, 'advisor', 'topic_max_chars') FROM '^\s*(\d+)\s*$'), '')::int;
    IF v_max IS NOT NULL AND v_topic IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'topic_required',
            'reason', 'topic is required: save this section topic by topic, one short topic label per save');
    END IF;
    IF v_max IS NOT NULL AND length(v_content) > v_max THEN
        RETURN jsonb_build_object('ok', false, 'code', 'topic_too_long', 'max', v_max, 'length', length(v_content),
            'reason', format('section_content has %s characters, at most %s per topic: split it into smaller topics', length(v_content), v_max));
    END IF;

    -- section_data: jsonb-Objekt direkt; JSON-String parsen (LLM-Output -> Parse-Fehler sind
    -- korrigierbar, kein RAISE). Leerer String = nicht angegeben: das Tool-Binding liefert ihn beim Weglassen.
    IF p_step IS NOT NULL THEN
        v_data := p_step->'data';
    ELSIF p ? 'section_data' AND jsonb_typeof(p->'section_data') IS DISTINCT FROM 'null'
       AND btrim(COALESCE(p->>'section_data', '')) <> '' THEN
        IF jsonb_typeof(p->'section_data') = 'string' THEN
            BEGIN
                v_data := (p->>'section_data')::jsonb;
            EXCEPTION WHEN OTHERS THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'section_data is not valid JSON: ' || left(p->>'section_data', 120));
            END;
        ELSE
            v_data := p->'section_data';
        END IF;
    END IF;

    -- handoff_tasks: Array oder JSON-String (Tool-Binding liefert Strings); jede Zeile pruefen, bevor irgendetwas schreibt
    -- (die Tabellen-CHECKs sind der Backstop, ihr RAISE kaeme als Owner-Alert statt als Rueckfrage).
    IF p ? 'handoff_tasks' AND jsonb_typeof(p->'handoff_tasks') IS DISTINCT FROM 'null'
       AND btrim(COALESCE(p->>'handoff_tasks', '')) <> '' THEN
        v_given := true;
        IF jsonb_typeof(p->'handoff_tasks') = 'string' THEN
            BEGIN
                v_tasks := (p->>'handoff_tasks')::jsonb;
            EXCEPTION WHEN OTHERS THEN
                RETURN jsonb_build_object('ok', false, 'reason', 'handoff_tasks is not valid JSON: ' || left(p->>'handoff_tasks', 120));
            END;
        ELSE
            v_tasks := p->'handoff_tasks';
        END IF;
        IF jsonb_typeof(v_tasks) IS DISTINCT FROM 'array' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'handoff_tasks must be a JSON array of {kind, payload, text}');
        END IF;
        SELECT string_agg(format('#%s: %s', i, why), '; ') INTO v_bad
        FROM (
            SELECT i, CASE
                WHEN jsonb_typeof(t) IS DISTINCT FROM 'object' THEN 'not an object'
                WHEN COALESCE(t->>'kind', '') NOT IN ('savings_goal', 'savings_plan', 'recurring_payment', 'recurring_transfer', 'other')
                    THEN 'kind must be savings_goal|savings_plan|recurring_payment|recurring_transfer|other'
                WHEN btrim(COALESCE(t->>'text', '')) = '' THEN 'text is empty'
                WHEN length(t->>'text') > 300 THEN 'text is longer than 300 characters'
                WHEN t ? 'payload' AND jsonb_typeof(t->'payload') NOT IN ('object', 'null') THEN 'payload must be a JSON object'
            END AS why
            FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)
        ) c WHERE why IS NOT NULL;
        IF v_bad IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'handoff_tasks rejected: ' || v_bad);
        END IF;
        SELECT min(i) INTO v_ti FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)
         WHERE length(btrim(COALESCE(t->>'why', ''))) > 160;
        IF v_ti IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'handoff_why_too_long', 'max', 160, 'task_index', v_ti,
                'reason', format('handoff_tasks #%s: why must be one sentence of at most 160 characters', v_ti));
        END IF;
        SELECT min(i) INTO v_ti FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)
         WHERE length(btrim(COALESCE(t->>'rest', ''))) > 120;
        IF v_ti IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'handoff_rest_too_long', 'max', 120, 'task_index', v_ti,
                'reason', format('handoff_tasks #%s: rest must be at most 120 characters', v_ti));
        END IF;
    END IF;
    -- Felder neben dem Text: why (aufklappbarer Hintergrund), open_points (bewusst Offenes, die DB vergibt Ids), resolves.
    IF length(v_why) > 400 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'why_too_long', 'max', 400, 'length', length(v_why),
            'reason', 'why must be at most 400 characters: keep only the background and its source');
    END IF;
    BEGIN
        v_ops := core.fn_jsonb_list(p->'open_points');
        v_res := core.fn_jsonb_list(p->'resolves');
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'open_points and resolves must be JSON arrays');
    END;
    SELECT COALESCE(jsonb_agg(btrim(CASE WHEN jsonb_typeof(e) = 'object' THEN e->>'text' ELSE e #>> '{}' END) ORDER BY i), '[]'::jsonb)
      INTO v_ops FROM jsonb_array_elements(v_ops) WITH ORDINALITY AS x(e, i);
    IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ops) t WHERE t = '' OR length(t) > 200) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'open_point_too_long', 'max', 200,
            'reason', 'each open point must be 1-200 characters');
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res) e WHERE (e #>> '{}') !~ '^\s*[0-9]{1,9}\s*$') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_open_point', 'reason', 'resolves must list open point ids (numbers)');
    END IF;
    SELECT w INTO v_word FROM (
        SELECT core.fn_mixed_script_word(t) AS w, n FROM (
            SELECT v_content AS t, 1 AS n UNION ALL SELECT v_why, 2 UNION ALL SELECT p->>'reason', 2
            UNION ALL SELECT x, 3 FROM jsonb_array_elements_text(v_ops) x
            UNION ALL SELECT t->>'text', 4 FROM jsonb_array_elements(v_tasks) t
            UNION ALL SELECT t->>'why', 5 FROM jsonb_array_elements(v_tasks) t
            UNION ALL SELECT t->>'rest', 6 FROM jsonb_array_elements(v_tasks) t) s) m
     WHERE w IS NOT NULL ORDER BY n LIMIT 1;
    IF v_word IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'mixed_script', 'word', v_word,
            'reason', format('the word "%s" mixes Latin letters with another script: write it in one script', v_word));
    END IF;
    IF (v_replace IS NOT NULL OR v_remove) AND v_topic IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_topic', 'topics', '[]'::jsonb,
            'reason', CASE WHEN v_remove THEN 'remove needs a topic: the label of the topic to drop'
                           ELSE 'replaces_topic needs a topic: the new label of the replaced topic' END);
    END IF;

    v_hpid := COALESCE(p_step->>'person', core.fn_handoff_person(p->>'chat_id'));
    IF jsonb_array_length(v_tasks) > 0 AND v_hpid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'cannot resolve the person for the handoff tasks');
    END IF;

    IF p_step IS NOT NULL THEN
        v_checked := p_step->'checked';
    ELSIF jsonb_array_length(v_tasks) > 0 THEN
        v_checked := agent.fn_advisor_check_tasks(v_domain, v_pkg, p->>'chat_id', v_tasks);
        IF jsonb_typeof(v_checked) = 'object' THEN
            RETURN v_checked;
        END IF;
    END IF;

    -- Relative Zeitangaben (*_date / since) rechnet die DB; as_of jedes Top-Level-Objekt-Blocks stempelt die fn
    -- (Provenienz-Stempel: "Stand der Erhebung" = Tag des Sektions-Saves; ein vom LLM mitgeschicktes as_of zaehlt nicht).
    IF jsonb_typeof(v_data) = 'object' AND p_step IS NULL THEN
        v_data := core.fn_resolve_fact_dates(v_data);
        SELECT COALESCE(jsonb_object_agg(k, CASE WHEN jsonb_typeof(v) = 'object'
                                                 THEN v || jsonb_build_object('as_of', to_char(core.fn_today(), 'YYYY-MM-DD'))
                                                 ELSE v END), '{}'::jsonb)
          INTO v_data
          FROM jsonb_each(v_data) AS x(k, v);
    END IF;

    -- Draft der (Domain, Person) sperren oder anlegen (genau einer: Partial-UNIQUE (domain, person_id); household = person_id NULL).
    -- Ohne Draft sperrt FOR UPDATE nichts: die Sperre reiht zwei gleichzeitige Erst-Speicherungen ein (sonst wirft die UNIQUE)
    PERFORM pg_advisory_xact_lock(hashtext('advisor_draft:' || v_domain || ':' || COALESCE(v_pid, '')));
    SELECT id, version INTO v_plan_id, v_version FROM agent.advisor_plans
    WHERE domain = v_domain AND person_id IS NOT DISTINCT FROM v_pid AND status = 'draft' FOR UPDATE;
    v_exists := FOUND;
    IF v_exists THEN
        v_state := agent.fn_advisor_fill_draft(v_plan_id);
        SELECT base_plan_id INTO v_base FROM agent.advisor_plans WHERE id = v_plan_id;
    ELSE
        SELECT ap.id, agent.fn_advisor_fill_state(ap.interview_state, '{}'::jsonb, v_domain, v_pid) INTO v_base, v_state
          FROM agent.advisor_plans ap
         WHERE ap.domain = v_domain AND ap.person_id IS NOT DISTINCT FROM v_pid AND ap.status = 'active';
    END IF;
    v_back := CASE WHEN NOT v_remove AND v_replace IS NULL THEN agent.fn_advisor_restore_topic(v_base, v_state, v_key, v_topic) END;
    v_state := COALESCE(v_back, v_state, '{}'::jsonb);

    -- resolves schliesst offene Punkte jedes Themas des Entwurfs (ein spaeteres Thema klaert, was ein frueheres offen liess).
    IF jsonb_array_length(v_res) > 0 THEN
        IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_res) r
                    WHERE NOT EXISTS (SELECT 1 FROM core.fn_plan_open_points(v_state) o
                                       WHERE o.id = btrim(r)::int AND NOT o.resolved)) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'unknown_open_point',
                'open', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', o.id, 'text', o.text) ORDER BY o.id)
                                    FROM core.fn_plan_open_points(v_state) o WHERE NOT o.resolved), '[]'::jsonb),
                'reason', 'resolves names an open point that does not exist or is already closed: use an id from the open list');
        END IF;
        v_refs  := agent.fn_advisor_point_refs(v_state, v_res);
        v_state := core.fn_plan_close_points(v_state, ARRAY(SELECT btrim(r)::int FROM jsonb_array_elements_text(v_res) r),
                                             concat_ws('/', v_key, v_topic));
    END IF;
    -- Rest eines Eintrags = offener Punkt desselben Ziels (Thema bzw. Abschnitt); gleicher Text nur einmal.
    v_ops := v_ops || COALESCE((SELECT jsonb_agg(to_jsonb(d.r) ORDER BY d.i) FROM (
                 SELECT DISTINCT ON (lower(btrim(t->>'rest'))) btrim(t->>'rest') AS r, i
                   FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)
                  WHERE btrim(COALESCE(t->>'rest', '')) <> ''
                    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ops) o WHERE lower(o) = lower(btrim(t->>'rest')))
                  ORDER BY lower(btrim(t->>'rest')), i) d), '[]'::jsonb);
    -- Ids fortlaufend je Entwurf; geschlossene zaehlen mit, damit keine Id zweimal vorkommt.
    SELECT COALESCE(max(o.id), 0) + 1 INTO v_next FROM core.fn_plan_open_points(v_state) o;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('id', v_next + i::int - 1, 'text', t) ORDER BY i), '[]'::jsonb)
      INTO v_ops FROM jsonb_array_elements_text(v_ops) WITH ORDINALITY AS x(t, i);

    IF jsonb_typeof(v_data) = 'object' THEN
        v_state := agent.fn_advisor_take_blocks(v_state, ARRAY(SELECT jsonb_object_keys(jsonb_strip_nulls(v_data))), v_key, COALESCE(v_replace, v_topic));
    END IF;
    v_sec := CASE WHEN jsonb_typeof(v_state->v_key) = 'object' THEN v_state->v_key ELSE '{}'::jsonb END;
    v_topics := CASE WHEN jsonb_typeof(v_sec->'topics') = 'array' THEN v_sec->'topics' ELSE '[]'::jsonb END;
    IF v_topic IS NULL AND jsonb_array_length(v_topics) > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'topic_required',
            'topics', (SELECT jsonb_agg(t->'topic' ORDER BY i) FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)),
            'reason', 'this section already has topics: save under one of their labels or a new topic label');
    END IF;
    IF v_topic IS NULL THEN
        -- Abschnitt als Ganzes (Key ueberschreiben = bewusste Korrektur des Interviews); Themen und Alt-Text bleiben.
        v_ops := core.fn_plan_merge_points(v_sec->'open_points', v_ops);
        v_data := agent.fn_advisor_merge_blocks(v_sec->'data', v_data, v_sec ? 'was');
        v_sec := (v_sec - 'content' - 'data' - 'saved_at' - 'why' - 'change_reason' - 'open_points' - 'carried')
              || jsonb_strip_nulls(jsonb_build_object('content', v_content, 'why', v_why, 'change_reason', p->>'reason', 'data', v_data, 'saved_at', now(),
                     'open_points', CASE WHEN v_ops <> '[]'::jsonb THEN v_ops END));
    ELSE
        -- Uebernommener Text eines Abschnitts ohne Themen: eigenes Thema, sonst druckte der Plan ihn neben Themen nicht mehr.
        IF v_topics = '[]'::jsonb AND v_sec ? 'was' THEN
            v_topics := jsonb_build_array(agent.fn_advisor_text_topic(v_sec,
                            -- beim Abspielen heisst er, wie der Schritt ihn anspricht: seine erste Bezeichnung hing an einem anderen Thema
                            CASE WHEN p_step->>'was' = '' THEN COALESCE(v_replace, v_topic) ELSE core.fn_ui_text(v_pkg || '.plan_section.' || v_key, agent.fn_person_lang(COALESCE(v_pid, agent.fn_owner_person_id()))->>'lang') END,
                            CASE WHEN v_replace IS NULL AND NOT v_remove AND p_step->>'was' IS DISTINCT FROM '' THEN ARRAY[lower(v_topic)] ELSE '{}'::text[] END) || '{"was": ""}'::jsonb);
            v_sec := v_sec - 'content' - 'legacy_content' - 'why' - 'data' - 'open_points' - 'carried' - 'was';
        END IF;
        SELECT (i - 1)::int INTO v_idx FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)
         WHERE lower(btrim(t->>'topic')) = lower(v_topic) LIMIT 1;
        -- replaces_topic: neue Bezeichnung an der Stelle des alten Themas statt eines zweiten Themas.
        IF v_replace IS NOT NULL THEN
            SELECT (i - 1)::int INTO v_rep_idx FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)
             WHERE lower(btrim(t->>'topic')) = lower(v_replace) LIMIT 1;
            IF v_rep_idx IS NULL THEN
                RETURN jsonb_build_object('ok', false, 'code', 'unknown_topic',
                    'topics', COALESCE((SELECT jsonb_agg(t->'topic' ORDER BY i) FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)), '[]'::jsonb),
                    'reason', format('replaces_topic "%s" is not a topic of this section: use one of the listed labels', v_replace));
            END IF;
            IF v_idx IS NOT NULL AND v_idx <> v_rep_idx THEN
                RETURN jsonb_build_object('ok', false, 'code', 'topic_exists',
                    'reason', format('topic "%s" already exists in this section: replace that one or pick another label', v_topic));
            END IF;
            v_replace := v_topics->v_rep_idx->>'topic';
            v_idx := v_rep_idx;
        END IF;
        v_was := v_topics->v_idx->>'was';
        IF p_step IS NOT NULL AND v_was IS DISTINCT FROM p_step->>'was' THEN
            RETURN jsonb_build_object('ok', false, 'code', 'target_changed',
                'reason', CASE WHEN v_was IS NULL THEN format('the topic "%s" it changes is not there any more', COALESCE(v_replace, v_topic))
                               ELSE format('it would overwrite the topic "%s" of the published plan', COALESCE(NULLIF(v_was, ''), v_topic)) END);
        END IF;
        IF v_remove AND (v_idx IS NULL OR jsonb_array_length(v_topics) = 1) THEN
            RETURN jsonb_build_object('ok', false, 'code', CASE WHEN v_idx IS NULL THEN 'unknown_topic' ELSE 'last_topic' END,
                'topics', COALESCE((SELECT jsonb_agg(t->'topic' ORDER BY i) FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)), '[]'::jsonb),
                'reason', CASE WHEN v_idx IS NULL THEN format('remove: "%s" is not a topic of this section: use one of the listed labels', v_topic)
                               ELSE format('"%s" is the only topic of this section: keep it with a one-line "does not apply" as content, section_data {} (takes its figures out) and handoff_tasks []', v_topic) END);
        END IF;
        v_ops := core.fn_plan_merge_points(v_topics->v_idx->'open_points', v_ops);
        -- Ein Top-Block gehoert genau einem Thema (der Merge zur Abschnitts-data verloere sonst still eine Haelfte).
        IF jsonb_typeof(v_data) = 'object' THEN
            SELECT string_agg(DISTINCT k, ', ') INTO v_bad
              FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i), jsonb_object_keys(jsonb_strip_nulls(v_data)) AS k
             WHERE (i - 1) IS DISTINCT FROM v_idx AND jsonb_typeof(t->'data') = 'object' AND t->'data' ? k;
            IF v_bad IS NOT NULL THEN
                RETURN jsonb_build_object('ok', false, 'code', 'block_in_two_topics',
                    'reason', format('facts block "%s" already belongs to another topic of this section: send it with that topic', v_bad));
            END IF;
        END IF;
        IF v_sec ? 'content' THEN
            v_legacy := true;
            v_sec := (v_sec - 'content')
                  || jsonb_build_object('legacy_content', concat_ws(E'\n\n', v_sec->>'legacy_content', v_sec->>'content'));
            IF jsonb_typeof(v_sec->'data') = 'object' THEN
                v_sec := v_sec || jsonb_build_object('legacy_data', COALESCE(v_sec->'legacy_data', '{}'::jsonb) || (v_sec->'data'));
            END IF;
        END IF;
        -- Ein Block, den ein Thema sendet, gehoert ab jetzt dem Thema: aus legacy_data entfernen, sonst kaeme er zurueck,
        -- sobald das Thema ihn wieder weglaesst. Nie von einem Thema gesendete Alt-Bloecke bleiben als Rueckfall.
        IF jsonb_typeof(v_data) = 'object' AND jsonb_typeof(v_sec->'legacy_data') = 'object' THEN
            v_sec := v_sec || jsonb_build_object('legacy_data',
                (v_sec->'legacy_data') - ARRAY(SELECT jsonb_object_keys(v_data)));
        END IF;
        v_old := jsonb_strip_nulls(jsonb_build_object('topic', v_topic, 'content', v_content, 'why', v_why, 'change_reason', p->>'reason',
                     'data', agent.fn_advisor_merge_blocks(v_topics->v_idx->'data', v_data, v_was IS NOT NULL),
                     'was', v_was, 'saved_at', now(), 'open_points', CASE WHEN v_ops <> '[]'::jsonb THEN v_ops END));
        IF v_remove THEN
            v_sec := v_sec || jsonb_build_object('gone', COALESCE(v_sec->'gone', '{}'::jsonb) || jsonb_build_object(lower(btrim(v_topics->v_idx->>'topic')), v_was), 'gone_at', COALESCE(v_sec->'gone_at', '{}'::jsonb)
                  || jsonb_build_object(lower(btrim(v_topics->v_idx->>'topic')), jsonb_strip_nulls(jsonb_build_object('topic', v_topics->v_idx->'topic', 'at', now(), 'reason', p->>'reason')))); v_topics := v_topics - v_idx; v_ops := '[]'::jsonb;
        ELSIF v_idx IS NULL THEN
            v_topics := v_topics || jsonb_build_array(v_old);
        ELSE
            v_topics := jsonb_set(v_topics, ARRAY[v_idx::text], v_old);
        END IF;
        -- Abschnitts-data abgeleitet (Publish, Plan-Luecken und Review lesen <key>.data): Alt-Bloecke, die ein Thema
        -- ueberschreibt, weichen dem Thema; data schreibt nur diese fn.
        v_sec := agent.fn_advisor_section_data(v_sec || jsonb_build_object('topics', v_topics, 'saved_at', now()));
    END IF;
    v_state := jsonb_set(v_state, ARRAY[v_key], v_sec, true);

    v_step := COALESCE(p_step, (p - ARRAY['domain', 'chat_id', 'plan_name', 'section_data', 'resolves', 'data'])
                  || jsonb_build_object('was', v_was, 'checked', v_checked, 'person', v_hpid, 'at', now(), 'refs', COALESCE(v_refs, '[]'::jsonb))
                  || CASE WHEN v_data IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('data', v_data) END);

    IF v_exists THEN
        UPDATE agent.advisor_plans SET interview_state = v_state, draft_steps = draft_steps || jsonb_build_array(v_step) WHERE id = v_plan_id;
    ELSE
        SELECT COALESCE(MAX(version), 0) + 1 INTO v_version
        FROM agent.advisor_plans WHERE domain = v_domain AND person_id IS NOT DISTINCT FROM v_pid;
        INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, interview_state, base_plan_id, draft_steps)
        VALUES (v_domain, v_pid, COALESCE(NULLIF(trim(p->>'plan_name'), ''), initcap(v_domain) || ' Plan v' || v_version),
                'draft', v_version, v_state, v_base, CASE WHEN v_base IS NOT NULL THEN jsonb_build_array(v_step) END)
        RETURNING id INTO v_plan_id;
        v_created := true;
    END IF;

    v_ids := agent.fn_advisor_save_tasks(jsonb_build_object('plan_id', v_plan_id, 'base', v_base, 'domain', v_domain, 'package', v_pkg,
                 'person_id', v_hpid, 'section_key', v_key, 'topic', v_topic, 'was', v_was, 'replaces', v_replace, 'remove', v_remove,
                 'restored', v_back IS NOT NULL, 'given', v_given, 'topics', COALESCE(v_sec->'topics', '[]'::jsonb), 'tasks', v_tasks, 'checked', v_checked, 'open_points', v_ops, 'at', p_step->'at'));

    SELECT COALESCE(jsonb_agg(k ORDER BY k), '[]'::jsonb) INTO v_keys
    FROM jsonb_object_keys(v_state) AS k;

    RETURN jsonb_build_object(
        'ok', true,
        'plan_id', v_plan_id,
        'version', v_version,
        'status', 'draft',
        'draft_created', v_created,
        'sections', v_keys,
        'section_count', jsonb_array_length(v_keys),
        'topics', COALESCE((SELECT jsonb_agg(t->'topic' ORDER BY i)
                              FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_sec->'topics') = 'array' THEN v_sec->'topics' ELSE '[]'::jsonb END)
                                   WITH ORDINALITY AS x(t, i)), '[]'::jsonb),
        'topic_replaced', v_idx IS NOT NULL,
        'open_points', COALESCE((SELECT jsonb_agg(jsonb_build_object('id', o->'id', 'text', o->'text') ORDER BY (o->>'id')::int)
                                   FROM jsonb_array_elements(v_ops) o WHERE NOT o ? 'resolved_at'), '[]'::jsonb),
        'handoff_task_count', jsonb_array_length(v_tasks),
        'handoff_task_ids', v_ids,
        'handoffs_deferred', (SELECT count(*) FROM jsonb_array_elements(v_checked) c WHERE c->>'blocked_code' IS NOT NULL),
        'deferred', COALESCE((SELECT jsonb_agg(jsonb_build_object('text', btrim(t->>'text'), 'blocked_code', v_checked->(i::int - 1)->>'blocked_code') ORDER BY i)
                                FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)
                               WHERE v_checked->(i::int - 1)->>'blocked_code' IS NOT NULL), '[]'::jsonb),
        'card_lines', CASE WHEN v_legacy THEN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'core.hitl.plan_legacy_replaced'))
                           ELSE '[]'::jsonb END
                   || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note',
                                    'value', CASE WHEN v_checked->(i::int - 1)->>'blocked_code' IS NOT NULL
                                                  THEN 'core.hitl.handoff_planned_deferred' ELSE 'core.hitl.handoff_planned' END,
                                    'params', jsonb_build_object('text', btrim(t->>'text'))) ORDER BY i)
                                FROM jsonb_array_elements(v_tasks) WITH ORDINALITY AS x(t, i)), '[]'::jsonb)
    );
END;
$$;
