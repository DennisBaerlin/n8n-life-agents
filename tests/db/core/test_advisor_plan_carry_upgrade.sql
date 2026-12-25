-- tests/db/core/test_advisor_plan_carry_upgrade.sql
-- Update einer Bestands-Installation: altes Schema mit Daten -> Init (zweimal) -> V044.
--   * die CHECKs der Vormerkung kennen danach planned, die Spalten sind da, die Daten unveraendert;
--   * V044 stellt nur Vormerkungen eines Entwurfs neben gueltigem Plan um: gleiche Domain und Person, ab Entwurfs-Beginn,
--     ohne follows_task_id, nie beim Eintragen zurueckgestellte; abgelaufenes working mit, laufendes nicht.
BEGIN;

ALTER TABLE agent.handoff_tasks DROP CONSTRAINT handoff_tasks_status_check, DROP CONSTRAINT handoff_tasks_blocked_check;
ALTER TABLE agent.handoff_tasks DROP COLUMN IF EXISTS replaced_by_plan_id;
ALTER TABLE agent.advisor_plans DROP COLUMN IF EXISTS base_plan_id;
DELETE FROM agent.handoff_tasks;
ALTER TABLE agent.handoff_tasks
  ADD CONSTRAINT handoff_tasks_status_check CHECK (status IN ('open', 'working', 'deferred', 'done', 'cancelled')),
  ADD CONSTRAINT handoff_tasks_blocked_check CHECK ((status = 'deferred') = (blocked_code IS NOT NULL) AND (blocked_code IS NULL OR blocked_code ~ '^[a-z][a-z0-9_]{1,40}$'));

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family','t',NULL,'lazy','f', '{"facts":{"persons":[{"person_id":"erika","first_name":"Erika","last_name":"M","role":"owner","birth_date":"1980-05-20","telegram_user_id":111},{"person_id":"lena","first_name":"Lena","last_name":"M","role":"partner","birth_date":"1981-05-20","telegram_user_id":222}]}}')
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, created_at) VALUES
  ('__up1__',NULL,'p','active',1,now() - interval '9 days'), ('__up1__',NULL,'p','draft',2,now() - interval '5 days'),
  ('__up2__',NULL,'p','draft',1,now() - interval '5 days'),
  ('__up3__','erika','p','active',1,now() - interval '9 days'), ('__up3__','erika','p','draft',2,now() - interval '5 days'), ('__up3__','lena','p','active',1,now() - interval '9 days');
INSERT INTO agent.handoff_tasks (id,domain,package,person_id,section_key,kind,text,status,claimed_at,blocked_code,created_at,closed_at,close_reason) OVERRIDING SYSTEM VALUE
SELECT 900000 + n, d, 'core', p, 'a', 'other', t, s, c, b, now() - make_interval(days => a), z, y FROM (VALUES
  (1,'__up1__','erika','gueltig','open',NULL::timestamptz,NULL,8,NULL::timestamptz,NULL),
  (2,'__up1__','erika','offen','open',NULL,NULL,4,NULL,NULL),
  (3,'__up1__','erika','zurueck','deferred',NULL,'end_date_future',4,NULL,NULL),
  (4,'__up1__','erika','eintragen zurueck','deferred',now(),'end_date_future',4,NULL,NULL),
  (5,'__up1__','erika','abgelaufen','working',now() - interval '30 days',NULL,4,NULL,NULL),
  (6,'__up1__','erika','laeuft','working',now(),NULL,4,NULL,NULL),
  (7,'__up1__','erika','fertig','done',NULL,NULL,4,now(),'entered'),
  (8,'__up1__','erika','folge','open',NULL,NULL,4,NULL,NULL),
  (9,'__up2__','erika','erster Plan','open',NULL,NULL,4,NULL,NULL),
  (10,'__up3__','erika','eigene','open',NULL,NULL,4,NULL,NULL),
  (11,'__up3__','lena','fremde','open',NULL,NULL,4,NULL,NULL)) x(n,d,p,t,s,c,b,a,z,y);
UPDATE agent.handoff_tasks SET follows_task_id = 900007 WHERE id = 900008;

\ir ../../../packages/core/db/agent.advisor_init.sql
\ir ../../../packages/core/db/agent.advisor_init.sql
\ir ../../../packages/core/db/migrations/V044__plan_draft_tasks_planned.sql

DO $$
DECLARE v jsonb;
BEGIN
  SELECT jsonb_object_agg(text, status) INTO v FROM agent.handoff_tasks WHERE id > 900000;
  IF (v <> '{"gueltig":"open","offen":"planned","zurueck":"planned","eintragen zurueck":"deferred","abgelaufen":"planned","laeuft":"working","fertig":"done","folge":"open","erster Plan":"open","eigene":"planned","fremde":"open"}') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V044]: %', v; END IF;
  IF ((SELECT blocked_code FROM agent.handoff_tasks WHERE id = 900003) IS DISTINCT FROM 'end_date_future' OR (SELECT claimed_at FROM agent.handoff_tasks WHERE id = 900005) IS NOT NULL) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [Stempel]'; END IF;
  IF ((SELECT count(*) FROM pg_constraint WHERE conrelid = 'agent.handoff_tasks'::regclass AND conname IN ('handoff_tasks_status_check','handoff_tasks_blocked_check')
        AND pg_get_constraintdef(oid) LIKE '%planned%') <> 2) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [CHECKs]'; END IF;
  BEGIN
    INSERT INTO agent.handoff_tasks (domain,package,person_id,section_key,kind,text,status) VALUES ('__up1__','core','erika','a','other','x','deferred');
    RAISE EXCEPTION 'FAIL [deferred ohne Code]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS [Update altes Schema]';
END $$;

ROLLBACK;
