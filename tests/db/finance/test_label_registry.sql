-- tests/db/finance/test_label_registry.sql
-- Vollstaendigkeit der Zeilen-Arten: Jede Spalte, die auf finance.recurring_payments zeigt, ist hier eingeordnet,
-- entweder als Besitzer (die Anzeige baut den Namen aus ihm, die Tabelle traegt die Sperre
-- finance_recurring_label_guard) oder als Nicht-Besitzer mit Grund. Eine neue Tabelle mit Raten-Verweis macht den Test
-- rot, bis Art, Text-Key (finance.recurring_name.<art>, de/en/ko prueft locale_lint) und Sperre da sind.
BEGIN;

CREATE TEMP TABLE label_registry (tbl text, col text, art text, grund text) ON COMMIT DROP;
INSERT INTO label_registry VALUES
  ('loans',                   'recurring_payment_id',     'loan',         NULL),
  ('insurances',              'recurring_payment_id',     'insurance',    NULL),
  ('pension',                 'recurring_payment_id',     'pension',      NULL),
  ('savings_goals',           'recurring_payment_id',     'savings_goal', NULL),
  ('savings_plans',           'recurring_payment_id',     'savings_plan', NULL),
  ('accounts',                'fee_recurring_payment_id', 'account_fee',  NULL),
  ('recurring_payments',      'predecessor_id',           NULL, 'Kette: Glied auf Vorgaenger, kein Bezug'),
  ('recurring_payment_skips', 'recurring_payment_id',     NULL, 'ausgesetzte Termine einer Zahlung'),
  ('recurring_payment_keys',  'recurring_payment_id',     NULL, 'Wiedererkennungs-Schluessel fuer den Kontoauszug'),
  ('price_up_notices',        'root_id',                  NULL, 'Preis-Meldung zu einer Kette'),
  ('transactions',            'recurring_payment_id',     NULL, 'Buchung eines Termins, eigene Arten ueber label_kind'),
  ('bank_todos',              'head_id',                  NULL, 'Bank-Aufgabe zu einer Kette');

CREATE TEMP VIEW label_registry_gaps AS
  SELECT c.conrelid::regclass::text AS tbl, a.attname::text AS col
    FROM pg_constraint c
    JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = any(c.conkey)
   WHERE c.contype = 'f' AND c.confrelid = 'finance.recurring_payments'::regclass
     AND NOT EXISTS (SELECT 1 FROM label_registry r
                      WHERE 'finance.' || r.tbl = c.conrelid::regclass::text AND r.col = a.attname);

DO $$
DECLARE
  r record;
  v_n int;
BEGIN
  -- 1 Jede Fremdschluessel-Spalte auf recurring_payments ist eingeordnet.
  SELECT count(*) INTO v_n FROM label_registry_gaps;
  IF v_n > 0 THEN
    RAISE EXCEPTION 'FAIL label_registry [1]: nicht eingeordnet: %',
      (SELECT string_agg(tbl || '.' || col, ', ') FROM label_registry_gaps);
  END IF;
  -- 1b Kein veralteter Eintrag: jede Zeile der Liste gibt es als Fremdschluessel.
  FOR r IN SELECT * FROM label_registry LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint c
                     JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = any(c.conkey)
                    WHERE c.contype = 'f' AND c.confrelid = 'finance.recurring_payments'::regclass
                      AND c.conrelid = ('finance.' || r.tbl)::regclass AND a.attname = r.col) THEN
      RAISE EXCEPTION 'FAIL label_registry [1b]: % .% ist kein Verweis auf recurring_payments', r.tbl, r.col;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS label_registry [1 jede Raten-Verweis-Spalte eingeordnet, keine veraltete Zeile]';

  -- 2 Jeder Besitzer und recurring_payments selbst tragen die Sperre als verzoegerten Constraint-Trigger.
  FOR r IN SELECT DISTINCT tbl FROM label_registry WHERE art IS NOT NULL UNION SELECT 'recurring_payments' LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = ('finance.' || r.tbl)::regclass AND t.tgname = 'finance_recurring_label_guard'
                      AND t.tgconstraint <> 0 AND t.tgdeferrable AND t.tginitdeferred AND t.tgenabled = 'O') THEN
      RAISE EXCEPTION 'FAIL label_registry [2]: finance.% ohne verzoegerte Sperre finance_recurring_label_guard', r.tbl;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS label_registry [2 Sperre auf jedem Besitzer und auf recurring_payments]';
END $$;

-- 3 Probe: eine neue Tabelle mit Raten-Verweis ist nicht eingeordnet und faellt auf.
CREATE TABLE finance.label_registry_probe (id int, rp int REFERENCES finance.recurring_payments(id));
DO $$
BEGIN
  IF (SELECT count(*) FROM label_registry_gaps WHERE tbl = 'finance.label_registry_probe' AND col = 'rp') <> 1 THEN
    RAISE EXCEPTION 'FAIL label_registry [3]: Probe-Tabelle nicht erkannt';
  END IF;
  RAISE NOTICE 'PASS label_registry [3 neue Tabelle mit Raten-Verweis faellt auf]';
END $$;

ROLLBACK;
