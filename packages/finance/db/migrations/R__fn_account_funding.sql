-- ============================================================
-- fn_account_funding (READ, STABLE, RAISE-frei) -- Spar-Deckung eines Kontos: reicht das Geld fuer seine Dauerauftraege
--   und Sparplaene? Andere Frage als fn_account_outlook („reicht es bis zum naechsten Geldeingang, mit Puffer"):
--   Horizont finance.funding_horizon_months (Default 24), kein Puffer, keine Zinsen (P2P/Festgeld -> eher vorsichtig).
--   Tagesreihe = finance.fn_account_projection ab d0 (Tag nach dem bestaetigten Stand, sonst heute), ausgewertet ab heute.
--   Schwelle = Ziel-Geld des Kontos je Tag (Ziel-Geld ist nicht frei): Start =
--   Ziel-Geld heute (Saldo - finance.fn_account_free_balance), auf den Saldo gedeckelt (eine bestehende Ueber-Zuordnung
--   ist keine Luecke der Zukunft, die App zeigt sie am Stand; sie verdeckt aber nie Geld aus spaeteren Raten). Danach je
--   Ziel Tag fuer Tag: eingehende Raten legen Ziel-Geld dazu, Ausfuehrungen seiner Sparplaene von diesem Konto verbrauchen es, nie unter 0. Ein Kauf nimmt also auch
--   Geld aus frueheren Raten; was ein Kauf vor der Rate zu viel nimmt, zahlt freies Geld, die Rate danach gleicht es nicht
--   aus. Ohne Ziel-Geld = 0 (darunter platzt die Ausfuehrung).
--   Alltagsausgaben (everyday): ein reines Spar-/Verrechnungskonto hat keine ('none'). Hat das Konto Abgaenge, die weder
--   Uebertrag noch Sparplan/Sparziel/Vorsorge sind (Miete, Strom, Kredit -> Ausgabenkonto), zaehlt die Schaetzung aus den
--   Auszuegen netto (fn_account_everyday_per_day.per_day_net, 'estimated'); ohne Auszug oder solange die Schaetzung noch
--   nicht gestartet ist, ist sie unbekannt ('unknown'; ausser die Auszuege zeigen gar keine Ausgaben)
--   -> neutral statt eines falschen „gedeckt"; reicht das Geld in der Sammelphase schon ohne Alltag nicht, bleibt die
--   Warnung (Alltag macht die Luecke nur groesser) (ein Gehaltskonto mit Kartenzahlungen sahe sonst immer gruen aus).
--   Ein vom Nutzer festgelegter Betrag ('account') gilt immer, auch auf einem Konto ohne solche Abgaenge.
--   Gewollter Abbau aus Guthaben ist ohne Markierung durch den Nutzer keine Luecke:
--     alert = Stand faellt innerhalb von finance.funding_alert_months (Default 3, gedeckelt auf den Horizont) unter die
--             Schwelle,
--     warn  = innerhalb des Horizonts (runs_out_on = erster Tag unter der Schwelle), ok sonst,
--     neutral = Kurs fehlt (fx_gap) oder Alltagsausgaben unbekannt.
--   p_alert_only = true (probe beim App-Start): rechnet nur das alert-Fenster (billig); die Fenster-Regel lebt nur hier.
--   p_horizon_months (opt.) ersetzt den Config-Horizont (fn_transfer_free_end rechnet das Ende einer Umschichtung weiter).
--   monthly_in/out = Summe von finance.fn_account_flows (je Kette das massgebliche Glied) in Kontowaehrung.
--   Geplantes Ende (Umschichtung mit Enddatum): freistehende Uebertrags-Ketten (fn_recurring_owner NULL),
--   deren Kopf ein Ende hat (letzter Termin fn_recurring_last_due, heute..Horizont), sind ein gewollter Abbau:
--     drawdown    = {last_date (spaetester letzter Termin), monthly (Summe ab, positiv), target_account_id (Ziel der
--                   groessten), to_plan (Ziel bezahlt einen Sparplan)} nur fuer Abgaenge und nur im Zustand ok (der
--                   Abbau fasst kein Ziel-Geld an und ist bestimmbar; sonst bleibt die Warnung bzw. neutral);
--     inflow_ends = spaetester letzter Termin endender Zugaenge, wenn das Konto danach unter die Schwelle faellt
--                   (runs_out_on nach diesem Termin). Beide Felder liest nur finance.account_funding_overview (Berater);
--                   die App zeigt sie bewusst nicht.
--   timing_fixable (nur mit runs_out_on vor den letzten 31 Tagen des Horizonts, sonst NULL): behebt ein frueherer Tag der
--     Eingaenge die Luecke? Wahr, wenn kein Tag unter der Schwelle bleibt, sobald je Zufluss-Kette ihr naechster Termin der
--     folgenden 31 Tage schon da waere (jeder Dauerauftrag-Eingang bis zu einen Monat frueher). Falsch bei einem endenden Zubringer oder echtem Fehlbetrag;
--     fn_savings_funding_fold raet nur bei wahr zum Vorziehen.
--   Konsumenten: fn_account_low_state (Konten-Tab, Spiegel-Pille am Sparplan), fn_savings_funding_fold,
--   finance.account_funding_overview, fn_transfer_free_end.
--   Rueckgabe: {ok, account_id, currency, balance, monthly_in, monthly_out, everyday (none|unknown|estimated|account),
--   everyday_per_day, everyday_per_month, min_projected
--   (absoluter tiefster Stand), min_date, runs_out_on, horizon_end, state, fx_gap, reserved (Ziel-Geld am Start),
--   min_free (tiefster Stand minus Schwelle), min_free_date (sein Tag), drawdown, inflow_ends, timing_fixable}
--   | {ok:false, reason} (Kreditkonto, unbekannt)
--   Tests: tests/db/finance/test_fn_account_funding.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_funding(p_account_id int, p_alert_only boolean DEFAULT FALSE,
                                                      p_horizon_months int DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_acct     finance.accounts%ROWTYPE;
    v_today    DATE := CURRENT_DATE;
    v_d0       DATE;
    v_months   INT;
    v_alert    INT;
    v_until    DATE;
    v_spend    BOOLEAN;
    v_ev       RECORD;
    v_per_day  NUMERIC := 0;
    v_per_mon  NUMERIC := 0;
    v_everyday TEXT := 'none';
    v_bal      NUMERIC;
    v_min      NUMERIC;
    v_min_date DATE;
    v_out_on   DATE;
    v_gap      BOOLEAN;
    v_in       NUMERIC;
    v_out      NUMERIC;
    v_fgap     BOOLEAN;
    v_state    TEXT;
    v_res      NUMERIC;   -- Ziel-Geld heute (Schwelle am Start, auf den Saldo gedeckelt)
    v_plan     NUMERIC;   -- dasselbe ungedeckelt = Summe der Anteile
    v_now      NUMERIC;
    v_min_free NUMERIC;
    v_free_date DATE;
    v_drawdown JSONB;
    v_in_ends  DATE;
    v_fixable  BOOLEAN;
BEGIN
    SELECT * INTO v_acct FROM finance.accounts WHERE id = p_account_id;
    IF NOT FOUND OR v_acct.account_type = 'loan' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Funding is only available for non-loan accounts.');
    END IF;
    v_months := GREATEST(COALESCE(p_horizon_months, core.fn_config_require('finance', 'finance', 'funding_horizon_months')::int), 1);
    v_alert  := LEAST(GREATEST(core.fn_config_require('finance', 'finance', 'funding_alert_months')::int, 1),
                      v_months);
    IF p_alert_only THEN
        v_months := v_alert;
    END IF;
    v_d0    := COALESCE(v_acct.last_reconciled_at + 1, v_today);
    v_until := (v_today + make_interval(months => v_months))::date;

    SELECT round(COALESCE(sum(f.monthly) FILTER (WHERE f.side = 'in'), 0), 2),
           round(COALESCE(sum(f.monthly) FILTER (WHERE f.side = 'out'), 0), 2),
           COALESCE(bool_or(f.monthly IS NULL), false)
    INTO v_in, v_out, v_fgap
    FROM finance.fn_account_flows(p_account_id) f;
    v_spend := finance.fn_account_has_expenses(p_account_id);

    SELECT * INTO v_ev FROM finance.fn_account_everyday_per_day(p_account_id);
    IF v_spend OR v_ev.source = 'account' THEN
        v_per_day  := v_ev.per_day_net;
        v_per_mon  := v_ev.per_month_net;
        v_everyday := CASE WHEN v_ev.source = 'account' THEN 'account'
                           WHEN v_ev.source = 'estimate' THEN 'estimated'
                           -- bekannt 0 nur, wenn gar nichts abging: spends laesst Sonderausgaben weg, hier zaehlen sie mit
                           WHEN v_ev.spends IS FALSE AND NOT EXISTS (SELECT 1 FROM finance.fn_account_everyday_basis(p_account_id) b
                                                                      WHERE b.unmatched_out < 0 AND (b.counted OR v_ev.days_counted = 0)) THEN 'estimated'
                           ELSE 'unknown' END;
    END IF;

    -- Schwelle = Ziel-Geld auf dem Konto (fn_account_free_balance: Saldo - frei), Start auf den Saldo gedeckelt (eine
    -- schon bestehende Ueber-Zuordnung zeigt die App als Pille am Stand, sie ist keine Luecke der Zukunft)
    SELECT COALESCE(GREATEST(b.balance - finance.fn_account_free_balance(p_account_id), 0), 0), COALESCE(b.balance, 0)
      INTO v_plan, v_now
      FROM finance.accounts a LEFT JOIN finance.account_balances b ON b.account_id = a.id WHERE a.id = p_account_id;
    v_res := LEAST(v_plan, GREATEST(COALESCE(v_now, 0), 0));

    WITH s AS (
        SELECT * FROM finance.fn_account_projection(p_account_id, v_d0, v_until, v_per_day)
    ), f AS (
        -- je Vorkommen: Abfluss eines ziel-verknuepften Sparplans (verbraucht das Ziel-Geld seines Ziels) bzw. Zufluss
        -- einer Ziel-Rate (neues Ziel-Geld, nicht frei)
        SELECT pf.due_date, pf.amount, og.id AS g_out, sg.id AS g_in, h.head
          FROM finance.fn_account_planned_flows(p_account_id, v_d0, v_until) pf
         CROSS JOIN LATERAL (SELECT finance.fn_recurring_lineage_head(pf.recurring_payment_id) AS head) h
          LEFT JOIN finance.savings_plans sp ON pf.amount < 0 AND sp.recurring_payment_id = h.head AND sp.savings_goal_id IS NOT NULL
          LEFT JOIN finance.savings_goals og ON og.id = sp.savings_goal_id AND og.status = 'active'
          LEFT JOIN finance.savings_goals sg ON pf.amount > 0 AND sg.recurring_payment_id = h.head AND sg.status = 'active'
    ), n AS (
        SELECT COALESCE(f.g_out, f.g_in) AS goal_id, f.due_date, sum(f.amount) AS net FROM f
         WHERE f.g_out IS NOT NULL OR f.g_in IS NOT NULL GROUP BY 1, 2
    ), sh AS MATERIALIZED (
        SELECT gs.goal_id, GREATEST(gs.share_native, 0) AS share
          FROM finance.savings_goal_account_share gs
         WHERE gs.account_id = p_account_id AND gs.goal_status = 'active'
    ), run AS (
        -- laufende Summe je Ziel an seinen Terminen (share = Anteil heute)
        SELECT n.goal_id, n.due_date, COALESCE(sh.share, 0) AS share,
               COALESCE(sh.share, 0) + sum(n.net) OVER (PARTITION BY n.goal_id ORDER BY n.due_date) AS cum
          FROM n LEFT JOIN sh ON sh.goal_id = n.goal_id
    ), lvl AS (
        -- Ziel-Geld nach dem Termin: der bisher tiefste Stand unter 0 kam aus freiem Geld (gedeckelt bei 0)
        SELECT run.goal_id, run.due_date, run.share,
               run.cum - LEAST(min(run.cum) OVER w, 0) AS amt,
               GREATEST(LEAST(run.share, min(run.cum) OVER w), 0) AS kept   -- davon noch vom Anteil heute
          FROM run WINDOW w AS (PARTITION BY run.goal_id ORDER BY run.due_date)
    ), chg AS MATERIALIZED (   -- je Tag die Aenderung ueber alle Ziele; ohne MATERIALIZED rechnet der Planer sie je Tag neu
        SELECT x.due_date, sum(x.step) AS delta, sum(x.used) AS used
          FROM (SELECT lvl.due_date, lvl.amt - lag(lvl.amt, 1, lvl.share) OVER w AS step, lag(lvl.kept, 1, lvl.share) OVER w - lvl.kept AS used
                  FROM lvl WINDOW w AS (PARTITION BY lvl.goal_id ORDER BY lvl.due_date)) x
         GROUP BY x.due_date
    ), st AS (   -- was heute zu viel verplant ist (v_plan - v_res), fehlt nur, solange noch so viel vom Anteil heute uebrig ist
        SELECT s.day, s.bal, s.fx_gap, v_plan + COALESCE(sum(chg.delta) OVER w, 0)
                                       - LEAST(v_plan - v_res, v_plan - COALESCE(sum(chg.used) OVER w, 0)) AS thr
          FROM s LEFT JOIN chg ON chg.due_date = s.day WINDOW w AS (ORDER BY s.day)
    )
    SELECT (SELECT st.bal FROM st WHERE st.day = GREATEST(v_today, v_d0)),
           (SELECT st.bal FROM st WHERE st.day >= v_today ORDER BY st.bal, st.day LIMIT 1),
           (SELECT st.day FROM st WHERE st.day >= v_today ORDER BY st.bal, st.day LIMIT 1),
           (SELECT min(st.day) FROM st WHERE st.day >= v_today AND st.bal < st.thr),
           (SELECT min(st.bal - st.thr) FROM st WHERE st.day >= v_today),
           (SELECT st.day FROM st WHERE st.day >= v_today ORDER BY st.bal - st.thr, st.day LIMIT 1),
           COALESCE((SELECT bool_or(st.fx_gap) FROM st), false),
           -- frueherer Tag hilft: an jedem Tag unter der Schwelle reicht es, wenn je Zufluss-Kette ihr naechster Termin der
           -- folgenden 31 Tage schon da waere (je Kette einer: zwei Monatstermine liegen oft weniger als 31 Tage auseinander).
           -- Nur Tage, deren 31-Tage-Fenster im Horizont liegt; sonst fehlten Eingaenge nach v_until. Ziel-Raten zaehlen
           -- nicht: sie heben Stand und Schwelle gleich, vorgezogen aendern sie den freien Stand nicht.
           NOT EXISTS (SELECT 1 FROM st WHERE st.day >= v_today AND st.day <= v_until - 31 AND st.bal < st.thr
                         AND st.bal - st.thr + COALESCE((SELECT sum(n.amount) FROM (
                                 SELECT DISTINCT ON (f.head) f.amount FROM f
                                  WHERE f.amount > 0 AND f.g_in IS NULL AND f.due_date > st.day AND f.due_date <= st.day + 31
                                  ORDER BY f.head, f.due_date) n), 0) < 0)
    INTO v_bal, v_min, v_min_date, v_out_on, v_min_free, v_free_date, v_gap, v_fixable;
    v_bal := COALESCE(v_bal, finance.fn_get_balance_as_of(p_account_id, v_today), 0);
    v_gap := v_gap OR v_fgap;

    v_state := CASE WHEN v_gap OR (v_everyday = 'unknown' AND (v_out_on IS NULL OR v_ev.source = 'none')) THEN 'neutral'
                    WHEN v_out_on <= (v_today + make_interval(months => v_alert))::date THEN 'alert'
                    WHEN v_out_on IS NOT NULL THEN 'warn'
                    ELSE 'ok' END;

    -- je Kette das massgebliche Glied aus fn_account_flows
    WITH e AS (
        SELECT f.side, f.monthly, r.account_id, r.target_account_id, finance.fn_recurring_last_due(r.id) AS last_due
          FROM finance.fn_account_flows(p_account_id) f
          JOIN finance.recurring_payments r ON r.id = f.rp_id
         WHERE r.target_account_id IS NOT NULL AND finance.fn_recurring_owner(r.id) IS NULL
    ), ending AS (
        SELECT * FROM e WHERE e.last_due BETWEEN v_today AND v_until
    ), dd AS (
        SELECT max(x.last_due) AS last_date, round(-sum(x.monthly), 2) AS monthly,
               (array_agg(x.target_account_id ORDER BY x.monthly, x.target_account_id))[1] AS target
          FROM ending x WHERE x.side = 'out' AND x.account_id = p_account_id
        HAVING count(*) > 0
    )
    SELECT (SELECT jsonb_build_object('last_date', dd.last_date, 'monthly', dd.monthly, 'target_account_id', dd.target,
                                      'to_plan', EXISTS (SELECT 1 FROM finance.fn_funding_accounts() fa
                                                          WHERE fa.kind = 'plan' AND fa.account_id = dd.target))
              FROM dd WHERE v_state = 'ok'),
           (SELECT max(x.last_due) FROM ending x WHERE x.side = 'in' AND x.target_account_id = p_account_id
              HAVING v_out_on IS NOT NULL AND v_out_on > max(x.last_due))
      INTO v_drawdown, v_in_ends;

    RETURN jsonb_build_object('ok', true,
        'account_id', p_account_id, 'currency', v_acct.currency,
        'balance', round(v_bal, 2), 'monthly_in', v_in, 'monthly_out', v_out,
        'everyday', v_everyday, 'everyday_per_day', v_per_day, 'everyday_per_month', v_per_mon,
        'min_projected', round(v_min, 2), 'min_date', v_min_date, 'runs_out_on', v_out_on, 'horizon_end', v_until,
        'state', v_state, 'fx_gap', v_gap, 'reserved', round(v_res, 2), 'min_free', round(v_min_free, 2), 'min_free_date', v_free_date,
        'drawdown', v_drawdown, 'inflow_ends', v_in_ends,
        'timing_fixable', CASE WHEN v_out_on IS NOT NULL AND v_out_on <= v_until - 31 THEN v_fixable END);
END;
$$;

-- ============================================================
-- finance.fn_account_has_expenses(p_account_id) (READ, STABLE, Hilfs-fn) -- ist das Konto ein Ausgabenkonto?
--   true = es hat Abgaenge, die weder Uebertrag noch Sparplan/Sparziel/Vorsorge sind (Miete, Strom, Kredit).
--   Konsumenten: fn_account_funding, fn_household_everyday_month.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_has_expenses(p_account_id int)
RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1 FROM finance.fn_account_flows(p_account_id) f
        JOIN finance.recurring_payments r ON r.id = f.rp_id
        CROSS JOIN LATERAL (SELECT finance.fn_recurring_lineage_head(r.id) AS head) h
        WHERE f.side = 'out' AND r.target_account_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM finance.savings_plans sp WHERE sp.recurring_payment_id = h.head)
          AND NOT EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.recurring_payment_id = h.head)
          AND NOT EXISTS (SELECT 1 FROM finance.pension p WHERE p.recurring_payment_id = h.head));
END;
$$;
