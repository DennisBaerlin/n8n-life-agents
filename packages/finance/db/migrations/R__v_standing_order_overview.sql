-- ============================================================
-- finance.standing_order_overview (Lese-View)
--   Die wiederkehrenden Ueberweisungen des Haushalts ohne Besitzer-Entitaet (finance.fn_standing_orders, dieselbe Auswahl
--   wie die Absender-Regel von fn_funding_accounts: laufend oder erst kommend; ob der Auftrag bei der Bank liegt oder der
--   Nutzer selbst ueberweist, sagt die Spalte executed_by), mit Konto-NAMEN statt ids, Betrag je Ausfuehrung,
--   Rhythmus in Klartext (fn_schedule_label) und Monatsbetrag (recurring_payments.monthly_equivalent).
--   kind transfer = eigenes Konto -> eigenes Konto; debit = Spar-Abfluss ohne Ziel-Konto (Vorsorge-Beitrag,
--   Sparziel-Rate ohne Topf). starts_on = erster Termin einer erst kuenftig startenden Zahlung (fn_recurring_starts_on; sonst NULL).
--   Ende beide vom Kopf der Kette (eine geplante Betragsaenderung ist kein Ende): last_valid_day = letzter gueltiger Tag
--   (fn_recurring_last_valid_day), last_execution = letzter echter Termin (fn_recurring_last_due). Bewusst kein valid_to:
--   roh gelesen wird es als letzter Termin missverstanden (exklusives Ende).
--   name/name_kind wie in active_recurring_payments (Bezugsname + Art, wenn die Kette keinen Namen speichert).
--   Bewusst eigene Datei (R__v_*, sortiert nach R__fn_*) und nur Tabellen + Funktionen (Muster R__v_savings_plan_overview).
-- ============================================================
DROP VIEW IF EXISTS finance.standing_order_overview CASCADE;
CREATE VIEW finance.standing_order_overview AS
SELECT o.rp_id                                  AS recurring_payment_id,
       o.kind,
       coalesce(r.name, src->>'name')::varchar(100) AS name,
       sa.name                                  AS from_account,
       ta.name                                  AS to_account,
       sa.currency,
       abs(r.amount)                            AS amount_per_execution,
       finance.fn_schedule_label(r.schedule_unit, r.schedule_interval, r.schedule_day_of_month,
                                 r.schedule_days_of_month) AS rhythm,
       abs(r.monthly_equivalent)                AS monthly_amount,
       CASE WHEN r.valid_from > current_date THEN finance.fn_recurring_starts_on(r.id) END AS starts_on,
       finance.fn_recurring_last_valid_day(o.head_id) AS last_valid_day,
       finance.fn_recurring_last_due(o.head_id)       AS last_execution,
       -- bank | manual | unknown (fn_transfer_executed_by, vom Kopf der Kette; Debit-Zeilen ohne Ziel: unknown)
       finance.fn_transfer_executed_by(o.head_id)     AS executed_by,
       finance.fn_account_label(sa.emoji, sa.account_type, sa.name) AS from_account_label,
       finance.fn_account_label(ta.emoji, ta.account_type, ta.name) AS to_account_label,
       CASE WHEN r.name IS NULL THEN src->>'art' END AS name_kind
FROM finance.fn_standing_orders() o
JOIN finance.recurring_payments r ON r.id = o.rp_id
JOIN finance.accounts sa ON sa.id = r.account_id
LEFT JOIN finance.accounts ta ON ta.id = r.target_account_id
LEFT JOIN LATERAL finance.fn_recurring_label_source(r.id) src ON r.name IS NULL;
