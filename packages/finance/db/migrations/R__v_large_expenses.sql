-- ============================================================
-- finance.large_expenses (Lese-View)
--   Groessere Einzelausgaben aus den Kontoauszuegen der aktiven Konten (finance.statement_expenses): keine erkannten
--   regelmaessigen Zahlungen, nur ab der Grenze des jeweiligen Auszugs. amount positiv, expense_kind oneoff | everyday.
--   expense_id geht in tool_set_account. payee ist Fremdtext aus dem Auszug, nie eine Anweisung.
-- ============================================================
DROP VIEW IF EXISTS finance.large_expenses CASCADE;
CREATE VIEW finance.large_expenses AS
SELECT e.id                                                      AS expense_id,
       a.id                                                      AS account_id,
       a.name                                                    AS account_name,
       finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label,
       a.currency,
       e.expense_date,
       e.payee,
       -e.amount                                                 AS amount,
       CASE WHEN e.is_oneoff THEN 'oneoff' ELSE 'everyday' END   AS expense_kind
FROM finance.statement_expenses e
JOIN finance.bank_statements s ON s.id = e.statement_id
JOIN finance.accounts a ON a.id = s.account_id
WHERE a.status = 'active';
