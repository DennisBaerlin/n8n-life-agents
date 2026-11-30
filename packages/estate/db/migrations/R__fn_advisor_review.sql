-- ============================================================
-- estate.fn_advisor_review (READ)
--   Review-fn der Nachlass-/Vorsorge-Domaene (Jahres-Review) im generischen Engine-Vertrag
--   fn(text,text,jsonb)->jsonb { alerts:[…] }: der Core-Wrapper core.fn_advisor_review_evaluate
--   dispatcht hierher (Registry core.advisors, domain 'estate') und latcht je alert ueber metric_key
--   (geteilte core.notification_state, source='advisor:estate').
--   Jeder alert traegt 'msg' = [tpl…] (Textkatalog, estate.advisor.*-Keys + typisierte Werte); der estate-eigene
--   cron_review_register rendert nur diese Struktur.
--   Bewusst kein digest: estate hat own_review_cron, der geteilte Quartals-Cron (der allein digests sendet) faechert
--   estate nicht; die Register-Luecken zeigt estate_overview (fn_render_register_body).
--
--   Eingabe: p_domain, p_person_id, p_observations werden ignoriert (uniforme Plugin-Signatur, Praezedenz
--   finance). estate ist Haushalt, nicht per_user wie career: estate_overview traegt keine
--   core.context_scopes-Zeile -> agent.fn_context_persons('estate_overview') ist leer -> der Eval-Cron
--   faechert household (person_id NULL). Delta zu career: statt eines Plan-Sidecars sind die Register-Tabellen
--   die Wahrheit; die Luecken rechnet estate.fn_gap_report() (doppel-guardet).
--   Config: advisor.estate_review_days (core.fn_config_require, fehlt die Zeile: config_missing).
--
--   Metriken (alle latch-faehig ueber metric_key):
--     (A) Staleness je Erwachsenem: person_records.last_reviewed_at aelter als advisor.estate_review_days
--         -> ein Alert je ueberfaelligem Erwachsenen (metric_key review_staleness:<pid>).
--         fn_confirm_review re-armt (stempelt last_reviewed_at -> Alert faellt aus dem Set ->
--         Reconcile-GC loescht den Latch). Grenze: NULL last_reviewed_at (nie bestaetigt) feuert nicht —
--         es gibt keine gerissene Frist-Basis; die Register-Luecke (missing person_record) deckt
--         Unvollstaendigkeit ab. Erst-Confirm startet die jaehrliche Re-Arm-Schleife.
--     (B) Fehlende Vorsorge-Dokumente je Erwachsenem (estate.v_directive_gaps, essential+recommended;
--         Haushalts-Urkunde deckt beide Partner) -> ein Alert je Erwachsenem mit ≥1 Luecke (metric_key
--         directive_gaps:<pid>), ruhig: feuert beim Auftauchen, re-armt per Person bei 0 Luecken.
--         Kind + situational nie (die View filtert).
--     (C) finance-Nachlass-Feld-Gaps guarded: estate.fn_gap_report().finance.gaps (policy_number/beneficiary/
--         claim_deadline_hours je Police, ownership/has_transmortal_poa je Konto) -> ein Singleton-Alert
--         finance_gaps. Doppel-guardet in fn_gap_report (fn_package_active('finance') + to_regprocedure
--         je Call-Site) -> finance absent/nicht lesbar => gaps=[] => kein Alert (graceful, kein Crash).
--   Digest (ungelatcht): strukturierte Zaehler (adults_total/reviews_recorded/stale_review_count/
--     directive_gap_count/register_gap_count/finance_gap_count/finance_status) + 'lines' (Zeilen-Struktur).
--
--   Darf nie RAISEn: der geteilte Drift-Cron wertet alle Advisor in einer materialisierten CTE aus,
--   eine Exception hier kippt auch den finance-/career-Lauf. Alle Datums-/Cast-Pfade defensiv geguarded.
--   Der Core-Wrapper faengt nur eine fehlende fn ab, nicht ein RAISE innerhalb.
--
--   Rollen-Pfad: aufgerufen vom Core-Wrapper unter dem Haupt-RW-Credential (Owner/DDL) -> erreicht estate.*
--   + core.fn_household_persons()/fn_config_require() (DEFINER-Fenster) + finance.* (via fn_gap_report, guarded).
--   estate.-qualifiziert (der Wrapper pinnt nur pg_catalog -> alles schema-qualifiziert). STABLE/INVOKER.
--   Rueckgabe jsonb: { ok:true, alerts:[{metric_key,kind,label,value,target?,msg}] }.
--   Alerts nur, wenn mind. ein estate.onboarding_state-Abschnitt completed ist ("erst einladen, dann mahnen").
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_advisor_review(p_domain text, p_person_id text DEFAULT NULL, p_observations jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_alerts       jsonb := '[]'::jsonb;
    v_stale_days   numeric;
    v_report       jsonb;
    v_fin_gaps     jsonb;
    v_fin_count    int;
    v_fin_items    text;
    r              record;
BEGIN
    v_stale_days := core.fn_config_require('estate', 'advisor', 'estate_review_days')::numeric;

    -- Eine Gap-Quelle (doppel-guardet): Vorsorge-Dokumente, Register-Feld-Luecken, finance-Nachlass-Felder.
    v_report     := estate.fn_gap_report();
    v_fin_gaps   := COALESCE(v_report->'finance'->'gaps', '[]'::jsonb);
    v_fin_count  := jsonb_array_length(v_fin_gaps);

    -- ---------- (A) Staleness je Erwachsenem (Register jaehrlich bestaetigen) ----------
    -- Nur nicht-NULL last_reviewed_at, das die Frist reisst; NULL = nie bestaetigt -> keine Staleness (die
    -- Register-Luecke deckt Unvollstaendigkeit). Erwachsene ueber das DEFINER-Fenster core.fn_household_persons().
    FOR r IN
        SELECT hp.person_id, hp.full_name,
               (current_date - pr.last_reviewed_at::date) AS age_days
        FROM core.fn_household_persons() hp
        JOIN estate.person_records pr ON pr.person_id = hp.person_id
        WHERE hp.role IN ('owner', 'partner')
          AND pr.last_reviewed_at IS NOT NULL
          AND (current_date - pr.last_reviewed_at::date) > v_stale_days
    LOOP
        v_alerts := v_alerts || core.fn_staleness_alert(
            'review_staleness:' || r.person_id, 'review_staleness', r.age_days, v_stale_days,
            jsonb_build_array(core.fn_ui_tpl('estate.advisor.review_stale', jsonb_build_object(
                'name', COALESCE(r.full_name, r.person_id), 'days', core.fn_ui_num(r.age_days),
                'threshold', core.fn_ui_num(v_stale_days)))));
    END LOOP;

    -- ---------- (B) Fehlende Vorsorge-Dokumente je Erwachsenem (aus v_directive_gaps) ----------
    -- Ein singleton-Alert je Erwachsenem (ruhig: feuert beim Auftauchen, re-armt per Person bei
    -- 0 Luecken). Der Text nennt die essenziellen Fehlstellen zuerst. Kind + situational filtert die View.
    FOR r IN
        SELECT g.person_id,
               max(g.full_name) AS full_name,
               count(*) AS gap_count,
               count(*) FILTER (WHERE g.recommendation = 'essential') AS essential_count,
               string_agg(g.label, ', ' ORDER BY g.label) FILTER (WHERE g.recommendation = 'essential') AS essential_labels
        FROM estate.v_directive_gaps g
        GROUP BY g.person_id
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'directive_gaps:' || r.person_id,
            'kind',       'directive_gap',
            'label',      'directive_gaps',
            'value',      r.gap_count,
            -- essential_labels = directive_types.label (gespeicherte Daten, deutsche Rechtsbegriffe bleiben deutsch)
            'msg',        jsonb_build_array(core.fn_ui_tpl(
                              CASE WHEN r.essential_count > 0 THEN 'estate.advisor.directive_gaps_essential'
                                   ELSE 'estate.advisor.directive_gaps' END,
                              jsonb_build_object('name', COALESCE(r.full_name, r.person_id),
                                                 'count', core.fn_ui_num(r.gap_count), 'labels', r.essential_labels))));
    END LOOP;

    -- ---------- (C) finance-Nachlass-Feld-Gaps (guarded via fn_gap_report) ----------
    -- Singleton-Alert: die konkreten Felder leben bei finance (Grenzregel) und werden dort nachgetragen ->
    -- ein Sammel-Nudge statt per-Feld-Laerm. Guard sitzt in fn_gap_report (Paket absent/nicht lesbar -> []).
    IF v_fin_count > 0 THEN
        SELECT string_agg(g->>'item', ', ') INTO v_fin_items
        FROM jsonb_array_elements(v_fin_gaps) g;
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'finance_gaps',
            'kind',       'finance_gap',
            'label',      'finance_gaps',
            'value',      v_fin_count,
            'msg',        jsonb_build_array(core.fn_ui_tpl('estate.advisor.finance_gaps', jsonb_build_object(
                              'count', core.fn_ui_num(v_fin_count), 'items', v_fin_items))));
    END IF;

    -- "Erst einladen, dann mahnen": solange kein estate-Onboarding-Abschnitt
    -- 'completed' ist, mahnt der Review nicht (die Nachfass-Karte core.fn_onboarding_nudges_due laedt zum Einrichten
    -- ein). Nur 'skipped' = "nicht jetzt" -> ebenfalls still. Leere alerts -> der Engine-Reconcile raeumt alte Latches,
    -- nach dem Start feuern die Luecken einmal als neu.
    IF NOT EXISTS (SELECT 1 FROM estate.onboarding_state WHERE status = 'completed') THEN
        v_alerts := '[]'::jsonb;
    END IF;

    RETURN jsonb_build_object('ok', true, 'alerts', v_alerts);
END;
$$;
