-- ============================================================
-- finance.fn_advisor_alert_prompt(p_alert, p_chat) — Berater-Punkt als offene Frage (Spar-Deckung, Plan-Luecken) (READ)
--   Registry-fn core.advisors.alert_prompt_fn (Manifest advisors.finance.alert_prompt_fn), gerufen von
--   core.fn_advisor_alert_prompts. Nur savings_funding (fn_advisor_funding_alerts) mit picture_values und plan_gaps mit plan_button
--   (fn_advisor_plan_gap_alerts, Karte ohne Bild, Knopf plan:finance); sonst NULL (der Punkt bleibt Zeile der Sammel-Meldung).
--   „Konto wird knapp“ hat eine eigene Meldung mit eigenem Schalter: finance.fn_account_short_due.
--   Rueckgabe {kind:'plan_point', card:{lines (Text-Fassung = die Saetze des Punkts, msg), picture, extra_buttons [Lösungen zeigen
--   plan:ask:finance:savings_funding:<konto>, Plan-Hinweise abschalten cron_off:drift_check]}, options:[], payload:{metric_key,
--   subject, account_id, label}, open_key (Eintrag in finance.fn_open_items)}; bei plan_gaps entfallen picture und account_id.
--   Familie: finance.fn_account_short_values(p_o) — Bild-Werte aus einem fn_account_outlook-Ergebnis (Aufrufer fn_advisor_hints).
--   Familie: finance.fn_account_short_everyday(p_v) — der Satz zu den eingerechneten Alltagsausgaben: festgelegt, geschaetzt oder
--     noch keine; steht immer hinter der Warnung (Unterschrift finance.account_short.with_everyday {main, everyday}).
--   Familie: finance.fn_account_short_picture(p_kind, p_v) — Bild-Spezifikation {template progress, data, caption} mit
--     typisierten Werten (gerendert beim Senden in core.fn_render_prompt): p_kind account_coverage (p_v = picture_values:
--     account_label, currency, min, min_date, short_date, single, buffer, has_history?, everyday_known?, suggestion?) oder savings_funding
--     (account_label, currency, min, min_date, runs_out_on). Marke „ins Minus“ (alert, Tiefstand < 0) bzw. „unter dem
--     Puffer“ (warn); Umbuchen-Zeile nur mit suggestion; ohne Kontoauszug und eigenen Betrag (has_history und
--     everyday_known = false) ohne Puffer-Zeile; in der Sammelphase sagt eine Zeile, dass der Alltag fehlt.
--   STABLE, INVOKER, search_path gepinnt. plpgsql (late-bound).
--   Tests: tests/db/finance/test_fn_advisor_alert_prompt.sql
-- ============================================================
-- finance.fn_account_short_values(p_o) — die Bild-Werte eines Punkts account_coverage aus dem Ergebnis von
--   finance.fn_account_outlook: roh und typisiert, ohne
--   Sprache {account_id, account_label, currency, min, min_date, short_date, single, buffer, shortfall, default_buffer,
--   provisional, everyday_source, everyday_per_month (positiv), suggestion {amount, by_date, from_account_label} | NULL}.
CREATE OR REPLACE FUNCTION finance.fn_account_short_values(p_o jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN jsonb_build_object(
        'account_id', (p_o->>'account_id')::int,
        'account_label', COALESCE(p_o->>'account_label', finance.fn_account_label_of((p_o->>'account_id')::int, p_o->>'account_name')),
        'currency', p_o->>'currency', 'min', (p_o->>'min_projected')::numeric, 'min_date', (p_o->>'min_date')::date,
        'short_date', COALESCE((p_o->>'short_date')::date, (p_o->>'min_date')::date),
        'single', COALESCE(p_o->>'short_date', p_o->>'min_date') IS NOT DISTINCT FROM p_o->>'min_date',
        'buffer', (p_o->>'buffer')::numeric, 'shortfall', (p_o->>'shortfall')::numeric,
        'has_history', COALESCE((p_o->>'has_history')::boolean, true),
        'everyday_known', COALESCE((p_o->>'everyday_known')::boolean, true),
        'everyday_source', p_o->>'everyday_source', 'everyday_per_month', abs((p_o->>'everyday_per_month')::numeric),
        'default_buffer', p_o->>'buffer_source' = 'default', 'provisional', COALESCE((p_o->>'provisional')::boolean, false),
        'suggestion', CASE WHEN jsonb_typeof(p_o->'suggestion') = 'object' THEN jsonb_build_object(
            'amount', (p_o->'suggestion'->>'amount')::numeric, 'by_date', (p_o->'suggestion'->>'by_date')::date,
            'from_account_label', COALESCE(p_o->'suggestion'->>'from_account_label',
                                           finance.fn_account_label_by_name(p_o->'suggestion'->>'from_account'))) END);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_values(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_everyday(p_v jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE p_v->>'everyday_source'
        WHEN 'account' THEN core.fn_ui_tpl('finance.account_short.everyday_account',
                 jsonb_build_object('per_month', core.fn_ui_money((p_v->>'everyday_per_month')::numeric, p_v->>'currency')))
        -- eine Schaetzung auf den Cent taeuschte Genauigkeit vor
        WHEN 'estimate' THEN core.fn_ui_tpl('finance.account_short.everyday_estimate',
                 jsonb_build_object('per_month', core.fn_ui_money((p_v->>'everyday_per_month')::numeric, p_v->>'currency', false, true)))
        -- bekannt ohne Betrag = die Auszuege zeigen keine (finance.fn_account_outlook everyday_known)
        ELSE core.fn_ui_tpl(CASE WHEN COALESCE((p_v->>'everyday_known')::boolean, false) THEN 'finance.account_short.everyday_none'
                                 ELSE 'finance.account_short.everyday_missing' END, '{}'::jsonb) END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_everyday(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_account_short_picture(p_kind text, p_v jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_cur  text := COALESCE(p_v->>'currency', 'EUR');
    v_acct text := p_v->>'account_label';
    v_min  numeric := (p_v->>'min')::numeric;
    v_flag jsonb := CASE WHEN v_min < 0
                         THEN jsonb_build_object('text', core.fn_ui_tpl('finance.account_short.flag_minus', '{}'::jsonb), 'tone', 'alert')
                         ELSE jsonb_build_object('text', core.fn_ui_tpl('finance.account_short.flag_under', '{}'::jsonb), 'tone', 'warn') END;
    v_s    jsonb := CASE WHEN jsonb_typeof(p_v->'suggestion') = 'object' THEN p_v->'suggestion' END;
    v_rows jsonb;
    v_cap  jsonb;
    v_title jsonb;
BEGIN
    IF p_kind = 'savings_funding' THEN
        v_title := core.fn_ui_tpl('finance.account_short.pic_title_funding',
                       jsonb_build_object('account', v_acct, 'date', core.fn_ui_date((p_v->>'runs_out_on')::date)));
        v_rows := jsonb_build_array(jsonb_build_object('symbol', '🐷', 'name', v_acct,
            -- das Datum steht nur im Titel; rechts der niedrigste Kontostand
            'value', core.fn_ui_money(v_min, v_cur),
            'note', core.fn_ui_tpl('finance.account_short.row_funding_note', '{}'::jsonb),
            'detail', core.fn_ui_tpl('finance.account_short.row_funding_detail', '{}'::jsonb),
            -- ein Sparkonto hat keinen Puffer: Marke nur bei Minus (sonst sagte sie dasselbe wie der Titel)
            'flag', CASE WHEN v_min < 0 THEN v_flag END));
        v_cap := jsonb_build_object('key', 'finance.hint.funding_runs_out',
                     'params', jsonb_build_object('account', v_acct, 'date', core.fn_ui_date((p_v->>'runs_out_on')::date)));
    ELSIF COALESCE((p_v->>'has_history')::boolean, true) IS FALSE AND COALESCE((p_v->>'everyday_known')::boolean, false) IS FALSE THEN
        v_title := core.fn_ui_tpl('finance.account_short.pic_title', jsonb_build_object('account', v_acct));
        v_rows := jsonb_build_array(jsonb_build_object('symbol', '🏦',
            'name', core.fn_ui_tpl('finance.account_short.row_no_statement', '{}'::jsonb),
            'detail', core.fn_ui_tpl('finance.account_short.row_no_statement_detail', '{}'::jsonb), 'flag', v_flag));
        v_cap := jsonb_build_object('key', 'finance.hint.account_short',
                     'params', jsonb_build_object('account', v_acct, 'date', core.fn_ui_date((p_v->>'min_date')::date),
                                                  'amount', core.fn_ui_money(greatest(-v_min, 0), v_cur)));
    ELSE
        v_title := core.fn_ui_tpl('finance.account_short.pic_title', jsonb_build_object('account', v_acct));
        v_rows := jsonb_build_array(jsonb_build_object('symbol', '🛟',
            'name', core.fn_ui_tpl('finance.account_short.row_buffer', '{}'::jsonb),
            'value', core.fn_ui_money((p_v->>'buffer')::numeric, v_cur),
            'note', core.fn_ui_tpl('finance.account_short.row_buffer_note', '{}'::jsonb),
            'detail', core.fn_ui_tpl(CASE WHEN (p_v->>'single')::boolean THEN 'finance.account_short.row_buffer_gone_on'
                                          ELSE 'finance.account_short.row_buffer_gone_from' END,
                                     jsonb_build_object('date', core.fn_ui_date((p_v->>'short_date')::date))),
            'flag', v_flag))
            || CASE WHEN COALESCE((p_v->>'everyday_known')::boolean, true) THEN '[]'::jsonb
                    ELSE jsonb_build_array(jsonb_build_object('symbol', '🛒',
                        'name', core.fn_ui_tpl('finance.account_short.row_no_everyday', '{}'::jsonb),
                        'detail', core.fn_ui_tpl('finance.account_short.row_no_everyday_detail', '{}'::jsonb))) END
            -- Symbol der Umbuchen-Zeile = Zeichen des Quell-Kontos
            || CASE WHEN v_s IS NOT NULL THEN jsonb_build_array(jsonb_build_object('symbol', finance.fn_account_label_symbol(v_s->>'from_account_label', '💸'),
                   'name', core.fn_ui_tpl('finance.account_short.row_move', jsonb_build_object('date', core.fn_ui_date((v_s->>'by_date')::date))),
                   'value', core.fn_ui_money((v_s->>'amount')::numeric, v_cur),
                   'note', core.fn_ui_tpl('finance.account_short.row_move_note', '{}'::jsonb),
                   'detail', core.fn_ui_tpl('finance.account_short.row_move_detail', jsonb_build_object('from', v_s->>'from_account_label'))))
                    ELSE '[]'::jsonb END;
        v_cap := jsonb_build_object(
            'key', CASE WHEN (p_v->>'single')::boolean THEN 'finance.account_short.caption_single' ELSE 'finance.account_short.caption' END
                   || CASE WHEN v_s IS NOT NULL THEN '_move' ELSE '' END,
            'params', jsonb_build_object('account', v_acct, 'date', core.fn_ui_date((p_v->>'short_date')::date),
                'buffer', core.fn_ui_money((p_v->>'buffer')::numeric, v_cur),
                'amount', CASE WHEN v_s IS NOT NULL THEN core.fn_ui_money((v_s->>'amount')::numeric, v_cur) END,
                'by', CASE WHEN v_s IS NOT NULL THEN core.fn_ui_date((v_s->>'by_date')::date) END,
                'from', v_s->>'from_account_label'));
    END IF;
    IF p_kind <> 'savings_funding' AND p_v ? 'everyday_source' THEN
        v_cap := jsonb_build_object('key', 'finance.account_short.with_everyday', 'params', jsonb_build_object(
                     'main', core.fn_ui_tpl(v_cap->>'key', v_cap->'params'), 'everyday', finance.fn_account_short_everyday(p_v)));
    END IF;
    RETURN jsonb_build_object('template', 'progress',
        'data', jsonb_build_object('title', v_title,
            'headline', core.fn_ui_money(v_min, v_cur),
            'headline_note', core.fn_ui_tpl('finance.account_short.pic_low_on', jsonb_build_object('date', core.fn_ui_date((p_v->>'min_date')::date))),
            'cells', 0, 'filled', 0, 'rows', v_rows,
            'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(current_date)))),
        'caption', v_cap);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_short_picture(text, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_advisor_alert_prompt(p_alert jsonb, p_chat text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pv    jsonb := p_alert->'picture_values';
    v_lines jsonb := COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', CASE WHEN i = 1 THEN 'warning' ELSE 'text' END,
                                                                   'key', m->>'value', 'params', COALESCE(m->'params', '{}'::jsonb)) ORDER BY i)
                                 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_alert->'msg') = 'array' THEN p_alert->'msg' ELSE '[]'::jsonb END)
                                      WITH ORDINALITY AS x(m, i)
                                WHERE m->>'kind' = 'tpl' AND NULLIF(m->>'value', '') IS NOT NULL), '[]'::jsonb);
BEGIN
    -- Plan-Luecken: Karte ohne Bild mit dem Plan-Knopf (plan:finance = derselbe Weg wie der Plan-Knopf im Menue;
    -- plan:resume ginge nur bei offenem Entwurf); nur Notreserve -> NULL (ihr Weg ist der Buchhalter, kein Knopf)
    IF p_alert->>'kind' = 'plan_gaps' THEN
        IF COALESCE((p_alert->>'plan_button')::boolean, false) IS FALSE THEN
            RETURN NULL;
        END IF;
        RETURN jsonb_build_object('kind', 'plan_point',
            'card', jsonb_build_object('lines', v_lines,
                'extra_buttons', jsonb_build_array(
                    jsonb_build_object('label_key', 'finance.advisor.btn_plan_resume', 'data', 'plan:finance'),
                    jsonb_build_object('label_key', 'core.advisor.btn_off', 'data', 'cron_off:drift_check'))),
            'options', '[]'::jsonb,
            'payload', jsonb_build_object('metric_key', p_alert->>'metric_key', 'subject', p_alert->>'metric_key', 'label', 'plan gaps'), 'open_key', 'plan_gaps');
    END IF;
    IF p_alert->>'kind' IS DISTINCT FROM 'savings_funding' OR jsonb_typeof(v_pv) IS DISTINCT FROM 'object'
       OR COALESCE(v_pv->>'account_id', '') !~ '^[0-9]{1,9}$' THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('kind', 'plan_point',
        'card', jsonb_build_object(
            'lines', v_lines,
            'picture', finance.fn_account_short_picture('savings_funding', v_pv),
            'extra_buttons', jsonb_build_array(
                jsonb_build_object('label_key', 'finance.account_short.btn_what', 'data', 'plan:ask:finance:savings_funding:' || (v_pv->>'account_id')),
                jsonb_build_object('label_key', 'core.advisor.btn_off', 'data', 'cron_off:drift_check'))),
        'options', '[]'::jsonb,
        'payload', jsonb_build_object('metric_key', p_alert->>'metric_key', 'subject', p_alert->>'metric_key', 'account_id', (v_pv->>'account_id')::int,
                                      'label', 'account short ' || (v_pv->>'account_id')), 'open_key', 'plan_funding');
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_advisor_alert_prompt(jsonb, text) FROM public;
