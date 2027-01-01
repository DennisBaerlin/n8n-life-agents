-- ============================================================
-- R__finance_views.sql — alle Finance-Reporting-Views (Repeatable).
--
-- Laeuft bei jeder Inhalts-Aenderung neu (Checksum ueber core.repeatable_should_apply), nach den
-- Baseline-Inits und den versionierten V__-Migrationen (Treiber-Reihenfolge in db_apply.ps1 /
-- apply_schema.sh): die Spalten-Endzustaende (z. B. loans.disbursement_account_id) liegen also
-- vor. Die View-Helfer fn_to_eur/fn_monthly_equivalent sind Inline-Baseline (in den *_init.sql),
-- nicht Tool-Repeatables -> existieren ebenfalls schon.
--
-- DROP VIEW IF EXISTS … CASCADE + CREATE VIEW statt CREATE OR REPLACE: robust gegen
-- Output-Spalten-Renames/Umsortierung (CREATE OR REPLACE kann Output-Spalten weder
-- umbenennen noch droppen).
-- Drop in umgekehrter, Create in normaler Dependency-Reihenfolge.
-- Inter-View-Deps: loan_summary->loan_overview; monthly_/parent_cashflow_summary->cashflow_summary_by_scope->
-- monthly_/parent_cashflow_overview; monthly_cashflow_overview und parent_cashflow_overview haengen an
-- recurring_cashflow_classified (eine Klassifikation); weitere Deps an den Drop-Zeilen unten.
-- SELECT * legt die Spalten beim Anlegen fest: Bekommt finance.recurring_payments eine neue Spalte, muss sich auch diese
-- Datei aendern, sonst fehlt sie nach einem Update in den Views (Waechter: schema_upgrade_test). Zuletzt: paused_since.
-- ============================================================

-- --- Drops (umgekehrte Dependency-Reihenfolge; CASCADE faengt evtl. Hand-Abhaengige) ---
DROP VIEW IF EXISTS finance.savings_goal_reserve_breakdown CASCADE;
DROP VIEW IF EXISTS finance.depot_reserve_status CASCADE;   -- haengt an depot_holdings_overview
DROP VIEW IF EXISTS finance.networth_by_asset_class CASCADE;
DROP VIEW IF EXISTS finance.networth_items CASCADE;   -- networth_by_asset_class aggregiert daraus
DROP VIEW IF EXISTS finance.loan_summary CASCADE;
DROP VIEW IF EXISTS finance.parent_cashflow_summary CASCADE;
DROP VIEW IF EXISTS finance.monthly_cashflow_summary CASCADE;   -- haengt an cashflow_summary_by_scope
DROP VIEW IF EXISTS finance.cashflow_summary_by_scope CASCADE;
DROP VIEW IF EXISTS finance.parent_cashflow_overview CASCADE;
-- Entfallene View (liquidity_net steht in monthly_cashflow_summary.monthly_account_change).
-- Drop bleibt, damit bestehende DBs die Alt-View verlieren (idempotent).
DROP VIEW IF EXISTS finance.monthly_liquidity_summary CASCADE;
DROP VIEW IF EXISTS finance.depot_holdings_overview CASCADE;
DROP VIEW IF EXISTS finance.active_insurances CASCADE;
DROP VIEW IF EXISTS finance.pension_overview CASCADE;
DROP VIEW IF EXISTS finance.maintenance_reserve_status CASCADE;   -- haengt an savings_goal_progress
DROP VIEW IF EXISTS finance.real_estate_overview CASCADE;
DROP VIEW IF EXISTS finance.savings_goal_progress CASCADE;
DROP VIEW IF EXISTS finance.account_reserve_status CASCADE;
DROP VIEW IF EXISTS finance.savings_goal_account_share CASCADE;
DROP VIEW IF EXISTS finance.account_overview CASCADE;
DROP VIEW IF EXISTS finance.monthly_cashflow_overview CASCADE;
DROP VIEW IF EXISTS finance.recurring_cashflow_classified CASCADE;
DROP VIEW IF EXISTS finance.loan_overview CASCADE;
DROP VIEW IF EXISTS finance.upcoming_recurring_payments CASCADE;
DROP VIEW IF EXISTS finance.active_recurring_payments CASCADE;
-- Entfallene View balance_drift_check (die Policy lebt in finance.fn_statements_due).
-- Drop bleibt, damit bestehende DBs die Alt-View verlieren (idempotent).
DROP VIEW IF EXISTS finance.balance_drift_check CASCADE;

-- ============================================================
-- VIEW: Currently active recurring payments
-- Rohe Betriebssicht aller aktiven recurring payments (inkl. interner Transfers, target_account_id
-- gesetzt, amount Quell-seitig negativ). Fuer Cashflow-Aggregate nicht diese View summieren -> die
-- transfer-bereinigten `monthly_cashflow_overview`/`_summary` nutzen (Doppelzaehl-Schutz).
-- rhythm = Klartext-Rhythmus (fn_schedule_label): amount gilt je Ausfuehrung, monthly_equivalent je Monat.
-- ============================================================
CREATE VIEW finance.active_recurring_payments AS
SELECT *,
       finance.fn_recurring_last_valid_day(id) AS last_valid_day,  -- inklusives Ende der Kette; valid_to ist exklusiv und je Glied
       finance.fn_schedule_label(schedule_unit, schedule_interval, schedule_day_of_month, schedule_days_of_month) AS rhythm,
       finance.fn_recurring_planned_overview(id, current_date) AS planned_changes   -- schon gespeicherte spaetere Betraege und Pausen
FROM finance.recurring_payments
WHERE status = 'active'
  AND valid_from <= current_date
  AND (valid_to IS NULL OR valid_to > current_date);

-- ============================================================
-- VIEW: Erfasste Zahlungen, die noch nicht gestartet sind
-- Je Kette hoechstens eine Zeile: das massgebliche Glied (fn_recurring_effective), wenn es erst kommt. Eine geplante
-- Betragsaenderung einer laufenden Kette steht deshalb nicht hier. Inkl. interner Transfers, wie active_recurring_payments.
-- counted_in_cashflow = zaehlt schon in der Monatsrechnung (fn_recurring_starts_within_cycle, gemessen am Geltungsbeginn valid_from; starts_on nennt den ersten Termin); false =
-- startet spaeter, zaehlt noch nicht, ist aber erfasst. Zusammen mit active_recurring_payments die Antwort auf „gibt es das
-- schon?" (fn_recurring_name_check, Buchhalter, Berater).
-- ============================================================
CREATE VIEW finance.upcoming_recurring_payments AS
SELECT *,
       finance.fn_recurring_starts_on(id) AS starts_on,   -- erster Termin, nicht der Geltungsbeginn
       finance.fn_recurring_last_valid_day(id) AS last_valid_day,
       finance.fn_schedule_label(schedule_unit, schedule_interval, schedule_day_of_month, schedule_days_of_month) AS rhythm,
       finance.fn_recurring_starts_within_cycle(valid_from, schedule_interval, schedule_unit, current_date) AS counted_in_cashflow
FROM finance.recurring_payments r
WHERE status = 'active'
  AND valid_from > current_date
  AND (valid_to IS NULL OR valid_to > valid_from)
  AND id = finance.fn_recurring_effective(id, current_date);

-- ============================================================
-- VIEW: Loan overview with current Restschuld (Kredit + Live-Saldo in einer Abfrage)
-- Eine Quelle: Rate und Abbuchungstag kommen aus dem heute gueltigen Glied der Raten-Kette
-- (fn_recurring_current); die Kredit-Zeile traegt keine Kopie. Abgeleitet (nie gespeichert):
--   initial_principal_rate           = rechnerische anfaengliche Tilgung in % p.a. aus Kreditbetrag + erster erfasster
--                                      Rate (aeltestes Glied, Jahreswert ueber fn_annual_equivalent) - Zins; nur mit
--                                      original_amount und Rate.
--   balance_at_*_projected           = voraussichtliche Restschuld zum Zinsbindungs- bzw. Laufzeitende (bei gleichem
--                                      Zins, ohne Sondertilgung; fn_loan_projected_balance; NULL wenn pausiert, ohne
--                                      Rate oder Datum <= heute).
-- ============================================================
CREATE VIEW finance.loan_overview AS
SELECT
    l.id,
    l.name,
    l.lender,
    -- Eigentuemer-Anzeige aus dem typisierten FK (core.fn_household_persons-Fenster; NULL=Haushalt).
    -- Output-Spaltenname bleibt borrower (Consumer-stabil).
    COALESCE(bp.full_name, 'Haushalt')  AS borrower,
    l.borrower_person_id,
    l.original_amount,
    l.disbursement_date,
    l.interest_rate,
    l.interest_rate_fixed_until,
    abs(rc.amount)                     AS monthly_annuity,   -- Rate des heute gueltigen Glieds (Spaltenname consumer-stabil)
    l.status,
    b.balance                          AS current_remaining_debt,
    l.loan_account_id,
    l.debit_account_id,
    l.notes,
    l.disbursement_account_id,
    -- Zins/Tilgung dynamisch aus der Live-Restschuld (nicht origination): exakt fuer laufende Kredite.
    -- Zinsanteil = aktuelle Restschuld x Zinssatz / 12; Tilgungsanteil = gegebene Rate - Zinsanteil.
    -- Die eine Zinsformel fn_loan_monthly_interest (wie Cashflow-Klassifikation + Raten-Vorschau).
    finance.fn_loan_monthly_interest(-b.balance, l.interest_rate) AS monthly_interest_current,
    abs(rc.amount) - finance.fn_loan_monthly_interest(-b.balance, l.interest_rate) AS monthly_principal_current,
    -- Kreditkonto-Waehrung + Restschuld in EUR-Basis.
    la.currency,
    finance.fn_to_eur(b.balance, la.currency) AS current_remaining_debt_eur,
    l.term_end_date,
    rc.schedule_day_of_month,
    l.recurring_payment_id,
    CASE WHEN l.original_amount > 0 AND fr.amount IS NOT NULL THEN
        ROUND(finance.fn_annual_equivalent(abs(fr.amount), fr.schedule_interval, fr.schedule_unit,
                                           COALESCE(cardinality(fr.schedule_days_of_month), 1))
              / l.original_amount * 100 - l.interest_rate, 2)
    END                                AS initial_principal_rate,
    finance.fn_loan_projected_balance(l.id, l.interest_rate_fixed_until, current_date) AS balance_at_fixed_until_projected,
    finance.fn_loan_projected_balance(l.id, l.term_end_date, current_date)             AS balance_at_term_end_projected,
    -- Voraussichtliches Tilgungsende + Zinsen bis dahin (fn_loan_projected_payoff,
    -- dieselbe Simulation wie balance_at_*; gleicher Zins, ohne Sondertilgung; NULL wenn so nie getilgt). Bewusst als
    -- Ausdruck in der SELECT-Liste, nicht als LATERAL-Join: eine nicht abgefragte Spalte rechnet die einfache View dann
    -- nicht mit (Write-fns, loan_summary, Agent-SQL lesen loan_overview ohne diese Spalten).
    (finance.fn_loan_projected_payoff(l.id, current_date)).payoff_date    AS payoff_date_projected,
    (finance.fn_loan_projected_payoff(l.id, current_date)).interest_total AS interest_remaining_projected,
    finance.fn_account_label(la.emoji, la.account_type, la.name) AS loan_account_label,
    -- Anzeige des Kredits: Zeichen seines Kreditkontos + Kreditname (wie die Mini-App, fn_app_account_value)
    finance.fn_account_label(la.emoji, la.account_type, l.name) AS label,
    finance.fn_recurring_planned_text(l.recurring_payment_id, current_date) AS planned_changes   -- schon gespeicherte spaetere Raten
FROM finance.loans l
LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(l.recurring_payment_id, current_date)
LEFT JOIN LATERAL (
    SELECT r.amount, r.schedule_interval, r.schedule_unit, r.schedule_days_of_month
    FROM finance.recurring_payments r
    WHERE r.id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
    ORDER BY r.valid_from, r.id LIMIT 1) fr ON true
LEFT JOIN finance.account_balances b ON b.account_id = l.loan_account_id
LEFT JOIN finance.accounts la ON la.id = l.loan_account_id
LEFT JOIN core.fn_household_persons() bp ON bp.person_id = l.borrower_person_id;

-- ============================================================
-- VIEW: Cashflow-Klassifikation — die eine Quelle fuer Konsum / Tilgung / Sparen
-- Je regulaer laufender Kette genau ein Glied + Klasse + EUR-Anteile: das massgebliche Glied
-- (fn_recurring_effective), aktiv, nicht beendet, nicht leer, nicht einmalig (fn_recurring_is_single: genau ein Termin ist
-- kein Monatsbetrag), gestartet oder innerhalb fn_recurring_starts_within_cycle
-- startend (nicht nur „heute gueltig": sonst fehlten frisch erfasste Zahlungen bis zu ihrem ersten Termin in Summen,
-- Alarmen, Notreserve und Runway). starts_on = erster Termin (fn_recurring_starts_on), nur vor dem Geltungsbeginn, sonst NULL. „Laeuft heute" bleibt
-- active_recurring_payments, spaeter Startendes steht in upcoming_recurring_payments.
-- Grenze (Test [15]): eine Abloesung als zwei getrennte Ketten (altes Gehalt endet, neues ab dem Folgetag, ohne predecessor_id)
-- zaehlt bis zum Wechsel doppelt, last_valid_day + starts_on zeigen das Paar.
-- Gelesen von monthly_cashflow_overview (Familie) und parent_cashflow_overview (Eltern-Blick) -> beide
-- Sichten klassifizieren identisch (keine zweite Definition). Reihenfolge (keine Exklusivitaet ueber
-- Tabellen hinweg, daher feste CASE-Prioritaet):
--   income          monthly_equivalent > 0 (auch eine Vorsorge-Auszahlung)
--   loan            Kredit-rp (loans.recurring_payment_id): Zins = Konsum, Rest = Tilgung. Zins aus
--                   fn_loan_monthly_interest (dieselbe Formel wie die Kreditraten-Vorschau), in der
--                   Kreditkonto-Waehrung, gedeckelt auf die Rate (Tilgung nie positiv). Fehlt der FX-Kurs
--                   der Kreditwaehrung -> ganze Rate Konsum + fx_gap (nie still verschwinden).
--   saving          negative rp eines Sparplans / Sparziels / Vorsorge-Vertrags (Vermoegensaufbau, ruhend
--                   stellbar -> keine Pflichtausgabe). Sparziel-Raten mit Topf (target_account_id) zaehlen
--                   hier als Sparen, obwohl sie ein interner Transfer sind.
--   saving_internal Spar-rp auf einem Konto, dessen Spar-Abfluss vollstaendig von laufenden Spar-Ueberweisungen
--                   gegenfinanziert ist (Sparziel-Topf = Verrechnungskonto des Sparplans; Eltern->Kind-Ziel +
--                   Kind-Sparplan) -> 0: das Geld galt beim Verlassen des Girokontos schon als gespart. Bei
--                   teilweiser Deckung bleibt die Klasse saving, nur der gegenfinanzierte Anteil faellt heraus.
--   transfer        sonstiger interner Transfer own<->own (cashflow-neutral; ein Cash-Runway ueber
--                   alle Transfers ist bewusst nicht gebaut) -> 0
--   consumption     alles Uebrige
-- Geld-Spalten in EUR, Vorzeichen roh (Ausgaben <= 0): income_eur, consumption_eur, principal_eur, saving_eur.
-- fx_gap = ein Betrag != 0 ohne EUR-Kurs (Zeile oder Kreditwaehrung) -> Summen melden es als has_fx_gap.
-- ============================================================
CREATE VIEW finance.recurring_cashflow_classified AS
WITH base AS (
    SELECT rp.*,
           a.name                                           AS account_name,
           finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
           a.currency,
           a.owner_person_id                                AS account_owner_person_id,
           finance.fn_to_eur(rp.monthly_equivalent, a.currency) AS monthly_equivalent_eur,
           ln.loan_id,
           ln.loan_interest_eur,
           ln.loan_interest_native,
           -- Besitzer zeigen immer auf den Kopf der Vorgaenger-Kette -> eine alte, noch laufende Zeile eines
           -- in die Zukunft geaenderten Sparplans/Kredits bleibt so Sparen/Kredit statt Konsum.
           EXISTS (SELECT 1 FROM finance.savings_plans sp WHERE sp.recurring_payment_id = h.head)
           OR EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.recurring_payment_id = h.head)
           OR EXISTS (SELECT 1 FROM finance.pension p WHERE p.recurring_payment_id = h.head) AS is_saving_link
    FROM finance.recurring_payments rp
    JOIN finance.accounts a ON a.id = rp.account_id
    CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_recurring_lineage_head(rp.id), rp.id) AS head) h
    LEFT JOIN LATERAL (
        SELECT l.id AS loan_id,
               finance.fn_loan_monthly_interest(-lb.balance, l.interest_rate)                    AS loan_interest_native,
               finance.fn_to_eur(finance.fn_loan_monthly_interest(-lb.balance, l.interest_rate), la.currency) AS loan_interest_eur
        FROM finance.loans l
        JOIN finance.accounts la ON la.id = l.loan_account_id
        LEFT JOIN finance.account_balances lb ON lb.account_id = l.loan_account_id
        WHERE l.recurring_payment_id = h.head
        ORDER BY l.id
        LIMIT 1
    ) ln ON true
    WHERE rp.id = finance.fn_recurring_effective(h.head, current_date)
      AND rp.status = 'active'
      AND (rp.valid_to IS NULL OR (rp.valid_to > current_date AND rp.valid_to > rp.valid_from))
      AND finance.fn_recurring_starts_within_cycle(rp.valid_from, rp.schedule_interval, rp.schedule_unit, current_date)
      AND NOT finance.fn_recurring_is_single(rp.id)
),
-- Spar-Zufluss je Konto (laufende Spar-Ueberweisungen in dieses Konto) vs. Spar-Abfluss von diesem Konto: der
-- gegenfinanzierte Anteil der dortigen Spar-Raten (LEAST(Zufluss/Abfluss, 1)) zaehlt nicht erneut als Sparen.
-- Anteilig, nicht die ganze Rate: Topf bekommt 50 Ziel-Rate, Sparplan bucht 500 ab -> 450 bleiben echtes Sparen.
saving_in AS (
    SELECT target_account_id AS acct, sum(-monthly_equivalent_eur) AS amt
    FROM base WHERE target_account_id IS NOT NULL AND is_saving_link AND loan_id IS NULL AND monthly_equivalent < 0
    GROUP BY target_account_id
),
saving_out AS (
    SELECT account_id AS acct, sum(-monthly_equivalent_eur) AS amt
    FROM base WHERE is_saving_link AND loan_id IS NULL AND monthly_equivalent < 0
    GROUP BY account_id
),
classed AS (
    SELECT b.*,
           -- LEAST ignoriert NULL (LEAST(NULL,1)=1) -> erst COALESCE, dann deckeln
           LEAST(COALESCE(si.amt / NULLIF(so.amt, 0), 0), 1) AS internal_share,
           CASE
               WHEN b.monthly_equivalent > 0 THEN 'income'
               WHEN b.loan_id IS NOT NULL THEN 'loan'
               WHEN b.is_saving_link AND b.monthly_equivalent < 0 THEN
                   CASE WHEN COALESCE(si.amt / NULLIF(so.amt, 0), 0) >= 1 THEN 'saving_internal' ELSE 'saving' END
               WHEN b.target_account_id IS NOT NULL THEN 'transfer'
               ELSE 'consumption'
           END AS cashflow_class,
           -- Konsum-Anteil einer Kreditrate: Zins (<= Rate); ohne Zins-EUR (FX fehlt) die ganze Rate
           CASE WHEN b.loan_interest_eur IS NULL THEN b.monthly_equivalent_eur
                ELSE GREATEST(b.monthly_equivalent_eur, -b.loan_interest_eur) END AS loan_consumption_eur
    FROM base b
    LEFT JOIN saving_in  si ON si.acct = b.account_id
    LEFT JOIN saving_out so ON so.acct = b.account_id
)
SELECT c.id,
       c.name,
       c.amount,
       c.schedule_interval,
       c.schedule_unit,
       c.schedule_days_of_month,   -- feste Monatstage (z. B. Broker-Kalender): "month, interval 1" heisst dann 4x/Monat
       c.monthly_equivalent,
       c.account_id,
       c.account_name,
       c.account_label,
       c.target_account_id,
       c.account_owner_person_id,
       c.status,
       c.valid_from,
       c.valid_to,
       c.currency,
       c.monthly_equivalent_eur,
       finance.fn_recurring_last_valid_day(c.id) AS last_valid_day,   -- inklusives Ende der Kette (valid_to ist exklusiv und je Glied)
       c.cashflow_class,
       CASE WHEN c.cashflow_class = 'income' THEN c.monthly_equivalent_eur ELSE 0 END          AS income_eur,
       CASE c.cashflow_class WHEN 'consumption' THEN c.monthly_equivalent_eur
                             WHEN 'loan'        THEN c.loan_consumption_eur ELSE 0 END      AS consumption_eur,
       CASE WHEN c.cashflow_class = 'loan'
            THEN c.monthly_equivalent_eur - c.loan_consumption_eur ELSE 0 END               AS principal_eur,
       CASE WHEN c.cashflow_class = 'saving'
            THEN round(c.monthly_equivalent_eur * (1 - c.internal_share), 2) ELSE 0 END    AS saving_eur,
       ((c.monthly_equivalent <> 0 AND c.monthly_equivalent_eur IS NULL)
        OR (c.cashflow_class = 'loan' AND c.loan_interest_native > 0 AND c.loan_interest_eur IS NULL)) AS fx_gap,
       CASE WHEN c.valid_from > current_date THEN finance.fn_recurring_starts_on(c.id) END AS starts_on
FROM classed c;

-- ============================================================
-- VIEW: Regular recurring payments normalized to monthly amounts (Familie)
-- Laufende Zahlungen plus die, die innerhalb eines Rhythmus ihren ersten Termin haben (starts_on).
-- Interne Transfers own<->own sind ausgeschlossen (cashflow_class='transfer'), damit eine Bewegung
-- zwischen eigenen Konten nicht als Haushalts-Ein-/Ausgabe doppelzaehlt (Standard Actual/YNAB).
-- Sparziel-Raten in einen Topf stehen als cashflow_class='saving' drin; Klasse + EUR-Anteile
-- (income/consumption/principal/saving) kommen aus recurring_cashflow_classified.
-- ============================================================
CREATE VIEW finance.monthly_cashflow_overview AS
SELECT id, name, amount, schedule_interval, schedule_unit, schedule_days_of_month, monthly_equivalent, account_id, account_name,
       status, valid_from, valid_to, currency, monthly_equivalent_eur, last_valid_day,
       target_account_id, cashflow_class, income_eur, consumption_eur, principal_eur, saving_eur, fx_gap, starts_on, account_label,
       -- Jahresbetrag aus dem Betrag je Ausfuehrung, nie Monatswert mal 12 (Rundung)
       finance.fn_to_eur(finance.fn_annual_equivalent(amount, schedule_interval, schedule_unit,
                                                      COALESCE(cardinality(schedule_days_of_month), 1)), currency) AS annual_equivalent_eur
FROM finance.recurring_cashflow_classified
WHERE cashflow_class <> 'transfer';

-- ============================================================
-- VIEW: Account overview with live balance
-- Basis fast jeder Konten-Abfrage: accounts + der per Trigger gepflegte Saldo.
-- ============================================================
CREATE VIEW finance.account_overview AS
SELECT
    a.id,
    a.name,
    a.account_type,
    a.bank,
    a.account_number,
    -- Eigentuemer-Anzeige aus dem typisierten FK (core.fn_household_persons-Fenster; NULL=Haushalt).
    -- Output-Spaltenname bleibt account_holder (Consumer-stabil).
    COALESCE(ap.full_name, 'Haushalt')  AS account_holder,
    a.owner_person_id,
    a.currency,
    a.status,
    a.settlement_account_id,
    a.fixed_deposit_maturity_date,
    a.fixed_deposit_auto_renew,
    b.balance,
    b.updated_at  AS balance_updated_at,
    a.notes,
    -- Saldo in EUR-Basis fuer Roll-ups/Net-Worth.
    finance.fn_to_eur(b.balance, a.currency) AS balance_eur,
    finance.fn_account_label(a.emoji, a.account_type, a.name) AS label
FROM finance.accounts a
LEFT JOIN finance.account_balances b ON b.account_id = a.id
LEFT JOIN core.fn_household_persons() ap ON ap.person_id = a.owner_person_id;

-- ============================================================
-- VIEW: Savings goal account share  (die eine Quelle des Ziel-Anteils je Konto)
-- Je (Ziel, Konto): Anteil = getaggte Transfers (transactions.savings_goal_id: Raten-Haben-Bein, deposit/withdrawal/
-- relocate) + Journal savings_goal_reserve_entries (Zuordnung ohne Geldbewegung, Sparplan-Kauf, Umschichten, void).
-- Beide Quellen sind vorzeichen-roh und derived (YNAB-Assign/Firefly-Piggy: Zuordnung != Geldbewegung).
--   share_eur    = Summe je Zeile fn_to_eur(Betrag, Waehrung, Datum) — dieselbe Live-Semantik fuer beide Quellen
--                  (die Legs eines goal-Kaufs kuerzen sich nach EUR exakt).
--   share_native = Anteil in Kontowaehrung, nur fuer saldo-basierte Konten (fn_goal_pot_account_types): Tag-Legs sind
--                  per Definition in Kontowaehrung, Journal-Zeilen dort laut fn_book_savings_reservation ebenfalls.
--                  Depot: NULL (manual = EUR, sparplan_buy = Depot-Waehrung -> nativ nicht addierbar).
--   manual_eur   = Anteil aus Hand-Zuordnungen (kind='manual'): Startbestand/spaetere Zuordnung, kein Spartempo
--                  (savings_goal_progress rechnet ihn aus observed_monthly_rate heraus).
-- Konsumenten u. a.: savings_goal_progress, account_reserve_status, depot_reserve_status, savings_goal_reserve_breakdown,
--   fn_goal_reserve_accounts, fn_book_savings_reservation, fn_void_transaction.
-- ============================================================
CREATE VIEW finance.savings_goal_account_share AS
WITH legs AS (
    SELECT t.savings_goal_id AS goal_id, t.account_id, t.amount AS amount, a.currency AS currency,
           t.transaction_date AS fx_date, false AS is_manual
    FROM finance.transactions t
    JOIN finance.accounts a ON a.id = t.account_id
    WHERE t.savings_goal_id IS NOT NULL
    UNION ALL
    SELECT e.savings_goal_id, e.account_id, e.delta_native, e.currency, e.value_date, e.kind = 'manual'
    FROM finance.savings_goal_reserve_entries e
), legs_eur AS (
    -- EUR je Bein einmal (Kurs-Lookup), dann fuer Summe, Hand-Anteil und Luecke wiederverwendet
    SELECT l.*, finance.fn_to_eur(l.amount, l.currency, l.fx_date) AS eur
    FROM legs l
)
SELECT l.goal_id,
       g.status                                                       AS goal_status,
       l.account_id,
       a.name                                                         AS account_name,
       a.account_type,
       a.currency                                                     AS account_currency,
       sum(l.eur)                                                     AS share_eur,
       CASE WHEN a.account_type = ANY (finance.fn_goal_pot_account_types()) THEN sum(l.amount) END AS share_native,
       COALESCE(sum(l.eur) FILTER (WHERE l.is_manual), 0)             AS manual_eur,
       -- Ein Bein ohne Wechselkurs faellt sonst still aus share_eur (sum ignoriert NULL) -> als Luecke melden
       -- (Muster networth_by_asset_class.has_fx_gap).
       COALESCE(bool_or(l.amount <> 0 AND l.eur IS NULL), false)      AS has_fx_gap,
       finance.fn_account_label(a.emoji, a.account_type, a.name)      AS account_label
FROM legs_eur l
JOIN finance.savings_goals g ON g.id = l.goal_id
JOIN finance.accounts a ON a.id = l.account_id
GROUP BY l.goal_id, g.status, l.account_id, a.name, a.account_type, a.currency, a.emoji;

-- ============================================================
-- VIEW: Savings goal progress  (Reserve-Modell, Ziel-Tag-Envelope)
-- current_amount = aktuelle Reserve des Ziels = vorzeichen-rohe Summe aller mit dem Ziel markierten
-- Buchungen (transactions.savings_goal_id) — ueber beliebig viele Konten (Tagesgeld + Depot). Reserve-
-- Zufluss (Sparrate-Haben-Bein, Einmal-Summe) zaehlt +, Entnahme/Reserve-Abfluss zaehlt - => eine Entnahme
-- senkt den Fortschritt automatisch (Fall "Erspartes anderweitig gebraucht"). Etablierter Standard
-- (YNAB/Actual-Umschlag, Firefly-Piggy): Fortschritt = aktueller Topf-Stand, nicht die Summe der Einzahlungen.
--   * Nur das Reserve-Bein wird getaggt (das Haben-Bein der Rate-Umbuchung; nie beide Beine -> sonst Netto-0).
--     Die Stempelung macht fn_book_recurring_transfer (Rate eines Ziels); Entnahme/Einmal tragen das Tag direkt.
--   * Kein Tag und kein Journal -> current_amount 0 (Defensiv-Zweig; ein Ziel ohne Reserve-Bewegung hat 0).
--   * Journal-Term = signed SUM(savings_goal_reserve_entries, je Zeile via fn_to_eur nach EUR) je Ziel (append-only,
--     derived -> driftfrei), additiv zum Tag-Term; auf jedem zuordenbaren Konto (Zuordnung ohne
--     Geldbewegung). Beides liefert savings_goal_account_share. Der Depot-Marktwert ist nur Deckung.
-- Erkenntnis-Fakten (DB rechnet, LLM reasoned darueber): expected_percent (Plan-Messlatte bei Raten-Ziel, sonst Zeit-Pace), pace_drift_pp,
--   observed_monthly_rate, projected_completion_date (beim beobachteten Tempo), required_catchup_rate
--   (um das Zieldatum zu halten). Anker durchgaengig created_at; Div/0 + Vorzeichen geguardet
--   (projected/catchup = NULL bei gedecktem Ziel bzw. Zieldatum nicht in der Zukunft). Toleranz-Schwelle
--   bewusst nicht hier — der Advisor wendet drift_pace_pp an.
-- Traegt beneficiary_person_id (beguenstigte Person je Ziel; NULL = Haushalt) ->
--   Pro-Kind-Ziel-Fortschritt; Fortschritt haengt am Ziel-rp, nicht am finanzierenden Konto (orthogonal).
-- Output-Spaltennamen current_amount/progress_percent sind consumer-stabil (fn_advisor_review liest sie namentlich).
-- ============================================================
CREATE VIEW finance.savings_goal_progress AS
WITH share AS (
    -- Tag-Term + Journal-Term je Ziel aus der einen Quelle savings_goal_account_share (EUR je Zeile, Live-Semantik).
    -- Der Marktwert eines Depots ist nur Deckel/Deckung (depot_reserve_status), nie der Fortschritt -> eine
    -- Kurs-Explosion blaeht current_amount nicht auf.
    -- manual = Hand-Zuordnungen (Startbestand), aus dem Spartempo herausgerechnet. Eine manual-Zeile mit source_tx_id ist eine
    -- echte Buchung, die fn_close_savings_goal beim Abbrechen festhielt: nach dem Wieder-Oeffnen bleibt sie Spartempo. In
    -- manual_eur steht sie weiter, fn_savings_goal_expected braucht sie dort.
    SELECT s.goal_id, sum(s.share_eur) AS saved,
           sum(s.manual_eur) - COALESCE((SELECT sum(finance.fn_to_eur(e.delta_native, e.currency, e.value_date))
                                           FROM finance.savings_goal_reserve_entries e
                                          WHERE e.savings_goal_id = s.goal_id AND e.kind = 'manual' AND e.source_tx_id IS NOT NULL), 0) AS manual,
           bool_or(s.has_fx_gap) AS fx_gap
    FROM finance.savings_goal_account_share s
    GROUP BY s.goal_id
),
-- saved = aktueller Reserve-Stand (Tags + Journal). Eine Quelle fuer alle Erkenntnis-Fakten unten (sonst driften
-- current_amount und progress/pace auseinander).
-- measurable = FALSE genau dann, wenn die Raten-rp des Ziels gerade laeuft (Praedikat wie
-- active_recurring_payments) und keinen Topf hat (target_account_id NULL): die Rate geht dann als nackte
-- Abbuchung unverfolgt vom Konto ab -> Fortschritt/Tempo sind nicht messbar (statt Dauer-"hinter Plan").
-- Beendete/pausierte Raten + einmalige getaggte Einzahlungen bzw. Journal-Eintraege bleiben messbar.
base AS (
    SELECT g.*,
           coalesce(s.saved, 0) AS saved,
           coalesce(s.fx_gap, false) AS fx_gap,
           -- Spartempo-Basis: was nicht aus Hand-Zuordnung stammt (nie negativ; eine Entnahme senkt es mit). Eine
           -- negative Netto-Zuordnung (Zuordnung unter schon eingezahltes Geld gesenkt) ist kein Spartempo -> bei 0 gekappt.
           GREATEST(coalesce(s.saved, 0) - GREATEST(coalesce(s.manual, 0), 0), 0) AS paced,
           -- ueber die ganze Vorgaenger-Kette: eine alte, noch laufende Zeile ohne Topf zaehlt mit, auch wenn
           -- der Kopf (auf den das Ziel zeigt) erst spaeter gilt.
           NOT EXISTS (SELECT 1
                       FROM finance.fn_recurring_lineage(g.recurring_payment_id) lid
                       JOIN finance.recurring_payments rp ON rp.id = lid
                       WHERE rp.status = 'active'
                         AND rp.valid_from <= current_date
                         AND (rp.valid_to IS NULL OR rp.valid_to > current_date)
                         AND rp.target_account_id IS NULL) AS measurable,
           -- Plan-Messlatte (EUR) bei Raten-Ziel; NULL = Rueckfall auf die Kalendertage (Regeln in der fn)
           finance.fn_savings_goal_expected(g.id) AS plan_expected
    FROM finance.savings_goals g
    LEFT JOIN share s ON s.goal_id = g.id
)
SELECT
    b.id,
    b.name,
    b.goal_type,
    b.target_amount,
    b.target_date,
    b.saved                                             AS current_amount,
    b.target_amount - b.saved                           AS remaining_amount,
    CASE
        WHEN b.target_amount > 0 AND b.measurable
        THEN round(b.saved / b.target_amount * 100, 2)
        ELSE NULL
    END                                                 AS progress_percent,
    (b.target_date - current_date)                      AS days_remaining,
    -- erwartet = was laut Ratenplan bis heute faellig war (b.plan_expected, fn_savings_goal_expected); ohne Plan-Messung
    -- (keine Raten-Kette, Sparplan-Quelle, Rate pausiert/beendet) linearer Zeit-Pace elapsed/total seit created_at.
    -- NULL wenn weder noch (Zieldatum nicht nach created_at)
    CASE WHEN b.plan_expected IS NOT NULL
         THEN round(b.plan_expected / b.target_amount * 100, 2)
         WHEN b.target_date > b.created_at::date
         THEN round(LEAST(GREATEST((current_date - b.created_at::date)::numeric
                                   / (b.target_date - b.created_at::date), 0), 1) * 100, 2)
         ELSE NULL END                                  AS expected_percent,
    -- pace_drift_pp = erwartet - tatsaechlich (positiv = hinter Plan); NULL wenn nicht messbar
    CASE WHEN b.plan_expected IS NOT NULL AND b.measurable
         THEN round((b.plan_expected - b.saved) / b.target_amount * 100, 2)
         WHEN b.target_date > b.created_at::date AND b.target_amount > 0 AND b.measurable
         THEN round(LEAST(GREATEST((current_date - b.created_at::date)::numeric
                                   / (b.target_date - b.created_at::date), 0), 1) * 100
                    - b.saved / b.target_amount * 100, 2)
         ELSE NULL END                                  AS pace_drift_pp,
    -- beobachtetes Monatstempo = bisher gespart (ohne Hand-Zuordnungen: ein Startbestand von 2000 ist kein Tempo von
    -- 2000/Monat) / vergangene Monate (GREATEST(1,..)-Guard). NULL bei paced<=0 (kein negatives "Spartempo").
    CASE WHEN b.paced > 0 AND b.measurable
         THEN round(b.paced
              / GREATEST(1, (current_date - b.created_at::date)::numeric / finance.fn_days_per_month()), 2)
         ELSE NULL END                                  AS observed_monthly_rate,
    -- voraussichtliches Erreichungs-Datum beim beobachteten Tempo; NULL wenn Tempo 0 oder bereits gedeckt
    CASE WHEN b.paced > 0 AND b.target_amount - b.saved > 0 AND b.measurable
         THEN (current_date + (round(
                 (b.target_amount - b.saved)
                 / (b.paced
                    / GREATEST(1, (current_date - b.created_at::date)::numeric / finance.fn_days_per_month()))
                 * finance.fn_days_per_month())::int) * interval '1 day')::date
         ELSE NULL END                                  AS projected_completion_date,
    -- noetige Nachhol-Rate pro Monat, um das Zieldatum zu halten; NULL wenn Zieldatum nicht in der Zukunft oder gedeckt. Bei
    -- monatlicher Rate geteilt durch die Raten, die bis dahin noch abgehen, sonst durch die Kalendermonate (aufgerundet)
    CASE WHEN b.target_date > current_date AND b.target_amount - b.saved > 0 AND b.measurable
         THEN round((b.target_amount - b.saved)
                    / COALESCE((SELECT NULLIF(finance.fn_savings_goal_open_rates(rp.id, b.target_date, current_date - 9), 0) FROM finance.recurring_payments rp
                                 WHERE rp.id = b.recurring_payment_id AND rp.schedule_unit = 'month' AND rp.schedule_interval = 1 AND rp.schedule_days_of_month IS NULL),
                               GREATEST(1, ceil((b.target_date - current_date)::numeric / finance.fn_days_per_month()))), 2)
         ELSE NULL END                                  AS required_catchup_rate,
    b.recurring_payment_id,
    b.beneficiary_person_id,
    b.priority,                                          -- Engpass-Reihung (kleiner = wichtiger; NULL = unpriorisiert)
    b.status,
    b.notes,
    b.measurable                                        AS progress_measurable,
    b.saved - b.paced                                   AS earmarked_amount,     -- davon Hand-Zuordnung (EUR)
    b.real_estate_id,                                   -- gesetzt = Instandhaltungsruecklage (ohne Ziel/Datum -> Prozent/Rest/Pace NULL)
    b.fx_gap                                            AS has_fx_gap,           -- ein Ziel-Anteil ohne Wechselkurs: current_amount zu niedrig
    -- Rueckstand in EUR = Soll-Stand heute (Plan-Messlatte bzw. linearer Zeit-Pace wie pace_drift_pp, ungerundet) minus
    -- Gespartes, >= 0; NULL ohne Messbarkeit oder bei fx-Luecke (der Stand waere zu niedrig, der Rueckstand zu hoch).
    CASE WHEN b.plan_expected IS NOT NULL AND b.measurable AND NOT b.fx_gap
         THEN round(GREATEST(b.plan_expected - b.saved, 0), 2)
         WHEN b.target_date > b.created_at::date AND b.target_amount > 0 AND b.measurable AND NOT b.fx_gap
         THEN round(GREATEST(LEAST(GREATEST((current_date - b.created_at::date)::numeric
                                            / (b.target_date - b.created_at::date), 0), 1) * b.target_amount
                             - b.saved, 0), 2)
         ELSE NULL END                                  AS behind_amount
FROM base b;

-- ============================================================
-- VIEW: Account reserve status  (proaktiver Reserve-Waechter)
-- Pro aktivem saldo-basiertem Konto (fn_goal_pot_account_types; Depots deckt depot_reserve_status per Marktwert —
--   ihr Buch-Saldo ~0 laege sonst immer unter der Zuordnung = Schein-Breach): live-Saldo vs. der darauf fuer aktive
--   Sparziele reservierte Betrag.
--   reserved = Summe savings_goal_account_share.share_native (Tags + Journal) ueber aktive Ziele, in der
--     Waehrung des Kontos -> Saldo vs. reserviert ist apfel-zu-apfel, kein FX. Quelle ist dieselbe wie
--     savings_goal_progress, nur per-Konto statt per-Ziel gruppiert.
--   breach = reserved>0 AND balance<reserved -> der Saldo deckt die zurueckgelegte Reserve nicht mehr
--     (der Owner hat „in seinen Sparbetrag eingegriffen"). Etablierter Standard: YNAB „Warn when target balance
--     not reached", Firefly „account balance >= sum of piggy allocations" — bei uns advisory (nie blockierend).
--   shortfall = GREATEST(reserved-balance, 0) (nie NULL; balance/reserved per COALESCE).
-- Wichtig (Tag-Envelope, per-Konto nicht per-Ziel): der Konto-Saldo poolt alle Earmarks -> „aus welchem Ziel
--   kam dieser Euro?" ist keine reale Tatsache; das ist eine Konto-Liquiditaets-Sicht. Per-Ziel-Drill-down
--   beantwortet der Agent on demand aus savings_goal_progress.
-- Ein completed/cancelled-Ziel faellt aus dem status='active'-Join -> es gibt seine Reserve frei -> ein Konto
--   kann dadurch ent-breachen (kein Bug). Ein hart-geloeschtes Ziel: savings_goal_id ON DELETE SET NULL -> der
--   Tag faellt automatisch raus.
-- Konsumenten: fn_reserve_breach (per-Konto-Read fuer den Buch-fn-Fold), fn_advisor_review (reserve_coverage),
--   finance_ro (Drill-down) — Lesezugriff aus dem schema-weiten GRANT (wie alle Views, kein per-View-GRANT).
-- ============================================================
CREATE VIEW finance.account_reserve_status AS
SELECT a.id                                             AS account_id,
       a.name                                           AS account_name,
       finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
       a.currency,
       COALESCE(b.balance, 0)                           AS balance,
       COALESCE(r.reserved, 0)                          AS reserved,
       GREATEST(COALESCE(r.reserved, 0) - COALESCE(b.balance, 0), 0) AS shortfall,
       (COALESCE(r.reserved, 0) > 0 AND COALESCE(b.balance, 0) < COALESCE(r.reserved, 0)) AS breach
FROM finance.accounts a
LEFT JOIN finance.account_balances b ON b.account_id = a.id
LEFT JOIN (
    SELECT s.account_id, sum(GREATEST(s.share_native, 0)) AS reserved  -- Tags + Journal je Konto, nur aktive Ziele; je Ziel bei 0 gekappt
    FROM finance.savings_goal_account_share s
    WHERE s.goal_status = 'active'
    GROUP BY s.account_id
) r ON r.account_id = a.id
WHERE a.status = 'active'
  AND a.account_type = ANY (finance.fn_goal_pot_account_types());

-- ============================================================
-- VIEW: Real estate overview with associated debt and net equity
-- Joins properties with their outstanding loans (via real_estate_id; active oder paused =
-- finance.fn_loan_is_outstanding, sonst fehlte ein pausierter Kredit im Eigenkapital)
-- and the loan accounts' current Restschuld (negative balance).
-- net_equity = current_value + associated_debt (debt is negative). active_loan_count zaehlt nur aktive.
-- has_fx_gap: eine Restschuld in Fremdwaehrung ohne Kurs fiele sonst still als 0 aus der Summe.
-- ============================================================
CREATE VIEW finance.real_estate_overview AS
SELECT
    re.id,
    re.name,
    re.current_value,
    re.value_updated_at,
    -- Eigentuemer-Anzeige aus dem typisierten FK (NULL=Haushalt); Name bleibt owner.
    COALESCE(rep.full_name, 'Haushalt')  AS owner,
    re.owner_person_id,
    re.status,
    -- Multi-Waehrung: Restschuld in EUR konvertieren (Loan-Konto-Waehrung); current_value gilt als EUR.
    coalesce(sum(finance.fn_to_eur(b.balance, ka.currency)), 0)                AS associated_debt,    -- negative, EUR
    re.current_value + coalesce(sum(finance.fn_to_eur(b.balance, ka.currency)), 0) AS net_equity,
    count(l.id) FILTER (WHERE l.status = 'active')      AS active_loan_count,
    re.notes,
    COALESCE(bool_or(b.balance <> 0 AND finance.fn_to_eur(b.balance, ka.currency) IS NULL), false) AS has_fx_gap,
    re.living_area_m2,                                   -- Instandhaltungsruecklage
    re.year_built
FROM finance.real_estate re
LEFT JOIN finance.loans l
    ON l.real_estate_id = re.id AND finance.fn_loan_is_outstanding(l.status)
LEFT JOIN finance.account_balances b
    ON b.account_id = l.loan_account_id
LEFT JOIN finance.accounts ka
    ON ka.id = l.loan_account_id
LEFT JOIN core.fn_household_persons() rep ON rep.person_id = re.owner_person_id
GROUP BY re.id, re.name, re.current_value, re.value_updated_at,
         rep.full_name, re.owner_person_id, re.status, re.notes, re.living_area_m2, re.year_built;

-- ============================================================
-- VIEW: maintenance_reserve_status (Instandhaltungsruecklage)
-- Je aktiver Immobilie (plus jede verkaufte, deren Ruecklage noch aktiv ist): Empfehlung nach II. BV
-- (finance.fn_maintenance_reserve_rate, NULL ohne Flaeche/Baujahr), die aktive Ruecklage (savings_goals.real_estate_id),
-- ihr Stand (savings_goal_progress.current_amount) und die eingestellte Monatsrate in EUR = Kopf der Raten-Kette
-- (auf ihn zeigt das Ziel immer), solange er aktiv und nicht beendet ist - auch wenn die erste Abbuchung erst kommt
-- (sonst meldete der Advisor direkt nach dem Anlegen "0 EUR laufen"). 0 ohne laufende Rate, NULL ohne Ruecklage oder
-- ohne Kurs fuer die Konto-Waehrung (has_fx_gap; ein fehlender Kurs faellt nie still als 0 aus).
-- gap_monthly_eur = Empfehlung - eingestellte Rate (positiv = darunter).
-- Konsumenten: fn_advisor_review (maintenance_reserve_low/_missing, Digest), Agent-Reads (postgres_select).
-- ============================================================
CREATE VIEW finance.maintenance_reserve_status AS
WITH base AS (
    SELECT re.id, re.name, re.status AS property_status, re.living_area_m2, re.year_built,
           finance.fn_maintenance_reserve_rate(re.living_area_m2, re.year_built) AS rec,
           g.id AS goal_id, g.name AS goal_name, g.recurring_payment_id
    FROM finance.real_estate re
    LEFT JOIN finance.savings_goals g ON g.real_estate_id = re.id AND g.status = 'active'
    WHERE re.status = 'active' OR g.id IS NOT NULL
),
run AS (
    SELECT b.goal_id,
           CASE WHEN b.goal_id IS NULL THEN NULL
                WHEN rp.id IS NULL THEN 0
                ELSE round(finance.fn_to_eur(abs(rp.monthly_equivalent), a.currency), 2) END AS monthly_eur,
           rp.id IS NOT NULL AND finance.fn_to_eur(abs(rp.monthly_equivalent), a.currency) IS NULL AS fx_gap
    FROM base b
    LEFT JOIN finance.recurring_payments rp
           ON rp.id = b.recurring_payment_id AND rp.status = 'active'
          AND (rp.valid_to IS NULL OR rp.valid_to > current_date)
    LEFT JOIN finance.accounts a ON a.id = rp.account_id
)
SELECT b.id                                                       AS real_estate_id,
       b.name                                                     AS real_estate_name,
       b.property_status,
       b.living_area_m2,
       b.year_built,
       CASE WHEN (b.rec->>'ok')::boolean THEN (b.rec->>'age_years')::int END       AS age_years,
       CASE WHEN (b.rec->>'ok')::boolean THEN b.rec->>'band' END                   AS band,
       CASE WHEN (b.rec->>'ok')::boolean THEN (b.rec->>'rate_eur_m2')::numeric END AS rate_eur_m2,
       CASE WHEN (b.rec->>'ok')::boolean THEN (b.rec->>'monthly_eur')::numeric END AS recommended_monthly,
       b.goal_id,
       b.goal_name,
       CASE WHEN b.goal_id IS NOT NULL THEN round(COALESCE(p.current_amount, 0), 2) END AS saved_eur,
       r.monthly_eur                                              AS running_monthly_eur,
       CASE WHEN (b.rec->>'ok')::boolean AND b.goal_id IS NOT NULL
            THEN (b.rec->>'monthly_eur')::numeric - r.monthly_eur END                AS gap_monthly_eur,
       COALESCE(r.fx_gap, false)                                  AS has_fx_gap,
       -- Jahresbetrag der Empfehlung (Flaeche x Satz) fuer die Herleitung in der Mini-App
       CASE WHEN (b.rec->>'ok')::boolean THEN (b.rec->>'annual_eur')::numeric END  AS recommended_annual
FROM base b
LEFT JOIN run r ON r.goal_id = b.goal_id
LEFT JOIN finance.savings_goal_progress p ON p.id = b.goal_id;

-- ============================================================
-- VIEW: Pension overview (net-worth building block)
-- One row per pension provision + the linked Beitrag (recurring_payment) if any.
-- current_value may be NULL (e.g. statutory) -> excluded from net-worth sums by callers.
-- Beitrag je Abbuchung + Rhythmus kommen aus dem heute gueltigen Glied der Beitrags-Kette; monthly_contribution
-- ist der daraus abgeleitete Monatswert (rp.monthly_equivalent; roh rp.amount waere bei jaehrlichem Beitrag falsch).
-- ============================================================
CREATE VIEW finance.pension_overview AS
SELECT
    p.id,
    p.name,
    p.pension_type,
    p.provider,
    p.contract_number,
    -- Eigentuemer-Anzeige aus dem typisierten FK (NULL=Haushalt); Name bleibt owner.
    COALESCE(pp.full_name, 'Haushalt')                 AS owner,
    p.owner_person_id,
    p.current_value,
    p.value_updated_at,
    p.guaranteed_monthly_pension,
    p.retirement_start_date,
    rc.monthly_equivalent                              AS monthly_contribution,  -- negative (expense) or NULL, Monatswert
    p.recurring_payment_id,
    p.status,
    p.notes,
    abs(rc.amount)                                     AS contribution_amount,   -- Beitrag je Abbuchung
    rc.schedule_interval,
    rc.schedule_unit
FROM finance.pension p
LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(p.recurring_payment_id, current_date)
LEFT JOIN core.fn_household_persons() pp ON pp.person_id = p.owner_person_id;

-- ============================================================
-- VIEW: Currently active insurances
-- Filters to insurances whose cover still runs and joins the debit account name: aktiv und nicht beendet, oder gekuendigt
-- mit einem Ende, das noch nicht erreicht ist (bis dahin gilt der Schutz und der Beitrag laeuft).
-- Eine Quelle: Beitrag je Abbuchung, Rhythmus, Tag und Konto aus dem heute gueltigen Glied der
-- Beitrags-Kette, das Vertragsende (valid_to, exklusiv) vom Kopf der Kette. annual_premium/monthly_equivalent sind
-- abgeleitet (fn_annual_equivalent bzw. rp.monthly_equivalent; Spaltennamen consumer-stabil, positiv). Ohne
-- Beitrags-Kette (beitragsfreie Police) sind die Beitrags-Spalten NULL.
-- Bewusst kein Filter auf valid_from: ohne genannten Vertragsbeginn steht dort die erste Abbuchung,
-- beim Erfassen meist die naechste. Bei uns anders als active_recurring_payments:
-- dort entscheidet der Start, ob gerade gezahlt wird, hier nur, ob der Vertrag existiert (Cashflow liest die Beitrags-rp).
-- ============================================================
CREATE VIEW finance.active_insurances AS
SELECT
    i.id,
    i.name,
    i.insurance_company,
    i.policy_number,
    -- Anzeige aus dem typisierten FK (NULL=Haushalt); Name bleibt policyholder.
    COALESCE(ip.full_name, 'Haushalt')  AS policyholder,
    i.policyholder_person_id,
    finance.fn_annual_equivalent(abs(rc.amount), rc.schedule_interval, rc.schedule_unit,
                                 COALESCE(cardinality(rc.schedule_days_of_month), 1)) AS annual_premium,
    -rc.monthly_equivalent              AS monthly_equivalent,
    rc.schedule_interval,
    rc.schedule_unit,
    rc.schedule_day_of_month,
    i.valid_from,
    hd.valid_to,
    rc.account_id,
    a.name  AS account_name,
    finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
    i.notes,
    abs(rc.amount)                      AS premium_amount,      -- Beitrag je Abbuchung
    i.recurring_payment_id,
    -- Inklusives Vertragsende. valid_to bleibt, weil Monitor-Trigger freies SQL auf dieser View speichern koennen.
    finance.fn_recurring_last_valid_day(i.recurring_payment_id) AS last_valid_day
FROM finance.insurances i
LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(i.recurring_payment_id, current_date)
LEFT JOIN finance.recurring_payments hd ON hd.id = i.recurring_payment_id
LEFT JOIN finance.accounts a ON a.id = rc.account_id
LEFT JOIN core.fn_household_persons() ip ON ip.person_id = i.policyholder_person_id
WHERE COALESCE(finance.fn_recurring_last_valid_day(i.recurring_payment_id), CASE WHEN i.status = 'active' THEN current_date END) >= current_date
  -- vor der ersten Abbuchung gekuendigt: nur leere Glieder [x,x), ihr letzter Tag x-1 liegt in der Zukunft, Schutz gab es nie
  AND (i.status = 'active' OR EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(i.recurring_payment_id))
                                         AND r.valid_to > GREATEST(r.valid_from, current_date)));

-- ============================================================
-- VIEW: Depot holdings with account name, book value and live market value
-- book_value      = shares * average_purchase_price (Gewinn-Basis, immer gefuellt).
-- market_value    = shares * juengster market_prices.price (NULL wenn kein Live-Kurs vorliegt -> ehrlich
--                   "noch kein Kurs" statt Buchwert-Fallback; der COALESCE-Fallback gilt nur im Summen-
--                   Roll-up networth_by_asset_class, nie in dieser Anzeige-View, sonst suggeriert
--                   unrealized_gain_eur=0 faelschlich "kein Gewinn"). price_as_of=NULL = derselbe Zustand.
--                   Nach einem Split zaehlt erst ein Kurs vom Tag danach (fn_holding_prices).
-- Die Kurs-Waehrung ist die im market_prices gespeicherte (= COALESCE(quote_currency, currency)) ->
-- die EUR-Konvertierung nimmt lp.price_currency, der Buchwert h.currency.
-- ============================================================
CREATE VIEW finance.depot_holdings_overview AS
SELECT
    h.id,
    h.account_id,
    a.name                                              AS account_name,
    finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
    a.account_type,
    h.isin,
    h.symbol,
    h.name,
    h.shares,
    h.average_purchase_price,
    round(h.shares * h.average_purchase_price, 2)       AS book_value,
    h.currency,
    h.updated_at,
    -- Buchwert in EUR-Basis fuer Portfolio-Roll-ups.
    finance.fn_to_eur(round(h.shares * h.average_purchase_price, 2), h.currency) AS book_value_eur,
    -- Live-Marktwert (NULL wenn kein Kurs): market_value nativ in lp.price_currency, _eur konvertiert,
    -- price_as_of als Kurs-Datum, unrealized_gain_eur = Marktwert_eur - Buchwert_eur (alle NULL ohne Kurs).
    lp.as_of                                            AS price_as_of,
    round(h.shares * lp.price, 2)                       AS market_value,
    finance.fn_to_eur(round(h.shares * lp.price, 2), lp.price_currency)          AS market_value_eur,
    finance.fn_to_eur(round(h.shares * lp.price, 2), lp.price_currency)
        - finance.fn_to_eur(round(h.shares * h.average_purchase_price, 2), h.currency) AS unrealized_gain_eur,
    -- Die Tool-Descriptions (sell/set/delete holding) sprechen von "holding_id from
    -- depot_holdings_overview"; die Spalte muss so heissen, sonst scheitert die Abfrage des Agenten.
    h.id                                                AS holding_id,
    -- market_value steht in der Kurs-Waehrung (USD bei einer US-Notierung), die
    -- Zeile traegt sonst nur die Buchwert-Waehrung (h.currency) -> price_currency macht das fuer freies SQL sichtbar;
    -- asset_class fuer den Anlageklassen-Schritt des Beraters (ungetaggte/unmapped Positionen benennen).
    lp.price_currency,
    h.asset_class,
    -- ok | stale | missing | pending aus finance.fn_holding_prices (Init-Helfer; dieselbe Regel wie
    -- fn_holding_price_status/fn_advisor_review) -> der Agent sagt "Kurs fehlt/veraltet", nach einem Split "Kurs folgt".
    lp.status                                           AS price_status,
    -- Der juengste Kurs selbst (in price_currency) fuer die Anzeige
    -- "Kurs 148,60 $" bei Fremdwaehrung, statt ihn aus market_value / shares zurueckzurechnen.
    lp.price                                            AS latest_price,
    -- nur fuer Summen (depot_reserve_status, fn_depot_cover_state): wie market_value_eur, nach einem Split bis zum neuen Kurs
    -- der letzte bekannte Wert
    finance.fn_to_eur(round(h.shares * lp.sum_price, 2), lp.sum_currency)        AS sum_value_eur
FROM finance.depot_holdings h
JOIN finance.accounts a ON a.id = h.account_id
LEFT JOIN finance.fn_holding_prices() lp ON lp.holding_id = h.id
WHERE h.shares > 0;   -- hide fully sold-off positions (shares=0)

-- ============================================================
-- VIEW: Eltern-Scope-Cashflow (Custodial off-budget)
-- Anders als monthly_cashflow_overview (= Gesamt-Familie, Transfers strukturell neutral) zeigt diese
-- View den Eltern-Blick: ein Eltern->Kind-Transfer verlaesst das Eltern-Budget und zaehlt als Ausgabe
-- (Geld bleibt im Familienvermoegen, ist aber dem Kind geschenkt). Standard YNAB/Actual: Transfer auf ein
-- off-budget-Konto = kategorisierte Ausgabe. Erkennung ausschliesslich ueber die Owner-Rolle des Kontos
-- (owner_person_id -> role='child' via core.fn_household_persons(), dem publizierten DEFINER-Lesefenster —
-- finance liest agent.persons nie direkt, .claude/rules/sql.md Cross-Schema-Read-Regel), nie ueber
-- Verwendungszweck/Text. Regeln:
--   * Quell-Konto-Owner = child  -> raus (Kind-eigene Bewegung, kein Eltern-Cashflow; z. B. Kind-Sparplan).
--   * Transfer (target_account_id gesetzt): nur rein, wenn Ziel-Konto-Owner = child (Eltern->Kind = Ausgabe);
--     own<->own / Eltern->Eltern-Transfer bleibt neutral (raus).
--   * Nicht-Transfer (target NULL) eines Nicht-Kind-Kontos -> zaehlt wie im Familie-Scope.
-- Doppelzaehl-Schutz: im 200-EUR-Szenario zaehlt der Eltern-Scope den Transfer (-200), der Familie-Scope den
-- Kind-Sparplan (-200) — nie beide in einem Scope. Der freie Transfer-name bleibt unveraendert (kein gespeichertes
-- "Sparen fuers Kind"); is_child_transfer ist ein abgeleitetes Anzeige-Label (render-at-fetch).
-- Klasse + EUR-Anteile aus recurring_cashflow_classified (dieselbe Klassifikation wie die Familie).
-- Im Eltern-Blick wird ein Eltern->Kind-Transfer ohne Sparziel (Familie: 'transfer') zu 'consumption' (Geschenk);
-- eine Sparziel-Rate in einen eigenen Topf (saving) bleibt drin, own<->own sonst raus.
-- ============================================================
CREATE VIEW finance.parent_cashflow_overview AS
SELECT
    c.id,
    c.name,
    c.amount,
    c.schedule_interval,
    c.schedule_unit,
    c.schedule_days_of_month,
    c.monthly_equivalent,
    c.account_id,
    c.account_name,
    c.account_label,
    c.status,
    c.valid_from,
    c.valid_to,
    c.currency,
    c.monthly_equivalent_eur,
    -- abgeleitetes Label (kein gespeicherter Wert): Eltern->Kind-Transfer
    (c.target_account_id IS NOT NULL AND tgtp.role = 'child') AS is_child_transfer,
    c.last_valid_day,
    c.target_account_id,
    CASE WHEN c.cashflow_class = 'transfer' THEN 'consumption' ELSE c.cashflow_class END AS cashflow_class,
    c.income_eur,
    CASE WHEN c.cashflow_class = 'transfer' THEN c.monthly_equivalent_eur ELSE c.consumption_eur END AS consumption_eur,
    c.principal_eur,
    c.saving_eur,
    c.fx_gap,
    c.starts_on
FROM finance.recurring_cashflow_classified c
LEFT JOIN core.fn_household_persons() srcp ON srcp.person_id = c.account_owner_person_id
LEFT JOIN finance.accounts ta ON ta.id = c.target_account_id
LEFT JOIN core.fn_household_persons() tgtp ON tgtp.person_id = ta.owner_person_id
WHERE srcp.role IS DISTINCT FROM 'child'                       -- Kind-eigene Bewegungen raus
  AND (c.target_account_id IS NULL                             -- Nicht-Transfer
       OR tgtp.role = 'child'                                  -- Eltern->Kind-Transfer
       OR c.cashflow_class IN ('saving', 'saving_internal'));  -- Sparziel-Rate in einen eigenen Topf

-- ============================================================
-- VIEW: Cashflow-Summen je Scope — eine Aggregation fuer Familie ('family') und Eltern ('parent')
-- Genau eine Zeile je Scope (VALUES-Liste, auch ohne Zahlungen). Summiert die Klassen-Anteile (EUR, Ausgaben <= 0):
--   monthly_income / monthly_consumption (inkl. Kreditzins) / monthly_principal (Tilgung)
--   monthly_obligations    = Konsum + Tilgung (Pflichtausgaben; Basis Notreserve/Runway)
--   monthly_free           = Einnahmen + Pflichtausgaben (frei verfuegbar; < 0 = cashflow_coverage)
--   monthly_saving         = Sparplaene + Sparziel-Raten + Vorsorge-Beitraege (ohne gegenfinanzierten Anteil)
--   monthly_from_investments = was P2P/Festgeld im Monat beitraegt: laufende Uebertraege auf ein Zahlkonto (fn_account_is_payment)
--                            minus Gegenrichtung ohne Ziel, dazu eine Sparziel-Rate, die direkt aus der Geldanlage kommt
--                            (saving_eur: verlaesst das Konto nicht, steht aber in monthly_saving). Nie < 0. Umschichtung,
--                            kein Einkommen: zaehlt nie zu frei. Texte sagen „aus Geldanlagen“, nie „auf dein Konto“.
--   monthly_account_change = frei + Sparen + aus Geldanlagen = echte Kontoveraenderung (< 0 bei frei >= 0 = savings_squeeze)
--   has_fx_gap             = eine Zeile ohne EUR-Kurs (Summen dann unvollstaendig, nie still 0)
--   investments_fx_gap     = dasselbe nur fuer monthly_from_investments (eigenes Feld: frei und Runway bleiben vollstaendig)
-- COALESCE je Summe: eine Klasse ohne Zeilen (oder nur mit FX-Luecken) ist 0, nie NULL -> die abgeleiteten
-- Spalten kippen nie still auf NULL; leere Quelle = alles 0 + Zaehler 0 (Konsumenten guarden darauf).
-- Bewusst neue Namen (nicht monthly_expenses/monthly_net/liquidity_net weiterverwenden):
-- gespeicherte Alt-Abfragen schlagen laut fehl statt still umzudeuten. Insurances laufen ueber ihre rp.
-- ============================================================
-- fn_account_is_payment: Zahlkonto = Geldkonto, von dem Ausgaben, Raten oder Alltag abgehen. Ein reines Sparkonto ist keins, auch
-- wenn es Geld ans Giro weitergibt: Wie viel dort ankommt, sagt der Zufluss nicht, im Zweifel warnt savings_squeeze zu frueh.
-- Steht hier, weil die View sie beim Anlegen braucht; plpgsql, weil sie Funktionen aus spaeteren Dateien liest (late-bound).
CREATE OR REPLACE FUNCTION finance.fn_account_is_payment(p_account_id int)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1
        FROM finance.accounts a
        WHERE a.id = p_account_id AND a.account_type IN ('cash', 'wallet')
          AND (EXISTS (SELECT 1 FROM finance.recurring_cashflow_classified o
                       WHERE o.account_id = a.id AND o.cashflow_class NOT IN ('income', 'transfer'))
               OR EXISTS (SELECT 1 FROM finance.fn_account_everyday_per_day(a.id) e WHERE e.spends)));
END;
$$;

CREATE VIEW finance.cashflow_summary_by_scope AS
SELECT sc.scope,
       t.inc                        AS monthly_income,
       t.cons                       AS monthly_consumption,
       t.princ                      AS monthly_principal,
       t.cons + t.princ             AS monthly_obligations,
       t.inc + t.cons + t.princ     AS monthly_free,
       t.sav                        AS monthly_saving,
       t.inc + t.cons + t.princ + t.sav + i.inflow AS monthly_account_change,
       t.has_fx_gap, t.income_count, t.consumption_count, t.loan_count, t.saving_count,
       i.inflow                     AS monthly_from_investments,
       i.fx_gap                     AS investments_fx_gap
FROM (VALUES ('family'), ('parent')) sc(scope)
CROSS JOIN LATERAL (
    SELECT COALESCE(sum(r.income_eur), 0)      AS inc,
           COALESCE(sum(r.consumption_eur), 0) AS cons,
           COALESCE(sum(r.principal_eur), 0)   AS princ,
           COALESCE(sum(r.saving_eur), 0)      AS sav,
           COALESCE(bool_or(r.fx_gap), false)  AS has_fx_gap,
           count(*) FILTER (WHERE r.cashflow_class = 'income')      AS income_count,
           count(*) FILTER (WHERE r.cashflow_class = 'consumption') AS consumption_count,
           count(*) FILTER (WHERE r.cashflow_class = 'loan')        AS loan_count,
           count(*) FILTER (WHERE r.cashflow_class = 'saving')      AS saving_count
    FROM (SELECT cashflow_class, income_eur, consumption_eur, principal_eur, saving_eur, fx_gap
          FROM finance.monthly_cashflow_overview WHERE sc.scope = 'family'
          UNION ALL
          SELECT cashflow_class, income_eur, consumption_eur, principal_eur, saving_eur, fx_gap
          FROM finance.parent_cashflow_overview WHERE sc.scope = 'parent') r
) t
CROSS JOIN LATERAL (
    SELECT GREATEST(COALESCE(sum(CASE WHEN c.cashflow_class <> 'transfer' THEN -c.saving_eur
                                      WHEN a.account_type IN ('p2p', 'fixed_deposit') THEN -c.monthly_equivalent_eur
                                      ELSE c.monthly_equivalent_eur END), 0), 0) AS inflow,
           COALESCE(bool_or(c.fx_gap), false)                                    AS fx_gap
    FROM finance.recurring_cashflow_classified c
    JOIN finance.accounts a  ON a.id = c.account_id
    JOIN finance.accounts ta ON ta.id = c.target_account_id
    LEFT JOIN core.fn_household_persons() ap ON ap.person_id = a.owner_person_id
    LEFT JOIN core.fn_household_persons() tp ON tp.person_id = ta.owner_person_id
    WHERE (sc.scope = 'family' OR (ap.role IS DISTINCT FROM 'child' AND tp.role IS DISTINCT FROM 'child'))
      AND CASE WHEN c.cashflow_class = 'saving' THEN a.account_type IN ('p2p', 'fixed_deposit')
               WHEN c.cashflow_class <> 'transfer' THEN false
               WHEN a.account_type IN ('p2p', 'fixed_deposit')
               THEN ta.account_type IN ('cash', 'wallet') AND finance.fn_account_is_payment(ta.id)
               WHEN a.account_type IN ('cash', 'wallet') AND ta.account_type IN ('p2p', 'fixed_deposit')
               THEN finance.fn_account_is_payment(a.id)
               ELSE false END
) i;

-- ============================================================
-- VIEW: Monthly cashflow summary (Single-Row, Familie) = cashflow_summary_by_scope 'family'.
-- Gelesen von fn_advisor_review (cashflow_coverage/savings_squeeze/Digest) und den Write-Folds.
-- ============================================================
CREATE VIEW finance.monthly_cashflow_summary AS
SELECT monthly_income, monthly_consumption, monthly_principal, monthly_obligations, monthly_free, monthly_saving,
       monthly_account_change, has_fx_gap, income_count, consumption_count, loan_count, saving_count, monthly_from_investments, investments_fx_gap
FROM finance.cashflow_summary_by_scope WHERE scope = 'family';

-- ============================================================
-- VIEW: Eltern-Scope-Cashflow Summary (Single-Row) = cashflow_summary_by_scope 'parent'.
-- Gelesen von fn_liquidity_snapshot (monthly_obligations = Pflicht-Basis fuer Notreserve/Runway, selber
-- Scope wie das freie Cash ohne Kinderkonten).
-- ============================================================
CREATE VIEW finance.parent_cashflow_summary AS
SELECT monthly_income, monthly_consumption, monthly_principal, monthly_obligations, monthly_free, monthly_saving,
       monthly_account_change, has_fx_gap, income_count, consumption_count, loan_count, saving_count, monthly_from_investments, investments_fx_gap
FROM finance.cashflow_summary_by_scope WHERE scope = 'parent';

-- ============================================================
-- VIEW: Loan summary (single row aggregate)
-- Aggregates outstanding loans (finance.fn_loan_is_outstanding = active oder paused): total_debt
-- zaehlt beide (sonst fehlten pausierte Kredite in debt_total, obwohl sie im Vermoegen zaehlen);
-- die Monatswerte (Rate, Zins, Tilgung) nur aktive (ein pausierter Kredit zahlt gerade nicht).
-- total_debt is negative (Restschuld). has_fx_gap: Restschuld in Fremdwaehrung ohne Kurs.
-- ============================================================
CREATE VIEW finance.loan_summary AS
SELECT
    count(*) FILTER (WHERE status = 'active')             AS active_loan_count,
    -- Multi-Waehrung: alle Geldsummen in EUR-Basis konvertiert (mixed-currency-Summe waere sonst falsch).
    sum(current_remaining_debt_eur)                       AS total_debt,                                    -- negative, EUR
    sum(finance.fn_to_eur(monthly_annuity, currency)) FILTER (WHERE status = 'active')      AS total_monthly_payment,
    -- Zins/Tilgung nur aus der aktuellen Restschuld, nicht aus den Ursprungswerten:
    sum(finance.fn_to_eur(monthly_interest_current, currency)) FILTER (WHERE status = 'active')  AS total_monthly_interest,   -- aus aktueller Restschuld
    sum(finance.fn_to_eur(monthly_principal_current, currency)) FILTER (WHERE status = 'active') AS total_monthly_principal,  -- Rate - Zins
    count(*) FILTER (WHERE status = 'paused')             AS paused_loan_count,
    COALESCE(bool_or(current_remaining_debt <> 0 AND current_remaining_debt_eur IS NULL), false) AS has_fx_gap
FROM finance.loan_overview
WHERE finance.fn_loan_is_outstanding(status);

-- ============================================================
-- VIEW: Gesamtvermoegen nach Anlageklasse
-- Eine Zeile je (bucket, asset_class) mit EUR-Wert; Quelle der per-Block-Allokations-Drift
-- (finance.fn_advisor_review). bucket = Entitaets-Typ-Diskriminator; was handelbar ist (Drift-Nenner), sagt die
-- Spalte tradeable (Drift-Regel: packages/finance/CLAUDE.md *Advisor*).
-- Klassen-Herkunft:
--   * Depot-Positionen (depot_holdings, shares>0): bucket='depot', asset_class = der Tag (NULL = ungetaggt
--     -> null_tag-Report); Wert = shares x juengstem market_prices.price (Fallback Buchwert avg, bis ein
--     Kurs vorliegt) in EUR.
--   * Cash (Giro/Tagesgeld): bucket='cash', Wert = Brutto-balance (kein Earmark-Netting). Das
--     Depot-Verrechnungs-/Tagesgeldkonto Typ cash zaehlt voll.
--   * Festgeld (fixed_deposit): eigene bucket='fixed_deposit'-Klasse, Wert = Brutto-balance, aber
--     tradeable=false -> Stabilitaets-Baustein, zaehlt in Net-Worth/FIRE-Pot, nicht im Rebalancing-Nenner
--     (illiquide bis Faelligkeit; Experten-Modell Bengen/Morningstar-Bucket).
--   * p2p: bucket='p2p' (Alternativ, nicht handelbar). Kredit (loan): bucket='loan' (negativ, Verbindlichkeit).
--   * Reine Depot-Konten (stocks_depot/crypto_depot, Saldo strukturell 0): nicht enthalten (Wert steckt in
--     den Holdings -> Doppelzaehl-Schutz).
--   * Immobilie -> bucket='real_estate' (Wert current_value, gilt als EUR), Vorsorge -> bucket='pension'
--     (current_value); abgeleitet aus dem Entitaets-Typ, kein Tag. Kredite/Restschuld stehen separat im
--     loan-bucket (kein Netten ins real_estate -> sauberes Brutto-Asset + separate Verbindlichkeit).
-- Custodial-Scope: jede Zeile traegt owner_person_id (Eigentuemer-Person aus
--   accounts/real_estate/pension; Depot erbt ueber das Konto via JOIN; Kreditkonto ohne owner -> Kreditnehmer;
--   NULL = Haushalt/gemeinsam). Nur aktive Depot-Konten (wie Cash). Drei
--   Sichten auf eine Datenbasis: T1 Gesamt-Familie (Caller lassen owner_person_id aus dem GROUP BY -> SUM
--   kollabiert, additiv) · T2 Eltern-/FIRE-Pool (Konsument schliesst role='child' via core.fn_household_persons()
--   aus) · T3 Pro-Kind (WHERE owner_person_id = Kind-Slug). owner_person_id ist roher Slug (kein Window-Join in
--   der View -> finance_ro liest sie unveraendert); die Rollen-Aufloesung macht der Konsument.
-- Zwei Ebenen einer Rechnung: finance.networth_items = je Objekt (Konto/Depot-Position/Immobilie/Vorsorge; item_kind,
--   item_id, item_name, item_label = Anzeige mit Konto-Zeichen, value_eur unrund, value_native) — die Mini-App klappt eine Anlageart damit in ihre Konten,
--   Depots und Objekte auf, die Teile ergeben die Zeile. networth_by_asset_class
--   aggregiert daraus (Ausgabe unveraendert).
-- ============================================================
CREATE VIEW finance.networth_items AS
WITH parts AS (
    -- Depot-Positionen: Marktwert (Fallback Buchwert), Klasse = asset_class-Tag (NULL = ungetaggt);
    -- Owner erbt ueber das Depot-Konto (JOIN accounts) — z. B. Kinder-Custodial-Depot.
    SELECT 'depot'::text AS bucket,
           h.asset_class AS asset_class,
           da.owner_person_id AS owner_person_id,
           -- Den Live-Kurs in seiner gespeicherten Waehrung (lp.currency = COALESCE(quote_currency,
           -- currency)) nach EUR konvertieren, nicht in h.currency -- sonst Fehl-Umrechnung, wenn die
           -- Quote-Waehrung von der Aufnahme-Waehrung abweicht (US-Listing in USD, Position EUR gefuehrt).
           -- Fallback = Buchwert in h.currency, bis ein Kurs vorliegt. sum_price: ein Split aendert den Wert nicht (fn_holding_prices).
           CASE WHEN lp.sum_price IS NOT NULL
                THEN finance.fn_to_eur(h.shares * lp.sum_price, lp.sum_currency)
                ELSE finance.fn_to_eur(h.shares * h.average_purchase_price, h.currency)
           END AS value_eur,
           -- Nativwert (fuer has_fx_gap): Kurs-Wert, sonst Buchwert; ohne beides keine FX-Luecke (fehlende Daten).
           COALESCE(h.shares * lp.sum_price, h.shares * h.average_purchase_price) AS value_native,
           'account'::text AS item_kind, da.id AS item_id, da.name::text AS item_name,
           finance.fn_account_label(da.emoji, da.account_type, da.name) AS item_label
    FROM finance.depot_holdings h
    JOIN finance.accounts da ON da.id = h.account_id
    LEFT JOIN finance.fn_holding_prices() lp ON lp.holding_id = h.id
    WHERE h.shares > 0
      AND da.status = 'active'   -- wie Cash unten: ein geschlossenes Depot zaehlt nicht

    UNION ALL
    -- Cash/Festgeld = Brutto-balance (kein Earmark-Netting); Festgeld eigene Klasse; p2p eigene Klasse; Bargeld (wallet) faellt in cash;
    -- Kredit negativ; reine Depot-Konten raus.
    SELECT CASE a.account_type WHEN 'p2p' THEN 'p2p' WHEN 'loan' THEN 'loan' WHEN 'fixed_deposit' THEN 'fixed_deposit' ELSE 'cash' END AS bucket,
           CASE a.account_type WHEN 'p2p' THEN 'p2p' WHEN 'loan' THEN 'loan' WHEN 'fixed_deposit' THEN 'fixed_deposit' ELSE 'cash' END AS asset_class,
           -- Kreditkonten legt fn_create_loan ohne owner an -> Eigentuemer = Kreditnehmer des Kredits
           -- (der Kredit eines Kindes gehoert in dessen Vermoegen, nicht in den Haushalts-Pool).
           COALESCE(a.owner_person_id, ln.borrower_person_id) AS owner_person_id,
           finance.fn_to_eur(b.balance, a.currency) AS value_eur,  -- cash/fixed_deposit brutto, p2p (Nennwert), loan (negativ)
           b.balance AS value_native,
           'account'::text, a.id, a.name::text AS item_name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS item_label
    FROM finance.accounts a
    JOIN finance.account_balances b ON b.account_id = a.id
    LEFT JOIN LATERAL (
        SELECT l.borrower_person_id FROM finance.loans l
         WHERE a.account_type = 'loan' AND l.loan_account_id = a.id
         ORDER BY l.id LIMIT 1
    ) ln ON true
    WHERE a.status = 'active'
      AND a.account_type IN ('cash','wallet','fixed_deposit','p2p','loan')   -- Bargeld (wallet) zaehlt als Klasse cash

    UNION ALL
    -- Immobilie (Brutto-Wert; gilt als EUR)
    SELECT 'real_estate', 'real_estate', re.owner_person_id, re.current_value, re.current_value,
           'real_estate', re.id, re.name::text, re.name::text
    FROM finance.real_estate re
    WHERE re.status = 'active' AND re.current_value IS NOT NULL

    UNION ALL
    -- Altersvorsorge (akkumulierter Wert; NULL bei unbekannt -> raus)
    SELECT 'pension', 'pension', p.owner_person_id, p.current_value, p.current_value,
           'pension', p.id, p.name::text, p.name::text
    FROM finance.pension p
    WHERE p.status = 'active' AND p.current_value IS NOT NULL
)
SELECT bucket, asset_class, owner_person_id, value_eur, value_native, item_kind, item_id, item_name, item_label
FROM parts;

CREATE VIEW finance.networth_by_asset_class AS
SELECT bucket,
       asset_class,
       owner_person_id,
       (bucket IN ('depot','cash')) AS tradeable,   -- handelbar/rebalancierbar (Drift-Nenner)
       round(sum(value_eur), 2)     AS value_eur,
       -- Ein Wert ohne Wechselkurs faellt sonst still als 0 aus value_eur (sum ignoriert
       -- NULL) -> als Luecke melden. Ein fehlender Marktpreis ist keine Luecke (Buchwert-Fallback oben).
       COALESCE(bool_or(value_native <> 0 AND value_eur IS NULL), false) AS has_fx_gap
FROM finance.networth_items
GROUP BY bucket, asset_class, owner_person_id;

-- ============================================================
-- VIEW: Depot-Reserve-Deckungs-Waechter
-- Je aktivem Depot-Konto: der Live-Marktwert vs. der darauf fuer aktive Sparziele reservierte Betrag (Σ der
-- Ziel-Anteile aus savings_goal_account_share, EUR). Spiegelt account_reserve_status (Cash, Saldo-basiert),
-- aber marktwert-basiert (ein Depot traegt keine Buchungen -> kein Saldo; der Wert steckt in den shares).
--   market_value = SUM(depot_holdings_overview.sum_value_eur) je Depot (EUR; NULL wenn keine gehaltene
--     Position einen Live-Kurs hat -> Deckung nicht ermittelbar).
--   reserved = Σ savings_goal_account_share.share_eur ueber aktive Ziele (goal_status='active' -> ein
--     completed/cancelled-Ziel gibt seine Depot-Reserve frei; ein hart-geloeschtes cascadet ohnehin weg).
--   breach = COALESCE(market_value,0) < reserved  (reserved>0). NULL-Preis -> COALESCE 0 -> breach=TRUE: ein
--     nicht ermittelbarer Marktwert deckt nichts, nie still FALSE (3-wertige Logik vermieden).
--   fx_missing = market_value IS NULL AND reserved>0: die Deckung ist nicht ermittelbar (kein Live-Kurs
--     oder fehlender FX-Kurs) -> der Advisor unterscheidet damit „Kurs fehlt" von „echt unterdeckt" (breach bleibt
--     fail-loud TRUE, aber der Alert-Text sagt bei fx_missing ehrlich „nicht ermittelbar" statt Fehldiagnose).
--   shortfall = GREATEST(reserved - COALESCE(market_value,0), 0) (nie NULL).
-- Advisory (wie account_reserve_status): kein Block; der Advisor wendet die Pace-bewusste Smart-Unterdrueckung an.
-- Konsumenten: fn_advisor_review (Deckungs-Dialog), finance_ro (Drill-down).
-- ============================================================
CREATE VIEW finance.depot_reserve_status AS
SELECT a.id                                             AS account_id,
       a.name                                           AS account_name,
       finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
       mv.market_value                                  AS market_value,   -- EUR; NULL = kein Live-Kurs
       COALESCE(res.reserved, 0)                        AS reserved,
       GREATEST(COALESCE(res.reserved, 0) - COALESCE(mv.market_value, 0), 0) AS shortfall,
       (COALESCE(res.reserved, 0) > 0 AND COALESCE(mv.market_value, 0) < COALESCE(res.reserved, 0)) AS breach,
       (mv.market_value IS NULL AND COALESCE(res.reserved, 0) > 0)          AS fx_missing   -- Deckung nicht ermittelbar
FROM finance.accounts a
LEFT JOIN (
    SELECT account_id, sum(sum_value_eur) AS market_value   -- NULL wenn keine Position einen Kurs hat
    FROM finance.depot_holdings_overview                        -- bereits shares>0-gefiltert
    GROUP BY account_id
) mv ON mv.account_id = a.id
LEFT JOIN (
    SELECT s.account_id, sum(s.share_eur) AS reserved   -- Ziel-Anteile je Depot in EUR (ein Depot traegt nur Journal), nur aktive Ziele
    FROM finance.savings_goal_account_share s
    WHERE s.goal_status = 'active'
    GROUP BY s.account_id
) res ON res.account_id = a.id
WHERE a.status = 'active'
  AND a.account_type IN ('stocks_depot', 'crypto_depot');

-- ============================================================
-- VIEW: Sparziel-Reserve-Aufschluesselung  ("wo liegt mein Ziel-Geld?")
-- Je (Ziel, Konto) eine Zeile aus savings_goal_account_share; source = Art des Kontos ('cash' = saldo-basiert,
-- 'depot' = Depot), nicht die Art der Buchung (Tag vs. Journal). reserved_amount in EUR (fn_to_eur je Zeile), damit
-- die Aufschluesselung ueber verschieden-waehrige Konten aufsummiert werden darf. Reiner Drill-down/Anzeige-Helfer
-- fuer den Advisor-Digest.
-- ============================================================
CREATE VIEW finance.savings_goal_reserve_breakdown AS
SELECT s.goal_id,
       CASE WHEN s.account_type IN ('stocks_depot', 'crypto_depot') THEN 'depot' ELSE 'cash' END AS source,
       s.account_id,
       s.account_name,
       s.account_label,
       s.share_eur                AS reserved_amount
FROM finance.savings_goal_account_share s;
