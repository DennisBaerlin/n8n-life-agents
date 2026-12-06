-- ============================================================
-- finance.fn_subscription_overview() (READ, STABLE) — Abos und Gebuehren des Haushalts mit Jahreswert (Abo-Ueberblick)
--   Die eine Adresse fuer „was ist ein Abo, was eine Gebuehr“: Angebot (fn_subscription_offer_due), Karte nach „Ja“
--   (fn_prompt_answer_subscription_offer) und die Liste im Chat (fn_list_card_subscriptions) lesen nur hieraus.
--   Ketten aus finance.recurring_cashflow_classified (je Kette das massgebliche Glied): cashflow_class consumption, Ausgabe, kein
--   Uebertrag, keine Besitzer-Entitaet (fn_recurring_owner leer: keine Versicherung, kein Kredit, keine Vorsorge, kein Sparziel),
--   kein Kinder-Konto, kein Ausschluss-Wort (fn_subscription_excluded).
--     * Gebuehr: Name mit Gebuehren-Wort (fn_fee_word), ohne Betragsgrenze;
--     * Abo: sonst, Monatswert in EUR hoechstens finance.subscriptions_max_monthly (die View fuehrt Ausgaben negativ). Ohne Kurs
--       (monthly_equivalent_eur NULL) ist die Grenze nicht pruefbar: die Zeile bleibt, ohne EUR-Jahreswert (fx_gap).
--   Dazu je Konto (kein Kinder-Konto) eine Zeile „Gebuehren laut Kontoauszug“: Summe der Abbuchungen (amount < 0, Erstattungen zaehlen nicht) category fee der letzten
--   finance.subscriptions_fee_window_months Monate ohne recurring_payment_id (eine erkannte Gebuehren-Kette zaehlt sonst doppelt).
--   Jahreswert: Kette = fn_annual_equivalent im Takt, Buchungen = die Summe des Zeitraums; in EUR ueber fn_to_eur.
--   RUECKGABE {abos:[...], fees:[...], abo_count, fee_count, count, abo_year, fee_year, total_year (EUR, ohne Zeilen ohne Kurs),
--   fx_gap (Zahl der Zeilen ohne Kurs), kids_excluded (Haushalt hat Kinder-Konten), window_months}; Zeile {kind abo|fee|fee_booked,
--   head_id (Kette) | NULL, account_id, name (NULL bei fee_booked), amount (positiv, Kontowaehrung), currency, per (fn_period_per;
--   window bei fee_booked), annual, annual_eur, account_label (fn_account_label), fx_gap}; je Liste nach annual_eur absteigend.
-- finance.fn_subscription_card(p_ov jsonb) (READ, STABLE) — Karten-Spezifikation des Ueberblicks (Frage subscription_list)
--   Eingabe p_ov = Rueckgabe von fn_subscription_overview.
--   Text-Fassung (erste Zeile = Bildunterschrift mit Anzahl und Jahressumme, je Abschnitt Kopf und Zeilen, 🧪-Satz) und ab core.cards.list_min_rows Eintraegen ein Bild
--   (Vorlage list) mit hoechstens core.cards.list_max_rows Zeilen: die teuersten ueber beide Abschnitte; fehlen Zeilen, sagt das
--   Abschnitts-Band „alle n zusammen …“ und more „und n weitere unter „Als Text zeigen““. Nur ein Abschnitt in der Uebersicht -> ohne Ueberschrift
--   (Kopf traegt die Summe). Kopf „(ohne n Zahlung in Fremdwaehrung)“ bei Zeilen ohne Kurs, „(ohne Kinder)“ bei Kinder-Konten.
--   Option help (Spar-Tipps zeigen). RUECKGABE {card:{lines, picture?}, options, has_fees}
--   Tests: tests/db/finance/test_fn_subscription_overview.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_subscription_overview()
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_max   numeric := core.fn_config_require('finance', 'finance', 'subscriptions_max_monthly')::numeric;
    v_win   int     := core.fn_config_require('finance', 'finance', 'subscriptions_fee_window_months')::int;
    v_kids  text[]  := ARRAY(SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'child');
    v_rows  jsonb;
BEGIN
    WITH ch AS (
        SELECT c.id, c.name, c.amount, c.currency, c.account_id, c.account_label, c.schedule_unit, c.schedule_interval,
               c.schedule_days_of_month, c.monthly_equivalent_eur,
               COALESCE(finance.fn_recurring_lineage_head(c.id), c.id) AS head
          FROM finance.recurring_cashflow_classified c
         WHERE c.cashflow_class = 'consumption' AND c.amount < 0 AND c.target_account_id IS NULL
           AND (c.account_owner_person_id IS NULL OR NOT c.account_owner_person_id = ANY (v_kids))
           AND NOT finance.fn_subscription_excluded(c.name)
           AND finance.fn_recurring_owner(c.id) IS NULL
    ), chains AS (
        SELECT ch.*, finance.fn_fee_word(ch.name) AS fee,
               abs(finance.fn_annual_equivalent(ch.amount, ch.schedule_interval, ch.schedule_unit,
                                                COALESCE(cardinality(ch.schedule_days_of_month), 1))) AS annual
          FROM ch
    ), booked AS (
        SELECT t.account_id, a.currency, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
               sum(-t.amount) AS total
          FROM finance.transactions t
          JOIN finance.accounts a ON a.id = t.account_id
         WHERE t.category = 'fee' AND t.recurring_payment_id IS NULL AND t.amount < 0
           AND t.transaction_date > current_date - make_interval(months => v_win)
           AND (a.owner_person_id IS NULL OR NOT a.owner_person_id = ANY (v_kids))
         GROUP BY t.account_id, a.currency, a.emoji, a.account_type, a.name
    ), rws AS (
        SELECT CASE WHEN c.fee THEN 'fee' ELSE 'abo' END AS kind, c.head AS head_id, c.account_id, c.name, abs(c.amount) AS amount,
               c.currency, finance.fn_period_per(c.schedule_unit::text, c.schedule_interval, c.schedule_days_of_month) AS per,
               c.annual, finance.fn_to_eur(c.annual, c.currency::char(3)) AS annual_eur, c.account_label
          FROM chains c
         WHERE c.fee OR c.monthly_equivalent_eur IS NULL OR -c.monthly_equivalent_eur <= v_max
        UNION ALL
        SELECT 'fee_booked', NULL, b.account_id, NULL, b.total, b.currency, 'window', b.total,
               finance.fn_to_eur(b.total, b.currency::char(3)), b.account_label
          FROM booked b WHERE b.total > 0
    )
    SELECT jsonb_agg(jsonb_build_object('kind', r.kind, 'head_id', r.head_id, 'account_id', r.account_id, 'name', r.name,
                                        'amount', r.amount, 'currency', r.currency, 'per', r.per, 'annual', r.annual,
                                        'annual_eur', r.annual_eur, 'account_label', r.account_label, 'fx_gap', r.annual_eur IS NULL)
                     ORDER BY r.annual_eur DESC NULLS LAST, r.kind, lower(COALESCE(r.name, '')), r.account_id)
      INTO v_rows FROM rws r;
    v_rows := COALESCE(v_rows, '[]'::jsonb);

    RETURN (SELECT jsonb_build_object(
        'abos', COALESCE(jsonb_agg(e ORDER BY i) FILTER (WHERE e->>'kind' = 'abo'), '[]'::jsonb),
        'fees', COALESCE(jsonb_agg(e ORDER BY i) FILTER (WHERE e->>'kind' <> 'abo'), '[]'::jsonb),
        'abo_count', count(*) FILTER (WHERE e->>'kind' = 'abo'),
        'fee_count', count(*) FILTER (WHERE e->>'kind' <> 'abo'),
        'count', count(*),
        'abo_year', COALESCE(sum((e->>'annual_eur')::numeric) FILTER (WHERE e->>'kind' = 'abo'), 0),
        'fee_year', COALESCE(sum((e->>'annual_eur')::numeric) FILTER (WHERE e->>'kind' <> 'abo'), 0),
        'total_year', COALESCE(sum((e->>'annual_eur')::numeric), 0),
        'fx_gap', count(*) FILTER (WHERE (e->>'fx_gap')::boolean),
        'kids_excluded', EXISTS (SELECT 1 FROM finance.accounts a WHERE a.owner_person_id = ANY (v_kids)),
        'window_months', v_win)
      FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS x(e, i));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_subscription_overview() FROM public;

CREATE OR REPLACE FUNCTION finance.fn_subscription_card(p_ov jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_min    int   := core.fn_config_require('core', 'cards', 'list_min_rows')::int;
    v_max    int   := core.fn_config_require('core', 'cards', 'list_max_rows')::int;
    v_n      int   := COALESCE((p_ov->>'count')::int, 0);
    v_na     int   := COALESCE((p_ov->>'abo_count')::int, 0);
    v_nf     int   := COALESCE((p_ov->>'fee_count')::int, 0);
    v_win    jsonb := core.fn_ui_num(COALESCE((p_ov->>'window_months')::int, 0));
    v_kids   boolean := COALESCE((p_ov->>'kids_excluded')::boolean, false);
    v_gap    int   := COALESCE((p_ov->>'fx_gap')::int, 0);
    v_lines  jsonb := '[]'::jsonb;
    v_groups jsonb := '[]'::jsonb;
    v_shown  int   := 0;
    v_what   jsonb;
    v_note   jsonb;
    v_cap    jsonb;
    v_pic    jsonb;
    g        record;
    r        record;
    v_prow   jsonb;
    v_gsum   jsonb;
    v_rated  boolean;
    v_ngroups int := (CASE WHEN v_na > 0 THEN 1 ELSE 0 END) + (CASE WHEN v_nf > 0 THEN 1 ELSE 0 END);
BEGIN
    v_what := CASE WHEN v_na > 0 AND v_nf > 0
                   THEN core.fn_ui_tpl('finance.subscriptions.count_both', jsonb_build_object(
                            'abos', core.fn_list_count('finance.subscriptions.count_abo_one', 'finance.subscriptions.count_abo_other', v_na),
                            'fees', core.fn_list_count('finance.subscriptions.count_fee_one', 'finance.subscriptions.count_fee_other', v_nf)))
                   WHEN v_nf > 0 THEN core.fn_list_count('finance.subscriptions.count_fee_one', 'finance.subscriptions.count_fee_other', v_nf)
                   ELSE core.fn_list_count('finance.subscriptions.count_abo_one', 'finance.subscriptions.count_abo_other', v_na) END;
    v_cap := jsonb_build_object('key', CASE WHEN v_kids THEN 'finance.subscriptions.caption_kids' ELSE 'finance.subscriptions.caption' END,
                                'params', jsonb_build_object('what', v_what, 'sum', core.fn_ui_money((p_ov->>'total_year')::numeric, 'EUR')));
    v_lines := jsonb_build_array(jsonb_build_object('kind', 'text') || v_cap);

    -- Rangfolge ueber beide Abschnitte (teuerste zuerst, dieselbe Ordnung wie die Uebersicht): die ersten v_max kommen ins Bild
    FOR g IN SELECT * FROM (VALUES ('abo', 'abos', 'finance.subscriptions.group_abos', 1),
                                   ('fee', 'fees', 'finance.subscriptions.group_fees', 2)) AS x(k, arr, label_key, ord)
              ORDER BY ord LOOP
        CONTINUE WHEN jsonb_array_length(COALESCE(p_ov->g.arr, '[]'::jsonb)) = 0;
        -- Gruppe ganz ohne Kurs: Kopf ohne Summe (sonst stuende dort 0,00 €)
        v_rated := EXISTS (SELECT 1 FROM jsonb_array_elements(p_ov->g.arr) x WHERE x->>'annual_eur' IS NOT NULL);
        v_lines := v_lines || jsonb_build_array(CASE WHEN v_rated
            THEN jsonb_build_object('kind', 'label', 'key', 'finance.subscriptions.group_line',
                     'params', jsonb_build_object('label', core.fn_ui_tpl(g.label_key),
                                                  'sum', core.fn_ui_money((p_ov->>(g.k || '_year'))::numeric, 'EUR')))
            ELSE jsonb_build_object('kind', 'label', 'key', g.label_key) END);
        v_prow := '[]'::jsonb;
        FOR r IN
            SELECT e, i, (SELECT count(*) FROM (SELECT x FROM jsonb_array_elements(p_ov->'abos') x
                                                 UNION ALL SELECT x FROM jsonb_array_elements(p_ov->'fees') x) z
                           WHERE (z.x->>'annual_eur')::numeric > (e->>'annual_eur')::numeric
                              OR ((e->>'annual_eur') IS NULL AND (z.x->>'annual_eur') IS NOT NULL)) AS rank_before
              FROM jsonb_array_elements(p_ov->g.arr) WITH ORDINALITY AS y(e, i)
             ORDER BY i
        LOOP
            DECLARE
                v_name jsonb := CASE WHEN r.e->>'kind' = 'fee_booked' THEN core.fn_ui_tpl('finance.subscriptions.fee_booked_name')
                                     ELSE to_jsonb(r.e->>'name') END;
                v_per  jsonb := CASE WHEN r.e->>'per' = 'window'
                                     THEN core.fn_ui_tpl('finance.subscriptions.per_window', jsonb_build_object('n', v_win))
                                     ELSE core.fn_ui_tpl(finance.fn_price_up_per_key(r.e->>'per')) END;
                v_amt  jsonb := core.fn_ui_money((r.e->>'amount')::numeric, r.e->>'currency');
            BEGIN
                v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'row',
                    'key', CASE WHEN (r.e->>'fx_gap')::boolean THEN 'finance.subscriptions.row_line_fx' ELSE 'finance.subscriptions.row_line' END,
                    'params', jsonb_build_object('name', v_name, 'amount', v_amt, 'per', v_per, 'account', r.e->>'account_label')));
                -- ins Bild: die v_max teuersten; bei Gleichstand entscheidet die Reihenfolge der Abschnitte (Abos zuerst)
                IF v_shown < v_max AND r.rank_before < v_max THEN
                    v_shown := v_shown + 1;
                    v_prow := v_prow || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
                        'symbol', CASE WHEN r.e->>'kind' = 'fee_booked' THEN finance.fn_list_symbol('transaction', 'fee')
                                       ELSE finance.fn_list_symbol('recurring', 'expense') END,
                        'name', v_name, 'detail', r.e->>'account_label', 'value', v_amt, 'note', v_per,
                        'flag', CASE WHEN (r.e->>'fx_gap')::boolean THEN jsonb_build_object('text',
                                    core.fn_ui_tpl('finance.subscriptions.flag_fx'), 'tone', 'warn') END)));
                END IF;
            END;
        END LOOP;
        IF jsonb_array_length(v_prow) > 0 THEN
            v_gsum := CASE WHEN NOT v_rated THEN NULL
                           WHEN jsonb_array_length(v_prow) < jsonb_array_length(p_ov->g.arr)
                           THEN core.fn_ui_tpl('finance.subscriptions.group_sum_all', jsonb_build_object(
                                    'n', core.fn_ui_num(jsonb_array_length(p_ov->g.arr)),
                                    'sum', core.fn_ui_money((p_ov->>(g.k || '_year'))::numeric, 'EUR')))
                           ELSE core.fn_ui_tpl('finance.subscriptions.group_sum', jsonb_build_object(
                                    'sum', core.fn_ui_money((p_ov->>(g.k || '_year'))::numeric, 'EUR'))) END;
            v_groups := v_groups || jsonb_build_array(CASE WHEN v_ngroups > 1
                THEN jsonb_strip_nulls(jsonb_build_object('label', core.fn_ui_tpl(g.label_key), 'sum', v_gsum, 'rows', v_prow))
                ELSE jsonb_build_object('rows', v_prow) END);
        END IF;
    END LOOP;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', 'finance.subscriptions.rule_hint'));

    IF v_n >= v_min THEN
        v_note := CASE WHEN v_gap > 0 THEN core.fn_list_count('finance.subscriptions.pic_note_fx_one', 'finance.subscriptions.pic_note_fx_other', v_gap)
                       ELSE core.fn_ui_tpl('finance.subscriptions.pic_note') END;
        IF v_kids THEN
            v_note := core.fn_ui_tpl('core.list.without_kids', jsonb_build_object('note', v_note));
        END IF;
        v_pic := jsonb_build_object('template', 'list',
            'data', jsonb_strip_nulls(jsonb_build_object(
                'title', core.fn_ui_tpl(CASE WHEN v_nf > 0 THEN 'finance.subscriptions.pic_title_fees' ELSE 'finance.subscriptions.pic_title' END),
                'headline', core.fn_ui_money((p_ov->>'total_year')::numeric, 'EUR'),
                'headline_note', v_note,
                'groups', v_groups,
                'more', CASE WHEN v_n > v_shown THEN core.fn_ui_tpl('finance.subscriptions.pic_more',
                                                       jsonb_build_object('n', core.fn_ui_num(v_n - v_shown))) END,
                'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(current_date))))),
            'caption', v_cap);
    END IF;
    RETURN jsonb_build_object(
        'card', jsonb_strip_nulls(jsonb_build_object('lines', v_lines, 'picture', v_pic)),
        'options', jsonb_build_array(jsonb_build_object('key', 'help', 'label_key', 'finance.subscriptions.btn_help')),
        'has_fees', v_nf > 0);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_subscription_card(jsonb) FROM public;
