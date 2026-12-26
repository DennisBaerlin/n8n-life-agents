-- tests/db/estate/test_fn_render_register_body.sql
-- Der geteilte Register-Body. Prueft die DRY-Garantie
-- (Overview == fn_render_register_body(false), also kein Sektions-Duplikat -> drift-frei), die
-- Maskierung am Body-Level (p_mask true/false) und die System-Steckbrief-Sektion. Self-contained.
BEGIN;

DO $$
DECLARE
  v_overview TEXT;
  v_body     TEXT;
  v_masked   TEXT;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES
    ('erika', 'Erika Beispiel', 'owner')
  ON CONFLICT (person_id) DO NOTHING;

  INSERT INTO estate.person_records (person_id, tax_id, pension_insurance_no)
  VALUES ('erika', '12345678901', '12345678A123');
  INSERT INTO estate.system_profile (scope, backup_key_location)
  VALUES ('household', 'Umschlag im Tresor');

  -- ---------- TEST 1: Wrapper-Identitaet (Overview == register_body(false)) = DRY-Garantie ----------
  v_overview := estate.fn_render_estate_overview('estate_overview');
  v_body     := estate.fn_render_register_body(false, 'de');
  IF v_overview IS DISTINCT FROM v_body THEN
    RAISE EXCEPTION 'FAIL [1 Overview != register_body(false) -> Wrapper driftet]'; END IF;
  RAISE NOTICE 'PASS [1] Overview == register_body(false) (kein Sektions-Duplikat)';

  -- ---------- TEST 2: Maskierung am Body-Level (der Binder reicht sie nur durch) ----------
  IF v_body NOT LIKE '%12345678901%' OR v_body NOT LIKE '%12345678A123%' THEN
    RAISE EXCEPTION 'FAIL [2 unmaskierter Body ohne Kennnummern]'; END IF;
  v_masked := estate.fn_render_register_body(true, 'de');
  IF v_masked LIKE '%12345678901%' OR v_masked LIKE '%12345678A123%' THEN
    RAISE EXCEPTION 'FAIL [2 register_body(true) liess Kennnummern durch]'; END IF;
  IF v_masked NOT LIKE '%••••••%' THEN
    RAISE EXCEPTION 'FAIL [2 Masken-Platzhalter fehlt]'; END IF;
  RAISE NOTICE 'PASS [2] p_mask maskiert Steuer-ID/RV-Nr. genau am Body';

  -- ---------- TEST 3: System-Steckbrief-Sektion im geteilten Body ----------
  IF v_body NOT LIKE '%estate.register.system%' OR v_body NOT LIKE '%Umschlag im Tresor%' THEN
    RAISE EXCEPTION 'FAIL [3 System-Steckbrief-Sektion fehlt im Body]'; END IF;
  -- -> erscheint damit auch im Overview (Test 1 == ) und im Binder (test_fn_render_emergency_binder).
  RAISE NOTICE 'PASS [3] System-Steckbrief-Sektion im geteilten Body (Overview + Binder)';
END $$;

-- ---------- Konten im Register: Konto mit Zeichen, Kontoart in der Sprache der lesenden Person (kein Rohwert) ----------
DO $$
DECLARE v_de TEXT; v_en TEXT;
BEGIN
  INSERT INTO core.package_registry (package, status) VALUES ('finance', 'active')
    ON CONFLICT (package) DO UPDATE SET status = 'active';
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('finance.enum.account_type.cash', 'de', 'Konto-Art-DE', 'finance'), ('finance.enum.account_type.cash', 'en', 'account-kind-EN', 'finance')
  ON CONFLICT DO NOTHING;
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji) VALUES ('__rb Giro__', 'cash', 'EUR', 'active', '🐷');
  v_de := estate.fn_render_register_body(false, 'de');
  v_en := estate.fn_render_register_body(false, 'en');
  IF position('🐷 __rb Giro__ (' || core.fn_ui_text('finance.enum.account_type.cash', 'de') IN v_de) = 0 THEN
    RAISE EXCEPTION 'FAIL [Konto de]: Zeile ohne Zeichen oder ohne deutsche Kontoart: %', replace(COALESCE(substring(v_de from position('__rb' in v_de) - 6 for 90), 'Konto fehlt im Register'), E'
', ' | '); END IF;
  IF position('🐷 __rb Giro__ (' || core.fn_ui_text('finance.enum.account_type.cash', 'en') IN v_en) = 0 THEN
    RAISE EXCEPTION 'FAIL [Konto en]: Zeile ohne Zeichen oder ohne englische Kontoart: %', replace(COALESCE(substring(v_en from position('__rb' in v_en) - 6 for 90), 'Konto fehlt im Register'), E'
', ' | '); END IF;
  IF core.fn_ui_text('finance.enum.account_type.cash', 'de') = core.fn_ui_text('finance.enum.account_type.cash', 'en') THEN
    RAISE EXCEPTION 'SETUP Katalog: de und en gleich'; END IF;
  IF v_de LIKE '%__rb Giro__ (cash%' THEN RAISE EXCEPTION 'FAIL [Rohwert]: Kontoart als Rohwert cash'; END IF;
  RAISE NOTICE 'PASS [Konten: Zeichen + Kontoart je Sprache]';
END $$;

-- ---------- Vollstaendig und geschwaerzt: jede neue Angabe in beiden Fassungen (p_mask false/true) ----------
DO $$
DECLARE
  v_full TEXT; v_mask TEXT; v_fail TEXT[] := '{}'; v_sp BIGINT; c RECORD;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('hans', 'Hans Beispiel', 'partner') ON CONFLICT (person_id) DO NOTHING;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('estate.enum.contact_role.notary', 'de', 'ROLLE-NOTAR', 'estate'), ('estate.enum.contract_category.telecom', 'de', 'ART-TELEFON', 'estate'),
    ('estate.enum.contract_action.cancel', 'de', 'AKTION-KUENDIGEN', 'estate'), ('estate.enum.digital_category.email', 'de', 'ART-MAIL', 'estate'),
    ('estate.enum.digital_action.delete', 'de', 'AKTION-LOESCHEN', 'estate'), ('estate.enum.legacy_status.not_configured', 'de', 'NACHLASS-AUS', 'estate'),
    ('estate.enum.storage_kind.bank_deposit_box', 'de', 'ART-SCHLIESSFACH', 'estate'), ('estate.enum.burial_type.seebestattung', 'de', 'ART-SEE', 'estate'),
    ('estate.enum.doc_form.privat', 'de', 'FORM-PRIVAT', 'estate'), ('estate.enum.health_insurance_type.gkv', 'de', 'KV-GESETZLICH', 'estate'),
    ('finance.enum.ownership.joint_or', 'de', 'KONTO-ODER', 'finance'), ('finance.enum.insurance_type.life', 'de', 'POLICE-LEBEN', 'finance')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;

  INSERT INTO estate.storage_places (name, kind, location, notes) VALUES ('Fach Nord', 'bank_deposit_box', 'Filiale Nord', 'NOTIZ-FUNDSTELLE') RETURNING id INTO v_sp;
  INSERT INTO estate.directives (owner_person_id, doc_type, doc_status, form, storage_place_id, location_note, notes)
  VALUES ('hans', 'erbvertrag', 'exists', 'privat', v_sp, 'zweites Regal', 'NOTIZ-DOKUMENT');
  INSERT INTO estate.directives (owner_person_id, doc_type, doc_status, form, registry, location_note, authorized_person)
  VALUES ('hans', 'testament', 'does_not_exist', 'notariell', 'ztr', 'ALTER-ORT', 'ALTER-BEVOLLMAECHTIGTER');
  INSERT INTO estate.provider_contracts (owner_person_id, category, provider, customer_no, contract_no, death_action, notes)
  VALUES ('hans', 'telecom', 'Funkhaus', 'KD-4711', 'VT-0815', 'cancel', 'NOTIZ-VERTRAG');
  INSERT INTO estate.digital_accounts (owner_person_id, category, provider, username, desired_action, legacy_contact_status, notes)
  VALUES ('hans', 'email', 'Mailhaus', 'hans@example.org', 'delete', 'not_configured', 'NOTIZ-DIGITAL');
  INSERT INTO estate.contacts (role, name, address, notes) VALUES ('notary', 'Notariat Linde', 'Lindenweg 1', 'NOTIZ-KONTAKT');
  INSERT INTO estate.special_assets (owner_person_id, asset_type, description, notes) VALUES ('hans', 'pet', 'Katze Mimi', 'NOTIZ-SONDERFALL');
  INSERT INTO estate.funeral_preferences (person_id, burial_type) VALUES ('hans', 'seebestattung');
  -- Kasse ohne Art (gkv/pkv nicht bekannt)
  INSERT INTO estate.person_records (person_id, health_insurance_name, health_insurance_no, notes) VALUES ('hans', 'Kasse Nord', 'K123456789', 'NOTIZ-PERSON');
  UPDATE estate.person_records SET health_insurance_type = 'gkv' WHERE person_id = 'erika';
  UPDATE estate.system_profile SET notes = 'NOTIZ-SYSTEM';
  INSERT INTO finance.accounts (name, account_type, currency, status, account_number, ownership, owner_person_id)
  VALUES ('Konto Hans', 'cash', 'EUR', 'active', 'DE00999', 'joint_or', 'hans');
  INSERT INTO finance.insurances (name, insurance_company, valid_from, insurance_type, policy_number, policyholder_person_id)
  VALUES ('Police Hans', 'Eichenversicherung', CURRENT_DATE, 'life', 'PN-5566', 'hans');

  v_full := estate.fn_render_register_body(false, 'de');
  v_mask := estate.fn_render_register_body(true, 'de');
  FOR c IN SELECT * FROM (VALUES
      -- Text, in der vollen Mappe, in der geschwaerzten
      ('NOTIZ-FUNDSTELLE', true, false), ('NOTIZ-DOKUMENT', true, false), ('NOTIZ-VERTRAG', true, false), ('NOTIZ-DIGITAL', true, false),
      ('NOTIZ-KONTAKT', true, false), ('NOTIZ-SONDERFALL', true, false), ('NOTIZ-PERSON', true, false), ('NOTIZ-SYSTEM', true, false),
      ('Lindenweg 1', true, false), ('zweites Regal', true, false), ('estate.register.location: Fach Nord', true, true),
      ('Police Hans (POLICE-LEBEN, Eichenversicherung, Hans Beispiel)', true, false), ('Police Hans (POLICE-LEBEN, Eichenversicherung)', false, true),
      ('DE00999', true, false), ('K123456789', true, false), ('Kasse Nord', true, true),
      ('KD-4711', true, true), ('VT-0815', true, true), ('PN-5566', true, true), ('hans@example.org', true, true),
      ('ROLLE-NOTAR', true, true), ('ART-TELEFON', true, true), ('AKTION-KUENDIGEN', true, true), ('ART-MAIL', true, true),
      ('AKTION-LOESCHEN', true, true), ('NACHLASS-AUS', true, true), ('ART-SCHLIESSFACH', true, true), ('ART-SEE', true, true),
      ('FORM-PRIVAT', true, true), ('KV-GESETZLICH', true, true), ('KONTO-ODER', true, true),
      -- "gibt es nicht" ohne alten Ort, Form, Register, Bevollmaechtigten
      ('ALTER-ORT', false, false), ('ALTER-BEVOLLMAECHTIGTER', false, false), ('ZTR', false, false), ('notariell', false, false),
      -- keine Rohwerte
      ('joint_or', false, false), ('not_configured', false, false), ('bank_deposit_box', false, false)
    ) AS x(txt, in_full, in_mask) LOOP
    IF (position(c.txt IN v_full) > 0) IS DISTINCT FROM c.in_full THEN v_fail := v_fail || ('voll ' || c.txt); END IF;
    IF (position(c.txt IN v_mask) > 0) IS DISTINCT FROM c.in_mask THEN v_fail := v_fail || ('geschwaerzt ' || c.txt); END IF;
  END LOOP;
  IF v_full !~ 'Konto Hans[^\n]*Hans Beispiel' THEN v_fail := v_fail || 'voll: Person am Konto'::text; END IF;
  IF v_mask ~ 'Konto Hans[^\n]*Hans Beispiel' THEN v_fail := v_fail || 'geschwaerzt: Person am Konto'::text; END IF;
  -- Fehlende Felder einer Police mit Bezeichnung statt Spaltennamen
  IF v_full ~ '(claim_deadline_hours|has_transmortal_poa|policy_number|insurance_type)[,) ]' THEN v_fail := v_fail || 'Luecken: Spaltenname'::text; END IF;
  IF cardinality(v_fail) > 0 THEN
    RAISE EXCEPTION 'FAIL [voll/geschwaerzt] (% Faelle): %', cardinality(v_fail), array_to_string(v_fail, ' | '); END IF;
  RAISE NOTICE 'PASS [Angaben und Notizen voll, geschwaerzt ohne Notizen, Anschrift, Konto- und Kassennummer]';
END $$;

ROLLBACK;
