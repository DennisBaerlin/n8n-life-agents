-- ============================================================
-- Advisor — Schema fuer Berater-Agenten
-- Zweck:   Persistenz der per Interview erstellten Plaene (Draft -> Publish -> Versionen).
--          Domaenen-neutral: die Tabelle heisst advisor_plans mit `domain`-Spalte (nicht
--          finance_advisor_plans); ein weiterer Berater nutzt dieselbe Tabelle/Functions mit
--          z. B. domain='career'.
--
-- Lifecycle einer Plan-Zeile:
--   draft       -> in Arbeit; fn_advisor_save_section upsertet Sektionen in interview_state
--   active      -> publiziert; fn_advisor_publish_plan persistiert plan_md + upsertet das
--                  Domaenen-Plan-Doc (finance -> 'financial_planning'; agent.core_contexts,
--                  lazy, global, managed_by='agent' [typisierte Spalte], package=Domain)
--   superseded  -> von einer neueren Version abgeloest (Versions-Audit, nie geloescht)
--
-- Person-Scope: Spalte person_id macht den Plan-Schluessel pro Person. NULL = Haushalt
--   (Finance-Konvention owner_person_id NULL=Haushalt) -> finance/financial_planning ist ein
--   Haushalts-Plan (person_id NULL). per_user-Domaenen (career/career_planning, scope-Registry
--   core.context_scopes) tragen die reale person_id (aus chat_id via fn_resolve_sender, nie LLM).
--   Die DB-Gesetze gelten je (domain, person_id); NULLS NOT DISTINCT haelt sie auch fuer die
--   household-NULL-Zeilen (sonst kollidieren zwei NULLs nicht -> stiller Verlust des "ein-active").
--   FK person_id -> agent.persons(person_id) ON DELETE RESTRICT setzt agent.persons_init.sql (laeuft
--   alphabetisch nach diesem Init).
--
-- Invarianten (DB-Gesetz, nicht Prompt):
--   * genau ein aktiver Plan pro (Domain, Person)  (Partial-UNIQUE advisor_plans_one_active_per_domain)
--   * genau ein Draft pro (Domain, Person)          (Partial-UNIQUE advisor_plans_one_draft_per_domain;
--                                          fn_advisor_save_section zielt immer auf "den" Draft)
--   * (domain, person_id, version) eindeutig         (UNIQUE — Versions-Audit luegt nie)
--
-- section_key ist freier text, kein ENUM: der Sektionskatalog (DIN-77230-inspiriert) ist
-- Prompt-Daten des jeweiligen Advisors, nicht Schema — neue Domaene = neuer Katalog, kein DDL.
--
-- Usage:   db_apply.ps1 -File packages\core\db\agent.advisor_init.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS agent;

-- ============================================================
-- TABLE
-- ============================================================

CREATE TABLE IF NOT EXISTS agent.advisor_plans (
    id              serial PRIMARY KEY,
    domain          text NOT NULL,         -- Pflicht, kein Default (Core kennt kein Paket)
    person_id       text,                  -- NULL = Haushalt (finance); reale person_id = per_user (career). FK -> agent.persons in agent.persons_init.sql.
    plan_name       text NOT NULL,
    status          text NOT NULL DEFAULT 'draft'
                        CHECK (status IN ('draft', 'active', 'superseded')),
    version         int  NOT NULL DEFAULT 1 CHECK (version >= 1),
    interview_state jsonb NOT NULL DEFAULT '{}'::jsonb,   -- { "<section_key>": {content | topics[{topic,content,data,saved_at}] + legacy_content/legacy_data, data, saved_at}, ... }; Marken carried/was/change_reason im Entwurf: agent.fn_advisor_fill_draft
    plan_md         text,                                  -- publizierter Voll-Plan (Markdown); NULL solange draft
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS synced_at timestamptz;
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS watch_candidates jsonb NOT NULL DEFAULT '[]'::jsonb;
COMMENT ON COLUMN agent.advisor_plans.synced_at IS 'Provenienz (Ausnahme c): letzter Plan-Durchlauf (core.fn_plan_sync)';
COMMENT ON COLUMN agent.advisor_plans.watch_candidates IS 'Provenienz (Ausnahme c): im Durchlauf gemeldete Kandidaten fuer Werte-Waechter, Leser ist Schritt 4 der Abfolge';

-- Vom Nutzer abgelehnte Plan-Erinnerungen; ein spaeterer Durchlauf bietet sie nicht erneut an (core.fn_plan_sync).
CREATE TABLE IF NOT EXISTS agent.plan_reminder_declines (
    id          serial PRIMARY KEY,
    domain      text NOT NULL CHECK (btrim(domain) <> ''),
    package     text NOT NULL CHECK (package ~ '^[a-z][a-z0-9_]*$'),
    person_id   text,
    label       text NOT NULL CHECK (length(btrim(label)) BETWEEN 1 AND 80),
    remind_on   date,
    declined_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS plan_reminder_declines_key
    ON agent.plan_reminder_declines (domain, person_id, lower(btrim(label))) NULLS NOT DISTINCT;

-- Bewusst so entschiedene Empfehlungen der Plan-Pruefung: core.fn_advisor_review_evaluate/_read lassen den Alert weg,
-- solange er acceptable traegt und seine latch_keys enthalten sind. Schreibweg nur core.fn_plan_sync (Karte).
CREATE TABLE IF NOT EXISTS agent.advisor_accepted_alerts (
    id           serial PRIMARY KEY,
    domain       text NOT NULL CHECK (btrim(domain) <> ''),
    package      text NOT NULL CHECK (package ~ '^[a-z][a-z0-9_]*$'),
    person_id    text,
    metric_key   text NOT NULL CHECK (length(metric_key) BETWEEN 1 AND 200),
    latch_keys   jsonb CHECK (latch_keys IS NULL OR jsonb_typeof(latch_keys) = 'array'),
    note         text NOT NULL CHECK (length(btrim(note)) BETWEEN 1 AND 200),
    accepted_at  timestamptz NOT NULL DEFAULT now(),
    last_seen_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON COLUMN agent.advisor_accepted_alerts.latch_keys IS 'Provenienz (Ausnahme c): Stufe des Alerts beim Annehmen (Probelauf), eine neue Stufe meldet neu';
COMMENT ON COLUMN agent.advisor_accepted_alerts.last_seen_at IS 'Provenienz (Ausnahme c): letzter Lauf, in dem der Alert noch gemeldet worden waere; Aufraeumen nach advisor.accepted_alert_grace_days ohne';
CREATE UNIQUE INDEX IF NOT EXISTS advisor_accepted_alerts_key
    ON agent.advisor_accepted_alerts (domain, person_id, metric_key) NULLS NOT DISTINCT;

-- Invarianten (siehe Kopf-Kommentar). NULLS NOT DISTINCT (PG15+): zwei household-NULL-Zeilen
-- kollidieren -> "genau ein active/draft pro (domain, person_id)" haelt auch fuer person_id=NULL
-- (sonst behandelt der Default NULLS DISTINCT zwei NULLs als verschieden -> stiller Verlust).
CREATE UNIQUE INDEX IF NOT EXISTS advisor_plans_one_active_per_domain
    ON agent.advisor_plans (domain, person_id) NULLS NOT DISTINCT WHERE status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS advisor_plans_one_draft_per_domain
    ON agent.advisor_plans (domain, person_id) NULLS NOT DISTINCT WHERE status = 'draft';
DO $$ BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'advisor_plans_domain_version_unique'
    ) THEN
        ALTER TABLE agent.advisor_plans
            ADD CONSTRAINT advisor_plans_domain_version_unique
            UNIQUE NULLS NOT DISTINCT (domain, person_id, version);
    END IF;
END $$;

-- ============================================================
-- TRIGGER: updated_at pflegen (gemeinsamer Helper agent.touch_updated_at, auch in guide_init/monitor_init;
-- hier idempotent mit-definiert, damit advisor_init standalone anwendbar bleibt)
-- ============================================================

CREATE OR REPLACE FUNCTION agent.touch_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := NOW(); RETURN NEW; END; $$;

DROP TRIGGER IF EXISTS trg_advisor_plans_touch ON agent.advisor_plans;
CREATE TRIGGER trg_advisor_plans_touch
    BEFORE UPDATE ON agent.advisor_plans
    FOR EACH ROW EXECUTE FUNCTION agent.touch_updated_at();

-- Plan teilen: Provenienz der Version (Ausnahme (c) "Snapshot mit Stempel"): die Aenderungs-Zusammenfassung, die der Publish aus dem
-- Themen-Unterschied zum Vorgaenger bildet (agent.fn_advisor_plan_changes, in der Owner-Sprache
-- gerendert und so festgehalten) + ihre Sprache (nie uebersetzt; die Mitglieder-Nachricht zeigt sie nur bei gleicher Sprache).
-- Gesetzt nur von agent.fn_advisor_publish_plan.
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS change_summary text;
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS change_summary_lang text;

-- Der gueltige Plan, aus dem dieser Entwurf aufgefuellt wurde (Provenienz, Ausnahme (c)); NULL = erster Plan oder noch nicht
-- aufgefuellt (Entwurf von vor dieser Spalte). Gesetzt nur von agent.fn_advisor_save_section und agent.fn_advisor_fill_draft.
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS base_plan_id int REFERENCES agent.advisor_plans(id) ON DELETE SET NULL;

-- Die angenommenen Speicher-Aufrufe dieses Entwurfs in Reihenfolge (Provenienz, Ausnahme (c)): der Endstand sagt nicht, welche Aenderung worauf
-- aufbaut; agent.fn_advisor_undo_topics nimmt eine zurueck, indem es die uebrigen auf dem gueltigen Plan neu abspielt. Je Schritt die Eingabe von
-- agent.fn_advisor_save_section und was beim Vereinbaren feststand: was (Bezeichnung des Ziel-Themas im gueltigen Plan), data (aufgeloeste Zahlen),
-- checked (Vorpruefung), person, at, refs (geklaerte Punkte). NULL = kein Protokoll (erster Plan, Entwurf von vor dieser Spalte, veroeffentlicht) und
-- bleibt es: ein halbes verloere beim Abspielen die aelteren Aenderungen. Gesetzt nur von agent.fn_advisor_save_step und agent.fn_advisor_undo_topics.
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS draft_steps jsonb;

-- Ganzer Durchgang eines neuen Entwurfs zu einem gueltigen Plan, nur auf Wunsch des Nutzers oder mit seinem Ja zur Empfehlung
-- des Beraters; sonst gilt der Entwurf als kleine Aenderung (core.fn_advisor_progress, Phase change). Gesetzt nur von agent.fn_prompt_answer_topic.
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS full_review boolean NOT NULL DEFAULT FALSE;

-- Gesamtcheck vor dem Veroeffentlichen (Provenienz der Version, Ausnahme (c)): die Funde, die der Berater mit dem Nutzer
-- geklaert hat, je {text, outcome resolved|deferred|accepted}, und die Zahl der Durchgaenge. Beide gesetzt oder beide NULL
-- (NULL = Version ohne Gesamtcheck). Gesetzt nur von agent.fn_advisor_publish_plan, die auch die
-- Elementform prueft; der CHECK ist der Backstop fuer die Form.
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS check_findings jsonb;
ALTER TABLE agent.advisor_plans ADD COLUMN IF NOT EXISTS check_passes int;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'advisor_plans_final_check_shape') THEN
        ALTER TABLE agent.advisor_plans ADD CONSTRAINT advisor_plans_final_check_shape CHECK (
            (check_findings IS NULL) = (check_passes IS NULL)
            AND (check_findings IS NULL OR jsonb_typeof(check_findings) = 'array')
            AND (check_passes IS NULL OR check_passes >= 1));
    END IF;
END $$;

-- Wuensche erwachsener Mitglieder an den Owner zu einem veroeffentlichten Haushalts-Plan ("Wunsch an den Owner").
-- Wortlaut in Originalsprache (nie uebersetzt). plan_id = die aktive Version beim Wunsch (Provenienz: "offen" heisst
-- abgeleitet "plan_id ist noch die aktive Version"). Personen-FK in agent.persons_init.sql (laeuft nach diesem Init).
-- Schreiber nur agent.fn_record_plan_wish. Frei-SQL (core_ro) gesperrt: Deny-Liste util_create_core_ro.
CREATE TABLE IF NOT EXISTS agent.advisor_plan_wishes (
    id         serial PRIMARY KEY,
    plan_id    int  NOT NULL REFERENCES agent.advisor_plans(id) ON DELETE CASCADE,
    person_id  text NOT NULL,
    wish_text  text NOT NULL CHECK (btrim(wish_text) <> '' AND length(wish_text) <= 2000),
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Folge-Bindung nach einem Knopf-Tipp (Muster "aktiver Handler je Chat" wie Rasa active_loop /
-- PTB ConversationHandler): ein Knopf startet einen Agenten am Router vorbei; die naechste Text-Nachricht dieses Chats
-- bekommt den Router-Hinweis followup_agent (einmalig, TTL beim Lesen). Eine Zeile je Chat, ein neuer Knopf
-- ueberschreibt (last write wins). Schreiber agent.fn_set_dispatch_followup, Leser+Loescher agent.fn_take_dispatch_followup.
-- Bei uns anders: einmalig statt bis zum Handoff (ab dem ersten gerouteten Folge-Turn traegt das Router-Gedaechtnis die
-- Sticky-Regel) und je Chat statt (chat, user) (nur Privatchats).
CREATE TABLE IF NOT EXISTS agent.dispatch_followup (
    chat_id text PRIMARY KEY CHECK (chat_id ~ '^[0-9]{1,18}$'),
    agent   text NOT NULL CHECK (agent ~ '^agent\.[a-z][a-z0-9_]*$'),
    set_at  timestamptz NOT NULL DEFAULT now()
);

-- Uebergabe Berater -> Buchhalter (Task-Lebenszyklus nach A2A; Uebergabe ueber einen
-- deterministischen Knopf statt Agent->Agent). Was der Nutzer in einem Plan-Abschnitt vereinbart hat
-- und gebucht werden muss (Sparziel, Sparplan, Dauerauftrag ...), legt agent.fn_advisor_save_section mit dem Abschnitt
-- an (hinter der Abschnitts-Karte); der Knopf [Jetzt eintragen] (core.fn_handle_handoff_cb) beansprucht die Aufgaben,
-- der Buchhalter fuehrt sie einzeln hinter seinen normalen Karten aus.
-- Lebenszyklus (Uebergaenge erzwingt agent.fn_handoff_tasks_final_guard): open -> working (Claim, claimed_at; nach der TTL
-- advisor.handoff_claim_ttl_minutes neu beanspruchbar; Fehler oder "ueberspringen" -> zurueck auf open) -> done | cancelled.
-- deferred = vereinbart, so noch nicht eintragbar (blocked_code): eigener Nicht-Endzustand statt open mit Grund, weil jeder
-- Leser open/working zaehlt und ein blockierter Punkt nie als eintragbar gelten darf. deferred -> working (Korrektur-Schritt)
-- oder cancelled. Endzustaende sind unveraenderlich; eine Korrektur ist eine neue Aufgabe mit follows_task_id. open verfaellt nie.
-- planned = in einem Entwurf neben einem gueltigen Plan vereinbart: bis zum Veroeffentlichen zaehlt nur der gueltige Plan. Eigener
-- Zustand statt eines Filters, weil jeder Leser open/working/deferred abfragt und planned so von selbst uebersieht. Der Publish macht
-- daraus open bzw. deferred (blocked_code steht schon daran) und schliesst, was replaced_by_plan_id als ersetzt markiert.
-- package = Lifecycle-/Purge-Owner (fn_pkg_purge_data), domain = fachliche Plan-Domain; das Ziel-Agent loest der Build
-- aus dem Manifest (advisors.<domain>.handoff_agent), keine Agenten-Spalte. person_id = die Person, die zugestimmt hat
-- (aus der chat_id, nie LLM); Personen-FK in agent.persons_init.sql (laeuft nach diesem Init).
-- kind = grobe Art fuer den Buchhalter (Validierung der Werte bleibt allein der Probelauf der Ziel-fn), payload = die
-- rohen Nutzerwerte, text = der Alltags-Satz fuer Karte und Uebersicht (Gespraechssprache, nie uebersetzt).
-- Schreiber: agent.fn_advisor_save_section (anlegen/ersetzen), core.fn_handle_handoff_cb + core.fn_release_handoff_tasks
-- (Claim), core.fn_defer_handoff_task (zurueckstellen), core.fn_complete_handoff_task / core.fn_cancel_handoff_task
-- (Endzustand), core.fn_reopen_handoff_task + agent.fn_record_handoff_correction (Folge-Aufgabe mit follows_task_id).
-- Frei-SQL (core_ro) gesperrt: Deny-Liste util_create_core_ro.
CREATE TABLE IF NOT EXISTS agent.handoff_tasks (
    id          serial PRIMARY KEY,
    domain      text NOT NULL CHECK (btrim(domain) <> ''),
    package     text NOT NULL CHECK (package ~ '^[a-z][a-z0-9_]*$'),
    person_id   text NOT NULL,
    section_key text NOT NULL CHECK (btrim(section_key) <> ''),
    kind        text NOT NULL CHECK (kind IN ('savings_goal', 'savings_plan', 'recurring_payment', 'recurring_transfer', 'other')),
    payload     jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
    text        text NOT NULL CHECK (btrim(text) <> '' AND length(text) <= 300),
    status      text NOT NULL DEFAULT 'open' CHECK (status IN ('planned', 'open', 'working', 'deferred', 'done', 'cancelled')),
    claimed_at  timestamptz,                -- Provenienz des Claims (Ausnahme (c)): wann [Jetzt eintragen] die Aufgabe beanspruchte
    created_at  timestamptz NOT NULL DEFAULT now(),
    closed_at   timestamptz,                -- Provenienz des Endzustands (Ausnahme (c))
    CONSTRAINT handoff_tasks_claim_check  CHECK (status <> 'working' OR claimed_at IS NOT NULL),
    CONSTRAINT handoff_tasks_closed_check CHECK ((status IN ('done', 'cancelled')) = (closed_at IS NOT NULL))
);
-- topic = das Thema des Abschnitts, in dem die Aufgabe vereinbart wurde (NULL = Abschnitt ohne Themen oder vor den Themen);
-- ein Themen-Save ersetzt die offenen Aufgaben seines Themas plus die themenlosen des Abschnitts (agent.fn_advisor_save_section).
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS topic text;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_topic_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_topic_check
            CHECK (topic IS NULL OR (btrim(topic) <> '' AND length(topic) <= 60));
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS handoff_tasks_open_idx ON agent.handoff_tasks (domain, person_id, status);
-- Stempel der letzten Aenderung (Ausnahme (c)): core.fn_plan_rollout_claim erkennt daran, ob ein Lauf an diesem Plan gearbeitet hat.
-- Zurueckstellen und Ueberspringen hinterlassen sonst keinen Zeitpunkt (claimed_at gehoert der Runde).
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
DROP TRIGGER IF EXISTS trg_handoff_tasks_touch ON agent.handoff_tasks;
CREATE TRIGGER trg_handoff_tasks_touch
    BEFORE UPDATE ON agent.handoff_tasks
    FOR EACH ROW EXECUTE FUNCTION agent.touch_updated_at();
-- why          = ein Satz, warum der Eintrag vereinbart wurde (Kartenzeile); vom Berater beim Vereinbaren.
-- wanted       = das beim Vereinbaren gepruefte Soll: ein fertiger Aufruf {tool, input} oder eine Liste davon (Vorpruefung
--                core.advisors.handoff_check_fn); nach dem Anlegen unveraenderlich (Trigger). Provenienz (Ausnahme (c)):
--                der Unterschied Soll gegen Ist wird nie gespeichert, sondern je Lesen abgeleitet (handoff_diff_fn).
-- entered_refs = welche Sachen der Abschluss angelegt oder geaendert hat [{type, id}], von der DB beim Abschluss
--                geschrieben (core.fn_complete_handoff_task), bei weiteren Teilen derselben Runde nur angehaengt.
--                Provenienz (Ausnahme (c)), nicht ableitbar.
-- blocked_code = warum deferred, bei planned: warum es beim Veroeffentlichen deferred wird (fester Schluessel aus der Liste des Pakets, Text <pkg>.handoff.blocked.<code>).
-- open_point_id = offener Punkt des Themas, der beim Eintragen bewusst offen bleibt (Rest; Id aus interview_state).
-- follows_task_id = die abgeschlossene Aufgabe, die diese korrigiert oder nachholt.
-- close_reason = wie der Endzustand entstand: entered (Werkzeug), done_elsewhere (schon im System), dropped (bewusst
--                gestrichen). NULL nur bei Altbestand vor dieser Spalte; das Ersatzweg-Register nimmt ihn deshalb als 'legacy'.
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS why text;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS wanted jsonb;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS entered_refs jsonb;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS blocked_code text;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS open_point_id int;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS follows_task_id int REFERENCES agent.handoff_tasks(id) ON DELETE SET NULL;
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS close_reason text;
-- replaced_by_plan_id = der Entwurf, der diese Vormerkung des gueltigen Plans ersetzt oder streicht; sie bleibt bis zu dessen
-- Veroeffentlichen eintragbar.
ALTER TABLE agent.handoff_tasks ADD COLUMN IF NOT EXISTS replaced_by_plan_id int REFERENCES agent.advisor_plans(id) ON DELETE SET NULL;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_why_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_why_check
            CHECK (why IS NULL OR (btrim(why) <> '' AND length(why) <= 160));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_wanted_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_wanted_check
            CHECK (wanted IS NULL OR jsonb_typeof(wanted) IN ('object', 'array'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_entered_refs_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_entered_refs_check
            CHECK (entered_refs IS NULL OR (jsonb_typeof(entered_refs) = 'array' AND status = 'done'
                   AND NOT jsonb_path_exists(entered_refs, '$[*] ? (@.type() != "object" || !(exists(@.type) && exists(@.id)))')));
    END IF;
    -- Bestand traegt beide CHECKs noch ohne planned: ersetzen statt nur anlegen
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_status_check' AND pg_get_constraintdef(oid) LIKE '%planned%') THEN
        ALTER TABLE agent.handoff_tasks DROP CONSTRAINT IF EXISTS handoff_tasks_status_check;
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_status_check
            CHECK (status IN ('planned', 'open', 'working', 'deferred', 'done', 'cancelled'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_blocked_check' AND pg_get_constraintdef(oid) LIKE '%planned%') THEN
        ALTER TABLE agent.handoff_tasks DROP CONSTRAINT IF EXISTS handoff_tasks_blocked_check;
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_blocked_check
            CHECK ((status <> 'deferred' OR blocked_code IS NOT NULL)
                   AND (blocked_code IS NULL OR (status IN ('deferred', 'planned') AND blocked_code ~ '^[a-z][a-z0-9_]{1,40}$')));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_open_point_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_open_point_check
            CHECK (open_point_id IS NULL OR open_point_id > 0);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_close_reason_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_close_reason_check
            CHECK (close_reason IS NULL
                   OR (close_reason IN ('entered', 'done_elsewhere') AND status = 'done')
                   OR (close_reason = 'dropped' AND status = 'cancelled'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'handoff_tasks_follows_check') THEN
        ALTER TABLE agent.handoff_tasks ADD CONSTRAINT handoff_tasks_follows_check
            CHECK (follows_task_id IS NULL OR follows_task_id <> id);
    END IF;
END $$;
-- Je abgeschlossener Aufgabe hoechstens eine Korrektur (zwei Tipps auf das Nachhol-Angebot legten sonst zwei an).
CREATE UNIQUE INDEX IF NOT EXISTS handoff_tasks_follows_uq ON agent.handoff_tasks (follows_task_id) WHERE follows_task_id IS NOT NULL;

-- Uebergangs-Gesetz (A2A: abgeschlossene Aufgaben starten nicht neu). Erlaubt: open -> working|deferred|done|cancelled,
-- working -> open|deferred|done|cancelled, deferred -> working|cancelled, planned -> open|deferred|cancelled (Publish), open|deferred ->
-- planned (nur beim Auffuellen eines alten Entwurfs, agent.fn_advisor_fill_draft). wanted aendert sich nie, ausser einmal von NULL auf den
-- Aufruf der Vorpruefung beim Nachholen (deferred -> working; beim Vereinbaren gab es noch keinen). Ein Endzustand aendert
-- sich nicht mehr, ausser Provenienz-Folgen: entered_refs eines done wird angehaengt (weiterer Teil derselben Runde),
-- follows_task_id und replaced_by_plan_id fallen auf NULL (ON DELETE SET NULL der Vorgaenger-Aufgabe bzw. des Plans). DELETE bleibt erlaubt (Purge, E2E).
CREATE OR REPLACE FUNCTION agent.fn_handoff_tasks_final_guard()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.wanted IS DISTINCT FROM OLD.wanted
       AND NOT (OLD.wanted IS NULL AND OLD.status = 'deferred' AND NEW.status = 'working') THEN
        RAISE EXCEPTION 'agent.handoff_tasks: wanted of task % is fixed once agreed', OLD.id;
    END IF;
    IF OLD.status IN ('done', 'cancelled') THEN
        IF (to_jsonb(NEW) - 'entered_refs' - 'follows_task_id' - 'replaced_by_plan_id')
               = (to_jsonb(OLD) - 'entered_refs' - 'follows_task_id' - 'replaced_by_plan_id')
           AND (NEW.replaced_by_plan_id IS NOT DISTINCT FROM OLD.replaced_by_plan_id OR NEW.replaced_by_plan_id IS NULL)
           AND (NEW.follows_task_id IS NOT DISTINCT FROM OLD.follows_task_id OR NEW.follows_task_id IS NULL)
           AND (NEW.entered_refs IS NOT DISTINCT FROM OLD.entered_refs
                OR (OLD.status = 'done' AND NEW.entered_refs @> COALESCE(OLD.entered_refs, '[]'::jsonb))) THEN
            RETURN NEW;
        END IF;
        RAISE EXCEPTION 'agent.handoff_tasks: task % is % and can no longer change', OLD.id, OLD.status;
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
           (OLD.status = 'planned' AND NEW.status IN ('open', 'deferred', 'cancelled'))
        OR (OLD.status = 'open' AND NEW.status IN ('planned', 'working', 'deferred', 'done', 'cancelled'))
        OR (OLD.status = 'working' AND NEW.status IN ('open', 'deferred', 'done', 'cancelled'))
        OR (OLD.status = 'deferred' AND NEW.status IN ('planned', 'working', 'cancelled'))) THEN
        RAISE EXCEPTION 'agent.handoff_tasks: task % cannot go from % to %', OLD.id, OLD.status, NEW.status;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_handoff_tasks_final ON agent.handoff_tasks;
CREATE TRIGGER trg_handoff_tasks_final
    BEFORE UPDATE ON agent.handoff_tasks
    FOR EACH ROW EXECUTE FUNCTION agent.fn_handoff_tasks_final_guard();

-- ============================================================
-- Lesezugriff auf advisor_plans (Paket-Isolation): advisor_plans liegt in `agent`
-- (Shared-Infra fuer weitere Berater). Der Advisor-Agent laeuft unter der
-- engen Paket-Leserolle finance_ro (schema-scoped auf finance) → er erreicht agent.advisor_plans
-- nicht direkt, sondern nur ueber die publizierte SECURITY-DEFINER-Read-fn
-- core.fn_advisor_read_plan(text) (EXECUTE-GRANT in core.fn_provision_package_roles). Darum hier
-- kein direkter GRANT SELECT … TO finance_ro. core_ro liest
-- advisor_plans nicht (nicht auf der Erlaubnisliste in util_create_core_ro); die RLS unten bleibt als zweiter
-- Riegel fuer die Personen-Plaene stehen; den Schreibpfad faehrt der Owner (fn_advisor_save_section/publish_plan);
-- die Core-Advisor-Engine (core.fn_advisor_hint_due via core.fn_advisor_review_evaluate,
-- der Zeitplan core.review via core.fn_advisor_review_read) liest den Plan ueber das DEFINER-Fenster.
-- ============================================================

-- Row-Level-Security ("strikt privat"): Personen-Plaene (person_id NOT NULL, per_user-
-- Domaenen wie career) sind fuer den Frei-SQL-Pfad core_ro unsichtbar; die Person liest ihren Plan nur ueber das
-- gebundene Fenster core.fn_advisor_read_plan. Muster + Begruendung (current_user statt TO core_ro, Owner/DEFINER
-- umgehen RLS, VIEW-Falle) wie agent.core_contexts in agent.core_init.sql.
ALTER TABLE agent.advisor_plans ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS advisor_plans_all ON agent.advisor_plans;
CREATE POLICY advisor_plans_all ON agent.advisor_plans USING (TRUE) WITH CHECK (TRUE);
DROP POLICY IF EXISTS advisor_plans_ro_household_only ON agent.advisor_plans;
CREATE POLICY advisor_plans_ro_household_only ON agent.advisor_plans AS RESTRICTIVE FOR SELECT
    USING (current_user NOT IN ('core_ro', 'core_ro_eval') OR person_id IS NULL);
