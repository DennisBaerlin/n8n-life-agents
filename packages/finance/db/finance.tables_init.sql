-- ============================================================
-- Finance Package — Schema "finance" (Tabellen praefixlos; das Schema ist der Namespace)
-- Usage:   psql -U <user> -d <database> -f finance.tables_init.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS finance;

-- Required for exclusion constraint on overlapping date ranges
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ============================================================
-- Umzug agent.finance_* -> finance.* (idempotent, beide Pfade korrekt):
--   Fresh-DB: keine agent.finance_*-Objekte -> alle Guards no-op; die CREATE-Statements unten legen
--             den Endzustand an.
--   Bestands-DB (lifeagents update): die Guards verschieben die echten Daten zuerst (SET SCHEMA + Praefix-
--             Strip) -> die CREATE ... IF NOT EXISTS / CREATE TYPE (duplicate_object) unten skippen, kein
--             Datenverlust. Owned Sequences ziehen mit ALTER TABLE SET SCHEMA automatisch um (PG-Doku).
--   ENUMs zuerst (nur SET SCHEMA, Name bleibt), dann Tabellen (SET SCHEMA + RENAME ohne finance_-Praefix);
--   Spalten referenzieren ENUMs per OID -> Move-Reihenfolge unkritisch. Die agent.fn_*-Orphans droppt
--   R__zz_drop_agent_finance_orphans.sql.
-- ============================================================
DO $$
DECLARE e TEXT;
BEGIN
    FOREACH e IN ARRAY ARRAY[
        'account_type','account_status','schedule_unit','loan_status','payment_status',
        'property_status','insurance_status','goal_status','pension_type','pension_status',
        'transaction_category'
    ] LOOP
        IF to_regtype('agent.'||e) IS NOT NULL AND to_regtype('finance.'||e) IS NULL THEN
            EXECUTE format('ALTER TYPE agent.%I SET SCHEMA finance', e);
        END IF;
    END LOOP;
END $$;

DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT * FROM (VALUES
        ('finance_currencies','currencies'),
        ('finance_fx_rates','fx_rates'),
        ('finance_accounts','accounts'),
        ('finance_account_interest_rates','account_interest_rates'),
        ('finance_account_balances','account_balances'),
        ('finance_depot_holdings','depot_holdings'),
        ('finance_recurring_payments','recurring_payments'),
        ('finance_recurring_payment_skips','recurring_payment_skips'),
        ('finance_real_estate','real_estate'),
        ('finance_pension','pension'),
        ('finance_pension_statements','pension_statements'),
        ('finance_loans','loans'),
        ('finance_insurances','insurances'),
        ('finance_savings_goals','savings_goals'),
        ('finance_savings_goal_allocations','savings_goal_allocations'),
        ('finance_savings_plans','savings_plans'),
        ('finance_transactions','transactions'),
        ('finance_transaction_audit','transaction_audit')
    ) AS m(src, dst) LOOP
        IF to_regclass('agent.'||r.src) IS NOT NULL AND to_regclass('finance.'||r.dst) IS NULL THEN
            EXECUTE format('ALTER TABLE agent.%I SET SCHEMA finance', r.src);
            EXECUTE format('ALTER TABLE finance.%I RENAME TO %I', r.src, r.dst);
        END IF;
    END LOOP;
END $$;

-- ============================================================
-- ENUM TYPES
-- ============================================================

DO $$ BEGIN
    CREATE TYPE finance.account_type AS ENUM (
        'cash',
        'p2p',
        'stocks_depot',
        'crypto_depot',
        'fixed_deposit',
        'loan'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- Bargeld (Geldboerse): eigene Kontoart, damit jeder Filter account_type = 'cash' (Monats-Check, Puffer, IBAN-Lernen,
-- Notreserve, Verrechnungskonto) es ohne Zusatz ausschliesst; summierende Stellen nehmen es ausdruecklich auf.
-- Nie in einem DO-Block oder V__ dieses Applies als Enum-Literal nutzen (unsafe use of new value): Vergleiche ueber ::text.
ALTER TYPE finance.account_type ADD VALUE IF NOT EXISTS 'wallet';

DO $$ BEGIN
    CREATE TYPE finance.account_status AS ENUM (
        'active',
        'closed'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.schedule_unit AS ENUM (
        'day',
        'week',
        'month',
        'year'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.loan_status AS ENUM (
        'active',
        'paused',
        'paid_off',
        'refinanced'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.payment_status AS ENUM (
        'active',
        'paused'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.property_status AS ENUM (
        'active',
        'sold'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.insurance_status AS ENUM (
        'active',
        'cancelled',
        'expired'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.goal_status AS ENUM (
        'active',
        'completed',
        'cancelled'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Pension / Altersvorsorge (German 3-pillar model). statutory = gesetzliche Rente,
-- occupational = betriebliche Altersvorsorge (bAV); riester/ruerup/private = 3rd pillar.
DO $$ BEGIN
    CREATE TYPE finance.pension_type AS ENUM (
        'statutory',
        'occupational',
        'riester',
        'ruerup',
        'private'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.pension_status AS ENUM (
        'active',
        'paused',
        'paid_out'
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    CREATE TYPE finance.transaction_category AS ENUM (
        'disbursement',    -- Kreditauszahlung (+ Giro, - Kreditkonto)
        'loan_payment',    -- Kreditrate verlässt Girokonto (-)
        'principal',       -- Tilgungsanteil auf Kreditkonto (+)
        'settlement',      -- Kreditablösung / Umschuldungsausgleich (+)
        'buy',             -- Depot-Kauf (Settlement-Konto -, shares +)
        'sell',            -- Depot-Verkauf (Settlement-Konto +, shares -)
        'dividend',        -- Dividendenausschüttung (Settlement-Konto +)
        'interest',        -- Zinsgutschrift
        'transfer',        -- Überweisung zwischen eigenen Konten
        'fee',             -- Trade-unabhängige Gebühren (Depot-/Kontoführung); nicht für Order-Gebühren
        'reconciliation',  -- Korrekturbuchung nach Saldo-Abgleich
        'other'            -- Sonstiges
    );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Werte auf Bestands-DBs nachziehen
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'fee';
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'reconciliation';
-- Bestandsuebernahme: Gegenbuchung zum synthetischen Kauf einer bereits gehaltenen Position
-- (fn_book_stock_buy existing_position) -> der Saldo des Verrechnungskontos bleibt unveraendert.
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'position_takeover';
-- Staking-Ertrag: Stueck-Zugang ohne Geldfluss (amount 0, Einstand 0), Form-CHECK finance_transactions_reward_shape.
-- Nie in einem DO-Block oder V__ nutzen (unsafe use of new value): Vergleiche ueber category::text.
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'reward';
-- Gegenbuchung zu einem Kauf/Verkauf, der schon im bestaetigten Kontostand steckt (fn_offset_confirmed_trade); Form-CHECK
-- finance_transactions_balance_offset_shape, Vergleiche wie bei 'reward' nur ueber category::text.
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'balance_offset';
-- Kapitalmassnahme (Split, Kennungswechsel, Abspaltung, wertlos ausgebucht): Stueck-Aenderung ohne Geldfluss (amount 0), Rest in
-- finance.corporate_actions; Form-CHECK finance_transactions_corporate_action_shape, Vergleiche nur ueber category::text.
ALTER TYPE finance.transaction_category ADD VALUE IF NOT EXISTS 'corporate_action';

-- ============================================================
-- CURRENCIES (ISO-4217 dimension — EUR aus fn_seed_reference_data; fn_ensure_currency legt genutzte Codes an, fn_upsert_fx_rates
-- jede Waehrung des Kurs-Feeds; minor_unit aus fn_currency_minor_unit)
-- minor_unit = Anzahl Nachkommastellen (EUR=2, CLP=0), massgeblich fuer Anzeige-/Rundungsregeln.
-- FK-Ziel aller currency-Spalten -> ein Tippfehler ('EURO','peso') wird zum lauten FK-Fehler statt zur
-- stillen Phantom-Waehrung, die kein Roll-up konvertieren kann.
-- kind: 'fiat' = Geld, 'metal' = Edelmetall-Code nach ISO 4217 (XAU Gold, XAG Silber; 1 Einheit = 1 Feinunze), nur
-- Kurs-Code fuer fx_rates (Taxonomie wie Frankfurter type currency|metal). Gesetz "Metall ist keine Geld-Waehrung":
-- jede andere Waehrungs-FK zeigt zusammengesetzt (Waehrung, currency_kind) auf (code, kind), currency_kind ist eine
-- konstante GENERATED-Spalte 'fiat' (unten; test_currency_metal_guard.sql prueft jede solche FK). Ein Konto in XAU
-- wuerde in jeder Euro-Summe als Geldbetrag gerechnet. Die Metalle seedet finance.fn_seed_reference_data (unten;
-- gelernte Feed-Codes sind fiat).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.currencies (
    code       char(3)  PRIMARY KEY,
    minor_unit smallint NOT NULL DEFAULT 2 CHECK (minor_unit BETWEEN 0 AND 4),
    symbol     varchar(8),
    name       varchar(50),
    kind       text     NOT NULL DEFAULT 'fiat' CHECK (kind IN ('fiat', 'metal'))
);
ALTER TABLE finance.currencies ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'fiat' CHECK (kind IN ('fiat', 'metal'));
CREATE UNIQUE INDEX IF NOT EXISTS finance_currencies_code_kind_uq ON finance.currencies (code, kind);

-- fn_is_metal (READ, STABLE) -- ist der Code ein Edelmetall (finance.currencies.kind = 'metal')? Unbekannt -> false.
--   Die Abfrage fuer einen einzelnen Code (Kurs-Upsert, Kurs-Waehrung der Markt-Kurse, fn_ensure_currency, Waechter-Methode
--   fx_rate); Mengen-Abfragen filtern currencies.kind direkt.
--   Inline-Baseline: die sql-Bodies der R__-fns pruefen sie beim CREATE.
CREATE OR REPLACE FUNCTION finance.fn_is_metal(p_code text)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.currencies c WHERE c.code = upper(trim(p_code)) AND c.kind = 'metal');
$$;

-- fn_metal_unit_factor (READ, IMMUTABLE) -- Faktor vom Preis je Feinunze auf den Preis je Einheit: ozt 1, g 1/31.1034768,
--   kg 1000/31.1034768 (1 Feinunze = 31,1034768 g per Definition). Unbekannte Einheit -> NULL. Die eine Adresse fuer
--   Metall-Einheiten (Pruefung und Rechnung der Waechter-Methode fx_rate).
CREATE OR REPLACE FUNCTION finance.fn_metal_unit_factor(p_unit text)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE lower(trim(p_unit))
        WHEN 'ozt' THEN 1::numeric
        WHEN 'g'   THEN 1 / 31.1034768
        WHEN 'kg'  THEN 1000 / 31.1034768
    END;
$$;

-- ============================================================
-- FX RATES (base -> quote, datiert). EUR ist die Reporting-Basis.
-- rate = wie viele <quote>-Einheiten pro 1 <base>-Einheit (EUR-quotiert, EZB-Konvention:
-- z. B. base=EUR, quote=CLP, rate=1450 => 1 EUR = 1450 CLP). Umrechnung eines CLP-Betrags
-- nach EUR: betrag / rate.
-- Befuellt vom deterministischen Zeitplan finance.refresh_fx_rates (Dienst kern; HTTP -> Upsert, kein LLM);
-- Roll-up-Views konvertieren per As-of-Lookup (juengster as_of <= Stichtag). Datiert, damit auch
-- realisierte Event-Kurse (Cross-Currency-Transfer) nachschlagbar bleiben.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.fx_rates (
    base_currency  char(3)        NOT NULL REFERENCES finance.currencies(code),
    quote_currency char(3)        NOT NULL REFERENCES finance.currencies(code),
    rate           numeric(20,10) NOT NULL CHECK (rate > 0),
    as_of          date           NOT NULL,
    source         varchar(50)    NOT NULL DEFAULT 'manual',
    updated_at     timestamptz    NOT NULL DEFAULT now(),
    PRIMARY KEY (base_currency, quote_currency, as_of)
);

CREATE INDEX IF NOT EXISTS idx_fx_rates_lookup
    ON finance.fx_rates (quote_currency, base_currency, as_of DESC);
-- Juengster Stand je Quelle (fn_feed_refresh_due stuendlich, fn_fx_feed_gap taeglich) ohne Scan aller Waehrungen.
CREATE INDEX IF NOT EXISTS idx_fx_rates_source_as_of
    ON finance.fx_rates (source, as_of DESC);

-- ============================================================
-- MARKET PRICES (Markt-Preis-Feed der Core-Advisor-Engine, datiert wie fx_rates)
-- Pro gehaltenem Depot-Symbol ein datierter Kurs in seiner Native-Waehrung (= Holding-Waehrung);
-- die Roll-up-/Drift-Views rechnen den Marktwert (shares x price) und konvertieren via finance.fn_to_eur.
-- Befuellt vom deterministischen Zeitplan finance.refresh_market_prices (Dienst kern; Yahoo Finance v8/chart fuer
-- Aktien/ETF und Krypto (TICKER-FIAT); HTTP -> finance.fn_upsert_market_prices, kein LLM). Symbol ist der stabile
-- Join-Key (immer vorhanden; isin NULL bei Krypto). PK (symbol, as_of) = idempotenter Tages-Upsert.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.market_prices (
    symbol     varchar(20)    NOT NULL,                 -- ticker (VWCE) oder crypto symbol (BTC) = Join-Key
    isin       varchar(12),                             -- NULL bei Krypto; nur sekundaerer Hint
    price      numeric(20,8)  NOT NULL CHECK (price > 0),-- Kurs je Anteil in <currency>; 8 NK fuer Krypto-Bruchteile
    currency   char(3)        NOT NULL DEFAULT 'EUR',   -- FK (currency, currency_kind) -> currencies unten (Metall-Sperre)
    as_of      date           NOT NULL,
    source     varchar(50)    NOT NULL DEFAULT 'yahoo',
    updated_at timestamptz    NOT NULL DEFAULT now(),
    traded_on  date,                                    -- Tag, an dem der Kurs gehandelt wurde (Yahoo regularMarketTime, Zeit der Boerse); am Wochenende davor. NULL = nicht bekannt
    PRIMARY KEY (symbol, as_of)
);
ALTER TABLE finance.market_prices ADD COLUMN IF NOT EXISTS traded_on date;

CREATE INDEX IF NOT EXISTS idx_market_prices_lookup
    ON finance.market_prices (symbol, as_of DESC);

-- ============================================================
-- ZEIT-KONSTANTEN (die eine Adresse der Monats-Normalisierung)
-- fn_days_per_month: ein Ort fuer den Durchschnitt 30.4375 (= 365.25/12). Genutzt u. a. von der
--   monthly_equivalent-GENERATED-Spalte (ueber fn_monthly_equivalent) und fn_period_months -> kein Drift.
-- fn_monthly_equivalent: normalisiert einen Betrag je (interval, unit) auf den Monat:
--   betrag * dpm / (interval * tage_pro_unit) mit day=1, week=7, month=dpm, year=365.25
--   (25 EUR/Woche -> ~109/Monat).
-- IMMUTABLE -> in STORED-GENERATED-Spalten nutzbar (die UDF-Sperre gilt nur fuer VIRTUAL-Spalten).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_days_per_month()
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$ SELECT 30.4375::numeric $$;

CREATE OR REPLACE FUNCTION finance.fn_monthly_equivalent(
    p_amount numeric, p_interval int, p_unit finance.schedule_unit
) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT ROUND(
        p_amount * finance.fn_days_per_month()
        / (GREATEST(p_interval, 1) * CASE p_unit
              WHEN 'day'   THEN 1.0
              WHEN 'week'  THEN 7.0
              WHEN 'month' THEN finance.fn_days_per_month()
              WHEN 'year'  THEN 12.0 * finance.fn_days_per_month()
          END), 2);
$$;

-- 4-arg-Form: p_per_unit Termine je Einheit (feste Monatstage, z. B. Broker-Kalender 2/9/16/23 = 4 je Monat).
-- Eigene Overload statt DEFAULT-Parameter (der kollidiert mit der 3-arg-Form, an der Kredit/Versicherung haengen).
CREATE OR REPLACE FUNCTION finance.fn_monthly_equivalent(
    p_amount numeric, p_interval int, p_unit finance.schedule_unit, p_per_unit int
) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT finance.fn_monthly_equivalent(p_amount * GREATEST(p_per_unit, 1), p_interval, p_unit);
$$;

-- fn_period_months: Monate je Periode eines Rhythmus (day/week ueber fn_days_per_month normalisiert). Die eine Adresse
-- fuer den Zins-Faktor einer Kreditrate (fn_loan_period_months, fn_loan_simulate) und den Jahreswert.
CREATE OR REPLACE FUNCTION finance.fn_period_months(p_interval int, p_unit finance.schedule_unit)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(COALESCE(p_interval, 1), 1) * CASE p_unit
               WHEN 'day'   THEN 1.0 / finance.fn_days_per_month()
               WHEN 'week'  THEN 7.0 / finance.fn_days_per_month()
               WHEN 'month' THEN 1.0
               WHEN 'year'  THEN 12.0
           END;
$$;

-- fn_annual_equivalent: Jahreswert eines Betrags je Abbuchung ohne Zwischenrundung
-- (monatlich 30 -> 360, jaehrlich 89 -> 89; p_per_unit = Termine je Einheit bei festen Monatstagen). Der Jahresbeitrag
-- einer Versicherung wird so aus der echten Abbuchung abgeleitet statt gespeichert (Views active_insurances,
-- loan_overview.initial_principal_rate). Bei nicht-jaehrlichem Rhythmus kann er um Cent vom genannten Jahresbeitrag
-- abweichen (100/Jahr monatlich = 8,33 je Abbuchung = 99,96): die Abbuchung ist die Wahrheit.
CREATE OR REPLACE FUNCTION finance.fn_annual_equivalent(
    p_amount numeric, p_interval int, p_unit finance.schedule_unit, p_per_unit int
) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT ROUND(p_amount * GREATEST(COALESCE(p_per_unit, 1), 1) * 12.0 / finance.fn_period_months(p_interval, p_unit), 2);
$$;

-- fn_insurance_period_amount: Beitrag je Abbuchung aus einer genannten Jahrespraemie (nur wenn der Nutzer den
-- Jahresbeitrag nennt; sonst kommt der Betrag je Abbuchung roh). Exakte Umkehrung von fn_monthly_equivalent
-- (365,25-Tage-Basis): day annual*n/365.25, week annual*n*7/365.25, month annual*n/12, year annual*n.
-- RUECKGABE: positiver Betrag (2 Nachkommastellen).
CREATE OR REPLACE FUNCTION finance.fn_insurance_period_amount(
    p_annual numeric, p_interval int, p_unit finance.schedule_unit
) RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT ROUND(
        p_annual * GREATEST(COALESCE(p_interval, 1), 1) * CASE p_unit
            WHEN 'day'   THEN 1.0
            WHEN 'week'  THEN 7.0
            WHEN 'month' THEN finance.fn_days_per_month()
            WHEN 'year'  THEN 365.25
        END / 365.25, 2);
$$;

-- fn_schedule_occurrences: das eine Faelligkeitsraster eines Rhythmus -- alle Termine d mit
-- p_from <= d <= p_until und d >= Anker. Monat: Tag aus dom (-1 Monatsletzter, -2 vorletzter, NULL = Tag des Ankers mit
-- Monatsend-Clamping gegen den Anker, sonst fester Tag) bzw. jeder Tag aus p_days (feste Monatstage). Rein und
-- IMMUTABLE (explizite timestamp-Casts + make_interval: keine Zeitzonen-Abhaengigkeit), LANGUAGE sql ohne STRICT/SET
-- -> inlinebar. Gerufen u. a. von fn_recurring_due_open (Scheduler, Gueltigkeit/Status/gebucht dort) und fn_loan_simulate
-- (Restschuld-Vorschau) -> Erinnerung und Vorschau rechnen dasselbe Raster. Im Init,
-- weil Views es (indirekt) nutzen.
CREATE OR REPLACE FUNCTION finance.fn_schedule_occurrences(
    p_anchor date, p_interval int, p_unit finance.schedule_unit, p_dom smallint, p_days smallint[],
    p_from date, p_until date
) RETURNS SETOF date LANGUAGE sql IMMUTABLE AS $$
    WITH a AS (
        SELECT p_anchor::timestamp AS f,
               GREATEST(COALESCE(p_interval, 1), 1) AS n,
               EXTRACT(YEAR FROM age(p_until::timestamp, p_anchor::timestamp))::int * 12
               + EXTRACT(MONTH FROM age(p_until::timestamp, p_anchor::timestamp))::int AS m
    )
    SELECT o.d FROM (
        SELECT gs::date AS d
        FROM a, generate_series(a.f, p_until::timestamp, make_interval(days => a.n)) gs
        WHERE p_unit = 'day'
        UNION ALL
        SELECT gs::date
        FROM a, generate_series(a.f, p_until::timestamp, make_interval(days => a.n * 7)) gs
        WHERE p_unit = 'week'
        UNION ALL
        SELECT (CASE
                  WHEN p_dom IN (-1, -2) THEN date_trunc('month', a.f) + make_interval(months => k * a.n + 1, days => p_dom)
                  WHEN p_dom IS NULL     THEN a.f + make_interval(months => k * a.n)
                  ELSE date_trunc('month', a.f) + make_interval(months => k * a.n, days => p_dom - 1)
                END)::date
        FROM a, generate_series(0, a.m / a.n + 1) k
        WHERE p_unit = 'month' AND p_days IS NULL
        UNION ALL
        SELECT (date_trunc('month', a.f) + make_interval(months => k * a.n, days => dd - 1))::date
        FROM a, generate_series(0, a.m / a.n + 1) k, unnest(p_days) dd
        WHERE p_unit = 'month' AND p_days IS NOT NULL
        UNION ALL
        SELECT (a.f + make_interval(years => k * a.n))::date
        FROM a, generate_series(0, (a.m / 12) / a.n + 1) k
        WHERE p_unit = 'year'
    ) o
    WHERE o.d >= p_anchor AND o.d >= p_from AND o.d <= p_until;
$$;

-- fn_savings_goal_expected (READ, STABLE): erwarteter Stand eines Sparziels mit Ratenplan, EUR -- die Messlatte der Ampel
--   (savings_goal_progress.expected_percent / pace_drift_pp / behind_amount). Erwartet = Hand-Zuordnung (Startbestand) + Summe
--   der Raten, die bis heute faellig waren (Raster fn_schedule_occurrences ueber die aktiven Glieder der Raten-Kette seit
--   Anlage des Ziels), gedeckelt am Ziel; eine negative Hand-Zuordnung (Entnahme) zaehlt 0. Eine Rate zaehlt erst, wenn sie
--   gebucht oder uebersprungen ist oder seit mindestens 10 Tagen faellig ist (Faelligkeit <= heute - 10): gebucht wird oft erst
--   Tage nach der Faelligkeit (Erinnerung, Kontoauszug), dieselbe Grenze wie fn_reconcile_account. Sonst waere die Ampel
--   an jedem Faelligkeitstag kurz rot.
--   Eingabe: p_goal_id. RUECKGABE: numeric (EUR) oder NULL = keine Plan-Messung, die View faellt auf die Kalendertage zurueck:
--   unbekanntes Ziel, Ziel ohne Betrag (Ruecklage) oder Betrag <= 0, ohne Raten-Kette, mit verknuepftem Sparplan (er fuettert
--   ueber Kaeufe; ein Verknuepfungsdatum fehlt im Schema) oder ohne laufendes Glied (pausiert/beendet).
--   Termine einer Pause (recurring_payment_skips.paused) zaehlen nicht: die Pause war gewollt. Eine einzeln uebersprungene
--   Rate zaehlt. Grenze: Sparziele sind EUR (|Rate| ohne Umrechnung).
--   Im Init, weil die View savings_goal_progress (R__finance_views laeuft vor allen R__fn_*) sie bindet; plpgsql, weil die
--   View savings_goal_account_share erst danach entsteht.
--   Tests: tests/db/finance/test_savings_goal_pace_plan.sql
CREATE OR REPLACE FUNCTION finance.fn_savings_goal_expected(p_goal_id int)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    g        RECORD;
    v_manual NUMERIC;
    v_rates  NUMERIC;
BEGIN
    SELECT sg.target_amount, sg.recurring_payment_id, sg.created_at::date AS created_day INTO g
      FROM finance.savings_goals sg WHERE sg.id = p_goal_id;
    IF NOT FOUND OR g.target_amount IS NULL OR g.target_amount <= 0 OR g.recurring_payment_id IS NULL THEN RETURN NULL; END IF;
    IF EXISTS (SELECT 1 FROM finance.savings_plans sp WHERE sp.savings_goal_id = p_goal_id) THEN RETURN NULL; END IF;
    IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_lineage(g.recurring_payment_id) lid
                   JOIN finance.recurring_payments rp ON rp.id = lid
                   WHERE rp.status = 'active' AND (rp.valid_to IS NULL OR rp.valid_to > current_date)) THEN
        RETURN NULL;
    END IF;
    SELECT COALESCE(sum(s.manual_eur), 0) INTO v_manual FROM finance.savings_goal_account_share s WHERE s.goal_id = p_goal_id;
    SELECT COALESCE(sum(abs(rp.amount)), 0) INTO v_rates
    FROM finance.fn_recurring_lineage(g.recurring_payment_id) lid
    JOIN finance.recurring_payments rp ON rp.id = lid AND rp.status = 'active'
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(
        rp.first_payment_date, rp.schedule_interval, rp.schedule_unit, rp.schedule_day_of_month, rp.schedule_days_of_month,
        GREATEST(rp.valid_from, g.created_day), LEAST(current_date, COALESCE(rp.valid_to - 1, current_date))) o(d)
    LEFT JOIN finance.recurring_payment_skips k ON k.recurring_payment_id = rp.id AND k.due_date = o.d
    WHERE k.paused IS DISTINCT FROM true
      AND (o.d <= current_date - 10 OR k.due_date IS NOT NULL
           OR EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = rp.id AND t.recurring_due_date = o.d));
    RETURN LEAST(GREATEST(v_manual, 0) + v_rates, g.target_amount);
END;
$$;

-- fn_savings_goal_open_rates (READ, STABLE): wie viele Raten eines Sparziels bis einschliesslich p_until noch abgehen
--   (Raster der Rate ab ihrem Start, gebuchte und uebersprungene zaehlen nicht). Teiler der noetigen Rate in fn_set_savings_goal und der Nachhol-Rate
--   der View savings_goal_progress; im Init und in plpgsql aus demselben Grund wie fn_savings_goal_expected.
--   Eingabe: p_rp_id (Rate des Ziels), p_until (Zieldatum), p_from (ab wann, leer = heute; die View nimmt eben faellige, noch
--   ungebuchte Raten mit, dieselbe Frist wie in fn_savings_goal_expected). Rueckgabe: Anzahl, 0 = keine mehr.
--   Tests: tests/db/finance/test_savings_goal_pace_plan.sql
CREATE OR REPLACE FUNCTION finance.fn_savings_goal_open_rates(p_rp_id int, p_until date, p_from date DEFAULT NULL)
RETURNS int LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT count(*)
    FROM finance.recurring_payments r
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit,
             r.schedule_day_of_month, r.schedule_days_of_month, GREATEST(COALESCE(p_from, core.fn_today()), r.valid_from), p_until) d
    WHERE r.id = p_rp_id
      AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = r.id AND k.due_date = d)
      AND NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_due_date = d
                        AND t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id))));
END;
$$;

-- fn_loan_simulate: die eine Simulation eines Kredits (Restschuld, Tilgungsende, Zinsen) -- rein, alle Eingaben als Argumente.
--   p_balance  = Restschuld heute (positiv), p_rate_pct = Jahreszins, p_segments = die Raten-Glieder der Kette
--   [{anchor, interval, unit, dom, days, valid_from, valid_to (exklusiv), amount (positiv)}], p_after = juengster
--   erledigter (gebuchter/uebersprungener) Faelligkeitstermin der Kette (NULL = keiner), p_target, p_today.
--   Rechnet jeden Rasterpunkt d mit d > p_after, valid_from <= d < valid_to, d <= p_target in Datumsfolge: Zins =
--   fn_loan_monthly_interest(Restschuld, Zins, fn_period_months) (dieselbe Formel + Rundung wie jede Buchung), Tilgung =
--   Rate - Zins. Faellige, noch nicht gebuchte Raten zaehlen mit; Annahme: gleicher Zins, keine Sondertilgung.
--   Guard (Ziel <= heute, ohne Segmente = pausiert / ohne Rate) und Deckel (ueber 2.400 Termine): alles NULL.
--   Im Init, weil loan_overview (R__finance_views laeuft vor allen R__fn_*) sie nutzt.
--   balance        = voraussichtliche Restschuld zum Zieldatum (2 Nachkommastellen), 0 sobald getilgt;
--   payoff_date    = Termin der Rate, die die Restschuld auf <= 0 bringt (NULL: bis p_target nicht getilgt, schon
--                    getilgt, Deckel oder Guard);
--   interest_total = Summe der Zinsanteile aller simulierten Raten bis p_target bzw. bis zur Tilgung (inkl. der
--                    letzten Teil-Rate); NULL bei Guard/Deckel, 0 wenn schon getilgt.
--   remaining_count = Zahl der simulierten Raten bis zur Tilgung bzw. bis p_target; NULL bei Guard/Deckel, 0 wenn
--                    schon getilgt.
--   last_payment   = Betrag der tilgenden Rate (Restschuld davor + ihr Zins), nur mit payoff_date.
-- Drop-Guard: CREATE OR REPLACE kann die OUT-Liste nicht aendern -> Drop nur, solange die Form ohne remaining_count
-- existiert. Keine View haengt direkt an fn_loan_simulate/fn_loan_projection (die sql-Wrapper
-- ohne BEGIN ATOMIC werden nicht als Abhaengigkeit gefuehrt); Grants stellt die Grant-Phase wieder her.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = 'finance' AND p.proname = 'fn_loan_simulate'
                  AND NOT ('remaining_count' = ANY (COALESCE(p.proargnames, '{}')))) THEN
        DROP FUNCTION finance.fn_loan_simulate(numeric, numeric, jsonb, date, date, date);
    END IF;
END $$;
CREATE OR REPLACE FUNCTION finance.fn_loan_simulate(
    p_balance numeric, p_rate_pct numeric, p_segments jsonb, p_after date, p_target date, p_today date,
    OUT balance numeric, OUT payoff_date date, OUT interest_total numeric,
    OUT remaining_count int, OUT last_payment numeric
) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_bal NUMERIC := p_balance;
    v_int NUMERIC := 0;
    v_i   NUMERIC;
    v_n   INT := 0;
    r     RECORD;
BEGIN
    IF p_target IS NULL OR p_today IS NULL OR p_target <= p_today OR p_balance IS NULL
       OR p_segments IS NULL OR jsonb_typeof(p_segments) <> 'array' OR jsonb_array_length(p_segments) = 0 THEN
        RETURN;
    END IF;
    IF v_bal <= 0 THEN
        balance := 0;
        interest_total := 0;
        remaining_count := 0;
        RETURN;
    END IF;
    FOR r IN
        SELECT o.d,
               (s->>'amount')::numeric AS amt,
               finance.fn_period_months((s->>'interval')::int, (s->>'unit')::finance.schedule_unit) AS months
        FROM jsonb_array_elements(p_segments) s
        CROSS JOIN LATERAL finance.fn_schedule_occurrences(
            (s->>'anchor')::date, (s->>'interval')::int, (s->>'unit')::finance.schedule_unit,
            NULLIF(s->>'dom', '')::smallint,
            CASE WHEN jsonb_typeof(s->'days') = 'array'
                 THEN ARRAY(SELECT x::smallint FROM jsonb_array_elements_text(s->'days') x) END,
            GREATEST((s->>'valid_from')::date, p_after + 1), p_target) o(d)
        WHERE NULLIF(s->>'valid_to', '') IS NULL OR o.d < (s->>'valid_to')::date
        ORDER BY o.d
    LOOP
        v_n := v_n + 1;
        IF v_n > 2400 THEN
            RETURN;
        END IF;
        v_i   := finance.fn_loan_monthly_interest(v_bal, p_rate_pct, r.months);
        v_int := v_int + v_i;
        IF v_bal + v_i <= r.amt THEN
            balance := 0;
            payoff_date := r.d;
            interest_total := v_int;
            remaining_count := v_n;
            last_payment := ROUND(v_bal + v_i, 2);
            RETURN;
        END IF;
        v_bal := v_bal - (r.amt - v_i);
    END LOOP;
    balance := ROUND(v_bal, 2);
    interest_total := v_int;
    remaining_count := v_n;
END;
$$;

-- fn_valid_schedule_days: Domaene einer Liste fester Monatstage (recurring_payments.schedule_days_of_month,
-- accounts.plan_execution_days) -- NULL oder leer, sonst eindimensional, ohne NULL, jeder Tag 1-28 (29/30/31
-- overflowen kurze Monate, wie fn_valid_schedule_dom), streng aufsteigend (kanonisch: eine Liste = eine Schreibweise).
-- IMMUTABLE fn statt Inline-CHECK, weil "streng aufsteigend" eine Unterabfrage braucht (im CHECK verboten).
CREATE OR REPLACE FUNCTION finance.fn_valid_schedule_days(p_days smallint[])
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_days IS NULL
        OR cardinality(p_days) = 0
        OR (array_ndims(p_days) = 1
            AND array_position(p_days, NULL) IS NULL
            AND 1 <= ALL (p_days) AND 28 >= ALL (p_days)
            AND p_days = ARRAY(SELECT DISTINCT d FROM unnest(p_days) d ORDER BY d));
$$;

-- fn_schedule_label: der Rhythmus einer Dauerzahlung in Klartext (englisch, Modell-Text) --
-- die eine Uebersetzung des Intervall-Trios + fester Monatstage. Ein Sparplan mit festen Ausfuehrungstagen
-- steht als month/1 + Tage; ohne Label liest der Agent nur amount und meldet den Betrag je Ausfuehrung als Monatsbetrag.
-- Feste Tage: 4 = "weekly", 2 = "twice a month" (Nutzer-Rhythmus wie in fn_resolve_plan_schedule), sonst "n times a month";
-- immer mit Anzahl je Monat und den Tagen, damit niemand den Monatsbetrag selbst hochrechnet. Im Init, weil
-- R__finance_views (active_recurring_payments) vor den R__fn_*-Dateien laeuft.
CREATE OR REPLACE FUNCTION finance.fn_schedule_label(p_unit finance.schedule_unit, p_interval smallint,
                                                     p_dom smallint, p_days smallint[])
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN cardinality(p_days) > 0 THEN
            CASE cardinality(p_days) WHEN 4 THEN 'weekly (4 times a month, ' WHEN 2 THEN 'twice a month ('
                 ELSE cardinality(p_days) || ' times a month (' END
            || 'on day ' || array_to_string(p_days, ', ') || ')'
        ELSE
            CASE p_unit
                WHEN 'day'   THEN CASE WHEN COALESCE(p_interval, 1) = 1 THEN 'daily' ELSE 'every ' || p_interval || ' days' END
                WHEN 'week'  THEN CASE WHEN COALESCE(p_interval, 1) = 1 THEN 'weekly' ELSE 'every ' || p_interval || ' weeks' END
                WHEN 'month' THEN CASE COALESCE(p_interval, 1) WHEN 1 THEN 'monthly' WHEN 3 THEN 'quarterly'
                                       WHEN 6 THEN 'half-yearly' WHEN 12 THEN 'yearly'
                                       ELSE 'every ' || p_interval || ' months' END
                WHEN 'year'  THEN CASE WHEN COALESCE(p_interval, 1) = 1 THEN 'yearly' ELSE 'every ' || p_interval || ' years' END
            END
            || CASE WHEN p_unit = 'month' AND p_dom = -1 THEN ', on the last day'
                    WHEN p_unit = 'month' AND p_dom = -2 THEN ', on the second-to-last day'
                    WHEN p_unit = 'month' AND p_dom IS NOT NULL THEN ', on day ' || p_dom
                    ELSE '' END
        END;
$$;

-- fn_loan_monthly_interest: die eine Zinsformel einer Kreditrate = positive Restschuld *
-- Jahreszins / 1200 * Monate der Raten-Periode (Default 1 = Monatszins), einmal auf Cent gerundet. Genutzt von
-- der Cashflow-Klassifikation (finance.recurring_cashflow_classified: Zins = Konsum, Rest = Tilgung; monatlich),
-- loan_overview und fn_get_loan_payment_split (HITL-Vorschau + Buchung, Perioden-Faktor der Rate) -> Uebersicht,
-- Karte und Buchung rechnen gleich. Im Init (nicht R__), weil R__finance_views vor den R__fn_*-Dateien laeuft.
CREATE OR REPLACE FUNCTION finance.fn_loan_monthly_interest(p_remaining numeric, p_annual_rate_pct numeric,
                                                            p_months numeric DEFAULT 1)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT ROUND(GREATEST(COALESCE(p_remaining, 0), 0) * COALESCE(p_annual_rate_pct, 0) / 1200.0
                 * COALESCE(p_months, 1), 2);
$$;

-- fn_interest_eligible_account_type: die eine Adresse der zins-faehigen Kontotypen
-- (Allowlist cash/fixed_deposit/p2p; p2p = z. B. Bondora Go & Grow, zinstragend). Sicher-per-Default: ein
-- kuenftiger account_type-ENUM-Wert ist ohne Eintrag hier zinslos. Genutzt von fn_interest_due_open (Filter),
-- fn_interest_rate_preview (speist fn_set_account_interest) / fn_book_interest_occurrence ({ok:false}-Guard),
-- fn_create_account, fn_interest_default_convention und dem Backstop-Trigger
-- trg_finance_reject_interest_rate_ineligible (s. u.). Im Init (nicht R__), weil der Init-Trigger
-- und die LANGUAGE-sql-fn fn_interest_due_open sie referenzieren -> sie muss vor der R-Phase existieren
-- (gleiches Muster wie fn_monthly_equivalent fuer die GENERATED-Spalte oben).
CREATE OR REPLACE FUNCTION finance.fn_interest_eligible_account_type(p_type finance.account_type)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_type IN ('cash', 'fixed_deposit', 'p2p');
$$;

-- fn_goal_pot_account_types / fn_goal_earmark_account_types: die eine Adresse der
-- Kontotypen eines Sparziels (Allowlist, sicher-per-Default wie oben). Topf = saldo-basiertes Konto, in das eine Sparrate
-- fliesst und dessen Saldo die Zuordnungen deckt (cash/fixed_deposit/p2p). Zuordenbar (Journal
-- savings_goal_reserve_entries) = Topf-Typen + Depots (Marktwert = Deckung). Kredit nie. Im Init, weil die Views in
-- R__finance_views (alphabetisch vor R__fn_*) und die Werkzeuge sie lesen.
CREATE OR REPLACE FUNCTION finance.fn_goal_pot_account_types()
RETURNS finance.account_type[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['cash', 'fixed_deposit', 'p2p']::finance.account_type[];
$$;
CREATE OR REPLACE FUNCTION finance.fn_goal_earmark_account_types()
RETURNS finance.account_type[] LANGUAGE sql IMMUTABLE AS $$
    SELECT finance.fn_goal_pot_account_types() || ARRAY['stocks_depot', 'crypto_depot']::finance.account_type[];
$$;
-- fn_emergency_reserve_account_types: Kontotypen, auf denen Notreserve-Geld liegen darf — nur Geld-Konten
-- (Giro/Tagesgeld: sofort verfuegbar, einlagengesichert). Festgeld (Laufzeit), P2P (keine Einlagensicherung) und
-- Depots (Kursrisiko) nicht. Topf, Zuordnung und Deckung lesen hier.
CREATE OR REPLACE FUNCTION finance.fn_emergency_reserve_account_types()
RETURNS finance.account_type[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['cash']::finance.account_type[];
$$;

-- fn_loan_is_outstanding: die eine Schulden-Definition -- ein Kredit ist offene Schuld,
-- solange er active oder paused ist (pausiert = Raten ausgesetzt, Restschuld besteht weiter; sonst fehlte er in
-- loan_summary (-> Advisor debt_total) und real_estate_overview.net_equity, obwohl sein Kreditkonto im Vermoegen zaehlt).
-- Genutzt von loan_summary, real_estate_overview, fn_liability_register, fn_sell_real_estate.
-- Im Init, weil die Views (R__finance_views sortiert vor R__fn_*) sie referenzieren.
CREATE OR REPLACE FUNCTION finance.fn_loan_is_outstanding(p_status finance.loan_status)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_status IN ('active', 'paused');
$$;

-- fn_maintenance_reserve_rate: die eine Rechen-Adresse fuer die empfohlene
-- Monatsrate einer Immobilie nach II. BV § 28 Abs. 2 (https://www.gesetze-im-internet.de/bvo_2/__28.html): Satz je m2
-- Wohnflaeche und Jahr nach dem Alter seit Bezugsfertigkeit "am Ende des Kalenderjahres" (= Kalenderjahr - year_built):
-- unter 22 Jahre / ab 22 / ab 32 (Gesetzeskonstanten hier). Die Betraege werden alle 3 Jahre per VPI angepasst
-- (§ 26 Abs. 4) und stehen deshalb in core.config finance.maintenance_rate_{under22,from22,from32}_eur_m2 (Werte:
-- packages/finance/manifest.json). Rate = Flaeche x Satz / 12,
-- auf ganze Euro
-- aufgerundet (Untergrenze, Dauerauftrags-tauglich). Zuschlaege (Aufzug, Waermelieferung) bewusst nicht.
-- Genutzt von maintenance_reserve_status, fn_create/set_savings_goal, fn_maintenance_card_lines (Karte von
-- fn_create/set_real_estate), fn_savings_goal_funding, Advisor.
-- Im Init, weil die View (R__finance_views sortiert vor R__fn_*) sie referenziert. STABLE (heute + Config).
-- RUECKGABE: {ok:true, age_years, band ('under22'|'from22'|'from32'), rate_eur_m2, annual_eur, monthly_eur}
--   | {ok:false, code:'maintenance_data_missing'|'invalid_maintenance_data', reason}.
CREATE OR REPLACE FUNCTION finance.fn_maintenance_reserve_rate(p_area numeric, p_year_built int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_age  INT;
    v_band TEXT;
    v_rate NUMERIC;
BEGIN
    IF p_area IS NULL OR p_year_built IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'maintenance_data_missing',
            'reason', 'The recommended maintenance reserve needs the living area (m2) and the year the building was '
                   || 'completed (year built) of the property - ask the user for the missing value, or for a monthly amount.');
    END IF;
    v_age := EXTRACT(YEAR FROM core.fn_today())::int - p_year_built;
    IF p_area <= 0 OR v_age < 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_maintenance_data',
            'reason', 'The living area must be positive and the year built cannot be in the future (got '
                   || p_area || ' m2, ' || p_year_built || ').');
    END IF;
    v_band := CASE WHEN v_age < 22 THEN 'under22' WHEN v_age < 32 THEN 'from22' ELSE 'from32' END;
    v_rate := CASE v_band
                  WHEN 'under22' THEN core.fn_config_require('finance', 'finance', 'maintenance_rate_under22_eur_m2')::numeric
                  WHEN 'from22'  THEN core.fn_config_require('finance', 'finance', 'maintenance_rate_from22_eur_m2')::numeric
                  ELSE                core.fn_config_require('finance', 'finance', 'maintenance_rate_from32_eur_m2')::numeric
              END;
    RETURN jsonb_build_object('ok', true, 'age_years', v_age, 'band', v_band, 'rate_eur_m2', v_rate,
        'annual_eur', round(p_area * v_rate, 2), 'monthly_eur', CEIL(p_area * v_rate / 12));
END;
$$;
-- Dieselbe Empfehlung fuer eine gespeicherte Immobilie (die eine Adresse fuer den Lookup Flaeche/Baujahr; Write-fns,
-- Karte). Unbekannte id -> wie fehlende Daten.
CREATE OR REPLACE FUNCTION finance.fn_maintenance_reserve_rate(p_real_estate_id int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_area NUMERIC;
    v_year INT;
BEGIN
    SELECT living_area_m2, year_built INTO v_area, v_year FROM finance.real_estate WHERE id = p_real_estate_id;
    RETURN finance.fn_maintenance_reserve_rate(v_area, v_year);
END;
$$;

-- ============================================================
-- ZINS-RASTER (die eine Quelle der Gutschrift-Termine)
--   fn_interest_grid_point(anchor, k, n, unit, dom) = der k-te Rasterpunkt (k >= 0) eines Zins-Regimes mit Anker
--     anchor. fn_interest_due_open zaehlt die Vorkommen damit auf, fn_interest_period_start / fn_interest_next_period_end
--     suchen darin -> Faelligkeit, Periodenbeginn und die "Erste Gutschrift" der Karte rechnen dasselbe Raster.
--   KALENDER-RASTER, wenn dom = -1 und (unit = 'year' oder unit = 'month' mit n in {1,2,3,4,6,12}): Rasterpunkte sind
--     die Kalender-Enden -- Monatsende; alle n Monate die Enden der Kalender-Monate mit Monatszahl mod n = 0
--     (Quartal 31.03./30.06./30.09./31.12., Halbjahr 30.06./31.12.); 'year' = 31.12. alle n Jahre. Punkt k=0 ist das
--     letzte Kalender-Ende im oder vor dem Anker-Monat (kann vor dem Anker liegen; der Anker selbst ist nie eine
--     Gutschrift -> die erste Periode ist eine Teilperiode ab Start; Start 24.10., vierteljaehrlich -> 31.12./31.03.).
--   ANKER-RASTER sonst: day/week = Anker + k*n Tage/Wochen; year = Jahrestag des Ankers; month mit
--     dom NULL = Anker-Tag, mit festem Tag = dieser Tag im Anker-Monat + k*n, mit dom -1 und n ausserhalb {1,2,3,4,6,12}
--     = Monatsende des Anker-Monats + k*n (Altzeilen; neue Zeilen lehnt fn_interest_schedule_reason ab).
--   fn_interest_grid_index(anchor, d, ...) = geschaetzter Index k des Rasterpunkts bei Datum d (Suchfenster der
--     Aufrufer: idx-2 .. idx+2, fn_interest_next_period_end bis idx+3; der Schaetzfehler ist hoechstens 1).
--   Init (nicht R__): die LANGUAGE-sql-fn fn_interest_due_open referenziert sie und liegt alphabetisch davor.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_interest_grid_is_calendar(p_n int, p_unit finance.schedule_unit, p_dom int)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_dom = -1 AND (p_unit = 'year' OR (p_unit = 'month' AND 12 % GREATEST(p_n, 1) = 0));
$$;

CREATE OR REPLACE FUNCTION finance.fn_interest_grid_point(
    p_anchor date, p_k int, p_n int, p_unit finance.schedule_unit, p_dom int
) RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN finance.fn_interest_grid_is_calendar(p_n, p_unit, p_dom) THEN (
            -- Monatsindex M = Jahr*12 + (Monat-1); Kalender-Ende, wenn (M+1) mod m = 0 (m = n bzw. 12 bei 'year').
            WITH c AS (
                SELECT (EXTRACT(YEAR FROM p_anchor)::int * 12 + EXTRACT(MONTH FROM p_anchor)::int - 1) AS a,
                       CASE p_unit WHEN 'year' THEN 12 ELSE GREATEST(p_n, 1) END AS m,
                       CASE p_unit WHEN 'year' THEN 12 * GREATEST(p_n, 1) ELSE GREATEST(p_n, 1) END AS step
            ), p AS (
                SELECT (c.a - ((c.a + 1) % c.m)) + p_k * c.step AS mi FROM c
            )
            SELECT (make_date(p.mi / 12, p.mi % 12 + 1, 1) + interval '1 month' - interval '1 day')::date FROM p)
        WHEN p_unit = 'day'  THEN p_anchor + p_k * GREATEST(p_n, 1)
        WHEN p_unit = 'week' THEN p_anchor + p_k * GREATEST(p_n, 1) * 7
        WHEN p_unit = 'year' THEN (p_anchor + (p_k * GREATEST(p_n, 1) || ' years')::interval)::date
        WHEN p_dom = -1 THEN
            (date_trunc('month', p_anchor) + (p_k * GREATEST(p_n, 1) || ' months')::interval
             + interval '1 month' - interval '1 day')::date
        WHEN p_dom IS NULL THEN (p_anchor + (p_k * GREATEST(p_n, 1) || ' months')::interval)::date
        ELSE (date_trunc('month', p_anchor) + (p_k * GREATEST(p_n, 1) || ' months')::interval
              + ((p_dom - 1) || ' days')::interval)::date
    END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_interest_grid_index(
    p_anchor date, p_date date, p_n int, p_unit finance.schedule_unit, p_dom int
) RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(0, CASE
        WHEN finance.fn_interest_grid_is_calendar(p_n, p_unit, p_dom) THEN
            ((EXTRACT(YEAR FROM p_date)::int * 12 + EXTRACT(MONTH FROM p_date)::int)
             - (EXTRACT(YEAR FROM p_anchor)::int * 12 + EXTRACT(MONTH FROM p_anchor)::int))
            / (CASE p_unit WHEN 'year' THEN 12 ELSE 1 END * GREATEST(p_n, 1))
        WHEN p_unit = 'day'  THEN (p_date - p_anchor) / GREATEST(p_n, 1)
        WHEN p_unit = 'week' THEN (p_date - p_anchor) / (7 * GREATEST(p_n, 1))
        WHEN p_unit = 'year' THEN (EXTRACT(YEAR FROM p_date) - EXTRACT(YEAR FROM p_anchor))::int / GREATEST(p_n, 1)
        ELSE ((EXTRACT(YEAR FROM p_date) - EXTRACT(YEAR FROM p_anchor))::int * 12
              + (EXTRACT(MONTH FROM p_date) - EXTRACT(MONTH FROM p_anchor))::int) / GREATEST(p_n, 1)
    END);
$$;

-- fn_interest_period_start (die eine Tiling-Quelle fuer den Perioden-Start): groesster Rasterpunkt
-- (fn_interest_grid_point) strikt < period_end, geclamped auf den Anker. Rein Schedule-abgeleitet (nie aus gebuchten/
-- uebersprungenen Tx) -> skip-invariant; aufeinanderfolgende Perioden kacheln lueckenlos period_start(k+1) ==
-- period_end(k), auch fuer Teilperioden (Regime-Ende/Kadenzwechsel nicht auf dem Raster) und die erste
-- Teilperiode eines Kalender-Rasters (Start 24.10., Quartal -> 24.10..31.12.). Grenze aus Anker + Index, nie aus dem
-- gerollten period_end subtrahiert (dom=-1-Overlap; QuantLib). Beide Zins-fns rufen sie (fn_interest_due_open je Zeile
-- direkt, fn_interest_amount_due ueber fn_interest_effective_period_start) mit ihren Regime-Parametern; den Schutz vor
-- Doppelverzinsung nach einem Raster-Wechsel auf Bestandsdaten (GREATEST mit der juengsten erledigten Periode)
-- traegt fn_interest_effective_period_start (die eine Regel fuer due_open und amount_due).
CREATE OR REPLACE FUNCTION finance.fn_interest_period_start(
    p_anchor date, p_period_end date, p_n int, p_unit finance.schedule_unit, p_dom int
) RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(p_anchor, (
        SELECT max(b)
        FROM (SELECT finance.fn_interest_grid_point(p_anchor, k, p_n, p_unit, p_dom) AS b
              FROM generate_series(GREATEST(0, finance.fn_interest_grid_index(p_anchor, p_period_end, p_n, p_unit, p_dom) - 2),
                                   finance.fn_interest_grid_index(p_anchor, p_period_end, p_n, p_unit, p_dom) + 2) k) g
        WHERE g.b < p_period_end));
$$;

-- fn_interest_next_period_end: der erste Rasterpunkt nach p_after (und nach dem Anker) -- die "Erste Gutschrift" der
-- HITL-Karte (fn_account_interest_defaults / fn_interest_rate_preview), aus demselben Raster wie die Faelligkeit.
CREATE OR REPLACE FUNCTION finance.fn_interest_next_period_end(
    p_anchor date, p_after date, p_n int, p_unit finance.schedule_unit, p_dom int
) RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT min(b)
    FROM (SELECT finance.fn_interest_grid_point(p_anchor, k, p_n, p_unit, p_dom) AS b
          FROM generate_series(GREATEST(0, finance.fn_interest_grid_index(p_anchor, GREATEST(p_after, p_anchor), p_n, p_unit, p_dom) - 2),
                               finance.fn_interest_grid_index(p_anchor, GREATEST(p_after, p_anchor), p_n, p_unit, p_dom) + 3) k) g
    WHERE g.b > GREATEST(p_after, p_anchor);
$$;

-- fn_interest_value_date: Gutschrift-Datum eines Periodenendes -- period_end selbst, mit posting_day_of_month
-- (Arrears) der n-te Tag im Folgemonat. Eine Formel fuer fn_interest_due_open und die Karte.
CREATE OR REPLACE FUNCTION finance.fn_interest_value_date(p_period_end date, p_pdom smallint)
RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_pdom IS NULL THEN p_period_end
                ELSE (date_trunc('month', p_period_end) + interval '1 month' + ((p_pdom - 1) || ' days')::interval)::date
           END;
$$;


-- ============================================================
-- ACCOUNTS
-- All account types in one table.
-- fixed_deposit_* columns are only populated for account_type = 'fixed_deposit'.
-- Depot accounts (stocks_depot, crypto_depot) have positions in depot_holdings and carry no transactions;
-- their balance is always 0. settlement_account_id links a depot to its cash settlement account; p2p and cash
-- accounts may carry one too (CHECK finance_accounts_settlement_kind below).
-- loan accounts carry negative balances (Restschuld), auto-maintained by trigger.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.accounts (
    id                          serial PRIMARY KEY,
    name                        varchar(100) NOT NULL,
    account_type                finance.account_type NOT NULL,
    bank                        varchar(100),
    account_number              varchar(50),            -- IBAN, depot number, P2P account ID — no format enforced
    settlement_account_id       int REFERENCES finance.accounts(id), -- depot: Verrechnungskonto; p2p/cash: verifiziertes Auszahlungskonto (CHECK settlement_kind)
    owner_person_id             text,                   -- Multi-Member: Eigentümer-Person, das einzige Inhaber-Feld (Slug aus family; NULL=Haushalt/gemeinsam); FK unten
    currency                    char(3) NOT NULL DEFAULT 'EUR',
    status                      finance.account_status NOT NULL DEFAULT 'active',
    fixed_deposit_maturity_date date,                   -- only for fixed_deposit
    fixed_deposit_auto_renew    boolean,                -- only for fixed_deposit
    last_reconciled_balance     numeric(12,2),          -- last user-confirmed real-world balance (reconciliation playbook)
    last_reconciled_at          date,                   -- date of that confirmation
    opening_balance_date        date,                   -- Stichtag des beim Anlegen genannten Saldos (fn_create_account); Vorkommen davor stecken im Saldo (fn_recurring_valid_from)
    -- Nachlass-relevante Konto-Attribute.
    -- ownership = rechtliche Kontoinhaberschaft: single=Einzelkonto, joint_or=Oder-Konto (Ueberlebender
    --   behaelt vollen Zugriff), joint_and=Und-Konto (nach Tod verfuegungsbeschraenkt). NULL=nicht erfasst.
    -- has_transmortal_poa = existiert eine transmortale Bankvollmacht (ueber den Tod hinaus)? Zugriffs-
    --   Beschleuniger fuer die Erben. NULL=unbekannt (bewusst kein DEFAULT false — im Register ehrlich offen).
    -- estate liest beide ueber finance.fn_account_register(); finance besitzt die Spalten.
    ownership                   text,
    has_transmortal_poa         boolean,
    notes                       text,
    created_at                  timestamptz NOT NULL DEFAULT now(),
    -- Depot accounts must have a settlement (Verrechnungs-) account; other types must not require one.
    CONSTRAINT finance_accounts_depot_needs_settlement CHECK (
        account_type NOT IN ('stocks_depot', 'crypto_depot')
        OR settlement_account_id IS NOT NULL
    ),
    -- Geschlossene ownership-Liste = struktureller Backstop (die Tool-Description fuehrt den Agenten).
    CONSTRAINT finance_accounts_ownership_chk CHECK (
        ownership IS NULL OR ownership IN ('single', 'joint_or', 'joint_and')
    )
);

-- Spalten auf Bestands-DBs nachziehen
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS last_reconciled_balance numeric(12,2);
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS last_reconciled_at date;
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS opening_balance_date date;

-- ownership + has_transmortal_poa auf Bestands-DBs. Der ownership-CHECK (geschlossene Liste) ist der strukturelle Backstop.
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS ownership text;
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS has_transmortal_poa boolean;
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_ownership_chk;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_ownership_chk
        CHECK (ownership IS NULL OR ownership IN ('single', 'joint_or', 'joint_and'));
END $$;

-- Kontonummer/IBAN ist die eindeutige Zuordnung eines Kontoauszugs zum Konto.
-- fn_normalize_account_number = die eine Normalform (Grossbuchstaben, ohne Leerzeichen, leer -> NULL); Init-Baseline-
-- Helfer (CHECK-gekoppelt, kein R__: ein CREATE OR REPLACE einer constraint-gekoppelten fn prueft Bestand nicht neu).
CREATE OR REPLACE FUNCTION finance.fn_normalize_account_number(p text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(upper(regexp_replace(p, '\s', '', 'g')), '');
$$;
-- fn_iban_valid: IBAN-Pruefziffer ISO 13616 mod 97. TRUE, wenn keine IBAN-Form
-- (Depotnummer, P2P-Id, maskierte Karte, NULL) oder IBAN mit stimmender Pruefziffer; FALSE nur fuer eine verlesene/
-- vertippte IBAN. Init-Baseline-Helfer wie oben (gekoppelt an CHECK finance_accounts_iban_chk unten). Konsumenten:
-- fn_create_account, fn_set_account, fn_statement_prepare (verlesene Kopf-IBAN -> unreadable statt "neues Konto").
CREATE OR REPLACE FUNCTION finance.fn_iban_valid(p text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_n      TEXT := upper(regexp_replace(COALESCE(p, ''), '\s', '', 'g'));
    v_r      TEXT;
    v_digits TEXT := '';
    v_c      TEXT;
BEGIN
    IF v_n !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}$' OR v_n ~ 'XXX' THEN   -- keine IBAN-Form bzw. mit X maskiert
        RETURN TRUE;
    END IF;
    v_r := substr(v_n, 5) || substr(v_n, 1, 4);   -- Laendercode + Pruefziffer ans Ende
    FOREACH v_c IN ARRAY regexp_split_to_array(v_r, '') LOOP
        v_digits := v_digits || CASE WHEN v_c ~ '[0-9]' THEN v_c ELSE (ascii(v_c) - 55)::text END;   -- A=10 .. Z=35
    END LOOP;
    RETURN (v_digits::numeric % 97) = 1;
END;
$$;
-- Idempotente Bereinigung vor CHECK/Index (Muster interest_period_end): normalisieren; bei Dubletten unter aktiven
-- Konten behaelt das aelteste die Nummer, die anderen werden geleert (NOTICE) — der naechste Kontoauszug lernt sie
-- neu. Kein Abbruch von `lifeagents update`.
DO $$
DECLARE v_n INT;
BEGIN
    UPDATE finance.accounts SET account_number = finance.fn_normalize_account_number(account_number)
    WHERE account_number IS DISTINCT FROM finance.fn_normalize_account_number(account_number);
    UPDATE finance.accounts a SET account_number = NULL
    WHERE a.status = 'active' AND a.account_number IS NOT NULL
      AND EXISTS (SELECT 1 FROM finance.accounts o
                  WHERE o.status = 'active' AND o.account_number = a.account_number AND o.id < a.id);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n > 0 THEN
        RAISE NOTICE 'finance: % Konto/Konten mit doppelter Kontonummer geleert (aeltestes behaelt sie).', v_n;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_number_normalized_chk') THEN
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_number_normalized_chk
            CHECK (account_number IS NULL OR account_number = finance.fn_normalize_account_number(account_number));
    END IF;
END $$;
-- Eindeutig nur unter aktiven Konten (ein geschlossenes Konto gibt seine Nummer frei).
CREATE UNIQUE INDEX IF NOT EXISTS finance_accounts_number_active_uq
    ON finance.accounts (account_number)
    WHERE account_number IS NOT NULL AND status = 'active';

-- Spiegelnde CHECKs der freundlichen Guards von fn_create_account/fn_set_account ({ok:false}): ein aktives Konto
-- traegt keine IBAN-foermige Nummer mit falscher Pruefziffer, ein aktives Festgeld ein Faelligkeitsdatum (ohne Datum
-- weder Faelligkeits-Hinweis noch Zins-Ende). Geschlossene Konten sind ausgenommen (Historie).
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_iban_chk') THEN
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_iban_chk
            CHECK (status <> 'active' OR account_number IS NULL OR finance.fn_iban_valid(account_number));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_fixed_deposit_maturity_chk') THEN
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_fixed_deposit_maturity_chk
            CHECK (account_type <> 'fixed_deposit' OR status <> 'active' OR fixed_deposit_maturity_date IS NOT NULL);
    END IF;
END $$;

-- Ein Verrechnungskonto haben nur Depots, P2P-Konten (das verifizierte Auszahlungskonto, z. B. Bondora Go&Grow ->
-- Girokonto des Inhabers; der Monats-Check paart Ein-/Auszahlungen ohne Gegen-IBAN damit) und Geld-Konten (cash)
-- eines Anbieters, dessen Export Ein-/Auszahlungen ohne Gegen-IBAN fuehrt (Profil mit counterparty_pattern, z. B.
-- Euro-Guthaben einer Krypto-Boerse). Die Profil-Bedingung prueft fn_settlement_account_reason (die Profile sind R__,
-- ein CHECK kann sie nicht lesen); dieser CHECK ist der Backstop der Kontoarten.
-- NOT VALID nur beim ersten Anlegen (ein Altbestand mit Verrechnungskonto bei anderer Kontoart liesse das Init sonst
-- scheitern; auf einer frischen DB gleichwertig). Kein DROP+ADD je Apply (Muster finance_transactions_transfer_grouped);
-- der Wechsel auf die Fassung mit cash ersetzt einmal (nur lockernd, der Bestand erfuellt sie).
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_settlement_kind') THEN
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_settlement_kind
            CHECK (settlement_account_id IS NULL OR account_type IN ('stocks_depot', 'crypto_depot', 'p2p', 'cash')) NOT VALID;
    ELSIF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_settlement_kind'
                        AND pg_get_constraintdef(oid) LIKE '%cash%') THEN
        ALTER TABLE finance.accounts DROP CONSTRAINT finance_accounts_settlement_kind;
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_settlement_kind
            CHECK (settlement_account_id IS NULL OR account_type IN ('stocks_depot', 'crypto_depot', 'p2p', 'cash'));
    END IF;
END $$;

-- Puffer je Konto: Mindeststand in Kontowaehrung, unter den die Kontovorschau
-- (fn_account_outlook) nicht fallen soll; NULL = Standard core.config finance.coverage_buffer_eur (umgerechnet).
-- Nur Geld-Konten (die Vorschau rechnet nur fuer sie). Nutzer-Praeferenz, nicht ableitbar. Gesetzt nur ueber
-- fn_set_account (HITL-Karte tool_set_account), die denselben Wert-Guard als {ok:false} spiegelt.
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS min_balance numeric(15,2);
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_min_balance_chk;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_min_balance_chk
        CHECK (min_balance IS NULL OR (min_balance >= 0 AND account_type = 'cash'));
END $$;

-- Alltagsausgaben je Konto und Monat in Kontowaehrung, vom Nutzer festgelegt; NULL = Schaetzung aus den Kontoauszuegen
-- (fn_account_everyday_per_day, die eine Rechen-Adresse; ein Wert hier hat Vorrang). Nutzer-Praeferenz, nicht ableitbar.
-- Gesetzt nur ueber fn_set_account (HITL-Karte tool_set_account), die denselben Wert-Guard als {ok:false} spiegelt.
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS everyday_monthly numeric(15,2);
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_everyday_monthly_chk;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_everyday_monthly_chk
        CHECK (everyday_monthly IS NULL OR (everyday_monthly >= 0 AND account_type = 'cash'));
END $$;

-- Bargeld-Konto (wallet): keine Kontonummer, kein Verrechnungskonto, keine Festgeld-Felder (Zins verhindert schon
-- fn_interest_eligible_account_type samt Trigger). account_type::text, weil der Wert im selben Apply per ADD VALUE
-- entstehen kann. Je Person hoechstens ein aktives: Index finance_accounts_wallet_person_uq unten. fn_create_account
-- spiegelt beides.
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_wallet_shape;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_wallet_shape CHECK (
        account_type::text <> 'wallet'
        OR (account_number IS NULL AND settlement_account_id IS NULL
            AND fixed_deposit_maturity_date IS NULL AND fixed_deposit_auto_renew IS NULL)
    );
END $$;
-- Bargeld-Konto je Person hoechstens ein aktives (NULL = gemeinsam, auch hoechstens eins). Das Praedikat braucht das
-- Enum-Literal (::text ist nicht IMMUTABLE): darum als eigene Top-Level-Anweisung, nie im DO-Block. Inits laufen im
-- Autocommit, ADD VALUE 'wallet' oben ist hier schon committet (sonst: unsafe use of new value).
CREATE UNIQUE INDEX IF NOT EXISTS finance_accounts_wallet_person_uq
    ON finance.accounts ((coalesce(owner_person_id, '')))
    WHERE account_type = 'wallet' AND status = 'active';

-- Konto-Zeichen. Im Init, weil der CHECK die Liste braucht und R__finance_views alphabetisch vor jedem R__fn_* laeuft.
-- Liste: je Zeichen genau ein Code-Punkt mit Standard-Emoji-Darstellung (kein VS16/ZWJ, sonst lehnt der CHECK je nach
-- Tastatur zufaellig ab), Unicode <= 11, keine Warn-Farben. Tests: tests/db/finance/test_fn_account_label.sql.
-- Nur erweitern; Entfernen braucht hier vor ADD CONSTRAINT ein idempotentes UPDATE ... SET emoji = NULL (eine V__ liefe zu spaet).
-- Bezeichnungen je Code-Punkt: Textkatalog finance.emoji.<hex> (locale_lint).
CREATE OR REPLACE FUNCTION finance.fn_account_emoji_choices()
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['🏦','💳','👛','💶','💰','🐷','📈','💎','🤝','🔒','🌱','🎯',
                 '🏠','🚗','🛒','🌴','🎓','🎁','👶','🐾','🔧','🧾','🌟','🍀']::text[];
$$;

-- Eingabe auf die Listen-Schreibweise bringen: Tastaturen und Modell haengen teils ein unsichtbares VS16 an, der CHECK bleibt streng.
CREATE OR REPLACE FUNCTION finance.fn_account_emoji_clean(p_emoji text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(replace(btrim(COALESCE(p_emoji, '')), chr(65039), ''), '');
$$;

-- Die eine Stelle fuer den Ersatz je Kontoart; er wird nie gespeichert (NULL = Ersatz gilt).
CREATE OR REPLACE FUNCTION finance.fn_account_emoji(p_emoji text, p_type finance.account_type)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(p_emoji, CASE p_type::text WHEN 'cash' THEN '🏦' WHEN 'p2p' THEN '🤝' WHEN 'stocks_depot' THEN '📈'
                                         WHEN 'crypto_depot' THEN '💎' WHEN 'fixed_deposit' THEN '🔒' WHEN 'loan' THEN '🧾'
                                         WHEN 'wallet' THEN '👛' END);
$$;

-- Name ohne fuehrendes Listen-Zeichen (samt VS16 und Leerzeichen); NULL = beginnt nicht damit. Guard emoji_in_name + Resolver.
CREATE OR REPLACE FUNCTION finance.fn_account_name_without_emoji(p_name text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN left(btrim(p_name), 1) = ANY(finance.fn_account_emoji_choices())
                THEN ltrim(substr(btrim(p_name), 2), chr(65039) || ' ') END;
$$;

-- Anzeigename. Ein Bestandsname, der schon mit einem Listen-Zeichen beginnt, bekommt kein zweites.
CREATE OR REPLACE FUNCTION finance.fn_account_label(p_emoji text, p_type finance.account_type, p_name text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN finance.fn_account_name_without_emoji(p_name) IS NOT NULL THEN p_name
                ELSE finance.fn_account_emoji(p_emoji, p_type) || ' ' || p_name END;
$$;

ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS emoji text;
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_emoji_chk;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_emoji_chk
        CHECK (emoji IS NULL OR emoji = ANY(finance.fn_account_emoji_choices()));
END $$;

-- depot-needs-settlement auf Bestands-DBs erzwingen
DO $$ BEGIN
    ALTER TABLE finance.accounts
        DROP CONSTRAINT IF EXISTS finance_accounts_depot_needs_settlement;
    ALTER TABLE finance.accounts
        ADD CONSTRAINT finance_accounts_depot_needs_settlement CHECK (
            account_type NOT IN ('stocks_depot', 'crypto_depot')
            OR settlement_account_id IS NOT NULL
        );
END $$;

-- ============================================================
-- ACCOUNT INTEREST RATES
-- Rate history per account. Both rate and crediting schedule can change independently.
-- schedule_interval + schedule_unit replace a rigid ENUM (e.g. interval=3, unit=month = quarterly crediting).
-- schedule_day_of_month: 1–28 = specific day, -1 = last day of month (no -2 here: interest grid), NULL = relative to first credit.
-- Exclusion constraint prevents overlapping validity periods per account.
-- day_count_convention = Tageszaehl-Methode je Rate-Zeile (kohaesiv mit
--   Satz+Schedule+Historie), bestimmt den taggenauen Perioden-Anteil in fn_interest_day_fraction
--   (30E/360 deutsche Methode, ACT/365, ACT/360). posting_day_of_month gesetzt = Arrears-Gutschrift
--   (value_date = posting_day_of_month im Monat nach dem Perioden-Ende; NULL = Gutschrift am Perioden-Ende).
--   auto_post = taegliche/woechentliche Auto-Buchung im Cron ohne HITL (Default per Kadenz, pro Konto
--   ueberschreibbar). Methode/auto_post werden bei der Anlage aus dem Kontotyp/der Kadenz vorgeschlagen
--   (fn_interest_default_convention / fn_interest_auto_post_default), im HITL-Gate mit Grund gezeigt.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.account_interest_rates (
    id                    serial PRIMARY KEY,
    account_id            int NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    annual_rate           numeric(6,4) NOT NULL,        -- e.g. 4.5000 = 4.5% p.a.
    schedule_interval     smallint NOT NULL DEFAULT 1,  -- every N units
    schedule_unit         finance.schedule_unit NOT NULL, -- unit (month = monthly crediting)
    schedule_day_of_month smallint,                     -- specific day; -1 = last day
    day_count_convention  text NOT NULL DEFAULT '30E/360', -- '30E/360' | 'ACT/365' | 'ACT/360'; CHECK below
    posting_day_of_month  smallint,                     -- set => Arrears: credit on this day of the month AFTER period_end
    auto_post             boolean,                      -- true => Cron books without HITL (daily/weekly default)
    valid_from            date NOT NULL,
    valid_to              date,                         -- NULL = currently active
    CONSTRAINT finance_account_interest_rates_no_overlap
        EXCLUDE USING gist (
            account_id WITH =,
            daterange(valid_from, coalesce(valid_to, '9999-12-31'::date), '[)') WITH &&
        )
);

-- Die drei Zins-Spalten auf Bestands-DBs. Der day_count-CHECK ist der strukturelle
-- Backstop (die fn_interest_default_convention liefert einen gueltigen Wert; ein Direktzugriff mit
-- Tippfehler scheitert hart statt still). DROP+ADD = idempotent je Apply.
ALTER TABLE finance.account_interest_rates ADD COLUMN IF NOT EXISTS day_count_convention text NOT NULL DEFAULT '30E/360';
ALTER TABLE finance.account_interest_rates ADD COLUMN IF NOT EXISTS posting_day_of_month smallint;
ALTER TABLE finance.account_interest_rates ADD COLUMN IF NOT EXISTS auto_post boolean;
DO $$ BEGIN
    ALTER TABLE finance.account_interest_rates DROP CONSTRAINT IF EXISTS finance_air_day_count_chk;
    ALTER TABLE finance.account_interest_rates ADD CONSTRAINT finance_air_day_count_chk
        CHECK (day_count_convention IN ('30E/360', 'ACT/365', 'ACT/360'));
END $$;

-- Tages-Domaenen (Spiegel: fn_valid_schedule_dom / fn_interest_terms_reason, {ok:false}). Buchungstag 1-28 | -1
-- (Monatsletzter): 29-31 liefen in kurzen Monaten ueber, die Perioden kachelten nicht mehr. -2 gibt es hier bewusst
-- nicht (das Zins-Raster kennt nur -1 als Kalender-Ende). Gutschrift-Tag 1-28: Arrears-Gutschrift im Folgemonat, ein
-- -1 laege vor dem Periodenende.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_air_schedule_dom_chk') THEN
        ALTER TABLE finance.account_interest_rates ADD CONSTRAINT finance_air_schedule_dom_chk
            CHECK (schedule_day_of_month IS NULL OR schedule_day_of_month = -1 OR schedule_day_of_month BETWEEN 1 AND 28);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_air_posting_dom_chk') THEN
        ALTER TABLE finance.account_interest_rates ADD CONSTRAINT finance_air_posting_dom_chk
            CHECK (posting_day_of_month IS NULL OR posting_day_of_month BETWEEN 1 AND 28);
    END IF;
END $$;

-- ============================================================
-- fn_interest_regimes -- die eine Quelle der Zins-Kadenz eines Kontos.
--   Ein Regime = zusammenhaengender Lauf von account_interest_rates-Zeilen mit gleicher Kadenz (schedule_interval,
--   schedule_unit, schedule_day_of_month); ein reiner Satzwechsel bleibt im Regime (Raster unveraendert, Satz-Mischung
--   macht fn_interest_rate_segments). Ein Kadenzwechsel beginnt ein neues Regime mit Anker = sein Start; das alte
--   endet dort (regime_end = Start des neuen; NULL = laufend). posting_day_of_month/auto_post aus der juengsten Zeile
--   des Regimes. Bewusst kein Bruch an Datumsluecken: eine Luecke zwischen Zeilen ist Datenkorruption und bleibt in
--   fn_interest_amount_due fail-closed (RAISE) statt still zinslos.
--   Gelesen von fn_interest_due_open (Faelligkeiten je Regime; keine Gutschrift am Wechseltag) und
--   fn_interest_amount_due (Regime des letzten Periodentags) -> beide nutzen dieselbe Kadenz.
--   Spalten: n = schedule_interval, unit = schedule_unit, dom = schedule_day_of_month, pdom = posting_day_of_month.
--   Init (nicht R__), weil die LANGUAGE-sql-fn fn_interest_due_open sie referenziert und alphabetisch vor ihr liegt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_interest_regimes(p_account_id int)
RETURNS TABLE(regime_start date, regime_end date, anchor date, n smallint, unit finance.schedule_unit,
              dom smallint, pdom smallint, auto_post boolean)
LANGUAGE sql STABLE AS $$
    WITH r AS (
        SELECT valid_from, valid_to, schedule_interval, schedule_unit, schedule_day_of_month,
               posting_day_of_month, COALESCE(auto_post, false) AS ap,
               CASE WHEN lag(schedule_interval) OVER w IS NULL
                      OR (lag(schedule_interval) OVER w, lag(schedule_unit) OVER w, lag(schedule_day_of_month) OVER w)
                         IS DISTINCT FROM (schedule_interval, schedule_unit, schedule_day_of_month)
                    THEN 1 ELSE 0 END AS brk
        FROM finance.account_interest_rates
        WHERE account_id = p_account_id
        WINDOW w AS (ORDER BY valid_from)
    ), g AS (
        SELECT *, sum(brk) OVER (ORDER BY valid_from) AS grp FROM r
    )
    SELECT min(valid_from),
           (array_agg(valid_to ORDER BY valid_from DESC))[1],
           min(valid_from),
           (array_agg(schedule_interval ORDER BY valid_from))[1],
           (array_agg(schedule_unit ORDER BY valid_from))[1],
           (array_agg(schedule_day_of_month ORDER BY valid_from))[1],
           (array_agg(posting_day_of_month ORDER BY valid_from DESC))[1],
           (array_agg(ap ORDER BY valid_from DESC))[1]
    FROM g
    GROUP BY grp
    ORDER BY 1;
$$;

-- fn_interest_last_done(account, before): Ende der juengsten erledigten Zinsperiode (Scheduler-Zinsbuchung mit
--   interest_period_end oder interest_skips) -- mit p_before nur Perioden, die vor diesem Tag enden; NULL = keine.
--   Die eine Definition von "erledigt" fuer fn_interest_effective_period_start, fn_interest_due_open (offen nur danach) und
--   fn_interest_rate_preview (kein Wechsel vor bereits Verzinstem). Generische Zinsen (interest_period_end NULL) zaehlen nie.
--   plpgsql: transactions/interest_skips entstehen weiter unten in dieser Datei.
CREATE OR REPLACE FUNCTION finance.fn_interest_last_done(p_account_id int, p_before date DEFAULT NULL)
RETURNS date LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT max(d.pe) FROM (
        SELECT t.interest_period_end AS pe FROM finance.transactions t
         WHERE t.account_id = p_account_id AND t.category = 'interest' AND t.interest_period_end IS NOT NULL
           AND (p_before IS NULL OR t.interest_period_end < p_before)
        UNION ALL
        SELECT s.period_end FROM finance.interest_skips s
         WHERE s.account_id = p_account_id AND (p_before IS NULL OR s.period_end < p_before)) d);
END;
$$;

-- fn_interest_effective_period_start(account, period_end): der wirksame Beginn der Zinsperiode, die an period_end endet
--   -- eine Regel fuer fn_interest_due_open (Faelligkeit/Karte) und fn_interest_amount_due (Betrag):
--   1. Raster-Beginn im Regime des letzten Periodentags (fn_interest_period_start, geclamped auf dessen Anker).
--   2. Erste Periode eines Folge-Regimes (Raster-Beginn = Anker): ein Rhythmuswechsel loest keine eigene Gutschrift am
--      Wechseltag aus (sonst Cent-Karten fuer einen einzelnen Tag bei einer am Folgetag korrigierten
--      Kadenz; eine Bank zahlt dort nichts). Die Periode beginnt stattdessen am letzten Rasterpunkt eines frueheren
--      Regimes (Punkt <= dessen Ende, echte Gutschrift dort), sonst am Anker des ersten Regimes -- der Rest wird mit der
--      naechsten regulaeren Gutschrift im neuen Rhythmus verzinst (Satz-Mischung ueber beide: fn_interest_rate_segments).
--   3. Nie vor der juengsten erledigten (gebuchten/uebersprungenen) Periode vor period_end (Schutz vor Doppelverzinsung,
--      auch nach dem Kalender-Raster auf Bestandsdaten; im konsistenten Fall wirkungslos).
--   Im Init (nicht R__): die LANGUAGE-sql-fn fn_interest_due_open ruft sie und liegt alphabetisch davor. plpgsql, weil
--   transactions/interest_skips weiter unten in dieser Datei entstehen (sql wuerde den Body beim CREATE pruefen).
CREATE OR REPLACE FUNCTION finance.fn_interest_effective_period_start(p_account_id int, p_period_end date)
RETURNS date LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (
    WITH regs AS (
        SELECT * FROM finance.fn_interest_regimes(p_account_id)
    ), cur AS (
        SELECT * FROM regs
         WHERE regime_start <= p_period_end - 1 AND (regime_end IS NULL OR p_period_end - 1 < regime_end)
         ORDER BY regime_start DESC LIMIT 1
    ), g AS (
        SELECT finance.fn_interest_period_start(cur.anchor, p_period_end, cur.n, cur.unit, cur.dom) AS ps,
               cur.anchor, cur.regime_start
          FROM cur
    ), prev AS (
        SELECT count(*) AS n_prev,
               min(r.anchor) AS first_anchor,
               max(x.pt) FILTER (WHERE x.pt > r.anchor) AS pt
          FROM regs r
          CROSS JOIN g
          CROSS JOIN LATERAL (SELECT finance.fn_interest_period_start(r.anchor, r.regime_end + 1, r.n, r.unit, r.dom) AS pt) x
         WHERE r.regime_start < g.regime_start
    )
    SELECT GREATEST(CASE WHEN g.ps = g.anchor AND prev.n_prev > 0 THEN COALESCE(prev.pt, prev.first_anchor) ELSE g.ps END,
                    finance.fn_interest_last_done(p_account_id, p_period_end))
      FROM g, prev);
END;
$$;

-- ============================================================
-- RECURRING PAYMENTS
-- Income and expenses with validity periods in one table.
-- For changed amounts (e.g. Elternzeit), add a new row with new valid_from.
-- Validity is half-open [valid_from, valid_to): valid_to is the first day no longer valid (stored exclusive;
-- the set/create fns convert the user's inclusive "last day" +1). Views, close_*, the split helper and
-- fn_recurring_due_open all read it this way. first_payment_date is only the rhythm anchor.
--
-- Example (Elternzeit):
--   name='Gehalt',    amount=3000,  valid_from=2024-01-01, valid_to=2024-12-01
--   name='Krankengeld',amount=1800,  valid_from=2024-12-01, valid_to=2025-06-01
--   name='Gehalt',    amount=3200,  valid_from=2025-06-01, valid_to=NULL
--
-- amount sign: positive = income, negative = expense
-- schedule_day_of_month: 1–28 specific day, -1 = last day, -2 = second-to-last day, NULL = relative to first_payment_date
-- monthly_equivalent: GENERATED — normalizes any payment schedule to a monthly amount for comparison
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.recurring_payments (
    id                    serial PRIMARY KEY,
    name                  varchar(100) NOT NULL,
    account_id            int NOT NULL REFERENCES finance.accounts(id),
    target_account_id     int,                             -- gesetzt => interner Transfer (Ziel/Haben), account_id=Quelle/Soll; cashflow-neutral; FK+CHECK in der Migration unten (Singular-Name, wie asset_class)
    amount                numeric(12,2) NOT NULL,          -- signed: + income, - expense (Transfer: NEGATIV = Quell-Sicht; gebucht wird abs())
    schedule_interval     smallint NOT NULL DEFAULT 1,     -- every N units
    schedule_unit         finance.schedule_unit NOT NULL,
    schedule_day_of_month smallint,                        -- 1-28, -1 = last day, -2 = second-to-last day, NULL = relative
    schedule_days_of_month smallint[],                     -- feste Monatstage (>=2, z. B. Broker-Kalender {2,9,16,23}); nur unit=month, statt day_of_month
    first_payment_date    date NOT NULL,                   -- anchor for date calculation
    valid_from            date NOT NULL,
    valid_to              date,                            -- NULL = indefinite
    monthly_equivalent    numeric(12,2) GENERATED ALWAYS AS (
                              finance.fn_monthly_equivalent(amount, schedule_interval, schedule_unit,
                                                            coalesce(cardinality(schedule_days_of_month), 1))
                          ) STORED,                        -- read-only: amount normalized to monthly (zentrale fn)
    status                finance.payment_status NOT NULL DEFAULT 'active',
    notes                 text,
    created_at            timestamptz NOT NULL DEFAULT now()
);

-- monthly_equivalent auf die zentrale fn_monthly_equivalent umstellen (Bestands-DBs).
-- Eine GENERATED-Expression ist nicht in-place aenderbar -> DROP+ADD der Spalte; abhaengige Views
-- (active_recurring_payments, monthly_cashflow_overview/_summary) werden per CASCADE mitgedroppt und
-- weiter unten via CREATE OR REPLACE VIEW neu erstellt. Idempotent (Guard auf die Expression).
DO $$ BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_attrdef d
        JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
        WHERE a.attrelid = 'finance.recurring_payments'::regclass
          AND a.attname = 'monthly_equivalent'
          -- voll-qualifiziert pruefen: nach SET SCHEMA traegt die GENERATED-Expr noch die alte
          -- agent.fn_monthly_equivalent-Referenz -> ohne 'finance.'-Match wuerde sie nach dem Orphan-DROP
          -- ins Leere zeigen. So definiert der Bestands-Pfad die Spalte auf finance.fn_* um (fresh = no-op).
          AND pg_get_expr(d.adbin, d.adrelid) LIKE '%finance.fn_monthly_equivalent%'
    ) THEN
        ALTER TABLE finance.recurring_payments DROP COLUMN monthly_equivalent CASCADE;
        ALTER TABLE finance.recurring_payments ADD COLUMN monthly_equivalent NUMERIC(12,2)
            GENERATED ALWAYS AS (finance.fn_monthly_equivalent(amount, schedule_interval, schedule_unit)) STORED;
    END IF;
END $$;

-- Feste Monatstage (ein Broker fuehrt "woechentlich" an festen Monatstagen aus = mehrmals im Monat, nicht
-- alle 7 Tage). schedule_days_of_month ersetzt bei unit=month den Einzeltag; CHECK = Gesetz (Tage nur bei month, nie
-- zusammen mit schedule_day_of_month, >= 2 -- ein Einzeltag gehoert in schedule_day_of_month: eine Schreibweise).
-- monthly_equivalent zaehlt die Tage (4-arg fn_monthly_equivalent): Bestands-DBs
-- stellen die GENERATED-Expression per SET EXPRESSION (PG 17) um -- kein DROP+ADD CASCADE, das die abhaengigen
-- R__-Views auf Bestands-DBs verloere (der Treiber faehrt R__ nur bei geaenderter Pruefsumme neu). Guard auf die
-- neue Expression (der LIKE-Guard oben passt auch auf die alte Formel).
ALTER TABLE finance.recurring_payments ADD COLUMN IF NOT EXISTS schedule_days_of_month smallint[];
DO $$ BEGIN
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_rp_schedule_days_chk;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_rp_schedule_days_chk CHECK (
        schedule_days_of_month IS NULL OR (
            schedule_unit = 'month' AND schedule_day_of_month IS NULL
            AND cardinality(schedule_days_of_month) >= 2
            AND finance.fn_valid_schedule_days(schedule_days_of_month)));
    IF NOT EXISTS (
        SELECT 1 FROM pg_attrdef d
        JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
        WHERE a.attrelid = 'finance.recurring_payments'::regclass
          AND a.attname = 'monthly_equivalent'
          AND pg_get_expr(d.adbin, d.adrelid) LIKE '%schedule_days_of_month%'
    ) THEN
        ALTER TABLE finance.recurring_payments ALTER COLUMN monthly_equivalent SET EXPRESSION AS (
            finance.fn_monthly_equivalent(amount, schedule_interval, schedule_unit,
                                          COALESCE(cardinality(schedule_days_of_month), 1)));
    END IF;
END $$;

-- target_account_id auf Bestands-DBs + FK + No-Self-Transfer-CHECK. target_account_id
-- IS NOT NULL markiert eine rp als internen Transfer (account_id=Quelle/Soll, target=Ziel/Haben) ->
-- recurring_cashflow_classified fuehrt sie als 'transfer' (cashflow-neutral, kein Doppelzaehlen) bzw. als
-- Sparziel-Rate in einen Topf als 'saving'. Der
-- CHECK ist der Backstop gegen Selbst-Transfer (Quelle==Ziel); die fn liefert die freundliche {ok:false}.
-- DROP+ADD CONSTRAINT = idempotent je Apply; ADD COLUMN IF NOT EXISTS deckt Bestands-DBs.
ALTER TABLE finance.recurring_payments ADD COLUMN IF NOT EXISTS target_account_id int;
DO $$ BEGIN
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_target_account_fk;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_target_account_fk
        FOREIGN KEY (target_account_id) REFERENCES finance.accounts(id);
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_no_self_transfer;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_no_self_transfer
        CHECK (target_account_id IS NULL OR target_account_id <> account_id);
END $$;

-- Betrag nie 0 (eine Null-Rate hat weder Richtung noch Cashflow). Tages-Domaene 1-28 | -1 (Monatsletzter) | -2
-- (vorletzter Tag): 29-31 liefen in kurzen Monaten ueber; Spiegel fn_valid_schedule_dom / fn_schedule_dom_reason.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'recurring_payments_amount_nonzero'
                   AND conrelid = 'finance.recurring_payments'::regclass) THEN
        ALTER TABLE finance.recurring_payments ADD CONSTRAINT recurring_payments_amount_nonzero CHECK (amount <> 0);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_rp_schedule_dom_chk') THEN
        ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_rp_schedule_dom_chk
            CHECK (schedule_day_of_month IS NULL OR schedule_day_of_month IN (-1, -2) OR schedule_day_of_month BETWEEN 1 AND 28);
    END IF;
END $$;

-- Vorgaenger-Kette (Lineage). Ein Validity-Split (fn_split_recurring_payment) oder ein
-- Reopen nach Soft-Close (fn_reopen_recurring_payment) legt eine Folge-rp an; predecessor_id zeigt auf die
-- Vorgaengerin. Besitzer-Entitaeten (Kredit/Sparplan/Sparziel/Versicherung/Vorsorge) zeigen immer auf den Kopf
-- der Kette (fn_repoint_recurring_owners); alte Vorkommen/Historie findet fn_recurring_lineage. DB-Gesetz:
-- lineare Kette (partieller UNIQUE = hoechstens ein Nachfolger) + FK NO ACTION (kein Mittelglied still
-- herausloeschbar; NO ACTION statt RESTRICT, damit eine ganze buchungsfreie Kette in einem Statement geloescht
-- werden kann).
ALTER TABLE finance.recurring_payments ADD COLUMN IF NOT EXISTS predecessor_id int;
DO $$ BEGIN
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_predecessor_fk;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_predecessor_fk
        FOREIGN KEY (predecessor_id) REFERENCES finance.recurring_payments(id);
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_predecessor_not_self;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_predecessor_not_self
        CHECK (predecessor_id IS NULL OR predecessor_id <> id);
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS finance_recurring_payments_predecessor_uq
    ON finance.recurring_payments (predecessor_id) WHERE predecessor_id IS NOT NULL;

-- Wer fuehrt einen wiederkehrenden Uebertrag aus -- 'bank' = Dauerauftrag bei
-- der Bank des Nutzers, 'manual' = der Nutzer ueberweist selbst (z. B. Auszahlung beim P2P-Anbieter). NULL = nicht angegeben.
-- Reine Nutzerangabe, gar nicht ableitbar (ob bei einem Giro ein Dauerauftrag besteht, steht nirgends in unseren Daten; keine
-- Ausnahme (a)-(c) der Regel „keine ableitbaren Spalten" noetig). Bewusst kein Buchungsschalter: gebucht wird nie von der App
-- selbst (Kontoauszug-Abgleich oder Zuruf), die Spalte steuert nur Hinweise. Den Standard je Kontoart liefert allein
-- finance.fn_transfer_executed_by; hier wird kein Standard
-- festgeschrieben (kein Backfill, NULL bleibt NULL). Nur an Uebertraegen (target_account_id gesetzt). Split/Reopen erben.
ALTER TABLE finance.recurring_payments ADD COLUMN IF NOT EXISTS executed_by text;
DO $$ BEGIN
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_executed_by_chk;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_executed_by_chk
        CHECK (executed_by IS NULL OR executed_by IN ('bank', 'manual'));
    ALTER TABLE finance.recurring_payments DROP CONSTRAINT IF EXISTS finance_recurring_payments_executed_by_transfer_chk;
    ALTER TABLE finance.recurring_payments ADD CONSTRAINT finance_recurring_payments_executed_by_transfer_chk
        CHECK (executed_by IS NULL OR target_account_id IS NOT NULL);
END $$;
COMMENT ON COLUMN finance.recurring_payments.executed_by IS
    'Nutzerangabe zu einem Uebertrag: bank = Dauerauftrag bei der Bank, manual = der Nutzer ueberweist selbst, NULL = nicht angegeben. Nicht ableitbar, kein Buchungsschalter. Aufgeloest (mit Kontoart-Standard) nur ueber finance.fn_transfer_executed_by.';

-- Konto-/Depotgebuehr: eigene Ausgabe-Zeile, das Konto verweist auf den Kopf ihrer Kette (fn_create_account legt beide an,
-- fn_repoint_recurring_owners zieht den Verweis nach einem Split nach, fn_close_account beendet die Kette). Die Spalte steht
-- hier statt bei accounts, weil der FK die erst hier angelegte Tabelle recurring_payments braucht.
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS fee_recurring_payment_id int;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_accounts_fee_recurring_payment_fk') THEN
        ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_fee_recurring_payment_fk
            FOREIGN KEY (fee_recurring_payment_id) REFERENCES finance.recurring_payments(id) ON DELETE SET NULL;
    END IF;
END $$;

-- fn_recurring_lineage: ids aller Glieder der Kette von p_rp_id (Vorgaenger und Nachfolger, inkl. sich selbst).
-- Eine Adresse fuer "gehoert dieses Vorkommen zu einem Sparplan/Kredit/..." (Besitzer zeigen auf den Kopf),
-- Historie ueber alle Glieder und Doppel-Pruefung ueber die Kette. Im Init (nicht R__), weil Views
-- (R__finance_views.sql sortiert vor R__fn_*) sie lesen. Unbekannte id -> leere Menge.
CREATE OR REPLACE FUNCTION finance.fn_recurring_lineage(p_rp_id int)
RETURNS SETOF int LANGUAGE sql STABLE AS $$
    WITH RECURSIVE up AS (
        SELECT id, predecessor_id FROM finance.recurring_payments WHERE id = p_rp_id
        UNION ALL
        SELECT r.id, r.predecessor_id
        FROM finance.recurring_payments r JOIN up ON r.id = up.predecessor_id
    ), down AS (
        SELECT id FROM up WHERE predecessor_id IS NULL
        UNION ALL
        SELECT r.id
        FROM finance.recurring_payments r JOIN down ON r.predecessor_id = down.id
    )
    SELECT id FROM down;
$$;

-- fn_recurring_lineage_head: der Kopf (neuestes Glied, ohne Nachfolger) der Kette von p_rp_id — die rp, auf die
-- Besitzer-Entitaeten zeigen (Richtung alt -> neu). Unbekannte id -> NULL. Im Init aus demselben Grund wie oben.
-- plpgsql mit festem Plan, ebenso fn_recurring_is_single, _effective, _last_valid_day und _owner: eine SQL-fn, die PostgreSQL nicht
-- einbettet, plant es bei jeder umgebenden Abfrage neu (drei Viertel ihrer Laufzeit), und Vorschau und Karten rufen sie je Kette.
-- fn_recurring_lineage bleibt SQL: im FROM wird sie eingebettet. Hoechstens eine Zeile wegen finance_recurring_payments_predecessor_uq.
CREATE OR REPLACE FUNCTION finance.fn_recurring_lineage_head(p_rp_id int)
RETURNS int LANGUAGE plpgsql STABLE SET plan_cache_mode = force_generic_plan AS $$
BEGIN
    RETURN (
        WITH RECURSIVE down AS (
            SELECT id FROM finance.recurring_payments WHERE id = p_rp_id
            UNION ALL
            SELECT r.id
            FROM finance.recurring_payments r JOIN down ON r.predecessor_id = down.id
        )
        SELECT d.id FROM down d
        WHERE NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = d.id));
END;
$$;

-- fn_recurring_current: das am Tag p_on gueltige Glied der Kette ([valid_from, valid_to)); gilt keines, das naechste
-- startende nicht leere Glied (Kette noch nicht gestartet oder Luecke: ein Vertrag vor dem Start mit geplanter Aenderung
-- zeigt den Start-Betrag, wie fn_recurring_effective); sonst der Kopf (Kette beendet). Die eine Adresse fuer "aktuelle
-- Rate/aktueller Beitrag" einer Entitaet, deren Rate nur an der Raten-Kette steht (loan_overview, active_insurances,
-- pension_overview, savings_plan_overview). Ohne Status-Blick (anders als fn_recurring_effective). Init wie oben.
-- Tests: tests/db/finance/test_prop_owned_recurring_views.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_current(p_rp_id int, p_on date)
RETURNS int LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        (SELECT r.id FROM finance.recurring_payments r
          WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
            AND r.valid_from <= p_on AND (r.valid_to IS NULL OR r.valid_to > p_on)
          ORDER BY r.valid_from DESC LIMIT 1),
        (SELECT r.id FROM finance.recurring_payments r
          WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
            AND r.valid_from > p_on AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)
          ORDER BY r.valid_from, r.id LIMIT 1),
        finance.fn_recurring_lineage_head(p_rp_id));
$$;

-- fn_recurring_starts_on (READ, STABLE): der erste Termin eines Glieds = kleinster Rasterpunkt in [valid_from, valid_to).
--   Die eine Adresse fuer "startet am" (starts_on der Views): valid_from ist der Geltungsbeginn und muss kein Termin sein
--   (genannter Vertragsbeginn, reaktivierte Zahlung). Suchfenster zwei Perioden + ein Monat wie fn_recurring_next_due;
--   liegt darin kein Termin (leeres oder zu kurzes Glied), valid_from. Unbekannte id -> NULL. Init, weil Views sie lesen.
--   Andere Frage als fn_recurring_first_due (R__fn_split_recurring_payment.sql: erster noch offene Termin nach dem juengsten
--   erledigten, NULL bei pausierter Zeile = Post-State einer Aenderung): hier zaehlen weder Status noch Erledigtes.
--   Tests: tests/db/finance/test_prop_recurring_change_vs_preview.sql (P5), test_prop_owned_recurring_views.sql (V8)
CREATE OR REPLACE FUNCTION finance.fn_recurring_starts_on(p_rp_id int)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        (SELECT min(o.d)
           FROM finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit,
                    r.schedule_day_of_month, r.schedule_days_of_month, r.valid_from,
                    -- Fenster ab dem spaeteren von Geltungsbeginn und Anker: vor dem Anker liegt nie ein Termin
                    GREATEST(r.valid_from, r.first_payment_date)
                    + (ceil(finance.fn_period_months(r.schedule_interval, r.schedule_unit) * 2 * 31)::int + 31)) AS o(d)
          WHERE r.valid_to IS NULL OR o.d < r.valid_to),
        r.valid_from)
    FROM finance.recurring_payments r WHERE r.id = p_rp_id;
$$;

-- fn_recurring_is_single (READ, STABLE): die eine Adresse fuer "einmalige erwartete Zahlung" = eine Zeile ohne Vorgaenger und
--   Nachfolger (keine Kette), mit Ende und genau einem Termin in [valid_from, valid_to) (Bauweise: Jahres-Rhythmus, Ende einen
--   Tag nach dem ersten Termin; kein eigener Rhythmus-Wert). Sie zaehlt nicht in die Monatsrechnung (regulaer Laufendes):
--   recurring_cashflow_classified und fn_account_flows lassen sie aus; faellig, sichtbar und im Monats-Check bleibt sie.
--   Unbekannte id -> FALSE. Init, weil die View sie liest (R__finance_views laeuft vor den R__fn_*).
--   Tests: tests/db/finance/test_fn_recurring_is_single.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_is_single(p_rp_id int)
RETURNS boolean LANGUAGE plpgsql STABLE SET plan_cache_mode = force_generic_plan AS $$
BEGIN
    RETURN COALESCE((
        SELECT r.valid_to IS NOT NULL AND r.predecessor_id IS NULL
           AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = r.id)
           AND (SELECT count(*) FROM finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit,
                    r.schedule_day_of_month, r.schedule_days_of_month, r.valid_from, r.valid_to - 1)) = 1
          FROM finance.recurring_payments r WHERE r.id = p_rp_id), false);
END;
$$;

-- fn_recurring_effective (READ, STABLE): das massgebliche Glied einer Raten-Kette fuer „laeuft oder kommt"
--   = (1) das am Tag p_on gueltige aktive Glied ([valid_from, valid_to)), (2) das naechste startende aktive Glied (Kette noch
--   nicht gestartet, Luecke zwischen zwei Gliedern, pausiert mit aktivem Nachfolger „laeuft wieder ab ..."), nicht der Kopf ->
--   eine kuenftige Kette mit geplanter Aenderung zeigt den Startbetrag, (3) das heute gueltige Glied gleich welchen Status,
--   (4) das naechste startende, (5) der Kopf (beendete Kette; Aufrufer filtern status und valid_to). Leere Glieder [d,d)
--   (entstehen beim Schliessen einer Kette mit geplanter Aenderung) sind nie massgeblich. Anders als fn_recurring_current
--   (faellt auf den Kopf zurueck). Init (nicht R__), weil Views sie lesen; damit kein Eintrag in docs/fn_catalog.md.
--   Konsumenten: recurring_cashflow_classified, upcoming_recurring_payments, fn_account_flows, fn_standing_orders.
--   RUECKGABE: recurring_payments.id | NULL (unbekannte id)
--   Tests: tests/db/finance/test_fn_recurring_effective.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_effective(p_rp_id int, p_on date)
RETURNS int LANGUAGE plpgsql STABLE SET plan_cache_mode = force_generic_plan AS $$
BEGIN
    RETURN (
        WITH l AS (
            SELECT r.id, r.status, r.valid_from, r.valid_to FROM finance.recurring_payments r
            WHERE r.id = ANY (ARRAY(SELECT x.id FROM finance.fn_recurring_lineage(p_rp_id) x(id)))
              AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)
        )
        SELECT COALESCE(
            (SELECT l.id FROM l WHERE l.status = 'active' AND l.valid_from <= p_on AND (l.valid_to IS NULL OR l.valid_to > p_on)
              ORDER BY l.valid_from DESC, l.id DESC LIMIT 1),
            (SELECT l.id FROM l WHERE l.status = 'active' AND l.valid_from > p_on ORDER BY l.valid_from, l.id LIMIT 1),
            (SELECT l.id FROM l WHERE l.valid_from <= p_on AND (l.valid_to IS NULL OR l.valid_to > p_on)
              ORDER BY l.valid_from DESC, l.id DESC LIMIT 1),
            (SELECT l.id FROM l WHERE l.valid_from > p_on ORDER BY l.valid_from, l.id LIMIT 1),
            finance.fn_recurring_lineage_head(p_rp_id)));
END;
$$;

-- fn_recurring_last_valid_day (READ, STABLE): der letzte noch gueltige Tag einer Raten-Kette (inklusiv), die eine Adresse
--   fuer jede Lese-Oberflaeche der Agenten. valid_to ist der erste nicht mehr gueltige Tag; roh gelesen wird er als letzter
--   Termin missverstanden. Massgeblich ist das neueste nicht leere Glied: ein Wechsel-Tag ist kein Ende (Glied vor einer geplanten
--   Aenderung), ein leerer Kopf [x,x) keins (fn_set_insurance, fn_goal_end_transfer kuerzen die Kette so). NULL = offenes Ende;
--   nur leere Glieder sind nie offen, dann gilt der Tag vor x (das genannte Ende ging beim Kuerzen verloren).
--   Das ist nicht der letzte Termin, den liefert fn_recurring_last_due. Init wie fn_recurring_effective: R__finance_views
--   laeuft vor den R__fn_*. Tests: tests/db/finance/test_fn_recurring_last_valid_day.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_last_valid_day(p_rp_id int)
RETURNS date LANGUAGE plpgsql STABLE SET plan_cache_mode = force_generic_plan AS $$
BEGIN
    RETURN (
        SELECT r.valid_to - 1
        FROM finance.recurring_payments r
        WHERE r.id = ANY (ARRAY(SELECT x.id FROM finance.fn_recurring_lineage(p_rp_id) x(id)))
        ORDER BY (r.valid_to IS NULL OR r.valid_to > r.valid_from) DESC, r.valid_from DESC, r.id DESC
        LIMIT 1);
END;
$$;

-- fn_recurring_planned_changes (READ, STABLE): die geplanten Aenderungen einer Raten-Kette nach p_after: Glieder, die lueckenlos an
--   ihren Vorgaenger anschliessen und nicht leer sind (ein Neustart nach einer Luecke ist keine Aenderung). Eine Zeile je Aenderung,
--   amount positiv. kind = was sich gegenueber dem Vorgaenger aendert: 'amount', 'dates' (Rhythmus oder Tag, gleicher Betrag), 'both',
--   'none'. label = '95.00 from 2027-06-01', bei anderen Terminen mit dem neuen Rhythmus dahinter und, wenn der Betrag gleich bleibt,
--   mit '(unchanged)': sonst liest sich 50 je Woche -> 200 je Monat wie eine Vervierfachung und ein neuer Zahltag wie ein neuer Betrag.
--   Konsumenten: active_recurring_payments und loan_overview (planned_changes), fn_recurring_later_planned, fn_change_owned_terms.
--   Init wie fn_recurring_effective. Tests: tests/db/finance/test_view_planned_changes.sql
DROP FUNCTION IF EXISTS finance.fn_recurring_planned_changes(int, date);   -- anderer Rueckgabetyp
CREATE FUNCTION finance.fn_recurring_planned_changes(p_rp_id int, p_after date)
RETURNS TABLE (valid_from date, amount numeric, kind text, label text) LANGUAGE sql STABLE AS $$
    SELECT r.valid_from, abs(r.amount),
           CASE WHEN r.amount = pr.amount THEN CASE WHEN d.other THEN 'dates' ELSE 'none' END
                ELSE CASE WHEN d.other THEN 'both' ELSE 'amount' END END,
           abs(r.amount) || CASE WHEN d.other AND r.amount = pr.amount THEN ' (unchanged)' ELSE '' END || ' from ' || r.valid_from
               || CASE WHEN d.other THEN ' (' || finance.fn_schedule_label(r.schedule_unit, r.schedule_interval, d.dom, r.schedule_days_of_month) || ')' ELSE '' END
    FROM finance.recurring_payments r
    JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
    CROSS JOIN LATERAL (SELECT x.dom, (r.schedule_unit, r.schedule_interval, r.schedule_days_of_month, x.dom)
                                      IS DISTINCT FROM (pr.schedule_unit, pr.schedule_interval, pr.schedule_days_of_month, x.pr_dom) AS other
                          FROM (SELECT CASE WHEN r.schedule_unit IN ('month', 'year') AND r.schedule_days_of_month IS NULL
                                            THEN COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date)::smallint) END AS dom,
                                       CASE WHEN pr.schedule_unit IN ('month', 'year') AND pr.schedule_days_of_month IS NULL
                                            THEN COALESCE(pr.schedule_day_of_month, extract(day FROM pr.first_payment_date)::smallint) END AS pr_dom) x) d
    WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.valid_from <= COALESCE(pr.valid_to, r.valid_from)
      AND r.valid_from > p_after AND (r.valid_to IS NULL OR r.valid_to > r.valid_from);
$$;

-- fn_recurring_planned_text (READ, STABLE): ihre label als ein Text fuer Agenten: '95.00 from 2027-06-01, ...'; NULL = keine.
CREATE OR REPLACE FUNCTION finance.fn_recurring_planned_text(p_rp_id int, p_after date)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT string_agg(c.label, ', ' ORDER BY c.valid_from)
    FROM finance.fn_recurring_planned_changes(p_rp_id, p_after) c;
$$;

-- fn_recurring_planned_overview (READ, STABLE): fuer die Ansicht active_recurring_payments: geplante Aenderungen und Pausen nach Datum,
--   'paused from 2027-03-01 to 2027-05-31, 35.00 from 2027-08-01'; NULL = nichts geplant. Pause = Luecke vor einem Neustart, gemessen am
--   letzten nicht leeren Glied davor (eine gekuendigte Aenderung bleibt als leeres Glied in der Kette). Nicht in
--   fn_recurring_planned_changes: Ablehnungen verlangen, deren Zeilen einzeln zurueckzusetzen, eine Pause laesst sich so nicht aufheben.
--   Tests: tests/db/finance/test_view_planned_changes.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_planned_overview(p_rp_id int, p_after date)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT string_agg(z.label, ', ' ORDER BY z.d)
    FROM (SELECT c.valid_from AS d, c.label FROM finance.fn_recurring_planned_changes(p_rp_id, p_after) c
          UNION ALL
          SELECT g.valid_from, 'paused from ' || g.prev_to || ' to ' || g.valid_from - 1
                 || CASE WHEN abs(g.amount) <> abs(g.prev_amount) THEN ', then ' || abs(g.amount) ELSE '' END
          FROM (SELECT r.valid_from, r.amount, lag(r.valid_to) OVER w AS prev_to, lag(r.amount) OVER w AS prev_amount
                FROM finance.recurring_payments r
                WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.status = 'active' AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)
                WINDOW w AS (ORDER BY r.valid_from, r.id)) g
          WHERE g.valid_from > g.prev_to AND g.prev_to > p_after) z;
$$;

-- fn_recurring_starts_within_cycle (READ, IMMUTABLE): die eine Regel „zaehlt schon regulaer".
--   Wer eine laufende Zahlung erfasst, nennt ihren naechsten Termin; der wird valid_from. Liegt er innerhalb eines eigenen
--   Rhythmus, wartet die Zahlung nur auf diesen Termin und zaehlt in der Monatsrechnung; liegt er spaeter, ist sie wirklich
--   neu und zaehlt erst, wenn sie ins Fenster rueckt. Fenster = p_on + GREATEST(ein Rhythmus, 1 Monat) + 3 Tage: die
--   Rechnung ist monatlich normiert (Tage/Wochen deshalb mindestens ein Monat, gleich wie „woechentlich" als feste
--   Monatstage), 3 Tage decken den laengsten Abstand zweier Monatsenden (28.2. -> 31.3.). Gestartetes (valid_from <= p_on)
--   zaehlt immer. Konsumenten: recurring_cashflow_classified, upcoming_recurring_payments, fn_set_savings_plan (Reopen).
--   Tests: tests/db/finance/test_fn_recurring_starts_within_cycle.sql
CREATE OR REPLACE FUNCTION finance.fn_recurring_starts_within_cycle(p_valid_from date, p_interval int, p_unit finance.schedule_unit, p_on date)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_valid_from <= GREATEST(
               p_on + CASE p_unit
                          WHEN 'day'   THEN make_interval(days   => GREATEST(COALESCE(p_interval, 1), 1))
                          WHEN 'week'  THEN make_interval(weeks  => GREATEST(COALESCE(p_interval, 1), 1))
                          WHEN 'month' THEN make_interval(months => GREATEST(COALESCE(p_interval, 1), 1))
                          WHEN 'year'  THEN make_interval(years  => GREATEST(COALESCE(p_interval, 1), 1))
                      END,
               p_on + interval '1 month')::date + 3;
$$;

-- ============================================================
-- RECURRING PAYMENT SKIPS (Fälligkeits-Scheduler)
-- Schlankes State-Modell: "gebucht" wird aus finance.transactions abgeleitet
-- (Tx mit recurring_payment_id + recurring_due_date = due_date); nur "übersprungen"
-- ist nicht ableitbar -> hier materialisiert. Ein Skip je (Zahlung, Fälligkeit).
-- Ein Saldo-Abgleich materialisiert offene Vorkommen <= Stichtag-10 als Skip (fn_reconcile_account).
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.recurring_payment_skips (
    recurring_payment_id int NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    due_date             date NOT NULL,
    skipped_at           timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (recurring_payment_id, due_date)
);
-- Nicht ableitbar: nachgetragene Abgleiche (V047) kennen ihre Skips nicht, reconciliations.skipped ist also kein Beleg fuer das Gegenteil.
ALTER TABLE finance.recurring_payment_skips ADD COLUMN IF NOT EXISTS paused boolean NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN finance.recurring_payment_skips.paused IS
    'true = der Termin fiel wegen einer Pause aus (fn_resume_recurring_chain), die Zahlung fand nicht statt; false = beim Abgleich als im bestaetigten Stand enthalten uebersprungen, oder schon unter dem Glied davor bezahlt (fn_set_insurance).';

-- ============================================================
-- RECURRING PAYMENT KEYS (Monats-Check)
-- Eindeutige Erkennungsmerkmale eines Dauerauftrags auf dem Kontoauszug, gelernt beim ersten bestaetigten Treffer
-- (source='statement') oder vom Nutzer genannt (source='user'). key_value ist normalisiert (Grossbuchstaben, ohne
-- Leerzeichen). Haengt an einem beliebigen Glied der Vorgaenger-Kette; Aufloesung ueber fn_recurring_lineage
-- (split-/reopen-fest, kein Repoint). Anbieterwechsel = neuer Schluessel, der alte bleibt Historie.
--   sepa_mandate      = '<Glaeubiger-ID>|<Mandatsreferenz>' -> identifiziert genau einen Vertrag -> global UNIQUE.
--   counterparty_iban = Gegen-IBAN -> nicht global eindeutig (Gehalt + Bonus vom selben Arbeitgeber, Miete +
--                       Stellplatz beim selben Vermieter) -> je Dauerauftrag eindeutig; Matching filtert damit und
--                       entscheidet ueber die Betragsnaehe.
-- Interne Transfers lernen keine Schluessel: deren Gegen-IBAN ist accounts.account_number des Zielkontos.
-- ============================================================
DO $$ BEGIN
    CREATE TYPE finance.rp_key_type AS ENUM ('sepa_mandate', 'counterparty_iban');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE TABLE IF NOT EXISTS finance.recurring_payment_keys (
    id                   serial PRIMARY KEY,
    recurring_payment_id int NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    key_type             finance.rp_key_type NOT NULL,
    key_value            text NOT NULL CHECK (key_value = upper(regexp_replace(key_value, '\s', '', 'g')) AND key_value <> ''),
    source               text NOT NULL DEFAULT 'statement' CHECK (source IN ('statement', 'user')),
    learned_at           timestamptz NOT NULL DEFAULT now(),
    UNIQUE (recurring_payment_id, key_type, key_value)
);
CREATE UNIQUE INDEX IF NOT EXISTS finance_recurring_payment_keys_mandate_uq
    ON finance.recurring_payment_keys (key_value) WHERE key_type = 'sepa_mandate';
CREATE INDEX IF NOT EXISTS idx_recurring_payment_keys_value ON finance.recurring_payment_keys (key_type, key_value);

-- ============================================================
-- BANK STATEMENTS (Monats-Check)
-- Ein Aggregat je eingespieltem Kontoauszug — bewusst keine Umsatzzeilen (Ausnahme: groessere Ausgaben,
-- statement_expenses; zugeordnete Zahlungen landen als Buchungen ihres Dauerauftrags, der Rest als eine
-- Abgleichsbuchung). Zweck: Doppel-Einspiel-Sperre (UNIQUE je Konto + Zeitraum-Ende), Takt der Erinnerung,
-- Alltagsausgaben-Schaetzung der Deckungs-Vorschau (unmatched_out/in je Tag) und die Ruecknahme des letzten Auszugs
-- (Provenienz: prev_last_reconciled_* = Abgleichsstand davor; Buchungen tragen transactions.bank_statement_id;
-- skipped = die beim Abgleich geschlossenen Vorkommen, learned_key_ids = die gelernten Schluessel). Fehlende Vorkommen
-- SIND Skips (recurring_payment_skips) — skipped haelt nur fest, welche dieser Lauf gesetzt hat.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.bank_statements (
    id                           serial PRIMARY KEY,
    account_id                   int NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    period_start                 date NOT NULL,
    period_end                   date NOT NULL,
    opening_balance              numeric(12,2) NOT NULL,
    closing_balance              numeric(12,2) NOT NULL,
    currency                     char(3) NOT NULL,
    line_count                   int NOT NULL CHECK (line_count >= 0),
    matched_count                int NOT NULL CHECK (matched_count >= 0),
    unmatched_out                numeric(12,2) NOT NULL CHECK (unmatched_out <= 0),
    unmatched_in                 numeric(12,2) NOT NULL CHECK (unmatched_in >= 0),
    prev_last_reconciled_balance numeric(12,2),
    prev_last_reconciled_at      date,
    skipped                      jsonb NOT NULL DEFAULT '[]'::jsonb,
    learned_key_ids              int[] NOT NULL DEFAULT '{}',
    created_at                   timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_bank_statements_period_chk CHECK (period_start <= period_end),
    UNIQUE (account_id, period_end)
);
-- Broker-CSV: Herkunft des Endsaldos. printed = auf dem Auszug gedruckt (Saldo-Probe Anfang +
-- Zeilen = Ende), owner = vom Owner aus der Bank-App genannt (CSV-Export ohne Salden). Ein errechneter Saldo wird nie
-- als bestaetigt gespeichert -> es gibt keinen dritten Wert.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS balance_source text NOT NULL DEFAULT 'printed';
DO $$ BEGIN
    ALTER TABLE finance.bank_statements ADD CONSTRAINT finance_bank_statements_balance_source_chk
        CHECK (balance_source IN ('printed', 'owner'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- Vormerkungen: Luecke App-Stand - (Anfang + Exportzeilen) dieses Abgleichs (< 0 = noch vorgemerkt, steckt
-- im Rest). Der naechste Export gleicht hoechstens -export_gap als "Ausgleich vorgemerkter Zahlungen" aus
-- (fn_statement_prepare pending_settled). NULL = gedruckter Auszug bzw. Abgleich von vor dieser Spalte.
-- Provenienz-Snapshot zum Abgleich (Ausnahme (c) der Regel "keine ableitbaren Spalten", .claude/rules/sql.md; Stempel =
-- diese Auszugszeile): nicht ableitbar, weil App-Stand und Exportzeilen nie gespeichert werden (Einzelumsaetze nur als
-- Hash in statement_seen_refs, closing_balance = App-Stand minus Zeilen nach period_end).
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS export_gap numeric(12,2);
DO $$ BEGIN
    ALTER TABLE finance.bank_statements ADD CONSTRAINT finance_bank_statements_export_gap_chk
        CHECK (export_gap IS NULL OR balance_source = 'owner');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- Einmalige Grossausgaben: oneoff_out = der Teil von unmatched_out aus einzelnen
-- ungematchten Abgaengen mit |Betrag| >= oneoff_threshold (Grenze core.config finance.everyday_oneoff_eur, in
-- Kontowaehrung zum period_end). Zaehlt nicht in die Alltags-Schaetzung der Kontovorschau (fn_account_everyday_basis).
-- Provenienz-Snapshot mit Stempel (Ausnahme (c), .claude/rules/sql.md): der Stand beim Einlesen; eine geaenderte Grenze
-- gilt ab dem naechsten Auszug. oneoff_threshold NULL = Auszug von vor dieser Regel bzw. ohne Wechselkurs (dann nichts
-- einmalig). Mit expense_threshold gilt fuer die Schaetzung die Einordnung in statement_expenses, nicht diese Summe.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS oneoff_out numeric(12,2) NOT NULL DEFAULT 0;
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS oneoff_threshold numeric(12,2);
DO $$ BEGIN
    ALTER TABLE finance.bank_statements ADD CONSTRAINT finance_bank_statements_oneoff_chk
        CHECK (oneoff_out <= 0 AND oneoff_out >= unmatched_out AND (oneoff_threshold IS NOT NULL OR oneoff_out = 0)
               AND (oneoff_threshold IS NULL OR oneoff_threshold > 0));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- checked_tx_ids = Buchungen, die dieser Abgleich als schon erfasst abgehakt hat: sie hatten damit ihre Bankzeile und decken
-- im naechsten Export keine neue (fn_statement_trades_booked). linked_tx_ids = davon die Kaeufe, die er einer
-- Sparplan-Ausfuehrung zugeordnet hat; die Ruecknahme loest sie wieder. Nicht transactions.bank_statement_id: die Ruecknahme
-- loescht alles mit dieser Herkunft, also auch Eintraege des Nutzers.
-- Provenienz-Snapshot zum Abgleich (Ausnahme (c) der Regel "keine ableitbaren Spalten", .claude/rules/sql.md; Stempel =
-- diese Auszugszeile): nicht ableitbar, weil die Zeilen der Datei nicht gespeichert werden. Leer = nichts abgehakt oder
-- Abgleich von vor dieser Spalte. Ohne FK: die id einer spaeter stornierten Buchung trifft nichts mehr.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS checked_tx_ids int[] NOT NULL DEFAULT '{}';
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS linked_tx_ids int[] NOT NULL DEFAULT '{}';
-- file_from = erster Tag der Bank-Datei: ab hier hat der Abgleich die Zeilen gesehen. period_start ist der Tag nach dem Schnitt und
-- liegt davor, wenn die Datei spaeter beginnt (fn_statement_trades_booked). Provenienz-Snapshot wie checked_tx_ids. NULL =
-- gedruckter Auszug oder Abgleich von vor dieser Spalte.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS file_from date;
-- returned = Zahlungen, die auf diesem Auszug abgingen und zurueckkamen (Ruecklastschrift) und deren Termin deshalb offen bleibt:
-- [{recurring_payment_id, due_date, name, amount, paid_on, returned_on, line_idx, return_idx}], amount signiert (fn_statement_returned).
-- Provenienz-Snapshot wie checked_tx_ids: nicht ableitbar, die Zeilen werden nicht gespeichert und gebucht ist nichts. Der
-- naechste Abgleich ueberspringt den Termin sonst, und die Nachholung faende ihn nicht mehr.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS returned jsonb NOT NULL DEFAULT '[]';
-- kept_open = Sparplan-Termine, deren Kauf der Auszug zeigte, aber nicht buchen konnte (vor einer Kapitalmassnahme gesperrt):
-- [{recurring_payment_id, due_date}]. Auch die naechsten Abgleiche ueberspringen sie nicht (fn_savings_kept_open). Nicht in returned: es kam nichts zurueck.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS kept_open jsonb NOT NULL DEFAULT '[]';
-- replaced_shares = Stueckzahlen von Kaeufen, die dieser Abgleich durch die genauen der Bank-Datei ersetzt hat:
-- [{transaction_id, old, new, estimated (shares_estimated davor), holding_id, name, date}] (fn_statement_write_shares). Provenienz-
-- Snapshot wie checked_tx_ids: der alte Wert steht sonst nirgends, und die Ruecknahme des Auszugs stellt ihn wieder her.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS replaced_shares jsonb NOT NULL DEFAULT '[]';
-- redated = Buchungen, deren Datum dieser Abgleich an den Auszug angepasst hat: [{transaction_id, old, new}] (fn_statement_redate).
-- Provenienz-Snapshot wie replaced_shares: das alte Datum steht sonst nirgends, und die Ruecknahme des Auszugs stellt es wieder her.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS redated jsonb NOT NULL DEFAULT '[]';
-- card_bills = Kreditkartenabrechnungen dieses Auszugs mit ihrem Rest und den abgehakten bzw. nicht hineinpassenden Terminen (Felder:
-- fn_statement_card_bill). Provenienz-Snapshot wie returned: nicht ableitbar, die Zeilen werden nicht gespeichert.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS card_bills jsonb NOT NULL DEFAULT '[]';

-- Groessere Ausgaben eines Auszugs einzeln: keine erkannte Zahlung, ab expense_threshold (core.config
-- finance.everyday_list_eur bzw. everyday_oneoff_eur, der kleinere Wert, in Kontowaehrung). is_oneoff = Sonderausgabe, zaehlt
-- nicht zu den geschaetzten Alltagsausgaben; Vorschlag beim Einlesen, der Nutzer aendert ihn (fn_set_statement_expense).
-- Gebucht ist weiter nur die eine Summe des Rests. expense_threshold NULL = Auszug von vor dieser Regel, kein Geld-Konto
-- oder ohne Wechselkurs: keine Zeilen, es gilt oneoff_out. payee = Fremdtext aus dem Auszug, hoechstens 120 Zeichen.
ALTER TABLE finance.bank_statements ADD COLUMN IF NOT EXISTS expense_threshold numeric(12,2);
CREATE TABLE IF NOT EXISTS finance.statement_expenses (
    id           serial PRIMARY KEY,
    statement_id int NOT NULL REFERENCES finance.bank_statements(id) ON DELETE CASCADE,
    expense_date date NOT NULL,
    payee        text,
    amount       numeric(12,2) NOT NULL CHECK (amount < 0),
    is_oneoff    boolean NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_statement_expenses_statement ON finance.statement_expenses (statement_id);

-- Broker-CSV: gesehene Bank-Referenzen je Konto, nur als Hash (md5 der transaction_id; Einzelumsaetze
-- werden nicht gespeichert). Zweck: eine spaet nachgebuchte Zeile mit Datum <= Schnitt erkennen (Dedup primaer per
-- Zeitraum, die Bank-ID nur ergaenzend; Muster hledger .latest / Actual imported_id). Faellt mit dem Auszug weg
-- (fn_void_bank_statement -> CASCADE), dann darf derselbe Export erneut eingespielt werden.
CREATE TABLE IF NOT EXISTS finance.statement_seen_refs (
    account_id   int  NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    ref_hash     text NOT NULL CHECK (ref_hash ~ '^[0-9a-f]{32}$'),
    statement_id int  NOT NULL REFERENCES finance.bank_statements(id) ON DELETE CASCADE,
    PRIMARY KEY (account_id, ref_hash)
);
CREATE INDEX IF NOT EXISTS idx_statement_seen_refs_statement ON finance.statement_seen_refs (statement_id);

-- ============================================================
-- PRICE UP NOTICES (Meldung "Preis gestiegen", Cron remind_price_up)
-- Je gemeldeter Erhoehung eine Zeile: Wurzel der Kette (stabil ueber Split/Reopen) + neuer Betrag in Cent = der Gegenstand;
-- der UNIQUE haelt eine Zeile je Erhoehung; ask_count zaehlt Erst-Meldung und Nachfragen (fn_price_up_due). Provenienz (Ausnahme (c)): alt/neu/Faelligkeit sind der
-- Stand beim Melden, nicht nachrechenbar, wenn der Auszug spaeter storniert wird (die Meldung bleibt beantwortet).
-- person_id ohne FK: wer gefragt wurde, bleibt Provenienz, auch wenn die Person spaeter aus dem Haushalt geht.
-- status: asked (gemeldet, offen) | taken (neuer Betrag uebernommen) | wrong (laut Nutzer ein Fehler, nicht uebernommen).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.price_up_notices (
    id               serial PRIMARY KEY,
    root_id          int    NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    amount_cents     bigint NOT NULL CHECK (amount_cents > 0),
    amount_old_cents bigint NOT NULL CHECK (amount_old_cents > 0),
    due_date         date   NOT NULL,
    person_id        text   NOT NULL CHECK (btrim(person_id) <> ''),
    status           text   NOT NULL DEFAULT 'asked' CHECK (status IN ('asked', 'taken', 'wrong')),
    asked_at         timestamptz NOT NULL DEFAULT now(),
    ask_count        int    NOT NULL DEFAULT 1 CHECK (ask_count >= 1),
    answered_at      timestamptz,
    answered_by      text,
    CONSTRAINT price_up_notices_subject_key UNIQUE (root_id, amount_cents),
    CONSTRAINT price_up_notices_up_check    CHECK (amount_cents > amount_old_cents),
    CONSTRAINT price_up_notices_answer_check CHECK ((status <> 'asked') = (answered_at IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_price_up_notices_person ON finance.price_up_notices (person_id, asked_at);

-- ============================================================
-- DEBIT DAY NOTICES (Frage "Soll ich mir den neuen Abbuchungstag merken?", Cron remind_debit_day)
-- Aufbau wie price_up_notices: eine Zeile je Wurzel der Kette und neuem Tag. Tage wie schedule_day_of_month (-1 = Monatsletzter, -2 = vorletzter).
-- due_date = juengster Termin der Belege beim Fragen. Ein Ja (taken) fragt erst bei einem spaeteren Termin neu, sonst kaeme die Frage sofort wieder,
-- wenn jemand den Tag danach selbst zurueckstellt.
-- status: asked (gefragt, offen) | taken (neuer Tag uebernommen) | kept (Tag bleibt, zu diesem neuen Tag nie wieder fragen).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.debit_day_notices (
    id               serial PRIMARY KEY,
    root_id          int      NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    old_day          smallint NOT NULL CHECK (old_day BETWEEN -2 AND 31 AND old_day <> 0),
    new_day          smallint NOT NULL CHECK (new_day = -1 OR new_day BETWEEN 1 AND 28),
    due_date         date     NOT NULL,
    person_id        text     NOT NULL CHECK (btrim(person_id) <> ''),
    status           text     NOT NULL DEFAULT 'asked' CHECK (status IN ('asked', 'taken', 'kept')),
    asked_at         timestamptz NOT NULL DEFAULT now(),
    ask_count        int      NOT NULL DEFAULT 1 CHECK (ask_count >= 1),
    answered_at      timestamptz,
    answered_by      text,
    CONSTRAINT debit_day_notices_subject_key  UNIQUE (root_id, new_day),
    CONSTRAINT debit_day_notices_moved_check  CHECK (new_day <> old_day),
    CONSTRAINT debit_day_notices_answer_check CHECK ((status <> 'asked') = (answered_at IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_debit_day_notices_person ON finance.debit_day_notices (person_id, asked_at);

-- ============================================================
-- BALANCE ORDER NOTICES (Frage "Passt der Dauerauftrag zum Ausgleich?", Cron remind_balance_order)
-- Gegenstand = Konto + Richtung + neuer Betrag. Kein Stichtag: er wird beim Ja neu gerechnet. Eine offene Frage je Konto (Teil-Index), zwei schloessen dieselbe
-- Luecke doppelt; aendert sich Richtung oder Betrag, ersetzt eine neue Zeile die offene.
-- source_account_id NULL = noch kein Konto gewaehlt. told_on = Tag der Meldung; der Merker (core.fn_notify_told) nennt kein Datum.
-- status: asked (gefragt, offen) | taken (uebernommen) | kept (bleibt; new sperrt das ganze Konto, up/down nur diesen Betrag).
-- order_root_id = Wurzel des Auftrags, den das Ja geaendert hat: taken sperrt nur ihn, ein zweiter Auftrag kann denselben neuen Betrag brauchen. Bei new NULL, sperrt nichts.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.balance_order_notices (
    id                serial PRIMARY KEY,
    account_id        int           NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    direction         text          NOT NULL CHECK (direction IN ('up', 'down', 'new')),
    new_amount        numeric(12,2) NOT NULL CHECK (new_amount > 0),
    source_account_id int           REFERENCES finance.accounts(id) ON DELETE CASCADE,
    order_root_id     int           REFERENCES finance.recurring_payments(id) ON DELETE SET NULL,
    person_id         text          NOT NULL CHECK (btrim(person_id) <> ''),
    status            text          NOT NULL DEFAULT 'asked' CHECK (status IN ('asked', 'taken', 'kept')),
    asked_at          timestamptz   NOT NULL DEFAULT now(),
    told_on           date,
    ask_count         int           NOT NULL DEFAULT 1 CHECK (ask_count >= 1),
    answered_at       timestamptz,
    answered_by       text,
    CONSTRAINT balance_order_notices_source_check CHECK (source_account_id <> account_id AND (source_account_id IS NOT NULL OR direction = 'new')),
    CONSTRAINT balance_order_notices_answer_check CHECK ((status <> 'asked') = (answered_at IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS balance_order_notices_open_key ON finance.balance_order_notices (account_id) WHERE status = 'asked';
CREATE INDEX IF NOT EXISTS idx_balance_order_notices_account ON finance.balance_order_notices (account_id, answered_at);

-- ============================================================
-- CARD BILL SENDERS (Frage "Ist das deine Kreditkartenabrechnung?"): wer auf einem Konto die Karte abrechnet
-- keys = alles, woran die Zeile wiederzuerkennen ist (fn_card_bill_keys); ein Treffer genuegt.
-- low_asks = Nachfragen in Folge, weil die Abrechnung niedriger war als die markierten Zahlungen.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.card_bill_senders (
    id          serial PRIMARY KEY,
    account_id  int    NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    keys        text[] NOT NULL CHECK (cardinality(keys) > 0 AND array_position(keys, NULL) IS NULL),
    status      text   NOT NULL DEFAULT 'asked' CHECK (status IN ('asked', 'yes', 'no')),
    ask_count   int    NOT NULL DEFAULT 1 CHECK (ask_count >= 1),
    low_asks    int    NOT NULL DEFAULT 0 CHECK (low_asks >= 0),
    asked_at    timestamptz NOT NULL DEFAULT now(),
    answered_at timestamptz,
    CONSTRAINT card_bill_senders_answer_check CHECK ((status <> 'asked') = (answered_at IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_card_bill_senders_account ON finance.card_bill_senders (account_id);

-- ============================================================
-- CARD PAYMENTS (Frage "Laufen sie ueber die Kreditkarte?"): status yes = die Kette steckt in der Abrechnung dieses Kontos
-- root_id = Wurzel der Kette, damit die Antwort einen neuen Betrag ueberlebt. Zieht die Zahlung auf ein anderes Konto um, gilt sie dort
-- nicht mehr (fn_card_payment_marked): es ist eine andere Karte.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.card_payments (
    id          serial PRIMARY KEY,
    root_id     int    NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE CASCADE,
    account_id  int    NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    status      text   NOT NULL DEFAULT 'asked' CHECK (status IN ('asked', 'yes', 'no')),
    ask_count   int    NOT NULL DEFAULT 1 CHECK (ask_count >= 1),
    asked_at    timestamptz NOT NULL DEFAULT now(),
    answered_at timestamptz,
    CONSTRAINT card_payments_root_key     UNIQUE (root_id),
    CONSTRAINT card_payments_answer_check CHECK ((status <> 'asked') = (answered_at IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_card_payments_account ON finance.card_payments (account_id);

-- ============================================================
-- RECURRING SUGGESTION DISMISSALS (Grabstein: ein "Nein" zu einem erkannten Dauerauftrag gilt dauerhaft)
-- Geschrieben nur bei einem Nein des Nutzers (fn_handle_recurring_suggestion_cb Verb no, auch die Gruppen-Antwort "Keine" ueber denselben Weg), nie bei
-- einer Ablehnung des Systems. fn_import_stage_recurring legt einen passenden Kandidaten nicht mehr in den Stapel
-- (fn_recurring_dismissed: Merkmale wie der Stapel-Abgleich, Betrag im Band fn_amount_within_tolerance); ein deutlich
-- anderer Betrag wird wieder vorgeschlagen (Muster: Ablehnung je Schluessel + Betragsband). Provenienz (Ausnahme (c)):
-- die Merkmale sind der Stand beim Nein, kein Band in Spalten.
-- direction wie im Stapel-Payload (income|expense; NULL bei Transfers).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.recurring_suggestion_dismissals (
    id                serial PRIMARY KEY,
    account_id        int           NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    entity_type       text          NOT NULL CHECK (entity_type IN ('recurring_payment', 'recurring_transfer')),
    direction         text          CHECK (direction IN ('income', 'expense')),
    counterparty_iban text,
    creditor_id       text,
    mandate_ref       text,
    series            text,
    name              text,
    amount            numeric(12,2) NOT NULL CHECK (amount > 0),
    dismissed_at      timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT recurring_suggestion_dismissals_feature_check
        CHECK (num_nonnulls(counterparty_iban, mandate_ref, series, name) >= 1),
    CONSTRAINT recurring_suggestion_dismissals_key UNIQUE NULLS NOT DISTINCT
        (account_id, entity_type, direction, counterparty_iban, creditor_id, mandate_ref, series, name, amount)
);

-- ============================================================
-- INTEREST SKIPS (Zins-Faelligkeits-Scheduler)
-- Spiegel zu recurring_payment_skips, aber auf Konto-Ebene (Zinsgutschrift haengt am Konto,
-- nicht an einer recurring_payments-Zeile). "gebucht" wird aus finance.transactions abgeleitet
-- (category='interest' + account_id + interest_period_end=period_end); nur "uebersprungen" ist hier
-- materialisiert. Ein Skip je (Konto, period_end). period_end = stabiler Perioden-Identitaets-Key
-- (kongruent zu transactions.interest_period_end). recurring_payment_skips.due_date ist dagegen ein echtes Datum.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.interest_skips (
    account_id  int NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    period_end  date NOT NULL,
    skipped_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (account_id, period_end)
);

-- ============================================================
-- REAL ESTATE
-- Assets (not accounts) — no transaction flow recorded here.
-- Loans (mortgages) reference this table via real_estate_id.
-- current_value is updated manually or periodically by the agent.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.real_estate (
    id               serial PRIMARY KEY,
    name             varchar(100) NOT NULL,             -- e.g. 'Wohnung München'
    current_value    numeric(12,2),                     -- estimated current market value
    value_updated_at date,                              -- date of last valuation
    owner_person_id  text,                              -- Multi-Member: Eigentümer-Person, das einzige Inhaber-Feld (Slug aus family; NULL=Haushalt); FK unten
    status           finance.property_status NOT NULL DEFAULT 'active',
    notes            text,
    sale_tx_id       int,                               -- Erloes-Tx von fn_sell_real_estate; Void dieser Tx setzt status zurueck. FK -> transactions UNTEN (Tabelle entsteht spaeter).
    living_area_m2   numeric(8,2),                      -- Instandhaltungsruecklage: Wohnflaeche m2; NULL = unbekannt
    year_built       smallint,                          -- Jahr der Bezugsfertigkeit (meist Baujahr; RESO YearBuilt); Alter wird abgeleitet
    created_at       timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE finance.real_estate ADD COLUMN IF NOT EXISTS sale_tx_id int;
ALTER TABLE finance.real_estate ADD COLUMN IF NOT EXISTS living_area_m2 numeric(8,2);
ALTER TABLE finance.real_estate ADD COLUMN IF NOT EXISTS year_built smallint;

-- ============================================================
-- PENSION / ALTERSVORSORGE
-- Retirement provisions as net-worth assets (German 3-pillar model). Asset-style like real_estate:
-- current_value = accumulated value (Rückkaufswert/Deckungskapital), updated manually/periodically.
-- For statutory (gesetzliche Rente) current_value is often unknown -> NULL allowed.
-- An optional monthly contribution (Beitrag) is mirrored as a recurring_payments row
-- (recurring_payment_id), analogous to insurances, so it shows up in the cashflow.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.pension (
    id                        serial PRIMARY KEY,
    name                      varchar(100) NOT NULL,        -- e.g. 'Eichenversicherung Rürup', 'DRV gesetzlich'
    pension_type              finance.pension_type NOT NULL,
    provider                  varchar(100),                 -- Anbieter/Versorgungsträger
    contract_number           varchar(50),
    owner_person_id           text,                         -- Multi-Member: Eigentümer-Person, das einzige Inhaber-Feld (Slug aus family; NULL=Haushalt); FK unten
    current_value             numeric(12,2),                -- Rückkaufswert/Deckungskapital; NULL if unknown
    value_updated_at          date,                         -- date of last valuation
    guaranteed_monthly_pension numeric(12,2),               -- optional: guaranteed monthly payout at retirement
    retirement_start_date     date,                         -- optional: expected start of payout
    recurring_payment_id      int REFERENCES finance.recurring_payments(id), -- optional monthly Beitrag
    status                    finance.pension_status NOT NULL DEFAULT 'active',
    notes                     text,
    created_at                timestamptz NOT NULL DEFAULT now()
);

-- ============================================================
-- PENSION STATEMENTS (Standmitteilungen) — datierte Snapshots als Child der einen Pension-Zeile.
-- Renteninformation (DRV), bAV-/Riester-/Rürup-Standmitteilungen, auslaendische Rentenbescheide: jaehrliche
-- Beobachtungen desselben Anspruchs, keine neuen Anwartschaften — deshalb nie eigene
-- pension-Rows (wuerden Net-Worth doppelt zaehlen, fn_resolve_pension brechen,
-- finance_pension_rp_uq kollidieren). Zeitreihe, nie ueberschreiben; der Advisor rechnet stets
-- mit dem juengsten Statement (max statement_date — kein dupliziertes "current"-Feld am Parent).
-- em_monthly = Rente bei voller Erwerbsminderung (Zahl AUF dem gRV-Statement, kein Pension-Typ;
-- kritischster Input: DIN-Stufe-1-Arbeitskraftluecke = Bedarf - EM-Rente).
-- disposable Child => ON DELETE CASCADE (ON-DELETE-Politik .claude/rules/sql.md *Integritaets-Konventionen*).
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.pension_statements (
    id             serial PRIMARY KEY,
    pension_id     int NOT NULL REFERENCES finance.pension(id) ON DELETE CASCADE,
    statement_date date NOT NULL,                 -- Datum der Standmitteilung (Pflicht-Metadatum)
    reached_claim  numeric(12,2),                 -- erreichter monatlicher Anspruch (ohne weitere Beitraege)
    projection     numeric(12,2),                 -- Hochrechnung monatlich (Annahme: Beitraege wie bisher)
    em_monthly     numeric(12,2),                 -- Rente bei voller Erwerbsminderung (monatlich)
    notes          text,
    created_at     timestamptz NOT NULL DEFAULT now(),
    UNIQUE (pension_id, statement_date)           -- dieselbe Standmitteilung nie doppelt
);

CREATE INDEX IF NOT EXISTS finance_pension_statements_pension_idx
    ON finance.pension_statements (pension_id, statement_date DESC);

-- Renteninformation-Rohwerte: gedruckte Werte des Bescheids, Provenienz-Snapshot zum statement_date
-- (Ausnahme (c) der Regel "keine ableitbaren Spalten", .claude/rules/sql.md) — die DRV rechnet sie, wir nie.
-- scenario_1pct/_2pct = Monatsrente bei 1 %/2 % jaehrlicher Rentenanpassung (nominal, ohne Kaufkraftverlust);
-- regular_retirement_date = Beginn der Regelaltersrente, auf den sich die Hochrechnung bezieht. Den Bezug nennt der feste
-- basis-Text von finance.fn_pension_outlook (Anspruch/Hochrechnung = heutiger Rentenwert, Szenarien = nominal).
ALTER TABLE finance.pension_statements ADD COLUMN IF NOT EXISTS earning_points          numeric(8,4);  -- Entgeltpunkte bisher
ALTER TABLE finance.pension_statements ADD COLUMN IF NOT EXISTS scenario_1pct           numeric(12,2);
ALTER TABLE finance.pension_statements ADD COLUMN IF NOT EXISTS scenario_2pct           numeric(12,2);
ALTER TABLE finance.pension_statements ADD COLUMN IF NOT EXISTS regular_retirement_date date;

-- ============================================================
-- LOANS
-- Full amortization data for interest/repayment calculation.
--
-- Each loan requires a dedicated account (account_type='loan') in finance.accounts.
-- That account's balance = current Restschuld (negative), auto-maintained by trigger.
--
-- Setup:
--   1. CREATE finance.accounts (account_type='loan') → note its id as loan_account_id
--   2. CREATE finance.loans linking loan_account_id + debit_account_id (Girokonto)
--   3. Book disbursement as two transactions:
--        Girokonto:    amount = +original_amount,  category='disbursement', loan_id=X
--        Kreditkonto:  amount = -original_amount,  category='disbursement', loan_id=X
--
-- Monthly payment (Annuität = Zins + Tilgung) — two transactions per installment:
--        Girokonto:    amount = -rate,              category='loan_payment'
--        Kreditkonto:  amount = +principal_portion, category='principal'
--   Interest portion is implicit: rate - principal_portion.
--
-- Zins/Tilgung einer Rate rechnet die DB immer aus der aktuellen Restschuld (fn_loan_monthly_interest;
-- loan_overview.monthly_*_current, fn_get_loan_payment_split) -- nie aus Ursprungswerten
-- (die "anfaengliche Tilgung" eines alten Angebots passt bei einem laufenden Kredit nicht zur Rate; die Rate ist die
-- Wahrheit).
--
-- EINE QUELLE: Rate, Rhythmus und Abbuchungstag stehen nur an der Raten-Kette
-- (recurring_payment_id -> Kopf, fn_recurring_lineage); loan_overview liest das heute gueltige Glied
-- (fn_recurring_current). Eine Ratenaenderung legt ein neues Glied an (Historie).
-- loan_overview.initial_principal_rate rechnet die anfaengliche Tilgung aus Kreditbetrag + erster Rate.
--   Laufender Kredit (Kreditkonto mit opening_balance_date, ohne Auszahlungskonto): Pflicht nur Restschuld, Zins,
--   Abbuchungskonto (+ Rate mit naechster Faelligkeit); original_amount / disbursement_date sind nachtragbar.
--   term_end_date = Laufzeitende (letzte Rate; bei Schlussrate deren Termin, Betrag in notes).
--
-- Refinancing / Umschuldung:
--   - Create the new loan first (fn_create_loan: own Kreditkonto, no payout booking)
--   - fn_settle_loan with new_loan_name: one leg on the old loan account (+Restschuld, category='settlement'), no money account;
--     old loan status='refinanced', replaced_by_loan_id -> new loan. Voiding that leg restores the old loan.
--
-- Family debts / paused repayment: keine Raten-Kette (recurring_payment_id NULL), status='paused'
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.loans (
    id                        serial PRIMARY KEY,
    name                      varchar(100) NOT NULL,
    lender                    varchar(100),              -- bank, family member, etc.
    borrower_person_id        text,                      -- Multi-Member: Kreditnehmer-Person, das einzige Inhaber-Feld (Slug aus family; NULL=Haushalt); FK unten
    original_amount           numeric(12,2),             -- original loan sum; informational for a running loan (NULL = not given)
    disbursement_date         date,                      -- payout date; informational for a running loan (NULL = not given)
    interest_rate             numeric(6,4) NOT NULL,     -- annual rate, e.g. 3.5000 = 3.5%
    interest_rate_fixed_until date,                      -- Zinsbindungsende
    term_end_date             date,                      -- Laufzeitende (Termin der letzten Rate); NULL = nicht angegeben
    status                    finance.loan_status NOT NULL DEFAULT 'active',
    loan_account_id           int NOT NULL REFERENCES finance.accounts(id), -- Kreditkonto (negative balance = Restschuld)
    debit_account_id          int REFERENCES finance.accounts(id),          -- Abbuchungskonto fuer die Rate (Girokonto)
    disbursement_account_id   int REFERENCES finance.accounts(id),          -- Konto, auf das die Kreditsumme floss; NULL = an Dritte/Verkaeufer oder laufender Kredit (keine Auszahlungsbuchung)
    real_estate_id            int REFERENCES finance.real_estate(id),
    recurring_payment_id      int REFERENCES finance.recurring_payments(id),
    notes                     text,
    settled_from              jsonb,                     -- Zustand vor dem Abschluss {status, chain:[{id,status,valid_to}], paid_off_on} (fn_mark_loan_paid_off); fn_void_transaction stellt ihn exakt wieder her
    replaced_by_loan_id       int REFERENCES finance.loans(id),             -- Umschuldung: der Kredit, der diese Schuld uebernommen hat (fn_settle_loan); NULL = keine
    created_at                timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE finance.loans ADD COLUMN IF NOT EXISTS settled_from jsonb;
ALTER TABLE finance.loans ADD COLUMN IF NOT EXISTS replaced_by_loan_id int REFERENCES finance.loans(id);
-- Laufender Kredit: Ursprungswerte optional; idempotent.
ALTER TABLE finance.loans ALTER COLUMN original_amount DROP NOT NULL;
ALTER TABLE finance.loans ALTER COLUMN disbursement_date DROP NOT NULL;


ALTER TABLE finance.loans ADD COLUMN IF NOT EXISTS term_end_date date;

-- Constraint: ein aktiver Kredit hat eine Raten-Kette; paused/paid_off/refinanced duerfen ohne sein.
-- Laufzeit-CHECKs (Spiegel der fn_create_loan/fn_set_loan-Guards): Zinsbindung nicht nach dem Laufzeitende, Laufzeitende
-- nicht vor der Auszahlung.
DO $$ BEGIN
    ALTER TABLE finance.loans DROP CONSTRAINT IF EXISTS finance_loans_active_needs_annuity;
    ALTER TABLE finance.loans ADD CONSTRAINT finance_loans_active_needs_annuity
        CHECK (recurring_payment_id IS NOT NULL OR status <> 'active');
    ALTER TABLE finance.loans DROP CONSTRAINT IF EXISTS finance_loans_term_end_chk;
    ALTER TABLE finance.loans ADD CONSTRAINT finance_loans_term_end_chk CHECK (
        term_end_date IS NULL
        OR ((interest_rate_fixed_until IS NULL OR interest_rate_fixed_until <= term_end_date)
            AND (disbursement_date IS NULL OR term_end_date >= disbursement_date)));
END $$;

-- ============================================================
-- INSURANCES
-- EINE QUELLE: Beitrag je Abbuchung, Rhythmus, Abbuchungstag, Vertragsende
-- und Abbuchungskonto stehen nur an der Raten-Kette (recurring_payment_id -> Kopf); active_insurances liest das heute
-- gueltige Glied und leitet Jahres-/Monatswert ab (fn_annual_equivalent, rp.monthly_equivalent).
-- fn_create_insurance verlangt einen
-- Beitrag; ohne Raten-Kette gibt es nur Altbestand/Direkt-Anlagen. valid_from = Vertragsbeginn (eigener Fakt: rp.valid_from klemmt auf den
-- Konto-Stichtag); status = Vertragszustand (cancelled/expired sind kein Zahlungszustand).
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.insurances (
    id                    serial PRIMARY KEY,
    name                  varchar(100) NOT NULL,
    insurance_company     varchar(100),
    policy_number         varchar(50),
    policyholder_person_id text,                         -- Multi-Member: Versicherungsnehmer-Person, das einzige Inhaber-Feld (Slug aus family; NULL=Haushalt); FK unten
    valid_from            date NOT NULL,                 -- Vertragsbeginn
    status                finance.insurance_status NOT NULL DEFAULT 'active',
    recurring_payment_id  int REFERENCES finance.recurring_payments(id),   -- Kopf der Beitrags-Kette (NULL = Beitrag fehlt noch)
    -- Nachlass-relevante Policen-Attribute.
    -- insurance_type = grobe Policen-Klasse (geschlossene Liste, s. CHECK; life/accident tragen Todesfall-
    --   Meldefristen); beneficiary = benannter Bezugsberechtigter (schlaegt das Testament, Bezugsrecht-Falle);
    -- coverage_amount = Versicherungssumme in EUR; claim_deadline_hours = die AVB-Meldefrist je Police
    --   (z. B. 48h Unfalltod GDV-AUB, 24-72h Lebensversicherung). estate liest sie ueber
    --   finance.fn_insurance_register() fuer Gap-Analyse + Todesfall-Checkliste; finance besitzt die Spalten.
    insurance_type        text,
    beneficiary           text,
    coverage_amount       numeric(14,2),
    claim_deadline_hours  int,
    notes                 text,
    created_at            timestamptz NOT NULL DEFAULT now(),
    -- Geschlossene insurance_type-Liste + Wert-Grenzen = strukturelle Backstops (Description fuehrt den Agenten).
    CONSTRAINT finance_insurances_type_chk CHECK (
        insurance_type IS NULL OR insurance_type IN (
            'life', 'accident', 'disability', 'health', 'care',
            'liability', 'household', 'residential_building', 'legal', 'vehicle', 'other'
        )
    ),
    CONSTRAINT finance_insurances_coverage_amount_chk CHECK (coverage_amount IS NULL OR coverage_amount >= 0),
    CONSTRAINT finance_insurances_claim_deadline_hours_chk CHECK (claim_deadline_hours IS NULL OR claim_deadline_hours > 0)
);

-- Die vier Nachlass-Felder auf Bestands-DBs.
ALTER TABLE finance.insurances ADD COLUMN IF NOT EXISTS insurance_type text;
ALTER TABLE finance.insurances ADD COLUMN IF NOT EXISTS beneficiary text;
ALTER TABLE finance.insurances ADD COLUMN IF NOT EXISTS coverage_amount numeric(14,2);
ALTER TABLE finance.insurances ADD COLUMN IF NOT EXISTS claim_deadline_hours int;
-- Nicht ableitbar: ein genannter Beginn kann derselbe Tag sein wie die erste Abbuchung. Bestand FALSE = gilt als genannt (nicht gespeichert).
ALTER TABLE finance.insurances ADD COLUMN IF NOT EXISTS valid_from_defaulted boolean NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN finance.insurances.valid_from_defaulted IS
    'true = kein Vertragsbeginn genannt, valid_from ist die erste Abbuchung (ohne Beitrag: der Anlagetag); eine Kuendigung davor zieht ihn auf heute (fn_set_insurance).';
DO $$ BEGIN
    ALTER TABLE finance.insurances DROP CONSTRAINT IF EXISTS finance_insurances_type_chk;
    ALTER TABLE finance.insurances ADD CONSTRAINT finance_insurances_type_chk
        CHECK (insurance_type IS NULL OR insurance_type IN (
            'life', 'accident', 'disability', 'health', 'care',
            'liability', 'household', 'residential_building', 'legal', 'vehicle', 'other'));
    ALTER TABLE finance.insurances DROP CONSTRAINT IF EXISTS finance_insurances_coverage_amount_chk;
    ALTER TABLE finance.insurances ADD CONSTRAINT finance_insurances_coverage_amount_chk
        CHECK (coverage_amount IS NULL OR coverage_amount >= 0);
    ALTER TABLE finance.insurances DROP CONSTRAINT IF EXISTS finance_insurances_claim_deadline_hours_chk;
    ALTER TABLE finance.insurances ADD CONSTRAINT finance_insurances_claim_deadline_hours_chk
        CHECK (claim_deadline_hours IS NULL OR claim_deadline_hours > 0);
END $$;

-- ============================================================
-- DEPOT HOLDINGS (stocks, ETFs, crypto)
-- Stores ISIN/symbol and share count only.
-- Market value = shares × live price (from market_prices, not stored here).
-- 8 decimal places on shares to support crypto fractions.
-- Buy/sell cash transactions are booked on the settlement account (not the depot account);
-- holding_id on each transaction links back to the affected position here.
-- shares is maintained automatically by trigger trg_finance_update_holding_shares
-- (source of truth = SUM(transactions.shares WHERE holding_id = X)) —
-- the agent never writes this column directly.
-- After full sell-off, shares=0; the row stays for history (filter via WHERE shares > 0).
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.depot_holdings (
    id                     serial PRIMARY KEY,
    account_id             int NOT NULL REFERENCES finance.accounts(id),
    isin                   varchar(12),                 -- NULL for crypto (no ISIN)
    symbol                 varchar(20) NOT NULL,        -- ticker (e.g. VWCE) or crypto symbol (e.g. BTC)
    name                   varchar(100) NOT NULL,
    shares                 numeric(18,8) NOT NULL DEFAULT 0,  -- trigger-maintained; never write directly
    average_purchase_price numeric(20,8),               -- gleitender Durchschnitt (fn_holding_avg_cost) inkl. Gebuehren; trigger-maintained; never write directly. (20,8) wie market_prices.price (Mini-Kurse < 0.0001)
    currency               char(3) NOT NULL DEFAULT 'EUR',
    asset_class            varchar(40),                 -- Allokations-Block-key (lowercase snake, kein FK -> advisor-JSON-key); CHECK = Backstop; auto-getaggt beim Kauf (HITL), korrigierbar via set_holding
    provider_symbol        varchar(30),                 -- optionaler Yahoo-Finance-Feed-Symbol-Override (einheitlich Yahoo). Aktie/ETF: Ticker mit Boersen-Suffix (VWCE.DE Xetra / AAPL US / VWRL.L London). Krypto: Yahoos TICKER-FIAT (BTC-EUR; bei mehrdeutigem Ticker das eindeutige UNI7083-USD). NULL = nicht abweichend -> Cron nutzt symbol (Aktie) bzw. symbol||'-EUR' (Krypto). Frei (kein FK/CHECK), HITL-gesetzt via book_stock_buy/set_holding.
    quote_currency         char(3),                     -- erwartete native Quote-Waehrung des Kurs-Feeds (z. B. USD bei US-Listing trotz EUR-gefuehrter Position). NULL = nicht abweichend -> Holding-Waehrung. FK->currencies (Backstop, unten); fn_upsert_market_prices nimmt COALESCE(quote_currency, currency).
    updated_at             timestamptz NOT NULL DEFAULT now()
);

-- DEFAULT 0 auf Bestands-DBs, wo shares keinen Default hatte
ALTER TABLE finance.depot_holdings ALTER COLUMN shares SET DEFAULT 0;

-- asset_class-Tag auf Bestands-DBs + Format-CHECK (Singular, Freitext, kein FK —
-- referenziert einen user-definierten target_allocation.blocks[].key im Plan-Sidecar; das Format-CHECK
-- ist der strukturelle Backstop, die Drift-fn meldet unmapped/null_tag als pflichtigen Orphan-Report).
ALTER TABLE finance.depot_holdings ADD COLUMN IF NOT EXISTS asset_class varchar(40);
DO $$ BEGIN
    ALTER TABLE finance.depot_holdings DROP CONSTRAINT IF EXISTS finance_depot_holdings_asset_class_fmt;
    ALTER TABLE finance.depot_holdings ADD CONSTRAINT finance_depot_holdings_asset_class_fmt
        CHECK (asset_class IS NULL OR asset_class ~ '^[a-z0-9_]+$');
END $$;

-- provider_symbol + quote_currency auf Bestands-DBs. Additiv/nullable -> Init-only
-- (Muster asset_class/person_id, keine V-Migration). provider_symbol = freier Feed-Symbol-Override (kein
-- FK/CHECK). quote_currency = native Quote-Waehrung mit FK->currencies als Backstop (der primaere Pfad ist
-- fn_book_stock_buy/fn_set_holding via fn_ensure_currency -> {ok:false} bei ungueltigem Code; der FK greift
-- nur bei Umgehung). NULL bei beiden = "nicht abweichend" (Cron nutzt symbol bzw. Holding-Waehrung).
ALTER TABLE finance.depot_holdings ADD COLUMN IF NOT EXISTS provider_symbol varchar(30);
ALTER TABLE finance.depot_holdings ADD COLUMN IF NOT EXISTS quote_currency  char(3);
-- FK finance_depot_holdings_quote_currency_fk steht bei den uebrigen Waehrungs-FKs (Multi-Waehrung, unten).

-- Partial UNIQUE indexes: one holding per (depot, isin) for stocks/ETFs;
-- one holding per (depot, symbol) for crypto (isin IS NULL).
CREATE UNIQUE INDEX IF NOT EXISTS finance_depot_holdings_isin_uq
    ON finance.depot_holdings (account_id, isin)
    WHERE isin IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS finance_depot_holdings_symbol_uq
    ON finance.depot_holdings (account_id, symbol)
    WHERE isin IS NULL;

-- ============================================================
-- SAVINGS GOALS
-- Covers savings targets. The agent calculates the required monthly savings rate
-- and creates a recurring_payment for it; recurring_payment_id links back to it.
-- Progress = Reserve-Stand (Ziel-Tag-Envelope + Reserve-Journal): finance.savings_goal_progress.
-- current_amount = Cash-Anteil (signed SUM(transactions.amount WHERE savings_goal_id), ueber beliebig viele
-- Konten, je via fn_to_eur konvertiert) + Depot-Anteil (signed SUM(fn_to_eur(delta_native, currency, value_date))
-- je Ziel — ein append-only Reserve-Journal). Nicht der Raten-Zaehler. Der Marktwert eines Depots ist Deckel/Deckung (depot_
-- reserve_status), nie die gespeicherte Reserve (Kurs-Explosion blaeht den Fortschritt nicht auf).
-- Regeln: Kopf von savings_goal_reserve_entries (unten); Gruende: docs/reference/finance.md "Sparziel-Reserve".
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.savings_goals (
    id                   serial PRIMARY KEY,
    name                 varchar(100) NOT NULL,         -- e.g. 'Urlaub 2027', 'Notgroschen'
    goal_type            varchar(50),                   -- optional free text label
    target_amount        numeric(12,2),                  -- NULL nur bei einer Instandhaltungsruecklage (Form-CHECK unten)
    target_date          date,                           -- dito
    beneficiary_person_id text,                          -- Multi-Member: begünstigte Person (Slug aus family; NULL=Haushalt); FK unten
    recurring_payment_id int REFERENCES finance.recurring_payments(id), -- monthly savings rate created by agent
    status               finance.goal_status NOT NULL DEFAULT 'active',
    priority             smallint,                       -- Engpass-Reihung (kleiner = wichtiger; NULL = unpriorisiert)
    notes                text,
    real_estate_id       int REFERENCES finance.real_estate(id),  -- gesetzt = Instandhaltungsruecklage dieser Immobilie (RESTRICT wie loans)
    created_at           timestamptz NOT NULL DEFAULT now()
);

-- Instandhaltungsruecklage: ein Sparziel mit real_estate_id ist eine dauerhafte Ruecklage ohne Zielbetrag
-- und Zieldatum (Sinking Fund, Muster YNAB-"Monthly Savings Builder"/Firefly-Piggy ohne Ziel); Form-CHECK
-- finance_savings_goals_shape + Partial-UNIQUE unten.
ALTER TABLE finance.savings_goals ALTER COLUMN target_amount DROP NOT NULL;
ALTER TABLE finance.savings_goals ALTER COLUMN target_date DROP NOT NULL;
ALTER TABLE finance.savings_goals ADD COLUMN IF NOT EXISTS real_estate_id int REFERENCES finance.real_estate(id);

-- Ruecklagen-Art: kind ist die EINE Adresse der Art, geschlossene Liste (Zweige fragen kind, nicht real_estate_id). goal = Sparziel mit Betrag + Datum,
-- maintenance_reserve = Instandhaltungsruecklage (genau dann real_estate_id), emergency_reserve = Notreserve (hoechstens
-- eine aktive; Ziel = fester Betrag oder target_months x Monatsausgaben, abgeleitet in fn_emergency_reserve_status;
-- Geld per Zuordnung auf Geld-Konten). Backfill hier im Init (idempotent) und VOR dem Form-CHECK unten, der bei jedem
-- Apply neu angelegt wird — eine V-Migration liefe erst nach dem Init und kaeme zu spaet.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
                    WHERE n.nspname = 'finance' AND t.typname = 'savings_goal_kind') THEN
        CREATE TYPE finance.savings_goal_kind AS ENUM ('goal', 'maintenance_reserve', 'emergency_reserve');
    END IF;
END $$;
ALTER TABLE finance.savings_goals ADD COLUMN IF NOT EXISTS kind finance.savings_goal_kind NOT NULL DEFAULT 'goal';
ALTER TABLE finance.savings_goals ADD COLUMN IF NOT EXISTS target_months numeric(4,1);  -- nur Notreserve: Ziel in Monatsausgaben
UPDATE finance.savings_goals SET kind = 'maintenance_reserve'
 WHERE real_estate_id IS NOT NULL AND kind <> 'maintenance_reserve';

-- priority — Engpass-Reihung der Ziele: target_date ASC, priority ASC NULLS LAST (kleiner = wichtiger,
-- NULL = unpriorisiert ans Ende). Reine Anzeige-/Reasoning-Hilfe (kein Constraint) -> der Advisor reasoned
-- darueber, die DB rechnet nichts daraus ab.
ALTER TABLE finance.savings_goals ADD COLUMN IF NOT EXISTS priority smallint;

-- ============================================================
-- SAVINGS GOAL RESERVE ENTRIES (Zweckbindung einer Reserve als append-only Journal)
-- Fuer jedes zuordenbare Konto (fn_goal_earmark_account_types: Topf-Typen + Depots):
-- "diese 3000 EUR auf dem Tagesgeld/P2P gehoeren zum Ziel" ohne Geldbewegung (YNAB-Assign/Firefly-Piggy). Der Anteil
-- eines Ziels je Konto = getaggte Transfers (transactions.savings_goal_id) + Journal, EINE Quelle:
-- finance.savings_goal_account_share. Jede Reserve-Bewegung haengt EINE Zeile
-- an (nie UPDATE/DELETE einer Zahl, ausser CASCADE bei Ziel-Hard-Delete) -> der Stand ist abgeleitet -> kann
-- strukturell nicht driften (kein gespeicherter, hochgezaehlter Betrag).
--   * delta_native + currency: vorzeichenbehaftete Bewegung in der Native-Waehrung `currency` (nicht der
--     Stand, nicht zwingend EUR). sparplan_buy speichert die Depot-Waehrung (fn_book_stock_buy, symmetrisch zum
--     nativen Cash-Bein -> Konservierung); manual speichert auf einem Depot EUR (Owner nennt ein absolutes EUR-Ziel
--     gegen den EUR-Marktwert), auf einem saldo-basierten Konto die KONTOWAEHRUNG (account_reserve_status vergleicht
--     nativ mit dem Saldo; fn_book_savings_reservation ist das Gesetz dafuer). Die EUR-Umrechnung macht erst die VIEW via fn_to_eur(delta_native, currency, value_date)
--     -> kein fn_to_eur am Insert (waere NULL bei fehlendem Kurs -> NOT-NULL-CHECK-Crash) und beide Reserve-Legs
--     (Cash+Depot) tragen dieselbe Live-Konvertierungs-Semantik (kein Frozen-vs-Live-Drift). CHECK (delta_native<>0):
--     eine No-op-Zeile ist sinnlos -> die fn lehnt delta=0 vorher ab; der CHECK ist der strukturelle Backstop.
--   * value_date: das FX-Umrechnungsdatum der Zeile = transaction_date des Kaufs (sparplan_buy) bzw. CURRENT_DATE
--     (manual). Pinnt den Kurs deterministisch -> die Depot-Reserve driftet nicht bei spaeteren Kurs-Revisionen und
--     bleibt zum getaggten Cash-Bein (das am transaction_date konvertiert) exakt gegengleich.
--   * kind: 'sparplan_buy' (goal-verknuepfter Kauf, source_tx_id gesetzt), 'manual' (Hand-Zuordnung
--     via fn_book_savings_reservation), 'derisk' (Umschichten beim Verkauf, fn_book_stock_sell: Depot -m,
--     Verrechnungskonto +m, Summe 0), 'void' (Gegenzeile, s. u.). CHECK = Backstop.
--   * source_tx_id: Herkunfts-Buchung (Kauf bei sparplan_buy, Verkauf bei derisk, beim Abbrechen festgehaltene Buchung bei
--     manual, fn_close_savings_goal); sonst NULL. ON DELETE SET
--     NULL — eine spaeter stornierte Herkunfts-Tx soll das Journal nicht blocken (Provenance-Link entfaellt, Zahl bleibt).
--   * account_id: das Konto, auf dem das Ziel-Geld liegt. Depot: gedeckt durch den Gesamt-Marktwert
--     (depot_reserve_status); saldo-basiert: gedeckt durch den Saldo (account_reserve_status).
--   * Multi-Row-Invarianten "Anteil je (Ziel, Konto) >= 0" und "Summe der aktiven Anteile <= Saldo" (saldo-basiert)
--     sind nicht per Gate-Trigger erzwungen (MVCC-Race) -> die book-fn-Guards ({ok:false}, Konto-Zeile FOR UPDATE)
--     + die Waechter-Advisories tragen sie.
-- ON DELETE CASCADE (savings_goal_id): die Zuordnung ist Metadaten ohne Eigenwert -> faellt mit dem Ziel weg
--   (abgebrochen/Hard-Delete); der Bestand selbst (depot_holdings) bleibt immer (RESTRICT, nie hier beruehrt).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.savings_goal_reserve_entries (
    id              serial PRIMARY KEY,
    savings_goal_id int           NOT NULL REFERENCES finance.savings_goals(id) ON DELETE CASCADE,
    account_id      int           NOT NULL REFERENCES finance.accounts(id),       -- Konto des Ziel-Geldes (Depot: Marktwert-Deckung, saldo-basiert: Saldo-Deckung)
    delta_native    numeric(14,2) NOT NULL CHECK (delta_native <> 0),             -- vorzeichenbehaftete Bewegung in der `currency`-Waehrung
    currency        char(3)       NOT NULL DEFAULT 'EUR',  -- FK (currency, currency_kind) -> currencies unten (Metall-Sperre). Waehrung von delta_native (Depot: Depot-Waehrung bei sparplan_buy, EUR bei manual; saldo-basiert: Kontowaehrung)
    value_date      date          NOT NULL DEFAULT current_date,                  -- FX-Umrechnungsdatum (= Kauf-transaction_date bzw. CURRENT_DATE)
    source_tx_id    int,          -- Herkunfts-Tx: Kauf (sparplan_buy) oder Verkauf (derisk); NULL bei manual und void. FK -> finance.transactions UNTEN (die Tabelle entsteht erst spaeter in dieser Datei -> Constraint nachgezogen).
    kind            text          NOT NULL CHECK (kind IN ('sparplan_buy', 'manual', 'derisk', 'void')),
    created_at      timestamptz   NOT NULL DEFAULT now()
);
-- 'void' = Gegenzeile, die fn_void_transaction anhaengt, wenn eine Kauf- oder Verkaufs-Tx mit Journal-Zeile
-- (source_tx_id) storniert wird (delta = -original, gleiche currency/value_date -> exakt gegengleich).
-- Append-only bleibt gewahrt: die Ursprungszeile wird nie geloescht/geaendert. DROP+ADD = Bestands-DBs.
DO $$ BEGIN
    ALTER TABLE finance.savings_goal_reserve_entries DROP CONSTRAINT IF EXISTS savings_goal_reserve_entries_kind_check;
    ALTER TABLE finance.savings_goal_reserve_entries ADD CONSTRAINT savings_goal_reserve_entries_kind_check
        CHECK (kind IN ('sparplan_buy', 'manual', 'derisk', 'void'));
END $$;

CREATE INDEX IF NOT EXISTS finance_savings_goal_reserve_entries_goal_idx
    ON finance.savings_goal_reserve_entries (savings_goal_id);
CREATE INDEX IF NOT EXISTS finance_savings_goal_reserve_entries_account_idx
    ON finance.savings_goal_reserve_entries (account_id);

-- ============================================================
-- SAVINGS GOAL RISK DECISIONS (bewusste Ausnahme "Sparziel unter 5 Jahren im Depot")
-- Append-only Protokoll (Muster savings_goal_reserve_entries; DefectDojo Risk Acceptance, Fowler
-- Audit Log): 'accept' = der Nutzer hat auf der Karte "Risiko eingehen" getippt, 'revoke' = "erinnere mich wieder"
-- bzw. Schliessen des Ziels. Gilt-Regel, Ablauf und Grenze leitet allein finance.fn_savings_goal_derisk_status ab
-- (kein gespeichertes expires_at). Schreiber: finance.fn_goal_depot_risk_fold (accept), fn_set_savings_goal und
-- fn_close_savings_goal (revoke); nie UPDATE/DELETE einer Zeile (ausser Ziel-CASCADE).
-- ON DELETE CASCADE: ohne Ziel keine Entscheidung (Hard-DELETE einer Fehlanlage).
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.savings_goal_risk_decisions (
    id              serial PRIMARY KEY,
    savings_goal_id int           NOT NULL REFERENCES finance.savings_goals(id) ON DELETE CASCADE,
    event           text          NOT NULL CHECK (event IN ('accept', 'revoke')),   -- text + CHECK wie savings_goal_reserve_entries.kind
    decided_at      timestamptz   NOT NULL DEFAULT now(),
    target_date     date,           -- Ausnahme (c) Snapshot: Zieldatum, das die Karte zeigte
    limit_eur       numeric(14,2),  -- Ausnahme (c) Snapshot: bestaetigte Freigabe-Grenze (EUR-Anteil im Depot, nie Marktwert)
    allowed_eur     numeric(14,2),  -- Ausnahme (c) Snapshot: was der Pfad beim Tipp erlaubte
    CONSTRAINT finance_goal_risk_decisions_shape CHECK (
        (event = 'accept' AND target_date IS NOT NULL AND limit_eur IS NOT NULL AND allowed_eur IS NOT NULL
                          AND limit_eur >= 0 AND allowed_eur >= 0)
     OR (event = 'revoke' AND target_date IS NULL AND limit_eur IS NULL AND allowed_eur IS NULL))
);
CREATE INDEX IF NOT EXISTS finance_goal_risk_decisions_goal_idx
    ON finance.savings_goal_risk_decisions (savings_goal_id, decided_at DESC, id DESC);
COMMENT ON COLUMN finance.savings_goal_risk_decisions.target_date IS 'Ausnahme (c) Snapshot: Zieldatum, das die Bestaetigungskarte zeigte';
COMMENT ON COLUMN finance.savings_goal_risk_decisions.limit_eur IS 'Ausnahme (c) Snapshot: bestaetigte Freigabe-Grenze in eingezahlten EUR (nie Marktwert)';
COMMENT ON COLUMN finance.savings_goal_risk_decisions.allowed_eur IS 'Ausnahme (c) Snapshot: erlaubter Depot-Anteil laut Pfad beim Tipp';

-- ============================================================
-- SAVINGS PLANS (Sparpläne)
-- Recurring automated investment plans (stocks/ETF/crypto).
-- Each plan owns one recurring_payment (settlement-account cash debit, monthly equivalent
-- visible in cashflow) + references the target depot + security metadata.
-- Execution = fn_book_stock_buy called with recurring_payment_id stamped ->
--   buy-Tx marks the occurrence as "booked" in fn_recurring_due_open automatically.
-- Smart-Close: no transactions -> hard-DELETE; transactions exist -> soft-close (valid_to + paused).
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.savings_plans (
    id                   serial PRIMARY KEY,
    name                 varchar(100) NOT NULL,
    depot_id             int NOT NULL REFERENCES finance.accounts(id) ON DELETE RESTRICT,
    isin                 varchar(12),                     -- NULL for crypto depots
    symbol               varchar(20) NOT NULL,            -- ticker (e.g. VWCE) or crypto (e.g. BTC)
    security_name        varchar(100) NOT NULL,
    recurring_payment_id int NOT NULL REFERENCES finance.recurring_payments(id) ON DELETE RESTRICT,
    beneficiary_person_id text,                           -- Multi-Member: begünstigte Person (Slug aus family; NULL=Haushalt); FK unten
    asset_class          varchar(40),                     -- Allokations-Block-key (lowercase snake, CHECK = Backstop, kein FK; Muster depot_holdings.asset_class). Bei Plan-Anlage erfasst, an jede Ausfuehrung vererbt -> Sparplaene erzeugen nie leere Tags
    status               finance.payment_status NOT NULL DEFAULT 'active',
    notes                text,
    created_at           timestamptz NOT NULL DEFAULT now()
);

-- Case-insensitive unique name for resolver
CREATE UNIQUE INDEX IF NOT EXISTS finance_savings_plans_name_uq
    ON finance.savings_plans (lower(name));

-- savings_goal_id — ein Sparplan gehoert zu einem Sparziel (Quellen-Verknuepfung).
-- Ein goal-verknuepfter Sparplan-Kauf speist den Depot-Anteil der Ziel-Reserve (Zwei-Schritt-Auto-Journal in
-- fn_book_stock_buy: Cash-Soll-Bein getaggt + savings_goal_reserve_entries-Zeile kind='sparplan_buy'). NULL =
-- freistehender Sparplan, kein Ziel. ON DELETE SET NULL ist Pflicht: sonst blockt ein verknuepfter Sparplan den Ziel-Hard-
-- Delete (fn_close_savings_goal DELETE savings_goals bei tx_count=0) -> ein geloeschtes Ziel laesst den Sparplan
-- entkoppelt stehen (der Plan selbst bleibt immer).
ALTER TABLE finance.savings_plans ADD COLUMN IF NOT EXISTS savings_goal_id int;
DO $$ BEGIN
    ALTER TABLE finance.savings_plans DROP CONSTRAINT IF EXISTS finance_savings_plans_savings_goal_id_fk;
    ALTER TABLE finance.savings_plans ADD CONSTRAINT finance_savings_plans_savings_goal_id_fk
        FOREIGN KEY (savings_goal_id) REFERENCES finance.savings_goals(id) ON DELETE SET NULL;
END $$;
CREATE INDEX IF NOT EXISTS finance_savings_plans_savings_goal_idx
    ON finance.savings_plans (savings_goal_id) WHERE savings_goal_id IS NOT NULL;

-- asset_class — Anlageklasse-Tag des Sparplans (== depot_holdings.asset_class-Format, ein
-- user-definierter target_allocation.blocks[].key). Bei Plan-Anlage erfasst (Agent schlägt vor), an jede
-- Ausführung vererbt (fn_book_savings_plan_execution → fn_book_stock_buy) → goal-/manuell-getaggte Positionen,
-- nie ein leerer Tag aus dem Sparplan-Cron. NULL = ungetaggt (periodische null_tag-Meldung als Netz).
-- Format-CHECK = der strukturelle Backstop (lowercase snake, kein FK — referenziert einen Plan-Sidecar-key).
ALTER TABLE finance.savings_plans ADD COLUMN IF NOT EXISTS asset_class varchar(40);
DO $$ BEGIN
    ALTER TABLE finance.savings_plans DROP CONSTRAINT IF EXISTS finance_savings_plans_asset_class_fmt;
    ALTER TABLE finance.savings_plans ADD CONSTRAINT finance_savings_plans_asset_class_fmt
        CHECK (asset_class IS NULL OR asset_class ~ '^[a-z0-9_]+$');
END $$;

-- Depot-Kalender: an welchen Monatstagen die Bank des Depots Sparplaene ausfuehrt.
--   NULL = unbekannt (fn_resolve_plan_schedule fragt bei woechentlich/zweimal monatlich einmal nach bzw. belegt
--   bekannte Banken per fn_broker_plan_days vor), '{}' = kein fester Kalender (echte 7-/14-Tage-Abstaende),
--   sonst die Tage (kanonisch, fn_valid_schedule_days). Gelernt im Sparplan-Write, gilt fuer alle weiteren Plaene
--   des Depots. Nur Depots (CHECK). Steht hier beim Sparplan-Block, weil es
--   ausschliesslich der Sparplan-Ableitung dient.
ALTER TABLE finance.accounts ADD COLUMN IF NOT EXISTS plan_execution_days smallint[];
DO $$ BEGIN
    ALTER TABLE finance.accounts DROP CONSTRAINT IF EXISTS finance_accounts_plan_execution_days_chk;
    ALTER TABLE finance.accounts ADD CONSTRAINT finance_accounts_plan_execution_days_chk CHECK (
        plan_execution_days IS NULL OR (
            account_type IN ('stocks_depot', 'crypto_depot')
            AND finance.fn_valid_schedule_days(plan_execution_days)));
END $$;

-- ============================================================
-- MULTI-MEMBER PERSON-SCOPING — additive person_id-Spalten + FK auf agent.persons.
-- NULL = Haushalt/gemeinsam. Der FK ON DELETE RESTRICT ist der strukturelle Verwaisungs-Schutz: eine
-- noch referenzierte Person ist aus `family` nicht entfernbar (der Reconcile-DELETE in
-- agent.fn_project_persons blockt -> der family-Write rollt atomar zurueck). agent.persons
-- existiert sicher (agent.persons_init.sql laeuft alphabetisch vor finance.tables_init.sql).
-- *_person_id ist das einzige Inhaber-Feld; Freitext-Inhaber (account_holder/owner/
-- policyholder/borrower) gibt es nicht. NULL=Haushalt/gemeinsam
-- (Joint-Konvention; kein M2M noetig). Getaggt wird ueber die create_*/set_*-Tools (Personen-NAME ->
-- core.fn_resolve_person -> Slug); kein Auto-Backfill (Freitext-Name ist kein verlaesslicher Person-Key).
-- ============================================================
DO $$
DECLARE
    r record;
    v_fk text;
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            ('accounts',       'owner_person_id'),
            ('real_estate',    'owner_person_id'),
            ('pension',        'owner_person_id'),
            ('insurances',     'policyholder_person_id'),
            ('loans',          'borrower_person_id'),
            ('savings_goals',  'beneficiary_person_id'),
            ('savings_plans',  'beneficiary_person_id')
        ) AS t(tbl, col)
    LOOP
        v_fk := 'finance_' || r.tbl || '_' || r.col || '_fk';
        EXECUTE format('ALTER TABLE finance.%I ADD COLUMN IF NOT EXISTS %I text', r.tbl, r.col);
        EXECUTE format('ALTER TABLE finance.%I DROP CONSTRAINT IF EXISTS %I', r.tbl, v_fk);
        EXECUTE format(
            'ALTER TABLE finance.%I ADD CONSTRAINT %I FOREIGN KEY (%I) '
            || 'REFERENCES agent.persons(person_id) ON DELETE RESTRICT',
            r.tbl, v_fk, r.col);
    END LOOP;
END $$;

-- ============================================================
-- TRANSACTIONS
-- All account movements. Signed amounts: positive = credit, negative = debit.
-- category is a structured ENUM; use 'other' for unlisted types.
--
-- Loan pattern (two transactions per event):
--   disbursement: + on cash account, - on loan account
--   loan_payment: - on cash account (full annuity)
--   principal:    + on loan account (Tilgungsanteil only, reduces Restschuld)
--   settlement:   + on loan account (full payoff / refinancing)
--
-- Depot pattern (ONE transaction per trade, on settlement account only):
--   buy:   amount = -(shares*price + order_fee), shares = +units acquired, holding_id set, order_fee set
--   sell:  amount = +(shares*price - order_fee), shares = -units disposed,  holding_id set, order_fee set
--   The order fee is folded into amount (it is part of the acquisition cost / proceeds) and additionally
--   stored in the order_fee column for tax/reporting. It is never a separate 'fee' transaction.
--   category='fee' is reserved for trade-independent fees (depot/account keeping) only.
--   Depot account itself receives no transaction; its balance stays 0.
--   depot_holdings.shares + average_purchase_price are trigger-maintained (never written directly):
--     shares = SUM(shares WHERE holding_id=X)
--     avg    = gleitender Durchschnitt, s. fn_holding_avg_cost
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.transactions (
    id                   serial PRIMARY KEY,
    account_id           int NOT NULL REFERENCES finance.accounts(id),
    amount               numeric(12,2) NOT NULL,        -- signed: + credit, - debit
    transaction_date     date NOT NULL,
    category             finance.transaction_category NOT NULL DEFAULT 'other',
    description          varchar(255),
    recurring_payment_id int REFERENCES finance.recurring_payments(id),
    loan_id              int REFERENCES finance.loans(id),
    holding_id           int REFERENCES finance.depot_holdings(id), -- depot buy/sell: links to specific holding
    shares               numeric(18,8),                                   -- Anteilsdelta: + buy, - sell; NULL for non-depot
    order_fee            numeric(12,2),                                   -- buy/sell: order fee already folded into amount; kept separately for tax/reporting (Anschaffungsnebenkosten). Never booked as a separate 'fee' transaction.
    unit_price           numeric(20,8),                                   -- nur Bestandsuebernahme (existing_position): der genannte Einstands-/Stueckpreis; fn_holding_avg_cost rechnet daraus statt aus dem cent-gerundeten amount. NULL = normaler Kauf (Kostenbasis = |amount|, Broker-Konvention). CHECK finance_transactions_unit_price_chk.
    interest_period_end  date,                                            -- Zins-Scheduler: das Perioden-Ende, das diese Gutschrift abdeckt. Idempotenz- + booked-Erkennungs-Key (nicht transaction_date — value_date/period_end sind bei Arrears entkoppelt). NULL = generische (Nicht-Scheduler-)Zinseinnahme (z. B. via fn_book_transaction) — fuer den Scheduler unsichtbar, zaehlt aber in die Zins-Basis.
    created_at           timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_transactions_category_consistency CHECK (
        CASE category
            WHEN 'buy'          THEN holding_id IS NOT NULL AND shares > 0  AND amount < 0
            WHEN 'sell'         THEN holding_id IS NOT NULL AND shares < 0  AND amount > 0
            WHEN 'dividend'     THEN holding_id IS NOT NULL AND shares IS NULL AND amount > 0
            WHEN 'disbursement' THEN loan_id IS NOT NULL
            WHEN 'loan_payment' THEN loan_id IS NOT NULL AND amount < 0
            WHEN 'principal'    THEN loan_id IS NOT NULL AND amount > 0
            WHEN 'settlement'   THEN loan_id IS NOT NULL
            WHEN 'fee'          THEN amount < 0 AND shares IS NULL
            WHEN 'interest'     THEN amount <> 0 AND shares IS NULL AND holding_id IS NULL
            ELSE TRUE
        END
    )
);

-- order_fee auf Bestands-DBs nachziehen
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS order_fee numeric(12,2);
-- Stueckpreis der Bestandsuebernahme (additiv, nullable).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS unit_price numeric(20,8);

-- Spiegel der fn_book_stock_buy/_sell-Guards ({ok:false}): eine negative Order-Gebuehr senkte still die
-- Anschaffungskosten bzw. erhoehte den Erloes; ein gesetzter Stueckpreis muss zum gebuchten Betrag passen
-- (fn_book_stock_buy rundet den Kurs auf 8 Stellen und rechnet amount und unit_price daraus). category::text wie
-- finance_transactions_position_takeover_shape.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_order_fee_chk') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_order_fee_chk
            CHECK (order_fee IS NULL OR order_fee >= 0);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_unit_price_chk') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_unit_price_chk CHECK (
            category::text <> 'buy' OR unit_price IS NULL
            OR (unit_price > 0 AND round(shares * unit_price + COALESCE(order_fee, 0), 2) = -amount));
    END IF;
END $$;

-- interest_period_end additiv (Init-only, nullable, keine V-Migration).
-- Bewusst kein harter CHECK "interest ⟹ interest_period_end IS NOT NULL": fn_book_transaction bucht
-- legitim generische category='interest'-Zeilen (Zinseinnahme ohne Scheduler-Periode) -> die blieben NULL
-- und ein Blanket-CHECK wuerde sie mit RAISE+Owner-Alert brechen. Der Scheduler keyt vollstaendig auf
-- interest_period_end (NULL = keine Scheduler-Gutschrift); fn_book_interest_occurrence setzt es immer.
-- Backfill: bestehende Scheduler-Gutschriften (Beschreibungs-Marker 'Zinsgutschrift <Datum>') hatten
-- period_end = transaction_date (kein Arrears) -> scheduler-bewusst machen, damit der
-- booked-Check sie erkennt (sonst Doppel-Gutschrift-Risiko auf Bestands-DBs). Idempotent (IS-NULL-Guard);
-- auf die Scheduler-Beschreibung gescopt, damit generische Zinseinnahmen NULL bleiben.
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS interest_period_end date;
UPDATE finance.transactions SET interest_period_end = transaction_date
    WHERE category = 'interest' AND interest_period_end IS NULL AND description LIKE 'Zinsgutschrift %';

-- recurring_due_date = Identitaet des Dauerauftrags-Vorkommens (die Faelligkeit, die
-- diese Buchung erledigt), entkoppelt vom Buchungsdatum (Ist-Datum laut Kontoauszug: Miete faellig 01.10., abgebucht
-- 02.10.). Muster interest_period_end (Init-only: Spalte + idempotenter Backfill + geguardeter CHECK). "Gebucht"
-- bleibt aus finance.transactions abgeleitet, keyt aber auf recurring_due_date statt transaction_date.
-- Backfill: Alt-Buchungen trugen transaction_date = due_date (alle Buch-fns buchten auf die Faelligkeit).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS recurring_due_date date;
UPDATE finance.transactions SET recurring_due_date = transaction_date
    WHERE recurring_payment_id IS NOT NULL AND recurring_due_date IS NULL;

-- Default-Trigger: eine rp-Buchung OHNE Faelligkeit erledigt das Vorkommen an ihrem Buchungsdatum (Alt-Semantik;
-- deckt Direkt-INSERTs in Tests/Fixtures). Die Buch-fns setzen die Faelligkeit explizit. Einzeilig, kein Cross-Row
-- -> kein MVCC-Thema; der CHECK unten ist der Backstop.
CREATE OR REPLACE FUNCTION finance.default_recurring_due_date()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.recurring_payment_id IS NOT NULL AND NEW.recurring_due_date IS NULL THEN
        NEW.recurring_due_date := NEW.transaction_date;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_finance_default_recurring_due_date ON finance.transactions;
CREATE TRIGGER trg_finance_default_recurring_due_date
    BEFORE INSERT OR UPDATE OF recurring_payment_id ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.default_recurring_due_date();

-- Herkunft aus einem Kontoauszug (Ruecknahme des letzten Auszugs loescht genau diese Buchungen) und
-- Stueckzahl nur geschaetzt (Sparplan-Ausfuehrung aus dem Kontoauszug: Betrag / Kurs vom Ausfuehrungstag; der
-- Depot-Check korrigiert sie spaeter).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS loan_interest_rate numeric(6,4);
COMMENT ON COLUMN finance.transactions.loan_interest_rate IS
    'Nur am Geld-Bein einer Kredit-Zahlung: der Jahreszins, mit dem das System sie in Zins und Tilgung geteilt hat (Provenienz, Ausnahme c der Regel "keine ableitbaren Spalten"): loans.interest_rate kennt nur den heutigen Satz, nach einer Zinsaenderung waere eine alte Rate sonst nicht neu zu rechnen. NULL = Aufteilung genannt (loan_split_named) oder Buchung von vor diesem Feld.';
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS loan_split_named boolean NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN finance.transactions.loan_split_named IS
    'Nur am Geld-Bein einer Kredit-Zahlung: Der Nutzer hat die Tilgung genannt, sie wird nie neu gerechnet. FALSE ohne loan_interest_rate = Buchung von vor diesen Feldern.';
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS bank_statement_id int
    REFERENCES finance.bank_statements(id) ON DELETE SET NULL;
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS shares_estimated boolean NOT NULL DEFAULT FALSE;
CREATE INDEX IF NOT EXISTS idx_transactions_bank_statement ON finance.transactions (bank_statement_id)
    WHERE bank_statement_id IS NOT NULL;

-- ============================================================
-- RECONCILIATIONS (Ruecknahme eines Kontoabgleichs)
-- Eine Zeile je bestaetigtem Kontostand (fn_reconcile_account: Chat, Sammel-Abgleich, Kontoauszug). Provenienz-
-- Schnappschuss (Ausnahme (c), .claude/rules/sql.md; Stempel = created_at): Stand davor, die von diesem Lauf
-- gesetzten Skips und die Korrekturbuchung. fn_void_bank_statement nimmt die juengste Zeile eines Kontos zurueck.
-- Spaetere Aenderungen: skipped waechst um Skips, die die Ruecknahme eines anderen Kontos uebergibt
-- (fn_reconciliation_release_skips); fn_apply_bank_statement ordnet die Zeilen seines Auszugs zu (bank_statement_id) und
-- leert reconciliation_tx_id, wenn es einen auf 0 geminderten Rest loescht. created_at datiert den Abgleich.
-- reconciliation_tx_id RESTRICT: Eine Korrekturbuchung, auf die eine Zeile zeigt, ist nicht loeschbar; RESTRICT prueft
-- sofort je Anweisung, Zeile bzw. Verweis muss also vor der Buchung weg sein.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.reconciliations (
    id                           serial PRIMARY KEY,
    account_id                   int NOT NULL REFERENCES finance.accounts(id) ON DELETE CASCADE,
    reconciled_at                date NOT NULL,
    confirmed_balance            numeric(12,2),
    prev_last_reconciled_at      date,
    prev_last_reconciled_balance numeric(12,2),
    prev_known                   boolean NOT NULL DEFAULT TRUE,
    skipped                      jsonb NOT NULL DEFAULT '[]'::jsonb,
    reconciliation_tx_id         int UNIQUE REFERENCES finance.transactions(id) ON DELETE RESTRICT,
    bank_statement_id            int REFERENCES finance.bank_statements(id) ON DELETE CASCADE,
    created_at                   timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_reconciliations_prev_chk
        CHECK (prev_known OR (prev_last_reconciled_at IS NULL AND prev_last_reconciled_balance IS NULL))
);
COMMENT ON TABLE finance.reconciliations IS 'Ein bestaetigter Kontostand je Zeile (Ruecknahme-Schnappschuss); mit bank_statement_id gilt der Stand davor des Auszugs, frei werden Skips von Auszug und Zeile.';
COMMENT ON COLUMN finance.reconciliations.confirmed_balance IS
    'Bestaetigter Saldo am reconciled_at. NULL nur bei nachgetragenen Zeilen (V047), deren Saldo nie gespeichert war.';
COMMENT ON COLUMN finance.reconciliations.prev_known IS
    'false = nachgetragene Zeile ohne gemerkten Stand davor: Korrektur geschuetzt, Abgleich nicht ruecknehmbar.';
COMMENT ON COLUMN finance.reconciliations.skipped IS
    'Die Skips, die die Ruecknahme freigibt: von diesem Abgleich gesetzte und vom Abgleich eines anderen Kontos uebergebene (fn_reconciliation_release_skips).';
ALTER TABLE finance.reconciliations ADD COLUMN IF NOT EXISTS value_origin text;
ALTER TABLE finance.reconciliations DROP CONSTRAINT IF EXISTS finance_reconciliations_value_origin_chk;
ALTER TABLE finance.reconciliations ADD CONSTRAINT finance_reconciliations_value_origin_chk
    CHECK (value_origin IS NULL OR (value_origin IN ('message', 'statement', 'file') AND bank_statement_id IS NULL));
COMMENT ON COLUMN finance.reconciliations.value_origin IS
    'Herkunft des bestaetigten Saldos ohne Auszug (Provenienz, Ausnahme (c)): message = in der Nachricht des Abgleichs genannt (fn_stated_amount); statement/file = aus dem gebundenen Angebot eines mitgeschickten Dokuments (fn_stated_or_offered); NULL = interner Aufrufer oder vor dieser Pruefung, unbekannt. Mit Auszug steht die Herkunft in bank_statements.balance_source.';
CREATE INDEX IF NOT EXISTS idx_reconciliations_account ON finance.reconciliations (account_id, id);
CREATE INDEX IF NOT EXISTS idx_reconciliations_statement ON finance.reconciliations (bank_statement_id)
    WHERE bank_statement_id IS NOT NULL;

DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_recurring_due_chk') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_recurring_due_chk
            CHECK (recurring_payment_id IS NULL OR recurring_due_date IS NOT NULL);
    END IF;
END $$;

-- category-consistency CHECK auf Bestands-DBs erneuern
-- (DROP + ADD, damit Upgrades auch neue Regeln aufnehmen)
DO $$ BEGIN
    ALTER TABLE finance.transactions
        DROP CONSTRAINT IF EXISTS finance_transactions_category_consistency;
    ALTER TABLE finance.transactions
        ADD CONSTRAINT finance_transactions_category_consistency CHECK (
            CASE category
                WHEN 'buy'          THEN holding_id IS NOT NULL AND shares > 0  AND amount < 0
                WHEN 'sell'         THEN holding_id IS NOT NULL AND shares < 0  AND amount > 0
                WHEN 'dividend'     THEN holding_id IS NOT NULL AND shares IS NULL AND amount > 0
                WHEN 'disbursement' THEN loan_id IS NOT NULL
                WHEN 'loan_payment' THEN loan_id IS NOT NULL AND amount < 0
                WHEN 'principal'    THEN loan_id IS NOT NULL AND amount > 0
                WHEN 'settlement'   THEN loan_id IS NOT NULL
                WHEN 'fee'          THEN amount < 0 AND shares IS NULL
                WHEN 'interest'     THEN amount <> 0 AND shares IS NULL AND holding_id IS NULL
                ELSE TRUE
            END
        );
END $$;

-- Der source_tx_id-FK von savings_goal_reserve_entries -> transactions wird hier nachgezogen
-- (die Reserve-Journal-Tabelle steht weiter oben bei den savings_goals, transactions entsteht aber erst hier).
-- ON DELETE SET NULL: eine spaeter stornierte Kauf-Tx soll das Journal nicht blocken — der
-- Provenance-Link entfaellt, die delta_native-Zahl bleibt (driftfreier Stand). DROP+ADD = idempotent je Apply.
DO $$ BEGIN
    ALTER TABLE finance.savings_goal_reserve_entries
        DROP CONSTRAINT IF EXISTS finance_savings_goal_reserve_entries_source_tx_fk;
    ALTER TABLE finance.savings_goal_reserve_entries
        ADD CONSTRAINT finance_savings_goal_reserve_entries_source_tx_fk
        FOREIGN KEY (source_tx_id) REFERENCES finance.transactions(id) ON DELETE SET NULL;
END $$;

-- real_estate.sale_tx_id -> transactions (zweite FK-Ausnahme neben source_tx_id; s. .claude/rules/sql.md).
-- fn_void_transaction setzt eine verkaufte Immobilie zurueck auf 'active', wenn genau diese Erloes-Tx storniert
-- wird; ON DELETE SET NULL raeumt den Link danach (Hard-Delete-Ledger). DROP+ADD = idempotent je Apply.
DO $$ BEGIN
    ALTER TABLE finance.real_estate DROP CONSTRAINT IF EXISTS finance_real_estate_sale_tx_fk;
    ALTER TABLE finance.real_estate ADD CONSTRAINT finance_real_estate_sale_tx_fk
        FOREIGN KEY (sale_tx_id) REFERENCES finance.transactions(id) ON DELETE SET NULL;
END $$;

-- Backfill Alt-Verkaeufe (vor sale_tx_id): eindeutiger Match auf die Erloes-Buchung, die fn_sell_real_estate
-- schreibt (Beschreibung + Betrag = Verkaufspreis + Datum = Verkaufsdatum). Mehrdeutig/kein Treffer -> bleibt NULL
-- (nicht zuruecksetzbar). Idempotent (nur sale_tx_id IS NULL).
UPDATE finance.real_estate r
SET sale_tx_id = m.tx_id
FROM (
    SELECT r2.id AS re_id, min(t.id) AS tx_id
    FROM finance.real_estate r2
    JOIN finance.transactions t
      ON t.description = 'Verkaufserlös ' || r2.name
     AND t.amount = r2.current_value
     AND t.transaction_date = r2.value_updated_at
    WHERE r2.status = 'sold' AND r2.sale_tx_id IS NULL
    GROUP BY r2.id
    HAVING count(*) = 1
) m
WHERE r.id = m.re_id;

-- ============================================================
-- ACCOUNT BALANCES
-- Current balance per account, auto-maintained by trigger.
-- Initialized to 0 when account is created (via trigger below).
-- Loan accounts carry negative balances = current Restschuld.
-- ============================================================

CREATE TABLE IF NOT EXISTS finance.account_balances (
    account_id int PRIMARY KEY REFERENCES finance.accounts(id),
    balance    numeric(12,2) NOT NULL DEFAULT 0,
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- ============================================================
-- STRUKTURELLE HAERTUNG (Defense-in-Depth)
-- Die fn_*-Guards liefern die freundliche {ok:false}-Meldung; diese Constraints sind das
-- Netz, falls eine fn umgangen wird (Direktzugriff, Bug, Umbau). Idempotent.
-- (Siehe .claude/rules/sql.md "Integritaets-Konventionen".)
-- ============================================================

-- Multi-Leg-Gruppierung: ein Write-fn = eine group_id = ein atomares Void (transfer- + loan-Paare).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS group_id uuid;
CREATE INDEX IF NOT EXISTS idx_transactions_group
    ON finance.transactions (group_id) WHERE group_id IS NOT NULL;

-- Bestandsuebernahme-Form (Backstop zu fn_book_stock_buy existing_position): die Gegenbuchung ist immer
-- positiv, gehoert per group_id zu ihrem Kauf (ein Void = beide Zeilen) und traegt keine Holding/Stueck.
-- category::text statt Enum-Literal: der CHECK entsteht so auch in derselben Transaktion wie das ADD VALUE.
DO $$ BEGIN
    ALTER TABLE finance.transactions DROP CONSTRAINT IF EXISTS finance_transactions_position_takeover_shape;
    ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_position_takeover_shape CHECK (
        category::text <> 'position_takeover'
        OR (amount > 0 AND group_id IS NOT NULL AND holding_id IS NULL AND shares IS NULL)
    );
END $$;

-- Staking-Ertrag-Form: Stueck-Zugang einer Position, gebucht auf dem Verrechnungskonto ohne Geldfluss.
-- Nur beim ersten Anlegen (kein DROP+ADD je Apply, das pruefte jedes Mal die ganze Tabelle); die Art ist neu, kein
-- Bestand kann sie verletzen. Eine spaetere Aenderung der Form braucht eine V-Migration.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_reward_shape') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_reward_shape CHECK (
            category::text <> 'reward'
            OR (amount = 0 AND holding_id IS NOT NULL AND shares > 0)
        );
    END IF;
END $$;

-- Form der Gegenbuchung zu einem Kauf/Verkauf im bestaetigten Stand: nie allein, nie mit Position (sonst zaehlten
-- Stuecke doppelt). Anlegen wie reward_shape.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_balance_offset_shape') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_balance_offset_shape CHECK (
            category::text <> 'balance_offset'
            OR (amount <> 0 AND group_id IS NOT NULL AND holding_id IS NULL AND shares IS NULL)
        );
    END IF;
END $$;

-- Wie eine Kredit-Zahlung geteilt wurde, steht nur an ihrem Geld-Bein: mit dem Satz des Systems oder genannt, nie beides. Anlegen wie reward_shape.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_loan_split_shape') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_loan_split_shape CHECK (
            (loan_interest_rate IS NULL AND NOT loan_split_named)
            OR (category::text = 'loan_payment' AND (loan_interest_rate IS NULL) = loan_split_named)
        );
    END IF;
END $$;

-- Form einer Kapitalmassnahme: kein Geld, immer an einer Position, immer mit Gruppe (ein Barausgleich gehoert dazu). shares traegt
-- das Vorzeichen; 0 = nur die Kennung wechselt. Anlegen wie reward_shape.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_corporate_action_shape') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_corporate_action_shape CHECK (
            category::text <> 'corporate_action'
            OR (amount = 0 AND holding_id IS NOT NULL AND shares IS NOT NULL AND group_id IS NOT NULL)
        );
    END IF;
END $$;

-- ============================================================
-- KAPITALMASSNAHMEN (Aktiensplit, Kennungswechsel, Abspaltung, wertlos ausgebucht) -- schreibt allein fn_book_corporate_action
--   Je Massnahme eine Zeile zu ihrer Buchung (category corporate_action, dort steht die Stueck-Aenderung). Zweck: Ruecknahme
--   (fn_void_transaction stellt *_old wieder her, solange noch *_new gilt), fruehere ISIN wiederfinden (fn_current_isin), nie doppelt,
--   Kurse von vor einem Split erkennen (fn_holding_prices). Faellt mit der Buchung weg (CASCADE).
--   ratio_new : ratio_old = Stuecke danach : davor (10 : 1 = aus 1 werden 10); NULL ohne Verhaeltnis.
--   holding_id bei spin_off = die neue Position; source_holding_id = die alte.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.corporate_actions (
    transaction_id      int PRIMARY KEY REFERENCES finance.transactions(id) ON DELETE CASCADE,
    holding_id          int  NOT NULL REFERENCES finance.depot_holdings(id) ON DELETE CASCADE,
    source_holding_id   int  REFERENCES finance.depot_holdings(id) ON DELETE SET NULL,
    kind                text NOT NULL,
    action_date         date NOT NULL,
    ratio_new           numeric(18,8),
    ratio_old           numeric(18,8),
    isin_old            varchar(12),
    isin_new            varchar(12),
    name_old            varchar(100),
    name_new            varchar(100),
    provider_symbol_old varchar(30),
    provider_symbol_new varchar(30),
    savings_plan_ids    int[] NOT NULL DEFAULT '{}',   -- Sparplaene, deren ISIN mitgewechselt hat
    created_at          timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_corporate_actions_kind_chk CHECK (kind IN ('split', 'isin_change', 'spin_off', 'write_off')),
    CONSTRAINT finance_corporate_actions_ratio_chk CHECK (
        (ratio_new IS NULL AND ratio_old IS NULL AND kind <> 'split') OR (ratio_new > 0 AND ratio_old > 0)),
    CONSTRAINT finance_corporate_actions_isin_chk CHECK (
        isin_new IS NOT NULL OR (isin_old IS NULL AND kind <> 'isin_change'))
);
CREATE INDEX IF NOT EXISTS idx_corporate_actions_holding ON finance.corporate_actions (holding_id, action_date);

-- Umbuchungs-Gruppierung (Backstop zu fn_book_transaction, das 'transfer' gar nicht annimmt, und zu
-- fn_book_transfer/fn_book_recurring_transfer, die beide Beine mit EINER group_id schreiben): eine transfer-Zeile
-- ohne group_id waere ein einbeiniger Transfer, den fn_void_transaction nicht als Paar stornieren kann.
-- NOT VALID nur beim ersten Anlegen (ein Altbestand mit einbeinigen Transfers liesse das Init sonst scheitern; auf einer
-- frischen DB gleichwertig). Kein DROP+ADD je Apply (das setzte den Constraint jedes Mal wieder auf NOT VALID).
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_transactions_transfer_grouped') THEN
        ALTER TABLE finance.transactions ADD CONSTRAINT finance_transactions_transfer_grouped
            CHECK (category::text <> 'transfer' OR group_id IS NOT NULL) NOT VALID;
    END IF;
END $$;

-- Oversell-Backstop: ein Depot-Bestand darf nie negativ werden (der shares-Trigger schreibt shares;
-- ein Oversell-Void laesst den Recompute am CHECK hart scheitern -> Rollback).
DO $$ BEGIN
    ALTER TABLE finance.depot_holdings DROP CONSTRAINT IF EXISTS finance_depot_holdings_shares_nonneg;
    ALTER TABLE finance.depot_holdings ADD CONSTRAINT finance_depot_holdings_shares_nonneg CHECK (shares >= 0);
END $$;

-- Positive-Wert-Backstops (spiegeln die fn-Guards 1:1).
DO $$ BEGIN
    ALTER TABLE finance.loans         DROP CONSTRAINT IF EXISTS finance_loans_amount_pos;
    ALTER TABLE finance.loans         ADD  CONSTRAINT finance_loans_amount_pos CHECK (original_amount > 0);
    -- Auszahlung auf ein eigenes Konto nur bei frischem Kredit mit Kreditbetrag (Spiegel des fn_create_loan-Guards).
    ALTER TABLE finance.loans         DROP CONSTRAINT IF EXISTS finance_loans_disbursement_needs_amount;
    ALTER TABLE finance.loans         ADD  CONSTRAINT finance_loans_disbursement_needs_amount
        CHECK (disbursement_account_id IS NULL OR original_amount IS NOT NULL);
    ALTER TABLE finance.savings_goals DROP CONSTRAINT IF EXISTS finance_savings_goals_target_pos;
    ALTER TABLE finance.savings_goals ADD  CONSTRAINT finance_savings_goals_target_pos CHECK (target_amount > 0);
    -- Form je Art (kind): Ziel mit Betrag + Datum; Instandhaltungsruecklage (real_estate_id) ohne beides; Notreserve ohne
    -- Datum und ohne Immobilie mit genau einem von festem Betrag / Monatsausgaben.
    ALTER TABLE finance.savings_goals DROP CONSTRAINT IF EXISTS finance_savings_goals_shape;
    ALTER TABLE finance.savings_goals ADD  CONSTRAINT finance_savings_goals_shape CHECK (
        (kind = 'goal' AND real_estate_id IS NULL AND target_amount IS NOT NULL AND target_date IS NOT NULL
             AND target_months IS NULL)
     OR (kind = 'maintenance_reserve' AND real_estate_id IS NOT NULL AND target_amount IS NULL AND target_date IS NULL
             AND target_months IS NULL)
     OR (kind = 'emergency_reserve' AND real_estate_id IS NULL AND target_date IS NULL
             AND (target_amount IS NULL) <> (target_months IS NULL)));
    ALTER TABLE finance.savings_goals DROP CONSTRAINT IF EXISTS finance_savings_goals_months_pos;
    ALTER TABLE finance.savings_goals ADD  CONSTRAINT finance_savings_goals_months_pos CHECK (target_months IS NULL OR target_months > 0);
    -- Wohnflaeche/Baujahr: feste Grenzen (current_date im CHECK waere nicht immutable; "nicht in der Zukunft" prueft die fn)
    ALTER TABLE finance.real_estate   DROP CONSTRAINT IF EXISTS finance_real_estate_area_pos;
    ALTER TABLE finance.real_estate   ADD  CONSTRAINT finance_real_estate_area_pos CHECK (living_area_m2 IS NULL OR living_area_m2 > 0);
    ALTER TABLE finance.real_estate   DROP CONSTRAINT IF EXISTS finance_real_estate_year_built_range;
    ALTER TABLE finance.real_estate   ADD  CONSTRAINT finance_real_estate_year_built_range CHECK (year_built IS NULL OR year_built BETWEEN 1800 AND 2200);
    ALTER TABLE finance.real_estate   DROP CONSTRAINT IF EXISTS finance_real_estate_value_nonneg;
    ALTER TABLE finance.real_estate   ADD  CONSTRAINT finance_real_estate_value_nonneg CHECK (current_value IS NULL OR current_value >= 0);
    ALTER TABLE finance.pension       DROP CONSTRAINT IF EXISTS finance_pension_value_nonneg;
    ALTER TABLE finance.pension       ADD  CONSTRAINT finance_pension_value_nonneg CHECK (current_value IS NULL OR current_value >= 0);
END $$;

-- Renteninformation-Gesetze. NOT VALID nur beim ersten Anlegen (Altbestand: eine gesetzliche Rente mit
-- eigener Monatsrente, ein negativer Altwert, liesse das Init sonst scheitern). Kein DROP+ADD je Apply (das setzte
-- den Constraint jedes Mal wieder auf NOT VALID; Muster finance_transactions_transfer_grouped).
DO $$ BEGIN
    -- Gesetzliche Rente: Monatsrente/Wert stehen in der Renteninformation (pension_statements), nie doppelt am Parent.
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_pension_statutory_no_amounts') THEN
        ALTER TABLE finance.pension ADD CONSTRAINT finance_pension_statutory_no_amounts
            CHECK (pension_type <> 'statutory' OR (guaranteed_monthly_pension IS NULL AND current_value IS NULL)) NOT VALID;
    END IF;
    -- Renteninformation: gedruckte Betraege >= 0, DRV-Szenarien steigen mit dem Anpassungssatz (NULL-tolerant;
    -- faengt vertauschte Werte aus der Auslesung).
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_pension_statements_nonneg') THEN
        ALTER TABLE finance.pension_statements ADD CONSTRAINT finance_pension_statements_nonneg CHECK (
            COALESCE(reached_claim, 0) >= 0 AND COALESCE(projection, 0) >= 0 AND COALESCE(em_monthly, 0) >= 0
            AND COALESCE(scenario_1pct, 0) >= 0 AND COALESCE(scenario_2pct, 0) >= 0 AND COALESCE(earning_points, 0) >= 0) NOT VALID;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'finance_pension_statements_scenarios_rise') THEN
        ALTER TABLE finance.pension_statements ADD CONSTRAINT finance_pension_statements_scenarios_rise CHECK (
            (scenario_1pct IS NULL OR projection IS NULL OR scenario_1pct >= projection)
            AND (scenario_2pct IS NULL OR scenario_1pct IS NULL OR scenario_2pct >= scenario_1pct)
            AND (scenario_2pct IS NULL OR projection IS NULL OR scenario_2pct >= projection)) NOT VALID;
    END IF;
END $$;

-- Die fuenf NOT VALID angelegten Regeln oben gleich pruefen, solange sie ungeprueft sind: frisch (leere Tabellen) und auf dem
-- Bestand, der sie schon geprueft hat (dann No-op), steht danach dieselbe gepruefte Regel. Eine Altzeile, die verstoesst,
-- gibt es nur unter dem Datenbank-Grundstand, den schema_baseline_guard (provisioning/lib/apply_schema.sh) vorher anhaelt.
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT c.conname, c.conrelid::regclass AS tbl FROM pg_constraint c
              WHERE NOT c.convalidated AND c.conname IN ('finance_accounts_settlement_kind', 'finance_transactions_transfer_grouped',
                    'finance_pension_statutory_no_amounts', 'finance_pension_statements_nonneg',
                    'finance_pension_statements_scenarios_rise') LOOP
        EXECUTE format('ALTER TABLE %s VALIDATE CONSTRAINT %I', r.tbl, r.conname);
    END LOOP;
END $$;

-- Multi-Waehrung: currency-Spalten an die Waehrungs-Dimension binden (FK = Tippfehler-Schutz).
-- finance.currencies enthaelt EUR (init-geseedet); alle weiteren Waehrungen registriert fn_ensure_currency on-demand. Idempotent.
-- fn_seed_reference_data (Konvention docs/package-contract.md §6): die Zeilen, die die Installation in finance.currencies schreibt; dieses
-- Init und core.fn_reset_user_data nach dem Leeren rufen sie. Hier statt bei der Tabelle, weil die Metall-Pruefung alle vier Tabellen braucht.
-- Anzeigename nur im Textkatalog (finance.value.metal_*); minor_unit 2 ist reine Anzeige. Ein Code, den eine Bestands-DB
-- schon als Geld nutzt (fn_ensure_currency lehnte Metalle bisher nicht ab), bleibt fiat: sonst braeche die FK-Pruefung
-- unten das ganze Update ab. Die WARNING steht im Update-Protokoll; dieses Metall bekommt dann keinen Preis.
CREATE OR REPLACE FUNCTION finance.fn_seed_reference_data()
RETURNS void LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE v_code text;
BEGIN
    INSERT INTO finance.currencies (code, minor_unit, symbol, name) VALUES
        ('EUR', 2, '€', 'Euro')
    ON CONFLICT (code) DO NOTHING;
    FOREACH v_code IN ARRAY ARRAY['XAU', 'XAG'] LOOP
        IF EXISTS (SELECT 1 FROM finance.accounts WHERE currency = v_code)
           OR EXISTS (SELECT 1 FROM finance.depot_holdings WHERE v_code IN (currency, quote_currency))
           OR EXISTS (SELECT 1 FROM finance.market_prices WHERE currency = v_code)
           OR EXISTS (SELECT 1 FROM finance.savings_goal_reserve_entries WHERE currency = v_code) THEN
            RAISE WARNING 'finance.currencies: % is used as money by existing rows, stays fiat (no precious-metal price)', v_code;
            CONTINUE;
        END IF;
        INSERT INTO finance.currencies (code, minor_unit, kind) VALUES (v_code, 2, 'metal')
        ON CONFLICT (code) DO UPDATE SET kind = 'metal' WHERE finance.currencies.kind <> 'metal';
    END LOOP;
END $$;
SELECT finance.fn_seed_reference_data();

-- Zusammengesetzt mit der konstanten currency_kind = 'fiat' (Metall-Sperre, Kopf von finance.currencies). Die einfachen FKs
-- aelterer Staende (auch die automatisch benannten *_fkey der Tabellen-Definition) fallen hier weg.
ALTER TABLE finance.accounts                     ADD COLUMN IF NOT EXISTS currency_kind text GENERATED ALWAYS AS ('fiat') STORED;
ALTER TABLE finance.depot_holdings               ADD COLUMN IF NOT EXISTS currency_kind text GENERATED ALWAYS AS ('fiat') STORED;
ALTER TABLE finance.market_prices                ADD COLUMN IF NOT EXISTS currency_kind text GENERATED ALWAYS AS ('fiat') STORED;
ALTER TABLE finance.savings_goal_reserve_entries ADD COLUMN IF NOT EXISTS currency_kind text GENERATED ALWAYS AS ('fiat') STORED;
DO $$ BEGIN
    ALTER TABLE finance.accounts        DROP CONSTRAINT IF EXISTS finance_accounts_currency_fk;
    ALTER TABLE finance.accounts        ADD  CONSTRAINT finance_accounts_currency_fk
        FOREIGN KEY (currency, currency_kind) REFERENCES finance.currencies(code, kind);
    ALTER TABLE finance.depot_holdings  DROP CONSTRAINT IF EXISTS finance_depot_holdings_currency_fk;
    ALTER TABLE finance.depot_holdings  ADD  CONSTRAINT finance_depot_holdings_currency_fk
        FOREIGN KEY (currency, currency_kind) REFERENCES finance.currencies(code, kind);
    -- quote_currency NULL = nicht abweichend: MATCH SIMPLE prueft dann nicht
    ALTER TABLE finance.depot_holdings  DROP CONSTRAINT IF EXISTS finance_depot_holdings_quote_currency_fk;
    ALTER TABLE finance.depot_holdings  ADD  CONSTRAINT finance_depot_holdings_quote_currency_fk
        FOREIGN KEY (quote_currency, currency_kind) REFERENCES finance.currencies(code, kind);
    ALTER TABLE finance.market_prices   DROP CONSTRAINT IF EXISTS market_prices_currency_fkey;
    ALTER TABLE finance.market_prices   DROP CONSTRAINT IF EXISTS finance_market_prices_currency_fk;
    ALTER TABLE finance.market_prices   ADD  CONSTRAINT finance_market_prices_currency_fk
        FOREIGN KEY (currency, currency_kind) REFERENCES finance.currencies(code, kind);
    ALTER TABLE finance.savings_goal_reserve_entries DROP CONSTRAINT IF EXISTS savings_goal_reserve_entries_currency_fkey;
    ALTER TABLE finance.savings_goal_reserve_entries DROP CONSTRAINT IF EXISTS finance_reserve_entries_currency_fk;
    ALTER TABLE finance.savings_goal_reserve_entries ADD  CONSTRAINT finance_reserve_entries_currency_fk
        FOREIGN KEY (currency, currency_kind) REFERENCES finance.currencies(code, kind);
END $$;

-- Multi-Waehrung: realisierter Umrechnungskurs auf Cross-Currency-Beinen (z. B. EUR->CLP-Transfer).
-- Bei gleicher Waehrung NULL. Tx-Waehrung selbst wird aus dem Konto abgeleitet (keine redundante Spalte).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS fx_rate numeric(20,10);

-- Ziel-Tag (Reserve-Envelope, YNAB/Actual-Modell). Markiert die Reserve-Bewegungen eines
-- Sparziels — das Haben-(Ziel-)Bein der Sparrate-Umbuchung, Einmal-Summen, Entnahmen — ueber beliebig viele
-- Konten (Tagesgeld + Depot). savings_goal_progress summiert sie vorzeichen-roh (Reserve-Zufluss +,
-- Entnahme/Reserve-Abfluss -) => eine Entnahme senkt den Fortschritt automatisch. Nur das Reserve-Bein wird
-- getaggt (nie beide Transfer-Beine -> sonst Netto-0). ON DELETE SET NULL: ein geloeschtes Ziel laesst die
-- Buchungen historisch stehen (kein Tx-Verlust).
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS savings_goal_id int
    REFERENCES finance.savings_goals(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_transactions_savings_goal
    ON finance.transactions (savings_goal_id) WHERE savings_goal_id IS NOT NULL;

-- ============================================================
-- INTEGRITAETS-HAERTUNG
-- ============================================================

-- (a) updated_at auf mutable Entitaeten + generischer Touch-Trigger. Liefert "wann zuletzt geaendert"
--     fuer die set_*/close_*-Pfade (created_at allein deckt das nicht ab).
CREATE OR REPLACE FUNCTION finance.touch_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.updated_at := NOW(); RETURN NEW; END; $$;

DO $$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'accounts','loans','insurances','pension',
        'real_estate','savings_goals','recurring_payments','savings_plans'
    ] LOOP
        EXECUTE format('ALTER TABLE finance.%I ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()', t);
        -- Bestands-DB: der per SET SCHEMA mitgezogene alte Trigger trg_finance_<t>_touch wird hier
        -- mit-aufgeraeumt (sonst feuerten nach dem Rename zwei Touch-Trigger; idempotent harmlos, aber unsauber).
        EXECUTE format('DROP TRIGGER IF EXISTS trg_finance_%s_touch ON finance.%I', t, t);
        EXECUTE format('DROP TRIGGER IF EXISTS trg_%s_touch ON finance.%I', t, t);
        EXECUTE format('CREATE TRIGGER trg_%s_touch BEFORE UPDATE ON finance.%I FOR EACH ROW EXECUTE FUNCTION finance.touch_updated_at()', t, t);
    END LOOP;
END $$;

-- Erst hier: Auf Bestands-DBs steht eine neue Spalte hinter updated_at (Schleife oben); weiter vorn angelegt, haetten die
-- Views mit SELECT * nach einem Update eine andere Spaltenfolge als nach einer Neuinstallation (schema_upgrade_test).
-- Pausenbeginn: Beim Fortsetzen werden nur Termine ab hier uebersprungen, ein schon vorher offener bleibt offen
-- (fn_resume_recurring_chain). Ein Trigger statt der schreibenden fn: Viele setzen den Status, eine vergessene fiele still aus.
-- Kein Nachtrag fuer schon pausierte Zeilen (NULL = unbekannt). Der Split erbt das Feld mit dem Status.
ALTER TABLE finance.recurring_payments ADD COLUMN IF NOT EXISTS paused_since date;
COMMENT ON COLUMN finance.recurring_payments.paused_since IS
    'Tag, an dem die Zeile pausiert wurde (Stempel, Ausnahme c der Regel "keine ableitbaren Spalten"); NULL = nicht pausiert oder vor diesem Feld pausiert. Setzt nur trg_finance_recurring_paused_since.';
CREATE OR REPLACE FUNCTION finance.trg_recurring_paused_since()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'active' THEN
        NEW.paused_since := NULL;
    ELSIF NEW.status = 'paused' AND OLD.status <> 'paused' THEN
        NEW.paused_since := core.fn_today();
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_finance_recurring_paused_since ON finance.recurring_payments;
CREATE TRIGGER trg_finance_recurring_paused_since
    BEFORE UPDATE OF status ON finance.recurring_payments
    FOR EACH ROW EXECUTE FUNCTION finance.trg_recurring_paused_since();

-- (b) entity <-> recurring_payment Exklusivitaet: eine recurring_payment darf je Tabelle nur EINER
--     Entitaet gehoeren (Partial-UNIQUE; verhindert die wahrscheinlichste Fehlanlage = doppelte Verknuepfung).
--     (Cross-Table-Exklusivitaet via Trigger bewusst nicht — MVCC-Races; siehe Integritaets-Konventionen.)
CREATE UNIQUE INDEX IF NOT EXISTS finance_insurances_rp_uq
    ON finance.insurances (recurring_payment_id) WHERE recurring_payment_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS finance_loans_rp_uq
    ON finance.loans (recurring_payment_id) WHERE recurring_payment_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS finance_pension_rp_uq
    ON finance.pension (recurring_payment_id) WHERE recurring_payment_id IS NOT NULL;
-- Hoechstens EINE aktive gesetzliche Rente je Person (NULL = Haushalt zaehlt als eine).
CREATE UNIQUE INDEX IF NOT EXISTS finance_pension_statutory_uq
    ON finance.pension (owner_person_id) NULLS NOT DISTINCT WHERE pension_type = 'statutory' AND status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS finance_savings_goals_rp_uq
    ON finance.savings_goals (recurring_payment_id) WHERE recurring_payment_id IS NOT NULL;
-- Hoechstens EINE aktive Instandhaltungsruecklage je Immobilie (fn_create/set_savings_goal lehnen vorher freundlich ab).
CREATE UNIQUE INDEX IF NOT EXISTS finance_savings_goals_reserve_uq
    ON finance.savings_goals (real_estate_id) WHERE real_estate_id IS NOT NULL AND status = 'active';
-- Hoechstens EINE aktive Notreserve im Haushalt (fn_create/set_savings_goal lehnen vorher freundlich ab, code reserve_exists).
CREATE UNIQUE INDEX IF NOT EXISTS finance_savings_goals_emergency_uq
    ON finance.savings_goals (kind) WHERE kind = 'emergency_reserve' AND status = 'active';
-- Die Art einer Ruecklage ist fest; einziger Wechsel: ein Sparziel wird zur Notreserve umgewidmet (bestehender
-- Notgroschen als Sparziel -> kein doppelt zugeordnetes Geld). fn_set_savings_goal prueft vorher freundlich.
CREATE OR REPLACE FUNCTION finance.trg_savings_goal_kind_fixed()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.kind IS DISTINCT FROM OLD.kind AND NOT (OLD.kind = 'goal' AND NEW.kind = 'emergency_reserve') THEN
        RAISE EXCEPTION 'The kind of savings goal % cannot change from % to %.', OLD.id, OLD.kind, NEW.kind;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_savings_goal_kind_fixed ON finance.savings_goals;
CREATE TRIGGER trg_savings_goal_kind_fixed BEFORE UPDATE OF kind ON finance.savings_goals
    FOR EACH ROW EXECUTE FUNCTION finance.trg_savings_goal_kind_fixed();
CREATE UNIQUE INDEX IF NOT EXISTS finance_savings_plans_rp_uq
    ON finance.savings_plans (recurring_payment_id) WHERE recurring_payment_id IS NOT NULL;

-- (b2) Doppelbuchungs-Riegel: struktureller Backstop gegen das TOCTOU-Race der
--     EXISTS-vor-INSERT-Idempotenz (zwei async Bucher: Folge-Tag-Cron vs. Agent-Override). Die Buchungs-fns
--     behalten den freundlichen EXISTS-Guard + ON CONFLICT DO NOTHING (Race verloren -> {ok:false}); DIESE
--     partiellen UNIQUE-Indizes sind das Gesetz (Muster (b) oben + die Skip-fns ON CONFLICT). Cross-row-
--     Invariante ueber Constraint, nicht Gate-Trigger (MVCC-Race, s. Integritaets-Konventionen).
--   RECURRING: 3-spaltig (rp_id, recurring_due_date, account_id) — ein interner Transfer bucht ZWEI Beine mit
--     identischem (rp_id, due), unterschieden nur durch account_id (Soll v_from / Haben v_to); ein 2-spaltiger Index
--     braeche jeden Transfer. Deckt recurring_occurrence + recurring_transfer + Kreditrate + Sparplan-Kauf. Keyt auf
--     die Faelligkeit, nicht aufs Buchungsdatum.
CREATE UNIQUE INDEX IF NOT EXISTS finance_transactions_recurring_due_uq
    ON finance.transactions (recurring_payment_id, recurring_due_date, account_id)
    WHERE recurring_payment_id IS NOT NULL;
--   INTEREST: (account_id, period_end) nur fuer Scheduler-Zins-Tx (period_end NOT NULL); generische Zins-
--     einnahmen via fn_book_transaction tragen period_end NULL und bleiben ausserhalb des Arbiters (bookbar).
CREATE UNIQUE INDEX IF NOT EXISTS finance_transactions_interest_occurrence_uq
    ON finance.transactions (account_id, interest_period_end)
    WHERE category = 'interest' AND interest_period_end IS NOT NULL;

-- (c) Void-Audit: Hard-DELETE einer Buchung haelt das geloeschte Payload als JSONB fest (in derselben
--     Transaktion von fn_void_transaction geschrieben). Kein voller immutable Ledger (bewusstes Nicht-Ziel).
--     Kein FK (die Tx ist danach weg).
CREATE TABLE IF NOT EXISTS finance.transaction_audit (
    id             serial PRIMARY KEY,           -- SERIAL = konsistent mit dem uebrigen Schema (IDENTITY ist die Forward-Konvention)
    transaction_id int NOT NULL,                 -- urspruengliche transactions.id (kein FK, Zeile geloescht)
    payload        jsonb NOT NULL,               -- vollstaendige geloeschte Zeile (to_jsonb)
    voided_at      timestamptz NOT NULL DEFAULT now()
);
-- Broker-CSV: warum geloescht. NULL = normales Void (Fehlbuchung); 'replaced_by_lots' = eine
-- Bestandsuebernahme wurde durch die echten Einzelkaeufe aus dem Broker-Export ersetzt (fn_replace_takeover_with_lots),
-- replaced_by_group = deren group_id (Provenienz-Stempel, kein FK: die Gruppe ist eine UUID ohne eigene Tabelle).
ALTER TABLE finance.transaction_audit ADD COLUMN IF NOT EXISTS reason text;
ALTER TABLE finance.transaction_audit ADD COLUMN IF NOT EXISTS replaced_by_group uuid;
DO $$ BEGIN
    ALTER TABLE finance.transaction_audit ADD CONSTRAINT finance_transaction_audit_reason_chk
        CHECK ((reason IS NULL AND replaced_by_group IS NULL)
            OR (reason = 'replaced_by_lots' AND replaced_by_group IS NOT NULL));
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ============================================================
-- ONBOARDING-FORTSCHRITT — paket-besessene Daten
--   Homogenes Muster zur Core-Referenzform agent.guide_onboarding_state (gleiche Spalten): je
--   Sektion ein Tri-State ('unknown'/'completed'/'skipped' als text+CHECK — kein geteilter
--   Cross-Schema-ENUM). Finance besitzt seine Sektionen (geseedet von
--   seed_data.sh aus packages/finance/onboarding/sections.json — kein Seed hier, die Tabelle
--   bleibt im Init leer). Gelesen/geschrieben ueber die Core-Schnittstelle core.fn_onboarding_status
--   / core.fn_set_onboarding_section (paket-schluessel-parametrisiert): finance_rw schreibt
--   direkt (eigenes Schema, INVOKER), finance_ro liest ueber die publizierte SECURITY-DEFINER-fn.
-- ============================================================
CREATE TABLE IF NOT EXISTS finance.onboarding_state (
    section_key text PRIMARY KEY,
    ord         int  NOT NULL,
    label       text NOT NULL,
    status      text NOT NULL DEFAULT 'unknown' CHECK (status IN ('unknown', 'completed', 'skipped')),
    updated_at  timestamptz NOT NULL DEFAULT now()
);
-- Nachfassen: Zeitpunkt der letzten Status-Aenderung, gesetzt nur von core.fn_set_onboarding_section
-- (Konvention jedes <pkg>.onboarding_state, s. agent.guide_init.sql).
ALTER TABLE finance.onboarding_state ADD COLUMN IF NOT EXISTS status_changed_at timestamptz NOT NULL DEFAULT now();

DROP TRIGGER IF EXISTS trg_onboarding_state_touch ON finance.onboarding_state;
CREATE TRIGGER trg_onboarding_state_touch BEFORE UPDATE ON finance.onboarding_state
    FOR EACH ROW EXECUTE FUNCTION finance.touch_updated_at();

-- ============================================================
-- INDEXES
-- ============================================================

CREATE INDEX IF NOT EXISTS idx_transactions_account_date
    ON finance.transactions (account_id, transaction_date);

CREATE INDEX IF NOT EXISTS idx_transactions_recurring
    ON finance.transactions (recurring_payment_id)
    WHERE recurring_payment_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_transactions_holding
    ON finance.transactions (holding_id)
    WHERE holding_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_recurring_payments_account_validity
    ON finance.recurring_payments (account_id, valid_from, valid_to);

CREATE INDEX IF NOT EXISTS idx_interest_rates_account_validity
    ON finance.account_interest_rates (account_id, valid_from);

CREATE INDEX IF NOT EXISTS idx_depot_holdings_account
    ON finance.depot_holdings (account_id);

-- Die Reserve-Journal-Indizes liegen inline an der savings_goal_reserve_entries-CREATE TABLE (goal_idx + account_idx).

CREATE INDEX IF NOT EXISTS idx_savings_plans_depot
    ON finance.savings_plans (depot_id);

CREATE INDEX IF NOT EXISTS idx_savings_plans_rp
    ON finance.savings_plans (recurring_payment_id);

-- ============================================================
-- TRIGGER: Initialize balance row when account is created
-- ============================================================

CREATE OR REPLACE FUNCTION finance.init_finance_balance()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO finance.account_balances (account_id, balance, updated_at)
    VALUES (NEW.id, 0, NOW())
    ON CONFLICT DO NOTHING;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_account_balance_init ON finance.accounts;
CREATE TRIGGER trg_finance_account_balance_init
    AFTER INSERT ON finance.accounts
    FOR EACH ROW EXECUTE FUNCTION finance.init_finance_balance();

-- ============================================================
-- TRIGGER: Auto-update balance after any transaction change
-- Uses full SUM recalculation for consistency (no drift on corrections).
-- On UPDATE with changed account_id, recalculates both old and new account.
-- Die Saldo-Zeile wird zuerst gesperrt (FOR UPDATE), dann summiert; summierte man vor dem Lock, rechneten zwei
-- parallele Buchungen (Cron || Chat) je ohne die andere und der zweite Upsert ueberschriebe den Saldo (Lost Update).
-- In READ COMMITTED nimmt jede Anweisung einer plpgsql-Funktion
-- einen neuen Snapshot -> die Summe nach dem Warten auf die Sperre sieht die committete Parallel-Buchung.
-- Deadlocks (zwei gegenlaeufige Transfers sperren A,B bzw. B,A) sind moeglich, ein lauter
-- Abbruch mit Rollback, kein stiller Fehler -> bewusst akzeptiert.
-- ============================================================

CREATE OR REPLACE FUNCTION finance.update_finance_balance()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_account_id INT;
BEGIN
    v_account_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.account_id ELSE NEW.account_id END;

    -- Zeile sicherstellen (Altkonto ohne Saldo-Zeile), sperren, dann summieren.
    INSERT INTO finance.account_balances (account_id, balance, updated_at)
    VALUES (v_account_id, 0, NOW())
    ON CONFLICT (account_id) DO NOTHING;
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_account_id FOR UPDATE;
    UPDATE finance.account_balances
    SET balance    = (SELECT COALESCE(SUM(amount), 0) FROM finance.transactions WHERE account_id = v_account_id),
        updated_at = NOW()
    WHERE account_id = v_account_id;

    -- If account_id changed on UPDATE, recalculate the old account too (gleiches Sperren-dann-Summieren)
    IF TG_OP = 'UPDATE' AND OLD.account_id <> NEW.account_id THEN
        PERFORM 1 FROM finance.account_balances WHERE account_id = OLD.account_id FOR UPDATE;
        UPDATE finance.account_balances
        SET balance    = (SELECT COALESCE(SUM(amount), 0) FROM finance.transactions WHERE account_id = OLD.account_id),
            updated_at = NOW()
        WHERE account_id = OLD.account_id;
    END IF;

    -- Reserve-Breach-Latch re-armen, sobald das Konto wieder >= der fuer Sparziele reservierten
    -- Linie liegt. account_reserve_status liest den soeben ge-upserteten Saldo (oben) -> konsistent in
    -- derselben Transaktion; .breach ist false, wenn balance>=reserved oder reserved=0. Der Trigger feuert auf
    -- allen Tx-Schreibpfaden (auch Zins/Dividende/Kreditrate) -> der Re-Arm ist pfad-unabhaengig (deshalb hier
    -- und nicht in den 2 Fold-fns). Nur das primaere Konto; der OLD.account_id-Zweig (Tx-Konto-Wechsel) bleibt
    -- unbehandelt, weil keine fn eine Tx zwischen Konten verschiebt.
    -- core.fn_notify_resolve ist No-op ohne Latch-Zeile (Erholung ohne je gefeuerten Breach).
    IF NOT COALESCE((SELECT s.breach FROM finance.account_reserve_status s WHERE s.account_id = v_account_id), false) THEN
        PERFORM core.fn_notify_resolve('finance', 'reserve_breach:' || v_account_id);
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_balance_update ON finance.transactions;
CREATE TRIGGER trg_finance_balance_update
    AFTER INSERT OR UPDATE OR DELETE ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.update_finance_balance();

-- ============================================================
-- TRIGGER: Reject transactions on closed accounts
-- Hard guard so the agent cannot accidentally book against a
-- closed account. Raised as exception with the account id.
-- ============================================================

CREATE OR REPLACE FUNCTION finance.reject_closed_account_txn()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT status FROM finance.accounts WHERE id = NEW.account_id) = 'closed' THEN
        RAISE EXCEPTION 'Account % is closed — no new transactions allowed', NEW.account_id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_reject_closed_account ON finance.transactions;
CREATE TRIGGER trg_finance_reject_closed_account
    BEFORE INSERT ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.reject_closed_account_txn();

-- ============================================================
-- TRIGGER: Kontotyp-Backstop
-- Ein Depot-Konto traegt nie eine Buchung (Kauf/Verkauf/Dividende laufen ueber das Verrechnungskonto; eine Buchung
-- auf dem Depot verschwaende still aus dem Vermoegen). Ein Kreditkonto bucht nur mit loan_id (Kredit-Tools) — sonst
-- entstuende eine Restschuld ohne Kredit. Die fn-Guards (finance.fn_bookable_account_reason) liefern vorher das
-- freundliche {ok:false}; dieser Trigger faengt jeden anderen Schreibpfad. Sicher als BEFORE-INSERT-Trigger, weil
-- account_type immutable ist (kein UPDATE-Pfad/Multi-Row/MVCC; Muster reject_interest_rate_ineligible_type).
-- ============================================================

CREATE OR REPLACE FUNCTION finance.reject_account_type_txn()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_type finance.account_type;
BEGIN
    SELECT account_type INTO v_type FROM finance.accounts WHERE id = NEW.account_id;
    IF v_type IN ('stocks_depot', 'crypto_depot') THEN
        RAISE EXCEPTION 'Account % is a depot account — transactions belong on its settlement account.', NEW.account_id;
    END IF;
    IF v_type = 'loan' AND NEW.loan_id IS NULL THEN
        RAISE EXCEPTION 'Account % is a loan account — transactions there need a loan_id (loan tools only).', NEW.account_id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_reject_account_type_txn ON finance.transactions;
CREATE TRIGGER trg_finance_reject_account_type_txn
    BEFORE INSERT ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.reject_account_type_txn();

-- ============================================================
-- TRIGGER: Reject interest-rate rows on non-interest-bearing account types
-- Backstop: nur zins-faehige Kontotypen (Allowlist: finance.fn_interest_eligible_account_type) duerfen eine
-- account_interest_rates-Zeile tragen. Die fn-Guards in
-- fn_set_account_interest / fn_book_interest_occurrence liefern die freundliche {ok:false}-Meldung VOR
-- diesem Trigger; der Trigger faengt jeden Nicht-fn-Schreibpfad (inkl. fn_create_account, das kein
-- ok-Feld hat). Sicher als reiner BEFORE-INSERT-Trigger, weil account_type immutable ist (fn_set_account
-- aendert ihn nie) -> kein UPDATE-Pfad/Multi-Row/MVCC. fn_interest_eligible_account_type ist weiter oben im
-- SELBEN Init definiert (nicht R__) -> existiert bei CREATE TRIGGER bereits; genau dieser Init-Verweis
-- erzwingt ihre Init-Platzierung (eine R__-fn waere hier noch nicht da). Die Trigger-fn selbst ist plpgsql.
-- ============================================================

CREATE OR REPLACE FUNCTION finance.reject_interest_rate_ineligible_type()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT finance.fn_interest_eligible_account_type(
            (SELECT account_type FROM finance.accounts WHERE id = NEW.account_id)) THEN
        RAISE EXCEPTION 'Interest rates apply only to cash, fixed-deposit and P2P accounts (account % is not eligible).', NEW.account_id;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_reject_interest_rate_ineligible ON finance.account_interest_rates;
CREATE TRIGGER trg_finance_reject_interest_rate_ineligible
    BEFORE INSERT ON finance.account_interest_rates
    FOR EACH ROW EXECUTE FUNCTION finance.reject_interest_rate_ineligible_type();

-- ============================================================
-- TRIGGER: Keep depot_holdings.shares in sync with transactions
-- Source of truth = SUM(transactions.shares WHERE holding_id = X).
-- The agent never writes depot_holdings.shares directly.
-- Fires on INSERT/UPDATE/DELETE; handles holding_id changes on UPDATE.
-- Sperren-dann-Rechnen wie update_finance_balance: das UPDATE rechnet sonst mit dem Snapshot vor dem Warten auf die
-- Zeilensperre (zwei parallele Buchungen derselben Position -> Lost Update). PERFORM ... FOR UPDATE zuerst, das folgende
-- UPDATE nimmt in READ COMMITTED einen neuen Snapshot (test_holding_trigger_lock.sql).
-- ============================================================

CREATE OR REPLACE FUNCTION finance.update_holding_shares()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_holding_id INT;
BEGIN
    v_holding_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.holding_id ELSE NEW.holding_id END;

    IF v_holding_id IS NOT NULL THEN
        PERFORM 1 FROM finance.depot_holdings WHERE id = v_holding_id FOR UPDATE;
        UPDATE finance.depot_holdings
        SET shares = (
                SELECT COALESCE(SUM(shares), 0)
                FROM finance.transactions
                WHERE holding_id = v_holding_id
                  AND shares IS NOT NULL
            ),
            updated_at = NOW()
        WHERE id = v_holding_id;
    END IF;

    -- If holding_id changed on UPDATE, recompute the old holding as well
    IF TG_OP = 'UPDATE' AND OLD.holding_id IS DISTINCT FROM NEW.holding_id AND OLD.holding_id IS NOT NULL THEN
        PERFORM 1 FROM finance.depot_holdings WHERE id = OLD.holding_id FOR UPDATE;
        UPDATE finance.depot_holdings
        SET shares = (
                SELECT COALESCE(SUM(shares), 0)
                FROM finance.transactions
                WHERE holding_id = OLD.holding_id
                  AND shares IS NOT NULL
            ),
            updated_at = NOW()
        WHERE id = OLD.holding_id;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_update_holding_shares ON finance.transactions;
CREATE TRIGGER trg_finance_update_holding_shares
    AFTER INSERT OR UPDATE OR DELETE ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.update_holding_shares();

-- ============================================================
-- FUNCTION: fn_holding_avg_cost — gleitender Durchschnittskaufpreis (Durchschnittskostenmethode)
--   EINE Formel-Adresse fuer Trigger + Backfill (Inline-Baseline, weil trigger-gekoppelt). Replay der
--   buy/sell-Zeilen einer Holding chronologisch (transaction_date, id):
--     buy : Kosten += |amount| (Order-Gebuehr ist in amount gefaltet -> Teil der Kostenbasis), Stueck += shares
--     sell: Kosten anteilig reduzieren (Durchschnitt bleibt gleich; Sell-Gebuehren beruehren ihn nie)
--   Bestand <= 0 (Vollverkauf, rueckdatierter Verkauf, Void eines Kaufs aus der Mitte) -> Kostenbasis auf 0;
--   ein Nachkauf startet neu (10@100, -5, +5@200 ergibt 150, nicht 133.33 aus allen Kaeufen aller Zeiten).
--   Nie Division durch <= 0. Bei Bestand 0 bleibt der letzte
--   Durchschnitt sichtbar; NULL nur, wenn die Holding nie einen Kauf hatte. Intern volle Genauigkeit,
--   gerundet wird nur das Ergebnis (8 Stellen = Spaltenpraezision numeric(20,8)).
--   Kostenbasis je Kauf: Bestandsuebernahme mit unit_price -> shares x unit_price + order_fee (der genannte
--   Einstand, ungerundet; Betrag/Stueck waere der Einstand mit Rundungsrest); sonst
--   |amount| = der abgebuchte Cent-Betrag inkl. Gebuehr (Broker-Konvention).
--   corporate_action (Split, wertlos ausgebucht): die Stuecke aendern sich, das bezahlte Geld bleibt; ohne Bestand danach faellt es
--   weg. Am selben Tag vor Kauf und Verkauf (die zaehlen schon in neuen Stuecken). Wertlos ausgebucht nimmt auch weg, was an diesem Tag
--   dazukam: Was der Bestand davor nicht hergibt (v_off), geht vom Kauf desselben Tages ab.
--   reward (Staking-Ertrag) zaehlt wie ein Kauf mit Kosten 0: der Durchschnitt sinkt, eine Position nur aus
--   Ertraegen hat Einstand 0 (Bewertung zum Marktwert bei Zufluss ist bewusst nicht umgesetzt, keine Steuerrechnung).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_holding_avg_cost(p_holding_id int)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_tx     RECORD;
    v_shares NUMERIC := 0;
    v_cost   NUMERIC := 0;
    v_avg    NUMERIC;
    v_off    NUMERIC := 0;
BEGIN
    FOR v_tx IN
        SELECT category::text AS category, shares,
               CASE WHEN category::text = 'reward' THEN 0
                    WHEN unit_price IS NOT NULL THEN shares * unit_price + COALESCE(order_fee, 0)
                    ELSE abs(amount) END AS cost
        FROM finance.transactions
        WHERE holding_id = p_holding_id
          AND category::text IN ('buy', 'sell', 'reward', 'corporate_action')
          AND shares IS NOT NULL
        ORDER BY transaction_date, (category::text = 'corporate_action') DESC, id
    LOOP
        IF v_tx.category = 'corporate_action' THEN
            v_shares := v_shares + v_tx.shares;
            IF v_shares > 0 THEN
                v_avg := v_cost / v_shares;
            ELSE
                v_off    := -v_shares;
                v_shares := 0;
                v_cost   := 0;
            END IF;
        ELSIF v_off > 0 THEN
            v_off := v_off - v_tx.shares;   -- Kauf oder Verkauf am Tag der Ausbuchung: schon mit ausgebucht
        ELSIF v_tx.category IN ('buy', 'reward') THEN
            IF v_shares <= 0 THEN
                v_shares := 0;
                v_cost   := 0;
            END IF;
            v_shares := v_shares + v_tx.shares;
            v_cost   := v_cost + v_tx.cost;
            v_avg    := v_cost / v_shares;
        ELSE
            IF v_shares + v_tx.shares <= 0 THEN
                v_cost := 0;
            ELSE
                v_cost := v_cost * (v_shares + v_tx.shares) / v_shares;
            END IF;
            v_shares := v_shares + v_tx.shares;   -- sell-shares sind negativ
        END IF;
    END LOOP;
    RETURN ROUND(v_avg, 8);
END;
$$;

-- ============================================================
-- TRIGGER: Keep depot_holdings.average_purchase_price in sync
-- Gleitender Durchschnitt via finance.fn_holding_avg_cost (s. dort). Der Agent schreibt
-- average_purchase_price nie direkt. Mirrors the shares trigger (INSERT/UPDATE/DELETE + holding_id changes),
-- inkl. Sperren-dann-Rechnen.
-- ============================================================

CREATE OR REPLACE FUNCTION finance.update_holding_avg_price()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_holding_id INT;
BEGIN
    v_holding_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.holding_id ELSE NEW.holding_id END;

    IF v_holding_id IS NOT NULL THEN
        PERFORM 1 FROM finance.depot_holdings WHERE id = v_holding_id FOR UPDATE;
        UPDATE finance.depot_holdings
        SET average_purchase_price = finance.fn_holding_avg_cost(v_holding_id),
            updated_at = NOW()
        WHERE id = v_holding_id;
    END IF;

    -- If holding_id changed on UPDATE, recompute the old holding as well
    IF TG_OP = 'UPDATE' AND OLD.holding_id IS DISTINCT FROM NEW.holding_id AND OLD.holding_id IS NOT NULL THEN
        PERFORM 1 FROM finance.depot_holdings WHERE id = OLD.holding_id FOR UPDATE;
        UPDATE finance.depot_holdings
        SET average_purchase_price = finance.fn_holding_avg_cost(OLD.holding_id),
            updated_at = NOW()
        WHERE id = OLD.holding_id;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_finance_update_holding_avg_price ON finance.transactions;
CREATE TRIGGER trg_finance_update_holding_avg_price
    AFTER INSERT OR UPDATE OR DELETE ON finance.transactions
    FOR EACH ROW EXECUTE FUNCTION finance.update_holding_avg_price();

-- Backfill: average_purchase_price aller Holdings mit Transaktionen per gleitendem Durchschnitt neu
-- rechnen (korrigiert Bestandswerte einer Buy-only-Formel nach Nachkauf). Idempotent; nur
-- Zeilen, deren Wert abweicht (kein Leer-UPDATE je Apply).
UPDATE finance.depot_holdings h
SET average_purchase_price = finance.fn_holding_avg_cost(h.id)
WHERE EXISTS (SELECT 1 FROM finance.transactions t WHERE t.holding_id = h.id)
  AND h.average_purchase_price IS DISTINCT FROM finance.fn_holding_avg_cost(h.id);

-- ============================================================
-- FUNCTION: fn_fx_eur_row — die eine Kurs-Suche (EUR-quotierte Zeile einer Waehrung zum Stichtag)
-- Juengster Kurs mit as_of <= Stichtag, sonst der AELTESTE danach (zeitlich naechster; vor dem ersten Kurs der
-- frueheste statt des neuesten, Muster Odoo). Keine Altersgrenze: das Alter meldet fn_fx_feed_gap/der Berater, wer
-- eine Grenze braucht (Waechter), prueft as_of selbst. Zwei LIMIT-1-Teilabfragen statt ORDER BY (as_of <= x) DESC,
-- damit beide als Index-Zugriff ueber idx_fx_rates_lookup laufen (die Tabelle waechst um alle Feed-Waehrungen je Tag).
-- Rueckgabe: (rate = Einheiten der Waehrung je 1 EUR, as_of der gefundenen Zeile); EUR -> (1, NULL), ohne jede
-- Zeile -> keine Zeile. Nutzer u. a.: fn_to_eur_unrounded (Betrag), fn_fx_rate (Paar samt Datum), fn_fx_rate_map
-- (Plausi-Karte), fn_app_fx_footer, fn_monitor_acquire_fx_rate.
-- Inline-Baseline VOR fn_to_eur_unrounded (deren sql-Body ruft sie).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_fx_eur_row(
    p_currency char(3),
    p_as_of    date DEFAULT current_date
) RETURNS TABLE (rate numeric, as_of date) LANGUAGE sql STABLE AS $$
    SELECT 1::numeric, NULL::date WHERE p_currency = 'EUR'
    UNION ALL
    SELECT x.rate, x.as_of
    FROM (
        (SELECT r.rate, r.as_of, 0 AS prio
         FROM finance.fx_rates r
         WHERE r.quote_currency = p_currency AND r.base_currency = 'EUR' AND r.as_of <= p_as_of
         ORDER BY r.as_of DESC
         LIMIT 1)
        UNION ALL
        (SELECT r.rate, r.as_of, 1 AS prio
         FROM finance.fx_rates r
         WHERE r.quote_currency = p_currency AND r.base_currency = 'EUR' AND r.as_of > p_as_of
         ORDER BY r.as_of ASC
         LIMIT 1)
        ORDER BY prio
        LIMIT 1
    ) x
    WHERE p_currency <> 'EUR';
$$;

-- ============================================================
-- FUNCTION: fn_to_eur_unrounded — wie fn_to_eur, aber ohne Cent-Rundung
-- Fuer Einheitswerte: Stueckpreis in Fremdwaehrung -> EUR (fn_statement_prepare), Puffer-Umrechnung
-- (fn_account_outlook ueber fn_config_eur_in_currency), EUR-Zwischenwert einer Waehrungs-Ueberweisung
-- (fn_book_recurring_transfer, rundet
-- danach EINMAL). Kurs aus fn_fx_eur_row (EINE Kurs-Suche; fn_to_eur rundet nur dieses Ergebnis).
-- EUR -> unveraendert; fehlt jeder Kurs -> NULL. Inline-Baseline VOR fn_to_eur (deren sql-Body ruft sie).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_to_eur_unrounded(
    p_amount   numeric,
    p_currency char(3),
    p_as_of    date DEFAULT current_date
) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN p_amount IS NULL   THEN NULL
        WHEN p_currency = 'EUR' THEN p_amount
        ELSE p_amount / NULLIF((SELECT r.rate FROM finance.fn_fx_eur_row(p_currency, p_as_of) r), 0)
    END;
$$;

-- ============================================================
-- FUNCTION: fn_to_eur — Multi-Waehrungs-Konversion in die Reporting-Basis EUR
-- Konvertiert einen Betrag aus seiner Native-Waehrung nach EUR ueber finance.fx_rates.
-- EUR -> unveraendert; sonst betrag / (EZB-Kurs base=EUR/quote=ccy), auf Cent gerundet. Kurs-Suche: fn_fx_eur_row
-- (juengster <= Stichtag, sonst der zeitlich naechste danach). Fehlt jeder Kurs -> NULL.
-- STABLE (liest Tabelle) -> in Views nutzbar, nicht in GENERATED-Spalten. Hier inline-Baseline
-- (keine R__-Repeatable), weil die Roll-up-Views (packages/finance/db/migrations/R__finance_views.sql) sie
-- referenzieren -> der Baseline-Helfer muss vor der R__-Phase existieren.
-- Cent-Rundung nur fuer Betraege: Einheitswerte (Stueckpreis, "1 Einheit in EUR") rechnen mit
-- fn_to_eur_unrounded (darueber) — sonst wird ein Kurs von 0.20 USD zu 0.19 EUR und 1 CLP zu 0.00 EUR.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_to_eur(
    p_amount   numeric,
    p_currency char(3),
    p_as_of    date DEFAULT current_date
) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN p_amount IS NULL   THEN NULL
        WHEN p_currency = 'EUR' THEN p_amount
        ELSE ROUND(finance.fn_to_eur_unrounded(p_amount, p_currency, p_as_of), 2)
    END;
$$;

-- ============================================================
-- KURS-FEED-HELFER -- im Init, weil depot_holdings_overview (R__finance_views, laeuft alphabetisch vor allen
-- R__fn_*) fn_price_status beim CREATE VIEW braucht; fn_feed_symbol rufen nur R__-fns und der Kurs-Cron.
--   fn_feed_symbol(isin, symbol, provider_symbol): das bei Yahoo angefragte Symbol. Aktie/ETF (ISIN vorhanden) =
--     COALESCE(provider_symbol, symbol); Krypto (ISIN NULL) = COALESCE(provider_symbol, symbol||'-EUR') (Yahoos
--     TICKER-FIAT). EINE Adresse fuer den Kurs-Cron (Get held symbols) und die Kurs-Status-Anzeige.
--   fn_price_status(as_of): 'missing' (nie ein Kurs) | 'stale' (juengster Kurs aelter als
--     core.advisor.price_stale_days, Default 7, Vergleich '>') | 'ok'. EINE Regel fuer depot_holdings_overview,
--     fn_holding_price_status, fn_advisor_review. as_of ist das ABRUF-Datum (fn_upsert_market_prices) -> ein
--     Wochenende macht nie stale; ein eingefrorener Kurs eines vom Handel genommenen Papiers bleibt 'ok' (bekannte
--     Grenze).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_feed_symbol(p_isin text, p_symbol text, p_provider_symbol text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN NULLIF(p_isin, '') IS NOT NULL
                THEN COALESCE(NULLIF(p_provider_symbol, ''), p_symbol)
                ELSE COALESCE(NULLIF(p_provider_symbol, ''), p_symbol || '-EUR')
           END;
$$;

-- fn_manual_rate_source (READ, IMMUTABLE) -- Kennung eines vom Nutzer genannten Kurses in fx_rates.source und
--   market_prices.source (fn_set_manual_fx_rate, fn_set_manual_price). Bewusst nicht 'manual': das ist der Spalten-Standard
--   von fx_rates und steht auch an Bestandszeilen ohne Quelle, die weiter der Feed-Regel folgen.
CREATE OR REPLACE FUNCTION finance.fn_manual_rate_source()
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'user'::text $$;

-- fn_price_status(as_of, source): wie oben; ein Hand-Kurs (source = fn_manual_rate_source()) wird erst nach
--   finance.manual_rate_stale_days stale, weil ihn niemand taeglich erneuert. Die Ein-Argument-Form gilt fuer Feed-Kurse.
-- plpgsql (late-bound): core.fn_config_require ist eine core-R__ -> beim Init-Apply nicht zwingend schon da.
CREATE OR REPLACE FUNCTION finance.fn_price_status(p_as_of date, p_source text)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days NUMERIC;
BEGIN
    IF p_as_of IS NULL THEN
        RETURN 'missing';
    END IF;
    -- Eigene Variable: plpgsql beendet die IF-Bedingung am ersten THEN, auch an dem eines CASE.
    v_days := CASE WHEN p_source = finance.fn_manual_rate_source()
                   THEN core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::numeric
                   ELSE core.fn_config_require('core', 'advisor', 'price_stale_days')::numeric END;
    IF (current_date - p_as_of) > v_days THEN
        RETURN 'stale';
    END IF;
    RETURN 'ok';
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_price_status(p_as_of date)
RETURNS text LANGUAGE sql STABLE AS $$ SELECT finance.fn_price_status(p_as_of, NULL::text) $$;

-- ============================================================
-- fn_holding_prices (READ) -- der Kurs je Position, die eine Adresse fuer Anzeige und Summen
--   Im Init, weil R__finance_views vor allen R__fn_* laeuft.
--   Ein Kurs von vor einem Split passt nicht zu den neuen Stuecken. Danach zaehlt nur ein Kurs, der zu ihnen gehoert (fn_split_price_side).
--   price/price_currency/as_of/source = dieser Kurs, sonst NULL. status = fn_price_status, dazu 'pending' ("Kurs folgt"): Split
--   gebucht, noch kein sicherer neuer Kurs, hoechstens finance.split_price_wait_days her; danach 'missing'.
--   Steht der Split nur in einem anderen Depot (fn_split_unrecorded), sind die Stuecke hier noch alte: kein Kurs, auch keiner von Hand,
--   bis er auch hier steht (Grund und Ausweg: fn_split_missing). Das gilt, solange einer fehlt, auch wenn ein juengerer schon da steht.
--   sum_price/sum_currency = Kurs fuer Summen (Vermoegen, Depotwert, Rendite): ohne neuen Kurs der letzte von vor dem Split, auf die
--   neuen Stuecke umgelegt. Ein Split aendert den Wert nicht, sonst fiele die Position im Gesamtvermoegen auf den Einstand. Ist offen,
--   zu welchen Stuecken er gehoert, entscheidet der Einstand.
--   Eingabe: p_as_of (NULL = heute) = Stichtag fuer Kurse und Massnahmen. Je Position genau eine Zeile (auch ohne Bestand).
--   Tests: tests/db/finance/test_corporate_action_prices.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_holding_prices(p_as_of date DEFAULT NULL)
RETURNS TABLE (holding_id int, price numeric, price_currency text, as_of date, source text, status text,
               sum_price numeric, sum_currency text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_day   date := COALESCE(p_as_of, 'infinity'::date);
    v_now   date := LEAST(p_as_of, core.fn_today());
    v_wait  int  := core.fn_config_require('finance', 'finance', 'split_price_wait_days')::int;
BEGIN
    RETURN QUERY
    SELECT h.id, lp.price, lp.currency::text, lp.as_of, lp.source::text,
           CASE WHEN lp.price IS NULL AND s.last_day >= v_now - v_wait THEN 'pending'
                ELSE finance.fn_price_status(lp.as_of, lp.source::text) END,
           COALESCE(lp.price, op.price), COALESCE(lp.currency, op.currency)::text
    FROM finance.depot_holdings h
    LEFT JOIN LATERAL (   -- der letzte Split, oder der aelteste, der hier fehlt; f = Kurs danach : davor
        SELECT x.last_day, x.booked_at, x.f, x.other
        FROM (SELECT c.action_date AS last_day, c.created_at AS booked_at, c.ratio_old / c.ratio_new AS f, false AS other
              FROM finance.corporate_actions c
              WHERE c.holding_id = h.id AND c.kind <> 'spin_off' AND c.ratio_new <> c.ratio_old AND c.action_date <= v_day
              UNION ALL
              SELECT c.action_date, c.created_at, c.ratio_old / c.ratio_new, true
              FROM finance.fn_split_unrecorded(h.id) u JOIN finance.corporate_actions c ON c.transaction_id = u.transaction_id
              WHERE u.old_units AND c.ratio_new <> c.ratio_old AND c.action_date <= v_day) x
        ORDER BY x.other DESC, CASE WHEN x.other THEN x.last_day END, x.last_day DESC LIMIT 1
    ) s ON true
    LEFT JOIN LATERAL (   -- Vergleichskurs: der letzte sicher alte, sonst der erste bekannte
        SELECT mp.price, mp.currency, COALESCE(mp.traded_on, mp.as_of) < s.last_day - v_wait AS sure
        FROM finance.market_prices mp
        WHERE s.last_day IS NOT NULL AND mp.symbol = h.symbol AND mp.as_of <= v_day
        ORDER BY (COALESCE(mp.traded_on, mp.as_of) < s.last_day - v_wait) DESC,
                 CASE WHEN COALESCE(mp.traded_on, mp.as_of) < s.last_day - v_wait THEN mp.as_of END DESC, mp.as_of LIMIT 1
    ) r ON true
    LEFT JOIN LATERAL (
        SELECT mp.price, mp.currency, mp.as_of, mp.source
        FROM finance.market_prices mp
        WHERE mp.symbol = h.symbol AND mp.as_of <= v_day
          AND (s.last_day IS NULL OR NOT s.other AND (
                  (mp.source = finance.fn_manual_rate_source() AND mp.as_of >= s.last_day AND mp.updated_at >= s.booked_at)   -- danach von Hand genannt
                  OR finance.fn_split_price_side(COALESCE(mp.traded_on, mp.as_of), s.last_day, v_wait, v_now,
                         CASE WHEN r.currency = mp.currency THEN mp.price / r.price END, s.f, r.sure) = 'new'))
        ORDER BY mp.as_of DESC LIMIT 1
    ) lp ON true
    LEFT JOIN LATERAL (
        SELECT CASE WHEN NOT s.other AND k.side = 'open' AND h.average_purchase_price > 0 AND h.currency = mp.currency
                         AND abs(ln(mp.price / h.average_purchase_price)) < abs(ln(mp.price * s.f / h.average_purchase_price)) THEN mp.price
                    ELSE round(mp.price * (   -- nur, was hier steht: ein fehlender Split hat die Stuecke nicht geaendert
                        SELECT COALESCE(exp(sum(ln(c.ratio_old / c.ratio_new))), 1) FROM finance.corporate_actions c
                        WHERE c.holding_id = h.id AND c.kind <> 'spin_off' AND c.ratio_new <> c.ratio_old
                          AND (c.action_date > k.d OR c.action_date = s.last_day) AND c.action_date <= v_day), 8) END AS price, mp.currency
        FROM finance.market_prices mp
        CROSS JOIN LATERAL (SELECT COALESCE(mp.traded_on, mp.as_of) AS d,
                                   finance.fn_split_price_side(COALESCE(mp.traded_on, mp.as_of), s.last_day, v_wait, v_now,
                                       CASE WHEN r.currency = mp.currency THEN mp.price / r.price END, s.f, r.sure) AS side) k
        WHERE lp.price IS NULL AND s.last_day IS NOT NULL AND mp.symbol = h.symbol AND mp.as_of <= v_day AND k.side <> 'new'
        ORDER BY (k.side = 'open' AND k.d >= s.last_day), mp.as_of DESC LIMIT 1
    ) op ON true;
END;
$$;

-- ============================================================
-- fn_split_price_side (READ) -- gehoert ein Kurs zu den Stuecken vor oder nach einem Split?
--   Der genannte Tag allein sagt es nicht: Die Bank bucht oft Tage nach dem ersten Handel in neuen Stuecken, und am Wochenende liefert
--   der Kursdienst noch den alten Kurs. Bis finance.split_price_wait_days vor und nach dem Tag entscheidet darum die Hoehe des
--   Kurses, wenn er der einen Lesart um mehr als finance.split_price_clear_pct naeher ist als der anderen (ein Kurssturz kurz vor einem
--   3:2 sieht sonst aus wie der neue Kurs); weiter weg entscheidet der Tag.
--   Eingabe: p_day (Handelstag, sonst Abruf-Tag), p_split, p_wait, p_now, p_move (Kurs : Vergleichskurs, NULL = keiner),
--   p_factor (Kurs danach : davor), p_sure (Vergleichskurs ist sicher ein alter).
--   Rueckgabe: 'old' | 'new' | 'open' (noch nicht zu entscheiden; nach Ablauf der Tage entscheidet der Tag, so endet "Kurs folgt").
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_price_side(p_day date, p_split date, p_wait int, p_now date, p_move numeric, p_factor numeric, p_sure boolean)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_clear numeric;
    v_old   numeric;   -- Abstand zum alten und zum umgerechneten Kurs
    v_new   numeric;
BEGIN
    IF abs(p_day - p_split) > p_wait THEN
        RETURN CASE WHEN p_day > p_split THEN 'new' ELSE 'old' END;
    END IF;
    IF p_move IS NOT NULL THEN
        v_clear := ln(1 + core.fn_config_require('finance', 'finance', 'split_price_clear_pct')::numeric / 100);
        v_old   := abs(ln(p_move));
        v_new   := abs(ln(p_move / p_factor));
        IF v_old - v_new > v_clear THEN RETURN 'new'; END IF;
        IF v_new - v_old > v_clear AND p_sure THEN RETURN 'old'; END IF;
    END IF;
    RETURN CASE WHEN p_now - p_split <= p_wait THEN 'open' WHEN p_day > p_split THEN 'new' ELSE 'old' END;
END;
$$;

-- ============================================================
-- fn_split_hits (READ) -- trifft eine Massnahme eines Papiers auch diese Position, obwohl sie hier nicht eingetragen ist?
--   Ja, wenn sie das Papier an dem Tag schon hielt (Kennung von damals, ohne ISIN gleiches Symbol), seither nie leer war und dieselbe
--   Massnahme nicht selbst hat: nach fn_corporate_action_repeat, oder dasselbe Verhaeltnis binnen finance.corporate_action_same_ratio_days
--   (die zweite Bank bucht Wochen spaeter); zwei gleiche Splits im Abstand von Jahren bleiben zwei. Ein eigener Kennungswechsel ist kein
--   Split; wechselte die Kennung um den Tag herum, zaehlt sie davor wie danach, denn die Tage der beiden Depots weichen voneinander ab.
--   Wer das neue Papier eines Umtauschs schon haelt, ist nicht betroffen.
--   Eingabe: p_holding, p_isin und p_symbol des Papiers vor der Massnahme, p_day, p_kind, p_new, p_old (ihre Art und ihr Verhaeltnis).
--   Rueckgabe: NULL = nicht betroffen; true = Stuecke wurden bis zu diesem Tag eingetragen, sind also alte (Ausnahme und Ausweg:
--   fn_split_missing); false = spaeter eingetragen, koennen schon neue sein.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_hits(p_holding int, p_isin text, p_symbol text, p_day date, p_kind text, p_new numeric, p_old numeric)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_h    finance.depot_holdings%ROWTYPE;
    v_isin text;
BEGIN
    SELECT * INTO v_h FROM finance.depot_holdings WHERE id = p_holding AND shares > 0;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT c.isin_old INTO v_isin FROM finance.corporate_actions c
    WHERE c.holding_id = p_holding AND c.isin_new IS NOT NULL AND c.action_date >= p_day ORDER BY c.action_date, c.transaction_id LIMIT 1;
    IF NOT FOUND THEN v_isin := v_h.isin; END IF;
    -- wird je Position und Massnahme gerufen: die teuren Fragen nur, wenn es eigene Massnahmen gibt
    IF (upper(v_isin) = upper(p_isin) OR (v_isin IS NULL AND p_isin IS NULL AND upper(v_h.symbol) = upper(p_symbol))) IS DISTINCT FROM true
       AND NOT EXISTS (SELECT 1 FROM finance.corporate_actions o WHERE o.holding_id = p_holding AND upper(p_isin) IN (upper(o.isin_old), upper(o.isin_new))
                         AND abs(o.action_date - p_day) <= core.fn_config_require('finance', 'finance', 'corporate_action_repeat_days')::int) THEN
        RETURN NULL;
    END IF;
    IF EXISTS (SELECT 1 FROM finance.corporate_actions o WHERE o.holding_id = p_holding AND o.kind <> 'spin_off')
       AND (finance.fn_corporate_action_repeat(p_holding, p_kind, p_day, p_new, p_old) IS NOT NULL
            OR EXISTS (SELECT 1 FROM finance.corporate_actions o WHERE o.holding_id = p_holding AND o.kind <> 'spin_off' AND p_new <> p_old AND o.ratio_new * p_old = o.ratio_old * p_new
                         AND abs(o.action_date - p_day) <= core.fn_config_require('finance', 'finance', 'corporate_action_same_ratio_days')::int)) THEN
        RETURN NULL;
    END IF;
    RETURN (WITH r AS (SELECT t.transaction_date AS d, t.created_at, row_number() OVER w AS no, sum(t.shares) OVER w AS run
                       FROM finance.transactions t WHERE t.holding_id = p_holding AND t.shares IS NOT NULL
                       WINDOW w AS (ORDER BY t.transaction_date, t.id))
            SELECT bool_or(core.fn_today(r.created_at) <= p_day) FROM r
            WHERE r.d < p_day AND r.no > COALESCE((SELECT max(e.no) FROM r e WHERE e.run <= 0), 0));   -- ab dem letzten leeren Stand
END;
$$;

-- ============================================================
-- fn_split_unrecorded (READ) -- Massnahmen desselben Papiers, die nur an einer anderen Position stehen
--   Zwei Depots, dieselbe Aktie: Die Bank aendert beide, gebucht wird je Depot. Wen eine Massnahme trifft, sagt fn_split_hits.
--   Ein Split 1:1 (Stuecke waren schon neue, fn_book_corporate_action) sagt nur etwas ueber sein eigenes Depot.
--   Eingabe: p_holding, p_tx (NULL = alle; sonst nur diese Massnahme). Rueckgabe je Massnahme: transaction_id, old_units (Rueckgabe von
--   fn_split_hits).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_unrecorded(p_holding int, p_tx int DEFAULT NULL)
RETURNS TABLE (transaction_id int, old_units boolean) LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    SELECT c.transaction_id, u.old_units
    FROM finance.corporate_actions c
    JOIN finance.depot_holdings x ON x.id = c.holding_id
    LEFT JOIN LATERAL (   -- die Kennung an dem Tag steht in der ersten Massnahme ab hier, die sie geaendert hat
        SELECT true AS changed, n.isin_old AS isin FROM finance.corporate_actions n
        WHERE n.holding_id = c.holding_id AND n.isin_new IS NOT NULL AND (n.action_date, n.transaction_id) >= (c.action_date, c.transaction_id)
        ORDER BY n.action_date, n.transaction_id LIMIT 1) n ON true
    CROSS JOIN LATERAL (SELECT finance.fn_split_hits(p_holding, CASE WHEN n.changed THEN n.isin ELSE x.isin END, x.symbol, c.action_date, c.kind, c.ratio_new, c.ratio_old) AS old_units) u
    WHERE c.transaction_id = COALESCE(p_tx, c.transaction_id) AND c.holding_id <> p_holding AND c.kind <> 'spin_off' AND NOT (c.kind = 'split' AND c.ratio_new = c.ratio_old) AND u.old_units IS NOT NULL;
END;
$$;

-- ============================================================
-- RESTSCHULD-VORSCHAU -- Lese-Helfer ueber die Raten-Kette, im Init (loan_overview nutzt sie;
-- R__finance_views laeuft vor allen R__fn_*), hier am Ende, weil sie transactions/account_balances lesen.
--   fn_recurring_last_done(rp): juengster erledigter (gebuchter oder uebersprungener) Faelligkeitstermin der ganzen
--     Kette ("gebucht" keyt auf recurring_due_date). NULL = noch keiner.
--   fn_recurring_segments(rp): die aktiven Glieder der Kette als Segment-Liste (p_segments von
--     fn_loan_simulate; Schluessel anchor/interval/unit/dom/days = first_payment_date/schedule_interval/_unit/
--     _day_of_month/_days_of_month; Gueltigkeit [valid_from, valid_to), Betrag positiv).
--   fn_loan_projected_balance(loan, target, today): voraussichtliche Restschuld zum Zieldatum (bei gleichem Zins, ohne
--     Sondertilgung) -- NULL bei pausiertem/abgeschlossenem Kredit, ohne Rate oder Ziel <= heute.
--   fn_loan_projected_payoff(loan, today) -> (payoff_date, interest_total): voraussichtliches Tilgungsende + Zinsen bis
--     dahin, dieselbe Simulation (fn_loan_simulate) bis heute + 100 Jahre (fn_schedule_occurrences erzeugt die Termine
--     vorab, also ein festes Ende; der 2.400-Termine-Deckel greift davor). Beide NULL, wenn der Kredit so nie getilgt
--     wird (Rate <= Zins), beim Deckel, pausiert/abgeschlossen oder ohne Rate.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_last_done(p_rp_id int)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT max(x.d) FROM (
        SELECT max(t.recurring_due_date) AS d FROM finance.transactions t
         WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
        UNION ALL
        SELECT max(s.due_date) FROM finance.recurring_payment_skips s
         WHERE s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
    ) x;
$$;

CREATE OR REPLACE FUNCTION finance.fn_recurring_segments(p_rp_id int)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_agg(jsonb_build_object(
               'anchor', r.first_payment_date, 'interval', r.schedule_interval, 'unit', r.schedule_unit,
               'dom', r.schedule_day_of_month, 'days', to_jsonb(r.schedule_days_of_month),
               'valid_from', r.valid_from, 'valid_to', r.valid_to, 'amount', abs(r.amount))
           ORDER BY r.valid_from)
    FROM finance.recurring_payments r
    WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.status = 'active';
$$;

-- fn_loan_projection: die EINE Eingabe-Aufbereitung (Restschuld, Glieder, letzter erledigter Termin) fuer
-- fn_loan_simulate; projected_balance, projected_payoff und fn_loan_runoff lesen hier (keine zweite Stelle zum Pflegen).
-- Drop-Guard wie bei fn_loan_simulate (OUT remaining_count, last_payment fuer fn_loan_runoff).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = 'finance' AND p.proname = 'fn_loan_projection'
                  AND NOT ('remaining_count' = ANY (COALESCE(p.proargnames, '{}')))) THEN
        DROP FUNCTION finance.fn_loan_projection(int, date, date);
    END IF;
END $$;
CREATE OR REPLACE FUNCTION finance.fn_loan_projection(p_loan_id int, p_target date, p_today date,
    OUT balance numeric, OUT payoff_date date, OUT interest_total numeric,
    OUT remaining_count int, OUT last_payment numeric)
LANGUAGE sql STABLE AS $$
    SELECT s.balance, s.payoff_date, s.interest_total, s.remaining_count, s.last_payment
    FROM finance.loans l
    LEFT JOIN finance.account_balances b ON b.account_id = l.loan_account_id
    CROSS JOIN LATERAL finance.fn_loan_simulate(
               GREATEST(-b.balance, 0), l.interest_rate,
               CASE WHEN l.status = 'active' THEN finance.fn_recurring_segments(l.recurring_payment_id) END,
               finance.fn_recurring_last_done(l.recurring_payment_id), p_target, p_today) s
    WHERE l.id = p_loan_id;
$$;

CREATE OR REPLACE FUNCTION finance.fn_loan_projected_balance(p_loan_id int, p_target date, p_today date)
RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT (finance.fn_loan_projection(p_loan_id, p_target, p_today)).balance;
$$;

-- Rechen-Horizont bis zum Tilgungsende (Endlos-Schutz der Simulation); eine Adresse fuer fn_loan_projected_payoff
-- und finance.fn_loan_runoff.
CREATE OR REPLACE FUNCTION finance.fn_loan_payoff_horizon(p_today date)
RETURNS date LANGUAGE sql IMMUTABLE AS $$
    SELECT (p_today + interval '100 years')::date;
$$;

CREATE OR REPLACE FUNCTION finance.fn_loan_projected_payoff(p_loan_id int, p_today date,
    OUT payoff_date date, OUT interest_total numeric)
LANGUAGE sql STABLE AS $$
    SELECT p.payoff_date, CASE WHEN p.payoff_date IS NOT NULL THEN p.interest_total END
    FROM finance.fn_loan_projection(p_loan_id, finance.fn_loan_payoff_horizon(p_today), p_today) p;
$$;

-- ============================================================
-- Werkszustand (docs/package-contract.md §6): keine Tabelle dieses Schemas traegt einen Marker, core.fn_reset_user_data leert alle.
--   Kurse und Waehrungen fuellt der Alltag aus den Bestaenden des Haushalts; was die Installation in finance.currencies schreibt, bringt
--   fn_seed_reference_data zurueck. IS NULL nimmt den Marker auch Bestands-DBs.
-- ============================================================
COMMENT ON TABLE finance.currencies    IS NULL;
COMMENT ON TABLE finance.fx_rates      IS NULL;
COMMENT ON TABLE finance.market_prices IS NULL;

-- ------------------------------------------------------------
-- Offene Schritte bei der Bank (Bank-Zettel). Betrag, Rhythmus, Start, Ende und Erledigt-durch-Buchung liest die Anzeige
-- aus der Kette (fn_bank_todo_visible); gespeichert wird nur, was nicht ableitbar ist.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS finance.bank_todos (
    id            serial PRIMARY KEY,
    head_id       int NOT NULL REFERENCES finance.recurring_payments (id) ON DELETE CASCADE,
    event         text NOT NULL CHECK (event IN ('setup', 'change', 'stop')),
    status        text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'done')),
    source        text NOT NULL DEFAULT 'card' CHECK (source IN ('card', 'backfill')),
    event_at      timestamptz NOT NULL DEFAULT now(),
    created_at    timestamptz NOT NULL DEFAULT now(),
    first_sent_at timestamptz,
    closed_at     timestamptz,
    CONSTRAINT bank_todos_closed_check CHECK ((status = 'done') = (closed_at IS NOT NULL))
);
COMMENT ON COLUMN finance.bank_todos.first_sent_at IS 'Provenienz (Ausnahme c): erste Zustellung, Basis der Nachfass-Runden.';
COMMENT ON COLUMN finance.bank_todos.closed_at IS 'Provenienz (Ausnahme c): Tipp auf erledigt.';
-- Vormerkung (agent.handoff_tasks.id), in deren Eintragen der Punkt entstand oder zuletzt geaendert wurde. Kein FK: die
-- Tabelle liegt in agent (finance_rw sieht sie nicht), Purge und E2E-Cleanup raeumen beide Seiten getrennt.
ALTER TABLE finance.bank_todos ADD COLUMN IF NOT EXISTS handoff_task_id int;
COMMENT ON COLUMN finance.bank_todos.handoff_task_id IS 'Provenienz (Ausnahme c): Vormerkung aus dem Eintragen, finance.fn_with_handoff; NULL = ausserhalb des Eintragens oder Altbestand.';
CREATE UNIQUE INDEX IF NOT EXISTS bank_todos_one_open ON finance.bank_todos (head_id) WHERE status = 'open';

-- Herkunft des Einstands einer Bestandsuebernahme (Provenienz-Ausnahme der Regel "keine ableitbaren Spalten"):
-- 'export' = echter Kauf mit Datum und Betrag aus der Bank-Datei (zaehlt in fn_depot_performance als Geldfluss),
-- 'estimated' = Schaetzung aus dem historischen Kurs oder Nutzer-Angabe bei Abspaltung/Einbuchung; NULL = alles andere.
ALTER TABLE finance.transactions ADD COLUMN IF NOT EXISTS cost_origin text
    CONSTRAINT finance_transactions_cost_origin_chk CHECK (cost_origin IN ('export', 'estimated'));

-- Gefuehrte Ersteinrichtung aus einer Export-Datei: nur, was nicht ableitbar ist (Datei, Bindung, Antworten). Der aktuelle
-- Schritt wird nie gespeichert (fn_setup_next leitet ihn aus Konten, Depots und Positionen ab). Eine Zeile = offen;
-- ab 7 Tagen abgelaufen (Praedikat in fn_setup_*), Abschluss und Abbruch loeschen sie samt file_id.
CREATE TABLE IF NOT EXISTS finance.setup_session (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    profile         text NOT NULL,
    chat_id         text NOT NULL,
    file_id         text NOT NULL,
    file_hash       text NOT NULL,
    cash_account_id int REFERENCES finance.accounts(id) ON DELETE SET NULL,
    batch_id        uuid,
    decisions       jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT finance_setup_session_profile_chat_uq UNIQUE (profile, chat_id)
);

-- Vermoegens-Tagesstand (Snapshot-Ausnahme c der Regel "keine ableitbaren Spalten"): der Live-Wert aus
-- finance.networth_items ist morgen nicht mehr rekonstruierbar (Kurs, Kontostand, Immobilien- und Vorsorgewert sind
-- Momentwerte). Eine Zeile je (Tag, Objekt, bucket, Klasse); die Summe je (Person, bucket, Klasse) ergibt
-- networth_by_asset_class des Tages. Einziger Schreiber fn_record_networth_snapshot (nur der heutige Tag).
-- Luecken bleiben Luecken: ein Tag ohne Lauf hat keine Zeilen; eine Anzeige fuellt beim Lesen auf und markiert das.
-- Kein FK auf Objekt und Person (Stempel wie transaction_audit): der Verlauf ueberlebt ein geloeschtes Konto und eine
-- entfernte Person. RESTRICT blockierte das Entfernen fuer immer, CASCADE senkte fruehere Familien-Summen, SET NULL
-- schoebe den Anteil eines Kindes rueckwirkend in den Eltern-Pool. bucket/item_kind ohne CHECK: die Wertemenge besitzt
-- networth_items; eine neue Art dort darf den Stunden-Lauf nicht abbrechen.
CREATE TABLE IF NOT EXISTS finance.networth_snapshots (
    snapshot_date   date        NOT NULL,
    item_kind       text        NOT NULL,
    item_id         int         NOT NULL,
    bucket          text        NOT NULL,
    asset_class     text,
    owner_person_id text,
    value_eur       numeric,
    has_fx_gap      boolean     NOT NULL,
    captured_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT networth_snapshots_value_check CHECK (value_eur IS NOT NULL OR has_fx_gap),
    CONSTRAINT networth_snapshots_day_item_uq
        UNIQUE NULLS NOT DISTINCT (snapshot_date, item_kind, item_id, bucket, asset_class)
);
COMMENT ON TABLE finance.networth_snapshots IS 'Snapshot (Ausnahme c): Vermoegens-Tagesstand je Objekt, Quelle networth_items, Schreiber fn_record_networth_snapshot';
COMMENT ON COLUMN finance.networth_snapshots.value_eur IS 'Snapshot (Ausnahme c): EUR-Wert zum captured_at, unrund (Summe der networth_items-Teile; gerundet wird beim Aggregieren wie in networth_by_asset_class). NULL = Waehrung ohne jeden Kurs.';
COMMENT ON COLUMN finance.networth_snapshots.owner_person_id IS 'Snapshot (Ausnahme c): Eigentuemer-Slug zum captured_at, ohne FK (bleibt nach Entfernen der Person). NULL = Haushalt.';
COMMENT ON COLUMN finance.networth_snapshots.captured_at IS 'Provenienz (Ausnahme c): letzter Lauf des Tages, der den Stand geschrieben hat.';
