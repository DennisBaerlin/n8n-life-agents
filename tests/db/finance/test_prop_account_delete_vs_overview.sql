-- tests/db/finance/test_prop_account_delete_vs_overview.sql
-- Eigenschafts-Test finance.fn_delete_account: Anlegen und Loeschen heben sich fuer jede Lese-Seite auf.
--   K1 je Konto-Art: nach Loeschen zeigen Kontoliste, Vermoegen, Cashflow, Faelligkeiten und die Konto-Nebentabellen
--      exakt den Stand vor dem Anlegen, und der Name ist nicht mehr aufloesbar
--   K2 ein referenziertes Konto wird abgelehnt und kein Leser sieht eine Aenderung
-- Namen und Betraege erfunden.
BEGIN;

CREATE FUNCTION pg_temp.world() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'accounts', (SELECT jsonb_agg(to_jsonb(o) - 'balance_updated_at' ORDER BY o.id) FROM finance.account_overview o),
    'networth', (SELECT jsonb_agg(to_jsonb(n) ORDER BY n.item_kind, n.item_id, n.asset_class) FROM finance.networth_items n),
    'cashflow', (SELECT to_jsonb(c) FROM finance.monthly_cashflow_summary c),
    'due', (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.recurring_payment_id, d.due_date)
              FROM finance.fn_recurring_due_open(current_date - 60, current_date + 90) d),
    'rates', (SELECT count(*) FROM finance.account_interest_rates),
    'balance_rows', (SELECT count(*) FROM finance.account_balances));
$f$;

DO $$
DECLARE
  v_r JSONB; v_base INT; v_before JSONB; v_p JSONB; v_id INT; v_name TEXT; v_hits INT; v_n INT := 0; v_m INT := 0;
  v_variants JSONB[];
BEGIN
  v_base := (finance.fn_create_account('{"name":"Propkonto Grundstock","account_type":"cash","opening_balance":613.27}'::jsonb)->>'account_id')::int;

  v_variants := ARRAY[
    '{"name":"Propweg Giro","account_type":"cash","bank":"Beispielbank"}'::jsonb,
    '{"name":"Propweg Null","account_type":"cash","opening_balance":0}'::jsonb,
    '{"name":"Propweg Zins","account_type":"cash","interest_rate":1.37,"interest_credit_unit":"month","interest_credit_day_of_month":-1}'::jsonb,
    jsonb_build_object('name','Propweg Festgeld','account_type','fixed_deposit','interest_rate',2.41,
      'interest_credit_unit','year','fixed_deposit_maturity_date', current_date + 400),
    '{"name":"Propweg Boerse","account_type":"wallet"}'::jsonb,
    '{"name":"Propweg Kredite","account_type":"p2p","currency":"USD"}'::jsonb,
    jsonb_build_object('name','Propweg Depot','account_type','stocks_depot','settlement_id', v_base)];

  FOREACH v_p IN ARRAY v_variants LOOP
    v_name := v_p->>'name';
    v_before := pg_temp.world();
    v_r := finance.fn_create_account(v_p);
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL K1 setup [%]: %', v_name, v_r; END IF;
    v_id := (v_r->>'account_id')::int;
    IF pg_temp.world() = v_before THEN RAISE EXCEPTION 'FAIL K1 [%]: das neue Konto ist fuer keinen Leser sichtbar', v_name; END IF;
    v_r := finance.fn_delete_account(jsonb_build_object('account_name', v_name));
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'account_id')::int <> v_id THEN
      RAISE EXCEPTION 'FAIL K1 delete [%]: %', v_name, v_r; END IF;
    IF pg_temp.world() IS DISTINCT FROM v_before THEN
      RAISE EXCEPTION 'FAIL K1 [%]: nach dem Loeschen % statt %', v_name, pg_temp.world(), v_before; END IF;
    SELECT r.hit_count INTO v_hits FROM finance.fn_resolve_account(v_name, NULL, FALSE) r;
    IF v_hits <> 0 THEN RAISE EXCEPTION 'FAIL K1 [%]: Name noch aufloesbar (% Treffer)', v_name, v_hits; END IF;
    v_n := v_n + 1;
  END LOOP;

  -- K2: je Referenz-Art ein Konto, das gehalten werden muss
  PERFORM finance.fn_create_account('{"name":"Propbleibt Buchung","account_type":"cash","opening_balance":47.83}'::jsonb);
  v_id := (finance.fn_create_account('{"name":"Propbleibt Abbuchung","account_type":"cash"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_id, -23.40, 'Propbleibt Beitrag', 1::smallint, 'month'::finance.schedule_unit,
    NULL::smallint, current_date + 5, NULL, NULL, NULL, NULL);
  v_id := (finance.fn_create_account('{"name":"Propbleibt Verrechnung","account_type":"cash"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name','Propbleibt Depot','account_type','stocks_depot','settlement_id', v_id));

  FOREACH v_name IN ARRAY ARRAY['Propbleibt Buchung', 'Propbleibt Abbuchung', 'Propbleibt Verrechnung'] LOOP
    v_before := pg_temp.world();
    v_r := finance.fn_delete_account(jsonb_build_object('account_name', v_name));
    IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL K2 [%]: referenziertes Konto geloescht %', v_name, v_r; END IF;
    IF pg_temp.world() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL K2 [%]: Ablehnung hat geschrieben', v_name; END IF;
    v_m := v_m + 1;
  END LOOP;

  RAISE NOTICE 'PASS prop account delete vs overview [K1: % Konto-Arten, K2: % Ablehnungen]', v_n, v_m;
END $$;

ROLLBACK;
