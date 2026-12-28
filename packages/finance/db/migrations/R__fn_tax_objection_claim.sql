-- ============================================================
-- finance.fn_tax_objection_claim (WRITE, Latch) -- die heutigen Erinnerungen an das Ende einer Einspruchsfrist, einmal je Bescheid
--   Faellig ist ein Steuer- oder Vorauszahlungsbescheid, dessen Frist (finance.tax_assessment_overview.objection_deadline) in
--   [p_on, p_on + finance.tax_objection_notice_days] endet: ein ausgefallener Lauf wird bis zum letzten Tag nachgeholt. Nie ein
--   ersetzter Bescheid, nie am Tag des Einlesens (die Karte nannte die Frist gerade).
--   Nur an den Owner. Abgeschaltet (core.fn_reminder_allowed('remind_tax_objection')) oder Owner ohne Telegram-Kopplung -> [] ohne
--   Budget und Merker. Budget Slot 'tax_objection' deadline: weder Tagesgrenze noch Pause halten eine gesetzliche Frist auf.
--   Merker core.notification_state Quelle 'finance:tax_objection', Key = Bescheid-id, mit Frist 30 Minuten: erst nach dem Senden
--   schreibt ihn core.fn_notify_commit fest, sonst kommt die Nachricht am naechsten Tag. Merker aelter als 400 Tage werden geloescht.
--   Eingabe: p_on (Stichtag, default heute).
--   Rueckgabe: jsonb-Array, je Frist-Tag eine Nachricht (ein Brief traegt oft beide Bescheide): [{chat_id (Owner), deadline,
--   assessment_ids[], msg: Katalog-Struktur (Titel, je Bescheid eine Zeile, Fusszeile)}].
--   Tests: tests/db/finance/test_fn_tax_objection_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_objection_claim(p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    -- clone-lint: ok nur Variablen und Einstieg nach dem Vorbild fn_loan_end_morning, die gemeinsame Logik liegt in fn_owner_reminder_chat
    c_src  CONSTANT text := 'finance:tax_objection';
    v_chat bigint;
    v_room boolean;
    v_hits jsonb := '[]'::jsonb;
    v_item record;
BEGIN
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    v_chat := finance.fn_owner_reminder_chat('remind_tax_objection');
    IF v_chat IS NULL THEN RETURN v_hits; END IF;
    FOR v_item IN
        SELECT o.id, o.kind, o.tax_year, o.assessment_date, o.objection_deadline,
               CASE WHEN t.person_id IS NOT NULL THEN split_part(o.person, ' ', 1) END AS name
          FROM finance.tax_assessment_overview o JOIN finance.tax_assessments t ON t.id = o.id
         WHERE NOT o.superseded AND core.fn_today(t.created_at) < p_on
           AND o.objection_deadline BETWEEN p_on
               AND p_on + core.fn_config_require('finance', 'finance', 'tax_objection_notice_days')::int
         ORDER BY o.objection_deadline, o.id
    LOOP
        CONTINUE WHEN core.fn_notify_told(c_src, v_item.id::text);
        v_room := COALESCE(v_room, core.fn_proactive_claim(NULL, 'tax_objection', 'deadline'));
        EXIT WHEN NOT v_room;
        IF core.fn_should_notify(c_src, v_item.id::text, interval '30 minutes') THEN
            v_hits := v_hits || jsonb_build_object('id', v_item.id, 'deadline', v_item.objection_deadline, 'line', jsonb_build_object(
                'kind', 'tpl',
                'value', CASE WHEN v_item.kind = 'income_tax' AND v_item.name IS NULL THEN 'finance.dialog.tax_objection_income_tax'
                              WHEN v_item.kind = 'income_tax' THEN 'finance.dialog.tax_objection_income_tax_person'
                              WHEN v_item.name IS NULL THEN 'finance.dialog.tax_objection_prepayment'
                              ELSE 'finance.dialog.tax_objection_prepayment_person' END,
                'params', jsonb_strip_nulls(jsonb_build_object('year', v_item.tax_year::text, 'name', v_item.name,
                    'date', jsonb_build_object('kind', 'date', 'value', v_item.assessment_date)))));
        END IF;
    END LOOP;
    RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('chat_id', v_chat, 'deadline', q.deadline, 'assessment_ids', q.ids, 'msg',
                       jsonb_build_array(jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.tax_objection_title', 'params',
                           jsonb_build_object('date', jsonb_build_object('kind', 'date', 'value', q.deadline))))
                       || q.lines
                       || jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.tax_objection_footer', 'params', '{}'::jsonb))
                   ORDER BY q.deadline), '[]'::jsonb)
            FROM (SELECT h->>'deadline' AS deadline, jsonb_agg(h->'id' ORDER BY n) AS ids, jsonb_agg(h->'line' ORDER BY n) AS lines
                  FROM jsonb_array_elements(v_hits) WITH ORDINALITY AS k(h, n) GROUP BY 1) q);
END $$;
