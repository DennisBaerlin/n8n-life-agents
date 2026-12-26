-- ============================================================
-- fn_interest_due_open (READ — Zins-Faelligkeits-Kern, Spiegel zu fn_recurring_due_open)
--   Eingabe: p_until (Stichtag). Liefert je aktivem verzinsten Einlagen-Konto (fn_interest_eligible_account_type) mit
--     laufender Zinszeile die noch offenen Zins-Vorkommen: (account_id, value_date, period_start, period_end, auto_post).
--     auto_post = auto_post des Regimes, aber false, wenn die Periode vor dem Regime-Anker beginnt (Rest des alten
--     Rhythmus immer mit Karte).
--   Offen = nicht gebucht (keine Scheduler-Zins-Tx mit interest_period_end = period_end) und nicht
--   uebersprungen (kein interest_skips mit period_end = period_end) und period_end liegt nach der juengsten
--   gebuchten/uebersprungenen Periode des Kontos (ein Raster, das schon ueberholt ist, wird nie nachtraeglich
--   angeboten oder per auto_post doppelt gebucht; der Cron bucht ohnehin aufsteigend). 90-Tage-Rueckfenster auf
--   value_date.
--
--   Kadenz je Regime (Quelle finance.fn_interest_regimes): Raster je Regime ab dessen Anker (ein Satzwechsel ohne
--     Kadenzwechsel verschiebt die Grenzen nicht; die Kadenz der offenen Zeile fuer die ganze Historie
--     ergaebe nach einem Kadenzwechsel eine Periode ueber schon verzinste Monate = Doppelverzinsung); am Wechseltag
--     gibt es keine eigene Gutschrift, der Rest seit dem letzten Rasterpunkt des alten Regimes laeuft in die erste
--     Periode des neuen (fn_interest_effective_period_start). Die Rasterpunkte liefert
--     finance.fn_interest_grid_point (eine Quelle, Init): dom -1 = Kalender-Enden (Monats-/Quartals-/Halbjahres-/
--     Jahresende), fester Tag / NULL = Anker-Raster. Der Anker selbst ist kein Gutschrift-Ende (period_end > anchor).
--   value_date = finance.fn_interest_value_date (period_end bzw. Arrears am posting_day_of_month des Folgemonats).
--   period_start = finance.fn_interest_effective_period_start (Raster-Beginn; erste Periode nach einem Rhythmuswechsel
--     ab dem letzten Rasterpunkt des alten Regimes; nie vor der juengsten erledigten Periode) -> dieselbe Regel wie
--     fn_interest_amount_due. ORDER BY period_end ASC.
--   "gebucht"/"uebersprungen" keyen auf interest_period_end / interest_skips.period_end, nicht auf transaction_date.
--   Generische Zinseinnahmen (interest_period_end NULL) sind fuer den Scheduler unsichtbar.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_interest_due_open(date);
CREATE OR REPLACE FUNCTION finance.fn_interest_due_open(p_until date)
RETURNS TABLE(account_id int, value_date date, period_start date, period_end date, auto_post boolean)
LANGUAGE sql STABLE AS $$
WITH acc AS (
    SELECT a.id AS aid, finance.fn_interest_last_done(a.id) AS last_done
    FROM finance.accounts a
    WHERE a.status = 'active'
      AND finance.fn_interest_eligible_account_type(a.account_type)   -- cash/fixed_deposit/p2p (eine Adresse)
      AND EXISTS (SELECT 1 FROM finance.account_interest_rates o WHERE o.account_id = a.id AND o.valid_to IS NULL)
),
reg AS (
    SELECT acc.aid, acc.last_done, r.anchor, GREATEST(r.n, 1) AS n, r.unit AS u, r.dom, r.pdom,
           r.auto_post AS ap, r.regime_end,
           LEAST(COALESCE(r.regime_end, p_until), p_until) AS lim
    FROM acc, finance.fn_interest_regimes(acc.aid) r
),
occ AS (
    -- Rasterpunkte aus der einen Raster-Quelle (fn_interest_grid_point: Kalender-Raster bei dom -1, sonst Anker)
    SELECT reg.*, finance.fn_interest_grid_point(reg.anchor, k, reg.n, reg.u, reg.dom) AS pe
    FROM reg, generate_series(0, finance.fn_interest_grid_index(reg.anchor, reg.lim, reg.n, reg.u, reg.dom) + 2) AS k
),
grid AS (
    SELECT DISTINCT o.aid, o.pe, o.ap, o.last_done, o.anchor,
           finance.fn_interest_value_date(o.pe, o.pdom) AS vd,
           finance.fn_interest_period_start(o.anchor, o.pe, o.n, o.u, o.dom) AS gps
    FROM occ o
    WHERE o.pe > o.anchor                                       -- der Anker selbst ist kein Gutschrift-Ende
      AND o.pe <= o.lim                                         -- im Regime (Rasterpunkte bis einschliesslich Regime-Ende)
),
proj AS (
    -- Wirksamer Periodenbeginn = fn_interest_effective_period_start (dieselbe Regel wie fn_interest_amount_due). Nur die
    -- erste Periode eines Regimes (Raster-Beginn = Anker) kann in ein frueheres Regime zurueckreichen -> nur dort die
    -- (teurere) fn; sonst ist sie identisch GREATEST(Raster-Beginn, juengste erledigte Periode).
    SELECT g.*,
           CASE WHEN g.gps = g.anchor THEN finance.fn_interest_effective_period_start(g.aid, g.pe)
                ELSE GREATEST(g.gps, g.last_done) END AS ps
    FROM grid g
)
-- Reicht die Periode in ein frueheres Regime zurueck (Rest seit dem letzten Rasterpunkt des alten Rhythmus), immer mit
-- Karte: auto_post des neuen Rhythmus (z. B. taeglich) gilt nicht fuer den Rest des alten.
SELECT p.aid, p.vd, p.ps, p.pe, (p.ap AND p.ps >= p.anchor)
FROM proj p
WHERE p.vd <= p_until
  AND p.vd >= p_until - 90                                      -- Rueck-Fenster auf value_date
  AND (p.last_done IS NULL OR p.pe > p.last_done)               -- nie hinter die juengste erledigte Periode
  AND NOT EXISTS (
      SELECT 1 FROM finance.transactions t
      WHERE t.account_id = p.aid AND t.category = 'interest' AND t.interest_period_end = p.pe)
  AND NOT EXISTS (
      SELECT 1 FROM finance.interest_skips s
      WHERE s.account_id = p.aid AND s.period_end = p.pe)
ORDER BY p.pe ASC;
$$;

-- ============================================================
-- fn_interest_to_ask (READ, STABLE) -- was der Zins-Cron heute bucht oder fragt (agent.finance.cron_remind_interest), und welches
--   Vorkommen tool_book_interest zu einem genannten Konto bucht: eine Auswahl fuer beide, sonst bucht die Antwort eine andere Periode.
--   Eingabe: p_until (Stichtag), p_account_id (NULL = Cron, alle Konten). Rueckgabe je Vorkommen aus fn_interest_due_open: account_id, value_date, period_end,
--     account_name, account_label, currency, amount (fn_interest_amount_due), auto_post. Aufsteigend nach period_end.
--   Nie schon abgeglichen (fn_reconciled_reason am Gutschrift-Tag: die Buchung wuerde abgelehnt).
--   Konto genannt: hoechstens eine Zeile, die aelteste Periode mit Betrag > 0 (auch mit Kontoauszug und auto_post); rechnet die DB
--     ueberall 0, die juengste: ein vom Nutzer genannter Betrag ist die letzte Gutschrift, nicht eine von vor Monaten.
--   Cron: nur Betrag > 0.
--   Frage (auto_post false): nicht an einem Konto mit Kontoauszug (den Zins hakt der Auszug ab, fn_statement_match) und je Konto
--     nur die aelteste -- der Betrag der naechsten rechnet mit der gebuchten Gutschrift davor, und wer die spaetere zuerst
--     bucht, verliert die aeltere (offen ist nur, was nach der juengsten erledigten Periode liegt).
--   Stilles Buchen (auto_post true): auch mit Kontoauszug; wartet nur hinter einer Frage, die nach allen Filtern gestellt wird.
--   Liest nur. plpgsql, weil fn_reconciled_reason alphabetisch spaeter angelegt wird.
--   Tests: tests/db/finance/test_fn_interest_due_open.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_interest_to_ask(date);
CREATE OR REPLACE FUNCTION finance.fn_interest_to_ask(p_until date, p_account_id int DEFAULT NULL)
RETURNS TABLE(account_id int, value_date date, period_end date, account_name text, account_label text, currency text,
              amount numeric, auto_post boolean)
LANGUAGE plpgsql STABLE AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY
    WITH due AS (
        SELECT o.account_id AS aid, o.value_date AS vd, o.period_end AS pe, COALESCE(o.auto_post, false) AS ap,
               a.name::text AS account_name, finance.fn_account_label(a.emoji, a.account_type, a.name)::text AS account_label, a.currency::text AS ccy,
               finance.fn_interest_amount_due(o.account_id, o.period_end) AS amt
        FROM finance.fn_interest_due_open(p_until) o JOIN finance.accounts a ON a.id = o.account_id
        WHERE (p_account_id IS NULL OR o.account_id = p_account_id)
          AND (p_account_id IS NOT NULL OR o.auto_post OR NOT EXISTS (SELECT 1 FROM finance.bank_statements b WHERE b.account_id = o.account_id))
          AND finance.fn_reconciled_reason(o.account_id, o.value_date) IS NULL
    ), ranked AS (
        SELECT d.*, min(d.pe) FILTER (WHERE NOT d.ap) OVER (PARTITION BY d.aid) AS first_ask,
               row_number() OVER (PARTITION BY d.aid ORDER BY COALESCE(d.amt > 0, false) DESC, CASE WHEN d.amt > 0 THEN d.pe END, d.pe DESC) AS n
        FROM due d WHERE d.amt > 0 OR p_account_id IS NOT NULL
    )
    SELECT r.aid, r.vd, r.pe, r.account_name, r.account_label, r.ccy, r.amt, r.ap
    FROM ranked r
    WHERE CASE WHEN p_account_id IS NOT NULL THEN r.n = 1
               ELSE r.first_ask IS NULL OR r.pe < r.first_ask OR (NOT r.ap AND r.pe = r.first_ask) END
    ORDER BY r.pe, r.account_name;
END;
$$;
