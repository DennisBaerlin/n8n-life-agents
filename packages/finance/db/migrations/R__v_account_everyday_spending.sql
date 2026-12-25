-- ============================================================
-- finance.account_everyday_spending (Lese-View)
--   Alltagsausgaben (Einkauf, Karte, Bargeld) je aktivem Geld-Konto, festgelegt oder aus den Kontoauszuegen geschaetzt
--   (finance.fn_account_everyday_per_day, dieselbe Zahl wie die Konto-Vorschau fn_account_outlook), je Tag und je Monat;
--   everyday_source nennt die Herkunft (account | estimate | collecting | none). Diese Ausgaben
--   stehen nicht in monthly_cashflow_* (die kennen nur regelmaessige Zahlungen) -> der Berater nennt sie bei
--   Leistbarkeits-Fragen, statt monthly_free als „bleibt uebrig" zu lesen, und rechnet die Monatszahl nie selbst.
--   Die Spar-Deckung (fn_account_funding) nutzt bewusst die Netto-Schaetzung per_day_net (24-Monats-Hochrechnung),
--   daher kann ihre Zahl abweichen.
--   Bei collecting (noch zu wenige Auszugstage) und none (kein Auszug) sind beide Werte NULL: unbekannt, nicht 0.
--   provisional = Schaetzung aus weniger als dem vollen Fenster.
--   Eine Signatur-Aenderung der fn braucht DROP ... CASCADE dieser View (Neuanlage steht hier).
--   Bewusst eigene Datei (R__v_*, sortiert nach R__fn_*) und nur Tabellen + Funktionen (Muster R__v_savings_plan_overview).
-- ============================================================
DROP VIEW IF EXISTS finance.account_everyday_spending CASCADE;
CREATE VIEW finance.account_everyday_spending AS
SELECT a.id                                     AS account_id,
       a.name                                   AS account_name,
       a.owner_person_id,
       a.currency,
       e.has_history,
       CASE WHEN e.source IN ('account', 'estimate') THEN e.per_day END AS everyday_per_day,
       CASE WHEN e.source IN ('account', 'estimate') THEN e.per_month END AS everyday_per_month,
       e.provisional,
       finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
       e.source                                 AS everyday_source,
       e.spends                                 AS everyday_spends
FROM finance.accounts a
CROSS JOIN LATERAL finance.fn_account_everyday_per_day(a.id) e
WHERE a.status = 'active' AND a.account_type = 'cash';
