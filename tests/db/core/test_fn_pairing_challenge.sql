-- tests/db/core/test_fn_pairing_challenge.sql
-- Sicherheits-Invarianten des Multi-User-Pairings:
--   * arm: Pflichtfelder (role), Entropie-Boden (>=8 alphanum) als {ok:false} und CHECK-Backstop
--   * arm: owner-no-rearm (Owner existiert in family-Facts -> kein erneutes Owner-Arm ohne CLI)
--   * consume: chat_id-Bindung (fremder Chat loest nicht ein, brennt nichts)
--   * consume: Identitaets-Bindung (Member-Code nur durch die armierte telegram_user_id)
--   * consume: Erfolg -> merge von telegram_user_id+role in eine bestehende family-Person
--               (Zwei-Stufen-Bootstrap; fn_validate_household_facts bleibt gruen)
--   * consume: Replay (consumed_at), Expiry, fail_count-Lockout (3 Fehlversuche -> invalidiert)
-- Fixture: family (powner owner + ppartner partner, beide ohne telegram_user_id) + leeres
-- finance_profile, in der Transaktion ge-upsertet (BEGIN...ROLLBACK -> kein Residual-State).
BEGIN;

DO $$
DECLARE
  r       JSONB;
  v_res   JSONB;
  v_exp   TIMESTAMPTZ;
BEGIN
  -- ---------- Fixture: leeres finance_profile zuerst (family-Bidirektional-Check liest es) ----------
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('finance_profile', 'pairing test fixture', 'finance_advisor', 'lazy', E'## fp',
          jsonb_build_object('managed_by','agent','protected', true,
                             'facts', jsonb_build_object()))
  ON CONFLICT (name) DO UPDATE
    SET description = EXCLUDED.description, content = EXCLUDED.content, metadata = EXCLUDED.metadata;

  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'pairing test fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent','protected', true,
            'facts', jsonb_build_object(
              'persons', jsonb_build_array(
                jsonb_build_object('person_id','powner','first_name','Owner','last_name','Person',
                                   'role','owner','birth_date','1980-01-01','as_of','2026-06-11'),
                jsonb_build_object('person_id','ppartner','first_name','Partner','last_name','Person',
                                   'role','partner','birth_date','1985-02-02','as_of','2026-06-11')
              ))))
  ON CONFLICT (name) DO UPDATE
    SET description = EXCLUDED.description, content = EXCLUDED.content, metadata = EXCLUDED.metadata;
  RAISE NOTICE 'PASS pairing fixture [family owner+partner ohne telegram_user_id, leeres finance_profile]';

  -- ---------- arm: Pflichtfeld role ----------
  r := agent.fn_arm_pairing_challenge('{"chat_id":"test_pair_a","challenge":"PAIRAAAA"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [fehlende role akzeptiert]'; END IF;

  -- ---------- arm: Entropie-Boden (kurzer Code) -> {ok:false} (freundlich, vor dem CHECK) ----------
  r := agent.fn_arm_pairing_challenge('{"chat_id":"test_pair_a","role":"partner","challenge":"AB12"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [Code unter Entropie-Boden akzeptiert]'; END IF;

  -- ---------- arm: owner-bootstrap darf gegen ein unpaired Owner-Skelett armieren ----------
  -- Zwei-Stufen-Bootstrap: das Owner-Skelett (powner: role=owner, ohne telegram_user_id)
  -- existiert, bevor der Owner seinen Code eintippt — sonst hat fn_consume keine Person zum Mergen.
  -- Der owner-no-rearm-Guard schuetzt nur den etablierten (gepairten) Owner vor Re-Bind, nicht das
  -- noch unverknuepfte Skelett. Arm muss hier also gelingen.
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OWNERSEED1"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL arm [owner-bootstrap gegen UNPAIRED Skelett abgelehnt: %]', r->>'reason'; END IF;

  -- ---------- arm: owner-no-rearm greift, sobald der Owner gepairt ist (telegram_user_id gesetzt) ----------
  -- powner eine numerische Identitaet geben (= etablierter Owner). Ein erneutes Owner-Arm muss jetzt
  -- abgelehnt werden (Privilege-Escalation-Schutz; Re-Arm braucht CLI-Zugriff).
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family',
    'facts', jsonb_build_object('persons', jsonb_build_array(jsonb_build_object('person_id','powner','telegram_user_id',111)))));
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OWNERSEED2"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [etablierter (gepairter) Owner re-armierbar]'; END IF;
  -- powner-Identitaet wieder loesen, damit die folgenden Member-Tests (ppartner/555) unbeeinflusst bleiben
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family',
    'facts', jsonb_build_object('persons', jsonb_build_array(jsonb_build_object('person_id','powner','telegram_user_id', NULL)))));
  RAISE NOTICE 'PASS arm [role-Pflicht / Entropie-Boden / owner-no-rearm nur gegen GEPAIRTEN Owner]';

  -- ---------- arm: Member (partner) fuer chat A, gebunden an telegram_user_id 555 ----------
  r := agent.fn_arm_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"role":"partner","challenge":"PAIRCODE1"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [member: %]', r->>'reason'; END IF;

  -- ---------- consume: fremder Chat loest nicht ein (chat_id-Bindung) ----------
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_b","telegram_user_id":555,"challenge":"PAIRCODE1","person_id":"ppartner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL consume [fremder Chat loest ein]'; END IF;

  -- ---------- consume: Identitaets-Mismatch (anderer Sender) -> {ok:false}, brennt 1 Versuch ----------
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":999,"challenge":"PAIRCODE1","person_id":"ppartner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL consume [fremde Identitaet loest Member-Code ein]'; END IF;
  IF (r->>'fail_count')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL consume [Identitaets-Mismatch zaehlt nicht als Fehlversuch: %]', r;
  END IF;

  -- ---------- consume: korrekt (chat+id+code) -> Merge in bestehende Person ----------
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"  PAIRCODE1  ","person_id":"ppartner"}'::jsonb);
  IF NOT (r->>'ok')::boolean OR r->>'role' IS DISTINCT FROM 'partner' THEN
    RAISE EXCEPTION 'FAIL consume [korrekter Code nicht eingeloest: %]', r;
  END IF;
  -- die family-Person traegt jetzt die numerische Identitaet; der Validator blieb gruen
  v_res := agent.fn_resolve_sender(555);
  IF (v_res->>'found')::boolean IS DISTINCT FROM true OR v_res->>'person_id' IS DISTINCT FROM 'ppartner' THEN
    RAISE EXCEPTION 'FAIL consume [telegram_user_id nicht in family-Facts gemerged: %]', v_res;
  END IF;
  -- as_of-Erhaltung: das Pairing heftet nur Identitaet an, es ist keine Fakten-Aktualisierung
  -- -> der Skelett-as_of der Person ('2026-06-11') muss unveraendert bleiben (nicht auf heute springen).
  IF (SELECT pp->>'as_of'
        FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') pp
       WHERE c.name = 'family' AND pp->>'person_id' = 'ppartner') IS DISTINCT FROM '2026-06-11' THEN
    RAISE EXCEPTION 'FAIL consume [Pairing ueberschrieb den Skelett-as_of der Person (Staleness-Stempel)]';
  END IF;
  RAISE NOTICE 'PASS consume [chat-/Identitaets-Bindung + Erfolg-Merge + as_of-Erhaltung]';

  -- ---------- consume: Replay (zweiter Einlosung schlaegt fehl) ----------
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"PAIRCODE1","person_id":"ppartner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL consume [Doppel-Einloesung / Replay]'; END IF;

  -- ---------- consume: Expiry ----------
  r := agent.fn_arm_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"role":"partner","challenge":"EXPIRED01"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [expiry-setup: %]', r->>'reason'; END IF;
  UPDATE agent.pairing_state SET expires_at = NOW() - INTERVAL '1 minute'
  WHERE chat_id = 'test_pair_a' AND challenge = 'EXPIRED01' AND consumed_at IS NULL;
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"EXPIRED01","person_id":"ppartner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL consume [abgelaufene Challenge eingeloest]'; END IF;
  RAISE NOTICE 'PASS consume [Replay + Expiry]';

  -- ---------- consume: fail_count-Lockout (3 Fehlversuche -> invalidiert, danach Sperre) ----------
  r := agent.fn_arm_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"role":"partner","challenge":"LOCKCODE1"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [lockout-setup: %]', r->>'reason'; END IF;
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"WRONGCODE","person_id":"ppartner"}'::jsonb);
  IF (r->>'fail_count')::int IS DISTINCT FROM 1 OR (r->>'locked')::boolean THEN
    RAISE EXCEPTION 'FAIL lockout [erster Fehlversuch: %]', r; END IF;
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"WRONGCODE","person_id":"ppartner"}'::jsonb);
  IF (r->>'fail_count')::int IS DISTINCT FROM 2 OR (r->>'locked')::boolean THEN
    RAISE EXCEPTION 'FAIL lockout [zweiter Fehlversuch: %]', r; END IF;
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"WRONGCODE","person_id":"ppartner"}'::jsonb);
  IF (r->>'fail_count')::int IS DISTINCT FROM 3 OR NOT (r->>'locked')::boolean THEN
    RAISE EXCEPTION 'FAIL lockout [dritter Fehlversuch muss locked=true setzen: %]', r; END IF;
  -- jetzt ist die Challenge invalidiert: selbst der korrekte Code wird abgewiesen
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_pair_a","telegram_user_id":555,"challenge":"LOCKCODE1","person_id":"ppartner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL lockout [korrekter Code nach Lockout eingeloest]'; END IF;
  IF r->>'reason' IS DISTINCT FROM 'no open pairing challenge' THEN RAISE EXCEPTION 'FAIL lockout [Ablehnung ohne Grund: %]', r; END IF;
  RAISE NOTICE 'PASS consume [fail_count-Lockout: 3 Fehlversuche invalidieren, korrekter Code danach gesperrt]';

  -- ---------- consume: Owner-Challenge (chat_id NULL) zaehlt Fehlversuche + lockt aus ----------
  -- Regression-Guard: die Owner-Bootstrap-Challenge wird mit chat_id NULL armiert (matcht jeden
  -- Chat). Der Fehlversuch-Pfad muss sie trotzdem treffen (chat_id IS NULL OR chat_id = v_chat) —
  -- sonst koennte der Owner-Code im 10-Min-Fenster ohne OWASP-Lockout gebruteforct werden.
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OWNERLOCK1"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL arm [owner-lockout-setup: %]', r->>'reason'; END IF;
  -- Falschversuch aus einem beliebigen Chat -> muss an der NULL-chat-Owner-Challenge zaehlen
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_attacker","telegram_user_id":777,"challenge":"WRONGOWNR","person_id":"powner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL owner-lockout [falscher Code eingeloest]'; END IF;
  IF (r->>'fail_count')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL owner-lockout [Owner-Challenge zaehlt Fehlversuch nicht (chat_id NULL nicht getroffen): %]', r;
  END IF;
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_attacker","telegram_user_id":777,"challenge":"WRONGOWNR","person_id":"powner"}'::jsonb);
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_attacker2","telegram_user_id":888,"challenge":"WRONGOWNR","person_id":"powner"}'::jsonb);
  IF (r->>'fail_count')::int IS DISTINCT FROM 3 OR NOT (r->>'locked')::boolean THEN
    RAISE EXCEPTION 'FAIL owner-lockout [3. Fehlversuch muss locked=true setzen: %]', r; END IF;
  -- jetzt ist die Owner-Challenge invalidiert: der korrekte Code wird abgewiesen
  r := agent.fn_consume_pairing_challenge(
        '{"chat_id":"test_owner","telegram_user_id":111,"challenge":"OWNERLOCK1","person_id":"powner"}'::jsonb);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL owner-lockout [korrekter Owner-Code nach Lockout eingeloest]'; END IF;
  RAISE NOTICE 'PASS consume [Owner-Challenge (chat_id NULL): Fehlversuche zaehlen + Lockout]';

  -- ---------- Entropie-CHECK als struktureller Backstop (Direkt-INSERT, kein fn) ----------
  BEGIN
    INSERT INTO agent.pairing_state (chat_id, role, challenge, expires_at)
    VALUES ('test_pair_a', 'partner', 'AB1', NOW() + INTERVAL '10 minutes');
    RAISE EXCEPTION 'FAIL CHECK [Code unter Entropie-Boden via Direkt-INSERT akzeptiert]';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
    RAISE NOTICE 'PASS CHECK [pairing_challenge_min_entropy blockt kurzen Code auch per psql: %]', SQLERRM;
  END;

  -- ============================================================
  -- Einladungs-Flow (Owner-initiiert) — arm(person_id) -> claim stagt -> Owner confirm/reject
  -- ============================================================
  -- frische Kind-Person als Einladungs-Ziel (ppartner ist oben bereits an 555 gepairt).
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family','facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','pchild','first_name','Kind','last_name','Person',
                       'role','child','birth_date','2015-03-03')))));

  -- arm: Member-Einladung traegt person_id (Owner stellt aus)
  r := agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVITE001","person_id":"pchild"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL invite-arm [%]', r->>'reason'; END IF;

  -- claim: Mitglied loest ein -> stagt, bindet nicht (vor Owner-Bestaetigung nicht aufloesbar)
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVITE001","telegram_user_id":4242,"chat_id":"4242","language_code":"en-GB"}'::jsonb);
  IF (r->>'staged')::boolean IS DISTINCT FROM true OR r->>'person_id' IS DISTINCT FROM 'pchild' THEN
    RAISE EXCEPTION 'FAIL claim [Member-Code nicht gestaged: %]', r; END IF;
  IF (agent.fn_resolve_sender(4242)->>'found')::boolean THEN
    RAISE EXCEPTION 'FAIL claim [Identitaet vor Owner-Confirm bereits gebunden]'; END IF;
  -- Telegram-Sprache (from.language_code) wird nur als normalisierter Vorschlag gemerkt (en-GB -> en).
  IF (SELECT language_hint FROM agent.pairing_state WHERE challenge='INVITE001') IS DISTINCT FROM 'en' THEN
    RAISE EXCEPTION 'FAIL claim [language_hint nicht normalisiert gemerkt: %]',
      (SELECT language_hint FROM agent.pairing_state WHERE challenge='INVITE001'); END IF;

  -- claim: zweite Einloesung desselben Codes -> pending (kein Doppel-Stage)
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVITE001","telegram_user_id":4242,"chat_id":"4242"}'::jsonb);
  IF (r->>'staged')::boolean OR (r->>'pending')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL claim [zweite Einloesung nicht als pending: %]', r; END IF;
  RAISE NOTICE 'PASS claim [Member-Einloesung stagt nicht-bindend; Doppel-Einloesung = pending]';

  -- confirm: Owner bestaetigt -> Bindung committet. Haushalt fertig + aktives persoenliches Paket (career) ->
  -- members_have_areas=true (Knopf 'Meine Bereiche' an der Bestaetigung).
  UPDATE agent.guide_onboarding_state SET status = 'completed';
  INSERT INTO core.package_registry (package, version, status) VALUES ('career','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('career_profile','per_user','own_user_only','career') ON CONFLICT (context_name) DO NOTHING;
  r := agent.fn_confirm_pairing(jsonb_build_object('id',
        (SELECT id FROM agent.pairing_state WHERE challenge='INVITE001' AND consumed_at IS NULL)));
  IF NOT (r->>'ok')::boolean OR r->>'member_chat_id' IS DISTINCT FROM '4242' THEN
    RAISE EXCEPTION 'FAIL confirm [Bindung nicht committet: %]', r; END IF;
  IF (r->>'members_have_areas')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL confirm [members_have_areas: %]', r; END IF;
  IF (agent.fn_resolve_sender(4242)->>'person_id') IS DISTINCT FROM 'pchild' THEN
    RAISE EXCEPTION 'FAIL confirm [Identitaet nach Owner-Confirm nicht gebunden]'; END IF;
  -- Vorschlag zurueck an den Orchestrator (Picker-Markierung), aber nie still gesetzt: family bleibt ohne language.
  IF r->>'language_hint' IS DISTINCT FROM 'en' OR (r->>'has_language')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL confirm [language_hint/has_language: %]', r; END IF;
  IF (SELECT pp ? 'language' FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') pp
      WHERE c.name = 'family' AND pp->>'person_id' = 'pchild') THEN
    RAISE EXCEPTION 'FAIL confirm [Sprache still in family gesetzt]'; END IF;

  -- confirm: zweites ✅ (Telegram-Retry) -> idempotenter no-op
  r := agent.fn_confirm_pairing(jsonb_build_object('id',
        (SELECT id FROM agent.pairing_state WHERE challenge='INVITE001')));
  IF (r->>'ok')::boolean OR (r->>'resolved')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL confirm [Doppel-Tap nicht idempotent: %]', r; END IF;
  RAISE NOTICE 'PASS confirm [Owner-Bestaetigung bindet; Doppel-Tap = idempotenter no-op]';

  -- reject: Owner lehnt eine frische Einladung ab -> keine Bindung
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family','facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','pchild2','first_name','Kind2','last_name','Person',
                       'role','child','birth_date','2017-04-04')))));
  r := agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVITE002","person_id":"pchild2"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL invite-arm2 [%]', r->>'reason'; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVITE002","telegram_user_id":5252,"chat_id":"5252","language_code":"fr"}'::jsonb);
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL claim2 [%]', r; END IF;
  -- Nicht unterstuetzte Telegram-Sprache (fr) -> kein Vorschlag.
  IF (SELECT language_hint FROM agent.pairing_state WHERE challenge='INVITE002') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL claim2 [fr darf keinen Vorschlag ergeben]'; END IF;
  r := agent.fn_reject_pairing(jsonb_build_object('id',
        (SELECT id FROM agent.pairing_state WHERE challenge='INVITE002' AND consumed_at IS NULL)));
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL reject [%]', r; END IF;
  IF (agent.fn_resolve_sender(5252)->>'found')::boolean THEN
    RAISE EXCEPTION 'FAIL reject [Mitglied nach Ablehnung doch gebunden]'; END IF;
  RAISE NOTICE 'PASS reject [Ablehnung verwirft den Stage ohne Bindung]';

  -- claim: Owner-Bootstrap-Code (person_id NULL) matcht den Member-Pfad nie
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OWNERONLY1"}'::jsonb);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL owner-arm [%]', r->>'reason'; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"OWNERONLY1","telegram_user_id":6363,"chat_id":"6363"}'::jsonb);
  IF (r->>'staged')::boolean THEN RAISE EXCEPTION 'FAIL claim [Owner-Code im Member-Pfad gestaged]'; END IF;

  -- claim: zwei offene Einladungen, gleiche Member-uid, verschiedene Personen -> kein Index-Konflikt
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family','facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','pchilda','first_name','KindA','last_name','Person','role','child','birth_date','2018-01-01'),
    jsonb_build_object('person_id','pchildb','first_name','KindB','last_name','Person','role','child','birth_date','2019-02-02')))));
  PERFORM agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVITEAAA","person_id":"pchilda"}'::jsonb);
  PERFORM agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVITEBBB","person_id":"pchildb"}'::jsonb);
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVITEAAA","telegram_user_id":8888,"chat_id":"8888"}'::jsonb);
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL claim-A [%]', r; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVITEBBB","telegram_user_id":8888,"chat_id":"8888"}'::jsonb);
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL claim-B [zweiter Stage derselben uid kollidierte (claimed_uid vs telegram_user_id-Index?): %]', r; END IF;
  RAISE NOTICE 'PASS claim [Owner-Code-Ausschluss + zwei gestagte Claims gleiche uid/verschiedene Person]';

  -- ============================================================
  -- Gesperrte uid (agent.access_blocks) kann sich auch mit gueltigem Code nicht verbinden
  -- ============================================================
  PERFORM agent.fn_block_knocker('{"telegram_user_id":7777}'::jsonb);

  -- claim: gueltige Member-Einladung, aber die einloesende uid ist gesperrt -> staged:false
  PERFORM agent.fn_set_context_facts(jsonb_build_object('context_name','family','facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','pblock','first_name','Block','last_name','Person','role','child','birth_date','2016-05-05')))));
  PERFORM agent.fn_arm_pairing_challenge('{"role":"child","challenge":"BLOCKINV1","person_id":"pblock"}'::jsonb);
  r := agent.fn_claim_pairing_challenge('{"challenge":"BLOCKINV1","telegram_user_id":7777,"chat_id":"7777"}'::jsonb);
  IF (r->>'staged')::boolean OR (r->>'blocked')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL claim [gesperrte uid gestaged statt abgewiesen: %]', r; END IF;
  -- die Einladung ist nicht verbraucht -> eine nicht gesperrte uid koennte sie weiter einloesen
  r := agent.fn_claim_pairing_challenge('{"challenge":"BLOCKINV1","telegram_user_id":7778,"chat_id":"7778"}'::jsonb);
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL claim [Block-Abweisung verbrannte die Einladung: %]', r; END IF;

  -- consume: Owner-Bootstrap-Code, einloesende uid gesperrt -> ok:false
  PERFORM agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"BLOCKOWN1"}'::jsonb);
  r := agent.fn_consume_pairing_challenge('{"chat_id":"7777","telegram_user_id":7777,"challenge":"BLOCKOWN1","person_id":"powner"}'::jsonb);
  IF (r->>'ok')::boolean OR (r->>'blocked')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL consume [gesperrte uid loeste den Owner-Code ein: %]', r; END IF;
  RAISE NOTICE 'PASS [gesperrte uid: claim staged:false + consume ok:false; Einladung nicht verbrannt]';

  RAISE NOTICE 'PASS fn_arm/fn_consume_pairing_challenge [alle Sicherheits-Invarianten]';
END $$;


-- ============================================================
-- Einladung haengt am Code der Einladung und am heutigen Stand der Familie (eigene Fixture)
-- ============================================================
DO $$
DECLARE
  r     JSONB;
  v_id  INT;
  v_cnt INT;
BEGIN
  DELETE FROM agent.pairing_state;
  UPDATE agent.core_contexts SET metadata = jsonb_build_object('managed_by','agent','protected', true,
    'facts', jsonb_build_object('persons', jsonb_build_array(
      jsonb_build_object('person_id','powner','first_name','Owner','last_name','Person','role','owner',
                         'birth_date','1980-01-01','telegram_user_id',111,'as_of','2026-06-11'),
      jsonb_build_object('person_id','pmax','first_name','Max','last_name','Person','role','partner',
                         'birth_date','1985-02-02','as_of','2026-06-11'),
      jsonb_build_object('person_id','plena','first_name','Lena','last_name','Person','role','partner',
                         'birth_date','1986-02-02','as_of','2026-06-11'))))
   WHERE name = 'family';

  -- drei falsche Codes eines Fremden sperren keine Einladung (nur der Code der Hauptperson zaehlt Fehlversuche)
  PERFORM agent.fn_arm_pairing_challenge('{"role":"partner","challenge":"INVMAX0001","person_id":"pmax"}');
  FOR v_cnt IN 1..3 LOOP
    r := agent.fn_consume_pairing_challenge('{"chat_id":"999","telegram_user_id":999,"challenge":"WRONGCODE9","person_id":"powner"}');
  END LOOP;
  IF r->>'reason' IS DISTINCT FROM 'no open pairing challenge' THEN RAISE EXCEPTION 'FAIL fremde Codes [zaehlen an einer Einladung: %]', r; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVMAX0001","telegram_user_id":222,"chat_id":"222"}');
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL fremde Codes [Einladung danach ungueltig: %]', r; END IF;

  -- zweiter Tipp: pending mit Person und Chat (Antwort "wartet"), kein zweiter Owner-Hinweis
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVMAX0001","telegram_user_id":222,"chat_id":"222"}');
  IF (r->>'pending')::boolean IS DISTINCT FROM true OR (r->>'staged')::boolean
     OR r->>'person_id' IS DISTINCT FROM 'pmax' OR r->>'member_chat_id' IS DISTINCT FROM '222' THEN
    RAISE EXCEPTION 'FAIL zweiter Tipp [%]', r; END IF;

  -- ein Einladungs-Code bindet nie ueber consume (Hauptperson getrennt -> sonst haengt das Mitglied an ihrem Eintrag)
  r := agent.fn_consume_pairing_challenge('{"chat_id":"222","telegram_user_id":222,"challenge":"INVMAX0001","person_id":"powner"}');
  IF (r->>'ok')::boolean OR (agent.fn_resolve_sender(222)->>'found')::boolean THEN
    RAISE EXCEPTION 'FAIL consume [Einladungs-Code ueber den Hauptperson-Weg gebunden: %]', r; END IF;

  -- Rolle nach dem Vormerken geaendert: es gilt der heutige Stand
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"pmax","role":"child"}]}}');
  SELECT id INTO v_id FROM agent.pairing_state WHERE challenge = 'INVMAX0001';
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF NOT (r->>'ok')::boolean OR r->>'role' IS DISTINCT FROM 'child'
     OR agent.fn_resolve_sender(222)->>'role' IS DISTINCT FROM 'child' THEN
    RAISE EXCEPTION 'FAIL confirm [Rolle aus der Einladung statt aus family: %]', r; END IF;

  -- Rolle vor dem Einloesen geaendert: die Owner-Karte zeigt die heutige Rolle
  PERFORM agent.fn_arm_pairing_challenge('{"role":"partner","challenge":"INVLENA001","person_id":"plena"}');
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"plena","role":"child"}]}}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVLENA001","telegram_user_id":222,"chat_id":"222"}');
  IF (r->>'staged')::boolean IS DISTINCT FROM true OR r->>'role' IS DISTINCT FROM 'child' THEN
    RAISE EXCEPTION 'FAIL claim [Karte zeigt die alte Rolle: %]', r; END IF;

  -- das Konto 222 gehoert schon Max -> freundliche, endgueltige Ablehnung (kein RAISE, danach kein "wartet" mehr)
  SELECT id INTO v_id FROM agent.pairing_state WHERE challenge = 'INVLENA001';
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'member_chat_id' IS DISTINCT FROM '222' OR COALESCE(r->>'reason','') = '' THEN
    RAISE EXCEPTION 'FAIL confirm [Konto schon vergeben: %]', r; END IF;
  IF (SELECT consumed_at FROM agent.pairing_state WHERE id = v_id) IS NULL THEN RAISE EXCEPTION 'FAIL confirm [Konto vergeben: Anfrage bleibt offen]'; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVLENA001","telegram_user_id":222,"chat_id":"222"}');
  IF (r->>'pending')::boolean THEN RAISE EXCEPTION 'FAIL claim [nach endgueltiger Ablehnung weiter pending: %]', r; END IF;

  -- Person nach dem Vormerken entfernt
  PERFORM agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVLENA002","person_id":"plena"}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVLENA002","telegram_user_id":333,"chat_id":"333"}');
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL claim [Setup Person entfernt: %]', r; END IF;
  v_id := (r->>'id')::int;
  r := agent.fn_remove_household_person('{"person_id":"plena"}');
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL Setup entfernen [%]', r; END IF;
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'member_chat_id' IS DISTINCT FROM '333' OR COALESCE(r->>'reason','') = '' THEN
    RAISE EXCEPTION 'FAIL confirm [Person fehlt: %]', r; END IF;
  IF (SELECT consumed_at FROM agent.pairing_state WHERE id = v_id) IS NULL THEN RAISE EXCEPTION 'FAIL confirm [Person fehlt: Anfrage bleibt offen]'; END IF;

  -- Person vor dem Einloesen entfernt -> nichts vormerken
  PERFORM agent.fn_arm_pairing_challenge('{"role":"child","challenge":"INVGONE001","person_id":"pgone"}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVGONE001","telegram_user_id":444,"chat_id":"444"}');
  IF (r->>'staged')::boolean OR (SELECT claimed_at FROM agent.pairing_state WHERE challenge = 'INVGONE001') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL claim [ohne Person vorgemerkt: %]', r; END IF;

  -- inzwischen Hauptperson: weder vormerken noch binden
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"pneu","first_name":"Neu","last_name":"Person","role":"partner","birth_date":"1990-01-01"}]}}');
  PERFORM agent.fn_arm_pairing_challenge('{"role":"partner","challenge":"INVNEU0001","person_id":"pneu"}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVNEU0001","telegram_user_id":555,"chat_id":"555"}');
  v_id := (r->>'id')::int;
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"pneu","role":"owner"}]}}');
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (agent.fn_resolve_sender(555)->>'found')::boolean
     OR (SELECT consumed_at FROM agent.pairing_state WHERE id = v_id) IS NULL THEN
    RAISE EXCEPTION 'FAIL confirm [Einladung bindet an eine Hauptperson: %]', r; END IF;

  -- nach dem Vormerken gesperrt: Bestaetigen bindet nicht
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"psperr","first_name":"Sperr","last_name":"Person","role":"partner","birth_date":"1991-01-01"}]}}');
  PERFORM agent.fn_arm_pairing_challenge('{"role":"partner","challenge":"INVSPERR01","person_id":"psperr"}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVSPERR01","telegram_user_id":666,"chat_id":"666"}');
  IF (r->>'staged')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL claim [Setup Sperre: %]', r; END IF;
  v_id := (r->>'id')::int;
  PERFORM agent.fn_block_knocker('{"telegram_user_id":666}');
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%blocked%' OR (agent.fn_resolve_sender(666)->>'found')::boolean
     OR (SELECT consumed_at FROM agent.pairing_state WHERE id = v_id) IS NULL THEN
    RAISE EXCEPTION 'FAIL confirm [gesperrtes Konto gebunden oder Anfrage offen: %]', r; END IF;

  -- Person inzwischen mit einem anderen Konto verbunden: endgueltig abgelehnt, danach kein "wartet" mehr
  PERFORM agent.fn_arm_pairing_challenge('{"role":"partner","challenge":"INVSPERR02","person_id":"psperr"}');
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVSPERR02","telegram_user_id":667,"chat_id":"667"}');
  v_id := (r->>'id')::int;
  PERFORM agent.fn_merge_member_identity('psperr', 668, 'partner');
  r := agent.fn_confirm_pairing(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'member_chat_id' IS DISTINCT FROM '667'
     OR agent.fn_resolve_sender(668)->>'person_id' IS DISTINCT FROM 'psperr' THEN
    RAISE EXCEPTION 'FAIL confirm [Person schon verbunden: %]', r; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"INVSPERR02","telegram_user_id":667,"chat_id":"667"}');
  IF (r->>'pending')::boolean THEN RAISE EXCEPTION 'FAIL confirm [Person schon verbunden: Anfrage bleibt offen: %]', r; END IF;
  RAISE NOTICE 'PASS Einladung [fremde Codes, zweiter Tipp, heutige Rolle, endgueltige Ablehnungen]';
END $$;


-- ============================================================
-- Zwei Hauptpersonen: der Code gilt genau der Person, fuer die er armiert wurde (eigene Fixture)
-- ============================================================
DO $$
DECLARE
  r     JSONB;
  v_bad TEXT;
BEGIN
  DELETE FROM agent.pairing_state;
  DELETE FROM agent.access_blocks;
  UPDATE agent.core_contexts SET metadata = jsonb_build_object('managed_by','agent','protected', true,
    'facts', jsonb_build_object('persons', jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','Muster','role','owner',
                         'birth_date','1980-01-01','telegram_user_id',111,'as_of','2026-06-11'),
      jsonb_build_object('person_id','otto','first_name','Otto','last_name','Muster','role','owner',
                         'birth_date','1981-01-01','telegram_user_id',222,'as_of','2026-06-11'),
      jsonb_build_object('person_id','lena','first_name','Lena','last_name','Muster','role','partner',
                         'birth_date','1986-02-02','as_of','2026-06-11'))))
   WHERE name = 'family';

  -- unlink -> arm -> consume bis zum Ende, waehrend Erika verbunden bleibt
  r := agent.fn_unlink_member_identity('{"person_id":"otto"}');
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [unlink: %]', r; END IF;
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"NOPERSON01"}');
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [ohne Person trotz verbundener Hauptperson armiert]'; END IF;
  FOREACH v_bad IN ARRAY ARRAY['erika','lena','niemand'] LOOP
    r := agent.fn_arm_pairing_challenge(jsonb_build_object('role','owner','challenge','BADPERSON1','person_id',v_bad));
    IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [Code fuer % armiert]', v_bad; END IF;
  END LOOP;
  r := agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OTTOCODE01","person_id":"otto"}');
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [arm otto: %]', r; END IF;
  r := agent.fn_claim_pairing_challenge('{"challenge":"OTTOCODE01","telegram_user_id":333,"chat_id":"333"}');
  IF (r->>'staged')::boolean THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [Owner-Code als Einladung vorgemerkt: %]', r; END IF;
  -- ein schon vergebenes Konto (Erika) bekommt Ottos Eintrag nie
  BEGIN
    r := agent.fn_consume_pairing_challenge('{"chat_id":"111","telegram_user_id":111,"challenge":"OTTOCODE01","person_id":"otto"}');
  EXCEPTION WHEN OTHERS THEN r := '{"ok":false}'; END;
  IF (r->>'ok')::boolean OR agent.fn_resolve_sender(111)->>'person_id' IS DISTINCT FROM 'erika' THEN
    RAISE EXCEPTION 'FAIL zwei Hauptpersonen [Erikas Konto an Otto gebunden: %]', r; END IF;
  -- der Aufrufer nennt die falsche Person: es gilt die des Codes
  r := agent.fn_consume_pairing_challenge('{"chat_id":"333","telegram_user_id":333,"challenge":"OTTOCODE01","person_id":"erika"}');
  IF NOT (r->>'ok')::boolean OR r->>'person_id' IS DISTINCT FROM 'otto' OR agent.fn_resolve_sender(333)->>'person_id' IS DISTINCT FROM 'otto'
     OR agent.fn_resolve_sender(333)->>'role' IS DISTINCT FROM 'owner' OR agent.fn_resolve_sender(111)->>'person_id' IS DISTINCT FROM 'erika' THEN
    RAISE EXCEPTION 'FAIL zwei Hauptpersonen [consume otto: %]', r; END IF;

  -- beide getrennt: Erikas Code bindet nie Otto (auch nicht, wenn der Aufrufer Otto nennt)
  PERFORM agent.fn_unlink_member_identity('{"person_id":"otto"}');
  PERFORM agent.fn_unlink_member_identity('{"person_id":"erika"}');
  PERFORM agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"ERIKACODE1","person_id":"erika"}');
  r := agent.fn_consume_pairing_challenge('{"chat_id":"444","telegram_user_id":444,"challenge":"ERIKACODE1","person_id":"otto"}');
  IF agent.fn_resolve_sender(444)->>'person_id' IS DISTINCT FROM 'erika' THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [consume erika: %]', r; END IF;

  -- ein neuer Code fuer Otto ersetzt den alten, drei falsche Codes sperren ihn
  PERFORM agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OTTOCODE02","person_id":"otto"}');
  PERFORM agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OTTOCODE03","person_id":"otto"}');
  FOR i IN 1..3 LOOP
    r := agent.fn_consume_pairing_challenge('{"chat_id":"999","telegram_user_id":999,"challenge":"OTTOCODE02","person_id":"otto"}');
  END LOOP;
  IF (r->>'locked')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL zwei Hauptpersonen [keine Sperre nach drei falschen Codes: %]', r; END IF;

  -- nach dem Armieren keine Hauptperson mehr: der Code macht sie nicht wieder dazu
  PERFORM agent.fn_arm_pairing_challenge('{"role":"owner","challenge":"OTTOCODE04","person_id":"otto"}');
  PERFORM agent.fn_set_context_facts('{"context_name":"family","facts":{"persons":[{"person_id":"otto","role":"partner"}]}}');
  r := agent.fn_consume_pairing_challenge('{"chat_id":"555","telegram_user_id":555,"challenge":"OTTOCODE04","person_id":"otto"}');
  IF (r->>'ok')::boolean OR (agent.fn_resolve_sender(555)->>'found')::boolean THEN
    RAISE EXCEPTION 'FAIL zwei Hauptpersonen [Code hebt die Rolle an: %]', r; END IF;
  RAISE NOTICE 'PASS zwei Hauptpersonen [unlink -> arm -> consume, Code gilt nur seiner Person]';
END $$;

ROLLBACK;
