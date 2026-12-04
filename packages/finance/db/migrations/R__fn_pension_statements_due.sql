-- ============================================================
-- fn_pension_statements_due (READ, STABLE) -- welche Renteninformation faellig ist (Erinnerung)
--   Aktive gesetzliche/betriebliche Renten, deren juengste Renteninformation aelter als 13 Monate ist (stale) -- dieselbe
--   Regel wie finance.fn_pension_outlook (eine Adresse). Ohne Information (never) nur die gesetzliche Rente: die DRV
--   schickt sie jaehrlich, viele Arbeitgeber eine bAV-Standmitteilung dagegen nicht (sonst kaeme jeden Monat eine
--   nicht abschaltbare bAV-Zeile). Konsument: finance.fn_docs_due_message (Inhalt fuer
--   agent.finance.cron_remind_pension_statement und den Knopf docs:text:pensions; finance_ro, kein LLM).
--   Eingabe: keine.
--   Rueckgabe: jsonb-Array (leer = '[]'): [{pension_id, pension_type, name, owner, owner_person_id, last_statement_date | null,
--   never}]. pension_id und pension_type: Zeilen-Schluessel bzw. Zeichen fuer fn_docs_due_message.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_pension_statements_due()
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'pension_id', (e->>'pension_id')::int, 'pension_type', e->>'pension_type',
               'name', e->>'name', 'owner', e->>'owner', 'owner_person_id', e->>'owner_person_id',
               'last_statement_date', e->'statement_date', 'never', (e->>'never')::boolean)), '[]'::jsonb)
    FROM jsonb_array_elements(finance.fn_pension_outlook('{"with_ids": true}'::jsonb)->'pensions') e
    WHERE (e->>'pension_type' = 'statutory' AND (e->>'never')::boolean)
       OR (e->>'pension_type' IN ('statutory', 'occupational') AND COALESCE((e->>'stale')::boolean, false));
$$;
