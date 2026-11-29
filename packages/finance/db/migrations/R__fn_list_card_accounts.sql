-- ============================================================
-- finance.fn_list_card_accounts(p jsonb) (READ) — Liste „Konten“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Schluessel accounts). Haushalts-Zeilen = finance.fn_app_accounts_listed (die eine
--   Konten-Regel: aktive cash/fixed_deposit/p2p ohne Kinder-Konten) + Bargeld (Kontoart wallet, Textvergleich: der
--   Typ entsteht in einer eigenen Migration; die Uebersicht zeigt ihn noch nicht); Kinder-Konten derselben
--   Arten in der Gruppe kids.
--   Depots fehlen (ihr Marktwert hat sein Zuhause im Depot-Bildschirm, account_overview.balance ist dafuer kein Wert),
--   Kreditkonten auch (Zuhause: Liste „Kredite“).
--   Zeile: Konto-Zeichen (finance.fn_account_emoji), Name, Saldo in Kontowaehrung; Einzelheiten Bank, Inhaber
--   („gemeinsam“ bei owner_person_id NULL, nie die View-Spalte account_holder), Festgeld-Ende.
--   Note „zusammen {sum}“ = Summe balance_eur der Haushalts-Zeilen; entfaellt, wenn einem Konto mit Saldo der Kurs fehlt.
--   Sichtbarkeit: nur owner/partner, sonst forbidden. SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC.
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 (gaps leer) | {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_accounts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_accounts(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_pid   text;
    v_hh    jsonb;
    v_kids  jsonb;
    v_n     int;
    v_sum   numeric;
    v_gap   boolean;
BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF jsonb_typeof(p) IS DISTINCT FROM 'object' OR jsonb_typeof(p -> 'person_id') IS DISTINCT FROM 'string' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'bad_request');
    END IF;
    v_pid := p ->> 'person_id';
    IF NOT core.fn_app_sees_household(v_pid) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;

    WITH listed AS (SELECT finance.fn_app_accounts_listed(v_pid) AS id),
    rws AS (
        SELECT (ao.id IN (SELECT id FROM listed) OR (ao.account_type::text = 'wallet' AND hp.role IS DISTINCT FROM 'child')) AS hh,
               ao.name, ao.balance_eur,
               (ao.balance <> 0 AND ao.balance_eur IS NULL) AS fxgap,
               jsonb_build_object(
                   'symbol', finance.fn_account_emoji(a.emoji, a.account_type),
                   'name', ao.name,
                   'value', core.fn_ui_money(ao.balance, ao.currency),
                   'note', NULL,
                   'detail', core.fn_list_parts(
                       to_jsonb(NULLIF(ao.bank, '')),
                       CASE WHEN ao.owner_person_id IS NULL THEN core.fn_ui_tpl('core.list.joint') ELSE to_jsonb(hp.full_name) END,
                       CASE WHEN ao.fixed_deposit_maturity_date IS NOT NULL THEN core.fn_ui_tpl('core.list.until',
                                jsonb_build_object('date', core.fn_ui_date(ao.fixed_deposit_maturity_date))) END),
                   'flag', NULL,
                   'kid', COALESCE(hp.role = 'child', false)) AS r
          FROM finance.account_overview ao
          JOIN finance.accounts a ON a.id = ao.id
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = ao.owner_person_id
         WHERE ao.id IN (SELECT id FROM listed)
            OR (ao.status = 'active' AND ao.account_type::text IN ('cash', 'fixed_deposit', 'p2p', 'wallet')
                AND (hp.role = 'child' OR ao.account_type::text = 'wallet'))
    )
    SELECT count(*), sum(balance_eur) FILTER (WHERE hh), bool_or(fxgap) FILTER (WHERE hh),
           jsonb_agg(r ORDER BY lower(name)) FILTER (WHERE hh), jsonb_agg(r ORDER BY lower(name)) FILTER (WHERE NOT hh)
      INTO v_n, v_sum, v_gap, v_hh, v_kids FROM rws;

    RETURN core.fn_list_card_result(v_n, '{}'::jsonb, core.fn_ui_tpl('finance.list.title.accounts'),
        CASE WHEN v_n > 0 THEN core.fn_list_count('finance.list.count.account_one', 'finance.list.count.account_other', v_n) END,
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false)
             THEN core.fn_ui_tpl('finance.list.note.balance', jsonb_build_object('sum', core.fn_ui_money(v_sum, 'EUR'))) END,
        ARRAY[core.fn_list_group('accounts', core.fn_ui_tpl('finance.list.group.accounts'), v_hh),
              core.fn_list_group('kids', core.fn_ui_tpl('core.list.group_kids'), v_kids, NULL, NULL, true)],
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false) THEN core.fn_ui_money(v_sum, 'EUR') END,
        core.fn_ui_tpl('finance.list.sum_note.balance'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_accounts(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
