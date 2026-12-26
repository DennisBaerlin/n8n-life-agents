-- ============================================================
-- estate.v_register_gaps (Gap-View — offene Feld-/Zeilen-Luecken der estate-Register)
--   Eine Zeile = ein konkreter, handlungsfaehiger Gap:
--     * provider_contract: death_action NULL (Todesfall-Aktion nicht entschieden)
--     * digital_account:   desired_action NULL (Todesfall-Aktion nicht entschieden)
--     * digital_account:   Schluesselkonto ohne access_path (im Ereignisfall gatet das
--                          E-Mail-Konto alle Resets — ohne Zugangs-Fundort kritisch)
--     * person_record:     Erwachsener ohne ein einziges Stammdaten-Feld (Zeile fehlt oder ist leer: eine
--                          leere Zeile vom Review-Stempel schliesst die Luecke nicht still)
--     * funeral_preferences: Erwachsener ohne Bestattungswunsch (Zeile fehlt oder Art/Vorsorge/Wuensche alle leer)
--   gap_code = stabiler Code; die Anzeige rendert estate.gap.<code> in der Sprache des Lesers
--   (fn_render_register_body). gap = englischer Modelltext (Sprachpolitik: der estate_ro-Frei-SQL-Leser ist das LLM).
--   Personen-Zeilen-Gaps nur fuer Erwachsene (owner|partner), nicht fuer Verstorbene (Todesfall open|completed — wie
--   v_directive_gaps). Offene Aktionen an Vertraegen/Konten Verstorbener bleiben: sie sind im Ereignisfall zu entscheiden.
--   Personen-Quelle = core.fn_household_persons() (View laeuft mit Owner-Rechten). person_id = owner_person_id der
--   Register-Zeile (provider_contract/digital_account) bzw. die Haushaltsperson (person_record/funeral_preferences).
--   Konsumiert von estate.fn_gap_report + estate_ro (Frei-SQL).
-- ============================================================
DROP VIEW IF EXISTS estate.v_register_gaps CASCADE;
CREATE VIEW estate.v_register_gaps AS
WITH living_adults AS (
    SELECT hp.person_id, hp.full_name
      FROM core.fn_household_persons() hp
     WHERE hp.role IN ('owner', 'partner')
       AND NOT EXISTS (SELECT 1 FROM estate.cases dc
                        WHERE dc.subject_person_id = hp.person_id AND dc.case_type = 'death' AND dc.status IN ('open', 'completed'))
)
SELECT 'provider_contract'::text AS area,
       c.id                      AS ref_id,
       c.owner_person_id         AS person_id,
       c.provider                AS item,
       'Death action OPEN (cancel/transfer/keep not decided)'::text AS gap,
       'death_action_open'::text AS gap_code
FROM estate.provider_contracts c
WHERE c.death_action IS NULL
UNION ALL
SELECT 'digital_account', a.id, a.owner_person_id, a.provider,
       'Death action OPEN (delete/memorialize/transfer/keep not decided)', 'digital_action_open'
FROM estate.digital_accounts a
WHERE a.desired_action IS NULL
UNION ALL
SELECT 'digital_account', a.id, a.owner_person_id, a.provider,
       'KEY ACCOUNT without access location (access_path) - in an event it gates every reset', 'key_account_no_access'
FROM estate.digital_accounts a
WHERE a.is_key_account AND a.access_path IS NULL
UNION ALL
SELECT 'person_record', NULL::bigint, hp.person_id, hp.full_name,
       'Official records missing entirely (tax ID, pension insurance no., health insurer, certificates location)',
       'person_record_missing'
FROM living_adults hp
-- nach Inhalt, nicht Zeilen-Existenz: fn_confirm_review legt fuer den Review-Stempel auch eine leere Zeile an
WHERE NOT EXISTS (SELECT 1 FROM estate.person_records pr WHERE pr.person_id = hp.person_id
                    AND coalesce(pr.tax_id, pr.pension_insurance_no, pr.health_insurance_type, pr.health_insurance_name,
                                 pr.health_insurance_no, pr.employer, pr.certificates_location) IS NOT NULL)
UNION ALL
SELECT 'funeral_preferences', NULL::bigint, hp.person_id, hp.full_name,
       'Funeral wishes not recorded (prepaid funeral contract unclear)', 'funeral_missing'
FROM living_adults hp
WHERE NOT EXISTS (SELECT 1 FROM estate.funeral_preferences f WHERE f.person_id = hp.person_id
                    AND (f.burial_type IS NOT NULL OR f.has_prepaid_contract IS NOT NULL OR f.wishes IS NOT NULL));
