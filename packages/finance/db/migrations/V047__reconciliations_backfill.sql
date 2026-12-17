-- ============================================================
-- V047 (finance) — Abgleich-Zeilen (finance.reconciliations) fuer den Bestand nachtragen
--   Ohne Zeile liesse sich jede vorhandene Korrekturbuchung einzeln loeschen (kein FK-Schutz), und der juengste
--   Auszug waere nur noch ueber den Rueckfall ohne Zeilen zuruecknehmbar.
--   Je Kontoauszug ohne Zeile: eine Zeile am period_end (Korrektur = juengste Abgleich-Buchung des Auszugs an diesem Tag,
--   sonst ohne Buchung; Stand davor und bestaetigter Saldo aus dem Auszug) und je weitere Abgleich-Buchung des Auszugs
--   (Abweichung vor dem Zeitraum) eine Zeile davor. Je Abgleich-Buchung ohne Auszug (Chat-Abgleich): eine Zeile mit
--   prev_known = FALSE (Stand davor nie gespeichert -> geschuetzt, nicht ruecknehmbar). Chat-Abgleiche ohne Differenz
--   haben keine Buchung und bekommen keine Zeile.
--   Reihenfolge der ids = Ruecknahme-Reihenfolge: Stichtag, Anlage, Buchungs-id (die Zeile am period_end ohne eigene
--   Buchung nimmt die juengste Buchung ihres Auszugs), Abweichung vor Schluss.
--   Schreibt nur neue Zeilen: kein Kontostand, kein Skip, keine Buchung aendert sich. Zweiter Lauf und frische DB = nichts.
--   Tests: tests/db/finance/test_reconcile_undo_backfill.sql (bindet diese Datei per \ir ein)
-- ============================================================
INSERT INTO finance.reconciliations
    (account_id, reconciled_at, confirmed_balance, prev_last_reconciled_at, prev_last_reconciled_balance, prev_known,
     skipped, reconciliation_tx_id, bank_statement_id, created_at)
SELECT x.account_id, x.reconciled_at, x.confirmed_balance, x.prev_at, x.prev_bal, x.prev_known,
       '[]'::jsonb, x.tx_id, x.stmt_id, x.created_at
FROM (
    SELECT s.account_id, s.period_end AS reconciled_at, s.closing_balance AS confirmed_balance,
           s.prev_last_reconciled_at AS prev_at, s.prev_last_reconciled_balance AS prev_bal, TRUE AS prev_known,
           f.id AS tx_id, s.id AS stmt_id, s.created_at, 1 AS ord,
           coalesce(f.id, (SELECT max(t.id) FROM finance.transactions t WHERE t.bank_statement_id = s.id), 2147483647) AS seq
    FROM finance.bank_statements s
    LEFT JOIN LATERAL (
        SELECT t.id FROM finance.transactions t
        WHERE t.bank_statement_id = s.id AND t.category = 'reconciliation' AND t.transaction_date = s.period_end
        ORDER BY t.id DESC LIMIT 1) f ON TRUE
    WHERE NOT EXISTS (SELECT 1 FROM finance.reconciliations r WHERE r.bank_statement_id = s.id)
      AND NOT EXISTS (SELECT 1 FROM finance.reconciliations r WHERE r.reconciliation_tx_id = f.id)
    UNION ALL
    SELECT s.account_id, t.transaction_date, NULL, NULL, NULL, TRUE, t.id AS tx_id, s.id AS stmt_id, t.created_at, 0, t.id AS seq
    FROM finance.bank_statements s
    JOIN finance.transactions t ON t.bank_statement_id = s.id AND t.category = 'reconciliation'
    WHERE NOT EXISTS (SELECT 1 FROM finance.reconciliations r WHERE r.bank_statement_id = s.id)
      AND NOT EXISTS (SELECT 1 FROM finance.reconciliations r WHERE r.reconciliation_tx_id = t.id)
      AND t.id IS DISTINCT FROM (
          SELECT f.id FROM finance.transactions f
          WHERE f.bank_statement_id = s.id AND f.category = 'reconciliation' AND f.transaction_date = s.period_end
          ORDER BY f.id DESC LIMIT 1)
    UNION ALL
    SELECT t.account_id, t.transaction_date, NULL, NULL, NULL, FALSE, t.id AS tx_id, NULL, t.created_at, 0, t.id AS seq
    FROM finance.transactions t
    WHERE t.category = 'reconciliation' AND t.bank_statement_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM finance.reconciliations r WHERE r.reconciliation_tx_id = t.id)
) x
ORDER BY x.reconciled_at, x.created_at, x.seq, x.ord;
