-- tests/db/core/test_config_runtime_switch.sql
-- core.config, Kategorie runtime: runtime.kern_packages nennt die Pakete, deren Agent im Dienst provisioning/kern antwortet.
--   (1) CHECK config_runtime_value_check: nur Paket-ids mit Komma als Wert und als Standard; sonst check_violation.
--   (2) Andere Kategorien bleiben frei (der CHECK greift nur bei category = 'runtime').
--   (3) Lesen wie die Naht in agent.sub_dispatch_agent (Knoten Runtime switch): Paket in der Liste = true, sonst false;
--       fehlt die Zeile, wirft der Pflicht-Leser (die Naht bleibt dann bei n8n).
BEGIN;

DO $$
DECLARE v text; v_in boolean;
BEGIN
  INSERT INTO core.config (category, key, value, default_value, package) VALUES ('runtime', '__t_list', 'none', 'none', '__tpkg');

  FOREACH v IN ARRAY ARRAY['', 'Career', 'career, finance', ' career', 'career,', ',career', 'career;finance', '9pkg'] LOOP
    BEGIN
      UPDATE core.config SET value = v WHERE category = 'runtime' AND key = '__t_list';
      RAISE EXCEPTION 'FAIL [1 wert] runtime = "%" wurde akzeptiert', v;
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
      UPDATE core.config SET default_value = v WHERE category = 'runtime' AND key = '__t_list';
      RAISE EXCEPTION 'FAIL [1 standard] runtime-Standard = "%" wurde akzeptiert', v;
    EXCEPTION WHEN check_violation THEN NULL;
    END;
  END LOOP;

  FOREACH v IN ARRAY ARRAY['none', 'career', 'career,finance', 'my_pkg2,career'] LOOP
    UPDATE core.config SET value = v WHERE category = 'runtime' AND key = '__t_list';
  END LOOP;

  -- (3) derselbe Ausdruck wie im Knoten Runtime switch
  UPDATE core.config SET value = 'career,finance' WHERE category = 'runtime' AND key = '__t_list';
  SELECT 'finance' = ANY (string_to_array(core.fn_config_require('__tpkg', 'runtime', '__t_list'), ',')) INTO v_in;
  IF v_in IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [3 lesen] finance steht in der Liste, bekam %', v_in; END IF;
  SELECT 'fin' = ANY (string_to_array(core.fn_config_require('__tpkg', 'runtime', '__t_list'), ',')) INTO v_in;
  IF v_in IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 lesen] ein Teilwort darf nicht treffen, bekam %', v_in; END IF;
  UPDATE core.config SET value = 'none' WHERE category = 'runtime' AND key = '__t_list';
  SELECT 'career' = ANY (string_to_array(core.fn_config_require('__tpkg', 'runtime', '__t_list'), ',')) INTO v_in;
  IF v_in IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 lesen] none = kein Paket, bekam %', v_in; END IF;
  BEGIN
    PERFORM core.fn_config_require('__tpkg', 'runtime', '__t_fehlt');
    RAISE EXCEPTION 'FAIL [3 lesen] fehlende Zeile muss werfen';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;

  -- (2) eine andere Kategorie nimmt denselben freien Text weiter an
  INSERT INTO core.config (category, key, value, package) VALUES ('__tcat', '__t_frei', 'Career, x', '__tpkg');

  RAISE NOTICE 'PASS core.config runtime.kern_packages [Listen-Form, Lesen, andere Kategorien frei]';
END $$;

ROLLBACK;
