-- ============================================================
-- fn_statement_match (READ, STABLE) -- Zuordnung der Kontoauszug-Zeilen zu erwarteten Zahlungen (Monats-Check)
--   Die eine Zuordnungs-Adresse fuer Vorschau (fn_statement_prepare) und Buchung (fn_apply_bank_statement ruft
--   prepare erneut). Deterministisch, kein LLM. Nur Zeilen nach p_cut (Tage bis p_cut stecken im bestaetigten Saldo).
--   Eingabe: p_account_id, p_cut (bestaetigter Tag), p_period_end, p_lines (jsonb-Array: date, amount, counterparty,
--   counterparty_iban, creditor_id, mandate_ref, purpose, optional kind/isin/symbol/sub_kind/transfer_fee/booked_tx).
--   Kandidaten:
--     * offene Dauerauftrags-Vorkommen dieses Kontos als Quelle (Soll-Betrag fn_recurring_occurrence_amount) oder als
--       Transfer-Ziel (+|amount|, nur gleiche Waehrung), Faelligkeit in [p_cut-10, p_period_end+5]
--       (Stufen C und E bis +10);
--     * offene Zins-Vorkommen dieses Kontos (Soll fn_interest_amount_due); Stufe B mit Zeile 5 Tage vor bis 10 Tage nach
--       value_date: Zinszeile der Bank (kind interest) mit jedem Betrag (die Bank ist die Wahrheit, gebucht wird ihr
--       Betrag, expected bleibt das Soll), gedruckte Zeile (kind NULL) nur mit "zins" im Text und Betrag Soll +-5 %
--       (mind. 0,10);
--     * Stufe 0: schon gebuchte Dauerauftrags-/Zinsbuchungen dieses Kontos im Zeitraum (z. B. das Gegenbein aus dem
--       Auszug des Partnerkontos oder eine manuell bestaetigte Abbuchung) und von Hand gebuchte Einzelbuchungen
--       — werden nicht erneut gebucht.
--   Stufen (Paar Zeile x Kandidat, Vorzeichen muss stimmen):
--     0 = gebuchte Buchung: gleicher Betrag (Zeile mit transfer_fee: auch Dauerauftrags-Transfer ohne Gebuehr-Bein =
--         Zeile + Gebuehr, expected <> amount), Buchungsdatum +-5 Tage. Liegt das Buchungsdatum nach period_end, nur wenn
--         die Buchung (alle Beine der group_id) aufs Zeilendatum verschiebbar ist (kein Bein-Konto dort abgeglichen):
--         fn_apply_bank_statement verschiebt sie, sonst zaehlte sie zusaetzlich im Rest.
--     0 (Handbuchung) = von Hand gebuchte Einzelbuchung dieses Kontos (fn_book_transaction: Kategorie other|fee|interest,
--         ohne Dauerauftrag/Zinsperiode/Position/Gruppe, nicht aus einem Auszug), Buchungsdatum bis period_end: gleicher
--         Betrag, +-5 Tage, nur Zeilen ohne Treffer der Stufen 0/A/T und nur eindeutig (die Zeile passt zu genau einer
--         solchen Buchung und die Buchung zu genau einer dieser Zeilen), sonst offen. Schlaegt Stufe B.
--     A = Schluessel: SEPA-Mandat (Glaeubiger-ID|Mandatsreferenz) oder Gegen-IBAN eines Glieds der Vorgaenger-Kette,
--         bzw. Gegen-IBAN = Kontonummer des Transfer-Gegenkontos; Betrag 50-150 % des Solls; Faelligkeit +-10 Tage.
--         Steuerzahlungen (fn_is_tax_payment) teilen sich ein Mandat: weicht der Betrag ab und passt die Zeile centgenau zu einer
--         anderen Steuerzahlung oder einer Handbuchung, zaehlt der Schluessel nur wie Stufe B (Nachzahlung ist keine Vorauszahlung).
--     B = Betrag + Datum: Zeile 5 Tage vor bis 10 Tage nach der Faelligkeit; Betrag exakt (+-0,005; ueber die Karte nur mit Namen) oder, wenn ein
--         Namens-Token des Dauerauftrags (>= 4 Zeichen) im Zeilentext steht, +-5 % (mind. 2,00). Verspaetete Abbuchung: 11-14 Tage
--         nur mit exaktem Betrag und Namens-Token, nur Rhythmus month/year ohne feste Monatstage (kuerzere Rhythmen schloessen sonst ein altes Vorkommen).
--     I = Zinszeile der Bank (kind interest, Eingang) ohne Zins-Termin im Stufe-B-Fenster (kein offenes Vorkommen, keine
--         gebuchte Scheduler-Zinsbuchung: die zaehlte sonst doppelt) -> generische Zinseinnahme (kind interest_income,
--         expected = Betrag; apply bucht category interest ohne interest_period_end). Schon gebuchter gleicher Betrag
--         (Stufe 0) und Handbuchung gehen vor.
--     C = Einnahme ueber 150 % des Solls mit Schluessel: Einnahme-Vorkommen ohne Transfer, Gegen-IBAN als Schluessel,
--         Faelligkeit +-10 Tage, nur fuer die nach Monatswert groesste Einnahme-Kette dieses Kontos mit dieser Gegen-IBAN
--         (je Kette das am Zeilendatum aktive Glied; gleich grosse: keine). Gebucht mit dem Ist-Betrag, keine
--         Plan-Anpassung (fn_statement_prepare); nachrangig nach A/B und Handbuchung, verdraengt keine Handbuchung.
--         Bekannte Grenze: eine grosse Einzelzahlung desselben Absenders (Erstattung, Abfindung ohne Handbuchung) im
--         Fenster eines offenen Gehalts-Vorkommens wird als dieses Gehalt gebucht (die Karte nennt sie, "Anpassen").
--         Liegt der Termin nach period_end, gilt C nur neben einer offenen Sonderzahlung (fn_statement_combined).
--     E = wie A fuer eine Einnahme mit Gegen-IBAN als Schluessel, deren Termin mehr als 5 Tage nach period_end liegt
--         (Gehalt zum Monatsletzten kommt am 23., der Auszug endet am 23.). Nachrangig nach Handbuchung und C.
--         E und C mit Termin nach period_end zaehlen ab dem echten Buchungstag (booking_date), nicht ab dem Schnitt.
--     V = erwartete Steuererstattung: laeuft nicht durch A-E, sondern danach durch fn_statement_tax_refund.
--     S = Sammelzahlung: nach der Zuordnung teilt fn_statement_combined eine Zeile auf mehrere erwartete Zahlungen
--         desselben Absenders auf (Gehalt plus Sonderzahlung, Miete plus Stellplatz); eine Zeile hat dann mehrere Treffer.
--   Korrekturen des Nutzers ("Anpassen") laufen danach: fn_statement_match_corrected.
--   Zuordnung gierig in fester Ordnung (Stufe -> |Betragsabweichung| -> Name im Zeilentext, in Stufe A fn_statement_key_rank -> |Tage| -> Zeile -> Kandidat): jede Zeile und
--   jeder Kandidat hoechstens einmal, erst danach V, Stufe F (Name und Termin, fn_statement_named), Stufe S und zuletzt Stufe D (anderer Tag im selben Monat, fn_statement_other_day). Muster YNAB/Actual: gleiche Betraege am selben Tag werden so stabil verteilt.
--   Bank-Export-Datei: Zeilen mit kind (fn_bank_export_normalize) treffen nur passende Kandidaten: buy nur einen
--   Sparplan bzw. gebuchten Kauf derselben Position (ISIN, Krypto per Symbol), cash/fee nie einen Sparplan oder Kauf,
--   interest den Zins ohne Textsuche und Betrags-Toleranz (sonst Stufe I), sell/dividend/reward/tax/corporate/unknown nichts (die Prepare behandelt sie selbst).
--   Gedruckter Auszug = kind NULL = keine kind-Filter.
--   Bank-Import-Modul (Transfers zwischen eigenen Konten, beide Import-Reihenfolgen):
--     0 (Gruppe, ckey 'g:') = schon gebuchter Ad-hoc-Transfer dieses Kontos (von Hand oder aus dem Auszug des
--         Partnerkontos): Gruppe nur aus transfer/fee-Beinen ohne Dauerauftrag/Zins, mit Bein auf einem anderen Konto;
--         Summe der Gruppen-Beine auf diesem Konto = Zeilenbetrag, +-5 Tage (Dauerauftrags-Transfers bleiben 't:').
--         Zeile mit transfer_fee (Auszahlung mit Gebuehr): auch Gruppe ohne Gebuehr-Bein = Zeile + Gebuehr (expected <>
--         amount; die Prepare bucht die Gebuehr als eigene Buchung nach, nie in die fremde Gruppe).
--     T = Gegen-IBAN = Kontonummer eines anderen aktiven eigenen Kontos, kein Dauerauftrag getroffen -> neuer Transfer
--         (other_account_id; Buchbarkeit/Abgleich/pending_pair prueft die Prepare).
--         Eine Ein-/Auszahlungs-Zeile ohne Gegen-IBAN (sub_kind deposit|withdrawal, Bondora-/Krypto-Boersen-Datei) trifft das
--         Verrechnungskonto (settlement_account_id) dieses Kontos. kind interest_line | legacy_return (Datei mit
--         gedrucktem Endstand) trifft nie etwas: die Prepare bucht sie als je eine Summe.
--   Lernen: ein Treffer eines Nicht-Transfer-Dauerauftrags schlaegt die Schluessel der Zeile vor, die die Kette noch
--   nicht hat (learn_mandate / learn_iban; gespeichert erst beim Buchen). Nichts bei Stufe B ohne Namen, wenn ein anderer
--   Dauerauftrag genauso gut passt: Der Absender haette sonst fuer immer die falsche Kette. Eine einmalige Steuerzahlung lernt kein Mandat: es ist
--   global eindeutig und gehoerte sonst nie der Vorauszahlung.
--   RUECKGABE: {matched:[{line_idx, stage, kind (recurring|interest|interest_income|booked|transfer), recurring_payment_id, due_date,
--   interest_period_end, transaction_id, group_id ('g:'-Treffer), other_account_id (Stufe T), tx_date, line_date, amount,
--   expected, name, side, learn_mandate, learn_iban, label (nur Stufe T: Anzeigename des Gegenkontos), interest_deviation
--   (nur kind interest: amount - expected, gebucht wird amount), combined/combined_with/guessed (fn_statement_combined), booked_on (nur Stufe D: Buchungstag der Bank)}],
--   unmatched:[line_idx], unmatched_out, unmatched_in}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_match(p_account_id int, p_cut date, p_period_end date, p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_ccy        CHAR(3);
    v_pairs      JSONB;
    v_pair       JSONB;
    v_used_lines INT[]  := '{}';
    v_used_cands TEXT[] := '{}';
    v_matched    JSONB  := '[]'::jsonb;
BEGIN
    SELECT currency INTO v_ccy FROM finance.accounts WHERE id = p_account_id;

    WITH lines AS (
        SELECT o.idx, o.d, o.real_d, o.amt, o.iban, o.kind,
               lower(COALESCE(o.line->>'counterparty', '') || ' ' || COALESCE(o.line->>'purpose', '')) AS txt,
               upper(o.line->>'isin') AS isin, upper(o.line->>'symbol') AS symbol,
               NULLIF(o.line->>'sub_kind', '') AS sub_kind, NULLIF(o.line->>'transfer_fee', '')::numeric AS tfee,
               (o.line->>'booked_tx')::int AS btx, o.mkey, count(*) OVER (PARTITION BY o.mkey, o.amt < 0) AS mkey_n,
               CASE WHEN o.iban IS NULL THEN ARRAY[lower(o.line->>'counterparty')] ELSE array_agg(lower(o.line->>'counterparty')) OVER (PARTITION BY o.iban) END AS cps
        FROM finance.fn_statement_lines(p_cut, p_lines) o
    ),
    occ AS (
        SELECT 'r:' || r.id || ':' || o.due_date AS ckey, r.id AS rp_id, o.due_date AS due, r.name,
               CASE WHEN r.account_id = p_account_id THEN 'source' ELSE 'target' END AS side,
               CASE WHEN r.account_id = p_account_id
                    THEN COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount)
                    ELSE abs(r.amount) END AS expected,
               CASE WHEN r.account_id = p_account_id THEN r.target_account_id ELSE r.account_id END AS other_acct,
               r.target_account_id,
               sp.id IS NOT NULL AS is_plan, upper(sp.isin) AS sp_isin, upper(sp.symbol) AS sp_symbol,
               r.schedule_unit IN ('month', 'year') AND r.schedule_days_of_month IS NULL AS long_cycle,
               r.monthly_equivalent AS mon, finance.fn_card_payment_marked(r.id) AS card
        FROM finance.fn_recurring_due_open(p_cut - 10, p_period_end + 10) o
        JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
        LEFT JOIN finance.savings_plans sp ON sp.recurring_payment_id = finance.fn_recurring_lineage_head(r.id)
        WHERE (r.account_id = p_account_id AND NOT finance.fn_tax_refund_expected(r.id))
           OR (r.target_account_id = p_account_id
               AND (SELECT a.currency FROM finance.accounts a WHERE a.id = r.account_id) = v_ccy)
    ),
    named AS (
        -- ein Wort aus dem Namen des Dauerauftrags steht im Zeilentext
        SELECT l.idx, o.ckey FROM lines l JOIN occ o ON (l.d - o.due) BETWEEN -5 AND 14 AND finance.fn_statement_names(o.name, l.txt)
    ),
    iwin AS (
        -- Zins-Termine im Fenster einer Zinszeile (5 Tage vor bis 10 Tage nach dem Termin): offene Vorkommen (value_date)
        -- und schon gebuchte Scheduler-Zinsen (Buchungsdatum). Ein gebuchter Termin sperrt Stufe I: sonst zaehlte ein
        -- vor der Bank gebuchter Zins doppelt.
        SELECT l.idx, c.src, c.pe, c.vd
        FROM lines l
        JOIN (SELECT 'open'::text AS src, i.period_end AS pe, i.value_date AS vd
              FROM finance.fn_interest_due_open(p_period_end + 5) i WHERE i.account_id = p_account_id
              UNION ALL
              SELECT 'booked', t.interest_period_end, t.transaction_date
              FROM finance.transactions t
              WHERE t.account_id = p_account_id AND t.category = 'interest' AND t.interest_period_end IS NOT NULL) c
          ON (l.d - c.vd) BETWEEN -5 AND 10
        WHERE l.amt > 0 AND (l.kind = 'interest' OR (l.kind IS NULL AND l.txt LIKE '%zins%'))
    ),
    found AS (
        -- Stufe 0: schon gebuchte Dauerauftrags-/Zinsbuchung dieses Kontos oder Kreditzahlung ohne Rate (Sondertilgung, Abloesung)
        SELECT l.idx, '0'::text AS stage, 'booked' AS kind, 't:' || t.id AS ckey, t.recurring_payment_id AS rp_id,
               t.recurring_due_date AS due, t.interest_period_end AS ipe, t.id AS tx_id, l.d, l.amt, t.amount AS expected,
               COALESCE(r.name, (SELECT ln.name FROM finance.loans ln WHERE ln.id = t.loan_id), t.description) AS name, NULL::text AS side, abs(l.d - t.transaction_date) AS ddiff,
               NULL::text AS learn_mandate, NULL::text AS learn_iban, t.transaction_date AS tx_date,
               -- Uebertrag: apply verschiebt nur das Bein dieses Kontos, das andere gehoert dem Auszug des anderen Kontos
               CASE WHEN t.category::text = 'transfer' THEN t.group_id END AS group_id, NULL::int AS other_id
        FROM lines l
        JOIN finance.transactions t ON t.account_id = p_account_id
             AND (t.recurring_payment_id IS NOT NULL OR t.interest_period_end IS NOT NULL OR t.category::text IN ('loan_payment', 'settlement'))
             AND t.transaction_date > p_cut AND t.transaction_date <= p_period_end + 5
             AND abs(l.d - t.transaction_date) <= 5
             -- Auszahlung mit Gebuehr (Profil), deren Dauerauftrags-Transfer der Auszug des Partnerkontos ohne Gebuehr
             -- gebucht hat: Buchung = Zeile + Gebuehr (expected <> amount, die Prepare bucht die Gebuehr nach)
             AND (t.amount = l.amt
                  OR (l.tfee > 0 AND t.category::text = 'transfer' AND t.amount = l.amt + l.tfee
                      AND NOT EXISTS (SELECT 1 FROM finance.transactions f
                                      WHERE f.group_id = t.group_id AND f.account_id = p_account_id AND f.category::text = 'fee')))
             -- Broker-CSV: ein Wertpapierkauf trifft nur einen gebuchten Kauf derselben Position, Geldzeilen nie einen Kauf
             AND (l.kind IS NULL
                  OR (l.kind IN ('cash', 'fee', 'interest') AND t.category::text <> 'buy')
                  OR (l.kind = 'buy' AND t.category::text = 'buy' AND EXISTS (
                          SELECT 1 FROM finance.depot_holdings h WHERE h.id = t.holding_id
                            AND (upper(h.isin) = l.isin OR (l.isin IS NULL AND upper(h.symbol) = l.symbol)))))
             -- steht die Buchung einer Zeile schon fest (fn_statement_trades_booked), bekommt sie genau diese und keine andere sie
             AND (l.btx = t.id OR (l.btx IS NULL AND NOT EXISTS (SELECT 1 FROM lines z WHERE z.btx = t.id)))
             AND (t.transaction_date <= p_period_end OR t.category::text = 'transfer' OR NOT EXISTS (
                     SELECT 1 FROM finance.transactions g
                     WHERE (g.id = t.id OR (t.group_id IS NOT NULL AND g.group_id = t.group_id))
                       AND finance.fn_reconciled_reason(g.account_id, l.d) IS NOT NULL))
        LEFT JOIN finance.recurring_payments r ON r.id = t.recurring_payment_id
        UNION ALL
        -- Stufe A/B: offene Dauerauftrags-Vorkommen
        SELECT l.idx, x.stage, 'recurring', o.ckey, o.rp_id, o.due, NULL::date, NULL::int, l.d, l.amt, o.expected,
               o.name, o.side, abs(l.d - o.due),
               CASE WHEN o.target_account_id IS NULL AND l.mkey IS NOT NULL AND NOT EXISTS (
                        SELECT 1 FROM finance.recurring_payment_keys k
                        WHERE k.key_type = 'sepa_mandate' AND k.key_value = l.mkey)
                    AND NOT (finance.fn_recurring_is_single(o.rp_id) AND finance.fn_is_tax_payment(o.rp_id)) THEN l.mkey END,
               CASE WHEN o.target_account_id IS NULL AND l.iban IS NOT NULL AND NOT EXISTS (
                        SELECT 1 FROM finance.recurring_payment_keys k
                        WHERE k.key_type = 'counterparty_iban' AND k.key_value = l.iban
                          AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(o.rp_id))) THEN l.iban END,
               NULL::date, NULL::uuid, NULL::int
        FROM lines l
        CROSS JOIN occ o
        CROSS JOIN LATERAL (SELECT EXISTS (SELECT 1 FROM named n WHERE n.idx = l.idx AND n.ckey = o.ckey) AS hit) nm
        CROSS JOIN LATERAL (SELECT (l.mkey IS NOT NULL AND EXISTS (
                                       SELECT 1 FROM finance.recurring_payment_keys k
                                       WHERE k.key_type = 'sepa_mandate' AND k.key_value = l.mkey
                                         AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(o.rp_id)))) AS mand,
                                   (l.iban IS NOT NULL AND EXISTS (
                                       SELECT 1 FROM finance.recurring_payment_keys k
                                       WHERE k.key_type = 'counterparty_iban' AND k.key_value = l.iban
                                         AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(o.rp_id)))) AS iban) ky
        CROSS JOIN LATERAL (
            SELECT abs(CASE WHEN o.due > p_period_end THEN l.real_d ELSE l.d END - o.due) <= 10
                   AND o.expected > 0 AND o.target_account_id IS NULL AND ky.iban
                   AND l.amt > o.expected * 1.5
                   -- Gegen-IBAN gilt je Kette (Gehalt und Zuschuss teilen sie): nur die groesste Einnahme-Kette des
                   -- Kontos nach Monatswert, sonst naehme der Zuschuss ein frueh gezahltes Gehalt bzw. die Jahres-
                   -- Sonderzahlung das Gehalt des Monats. Der Schluessel bleibt nach einem Split am alten Glied,
                   -- darum zaehlt das am Zeilendatum aktive Glied seiner Kette.
                   AND NOT EXISTS (
                       SELECT 1 FROM finance.recurring_payment_keys k2
                       CROSS JOIN LATERAL finance.fn_recurring_lineage(k2.recurring_payment_id) AS lid(id)
                       JOIN finance.recurring_payments r2 ON r2.id = lid.id
                       WHERE k2.key_type = 'counterparty_iban' AND k2.key_value = l.iban
                         AND r2.account_id = p_account_id AND r2.target_account_id IS NULL AND r2.amount > 0
                         AND r2.id NOT IN (SELECT finance.fn_recurring_lineage(o.rp_id))
                         AND r2.monthly_equivalent >= o.mon
                         -- Praedikat von active_recurring_payments, aber am Zeilendatum statt heute (Auszug liegt zurueck)
                         AND r2.status = 'active' AND r2.valid_from <= l.d AND (r2.valid_to IS NULL OR r2.valid_to > l.d))
                   AS hit) cx
        CROSS JOIN LATERAL (
            SELECT CASE
                WHEN o.due > p_period_end + 5
                THEN CASE WHEN o.expected > 0 AND o.target_account_id IS NULL AND ky.iban AND abs(l.real_d - o.due) <= 10
                               AND l.amt BETWEEN o.expected * 0.5 AND o.expected * 1.5 THEN 'E' WHEN cx.hit THEN 'C' END
                WHEN abs(l.d - o.due) <= 10
                     AND abs(l.amt) BETWEEN abs(o.expected) * 0.5 AND abs(o.expected) * 1.5
                     AND ( ky.mand OR ky.iban
                        OR (l.iban IS NOT NULL AND o.other_acct IS NOT NULL AND l.iban =
                               (SELECT a.account_number FROM finance.accounts a WHERE a.id = o.other_acct)) )
                THEN 'A'
                WHEN (l.d - o.due) BETWEEN -5 AND 10
                     AND ( (abs(l.amt - o.expected) <= 0.005 AND (nm.hit OR NOT o.card))
                        OR ( abs(l.amt - o.expected) <= GREATEST(abs(o.expected) * 0.05, 2) AND nm.hit ) )
                THEN 'B'
                WHEN (l.d - o.due) BETWEEN 11 AND 14 AND o.long_cycle AND abs(l.amt - o.expected) <= 0.005 AND nm.hit
                THEN 'B'
                WHEN cx.hit THEN 'C'
            END AS stage
        ) x
        WHERE x.stage IS NOT NULL AND sign(l.amt) = sign(o.expected)
          -- Broker-CSV: Kauf-Zeile nur gegen einen Sparplan derselben Position, Geldzeile nie gegen einen Sparplan,
          -- Verkauf/Dividende/Steuer/unbekannt nie gegen einen Dauerauftrag (gedruckter Auszug: kind NULL, kein Filter)
          AND (l.kind IS NULL
               OR (l.kind = 'buy' AND o.is_plan AND (o.sp_isin = l.isin OR (o.sp_isin IS NULL AND l.isin IS NULL AND o.sp_symbol = l.symbol)))
               OR (l.kind IN ('cash', 'fee') AND NOT o.is_plan))
        UNION ALL
        -- Zins-Vorkommen (Stufe B): die Bank-Kennzeichnung (kind interest) reicht, der Betrag ist der der Bank (die
        -- Prepare nennt die Abweichung); gedruckter Auszug nur mit "zins" im Text und Betrag Soll +-5 % (mind. 0,10)
        SELECT w.idx, 'B'::text, 'interest', 'i:' || w.pe, NULL::int, NULL::date, w.pe, NULL::int, l.d, l.amt,
               finance.fn_interest_amount_due(p_account_id, w.pe), 'interest', NULL, abs(l.d - w.vd),
               NULL, NULL, NULL::date, NULL::uuid, NULL::int
        FROM iwin w
        JOIN lines l ON l.idx = w.idx
        WHERE w.src = 'open'
          AND (l.kind = 'interest'
               OR abs(l.amt - finance.fn_interest_amount_due(p_account_id, w.pe))
                  <= GREATEST(finance.fn_interest_amount_due(p_account_id, w.pe) * 0.05, 0.10))
        UNION ALL
        -- Stufe I: Zinszeile der Bank ohne Zins-Termin im Fenster -> generische Zinseinnahme (interest_period_end NULL)
        SELECT l.idx, 'I'::text, 'interest_income', 'n:' || l.idx, NULL::int, NULL::date, NULL::date, NULL::int, l.d, l.amt,
               l.amt, 'interest', NULL, 0, NULL, NULL, NULL::date, NULL::uuid, NULL::int
        FROM lines l
        WHERE l.kind = 'interest' AND l.amt > 0
          AND NOT EXISTS (SELECT 1 FROM iwin w WHERE w.idx = l.idx)
        UNION ALL
        -- Stufe 0 (Gruppe): schon gebuchter Ad-hoc-Transfer (von Hand oder aus dem Auszug des Partnerkontos)
        SELECT l.idx, '0'::text, 'booked', 'g:' || g.group_id, NULL::int, NULL::date, NULL::date, g.tx_id, l.d, l.amt, g.amt,
               g.name, NULL::text, abs(l.d - g.tx_date), NULL::text, NULL::text, g.tx_date, g.group_id, NULL::int
        FROM lines l
        JOIN (SELECT t.group_id, sum(t.amount) AS amt, min(t.id) AS tx_id, min(t.transaction_date) AS tx_date,
                     min(t.description) AS name, bool_or(t.category::text = 'fee') AS has_fee
              FROM finance.transactions t
              WHERE t.account_id = p_account_id AND t.group_id IS NOT NULL
                AND t.transaction_date > p_cut AND t.transaction_date <= p_period_end + 5
              GROUP BY t.group_id) g
          -- Auszahlung mit Gebuehr (Profil), deren Transfer das Partnerkonto ohne Gebuehr gebucht hat: Gruppe = Zeile +
          -- Gebuehr -> expected <> amount, apply bucht die Gebuehr als eigene Buchung nach
          ON (g.amt = l.amt OR (l.tfee > 0 AND NOT g.has_fee AND g.amt = l.amt + l.tfee)) AND abs(l.d - g.tx_date) <= 5
        WHERE (l.kind IS NULL OR l.kind IN ('cash', 'fee'))
          AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.group_id = g.group_id
                          AND (x.category::text NOT IN ('transfer', 'fee') OR x.recurring_payment_id IS NOT NULL
                               OR x.interest_period_end IS NOT NULL))
          AND EXISTS (SELECT 1 FROM finance.transactions x WHERE x.group_id = g.group_id AND x.account_id <> p_account_id)
        UNION ALL
        -- Stufe T: Gegen-IBAN = Kontonummer eines anderen aktiven eigenen Kontos -> neuer Transfer
        SELECT l.idx, 'T'::text, 'transfer', 'x:' || l.idx, NULL::int, NULL::date, NULL::date, NULL::int, l.d, l.amt, l.amt,
               a.name, CASE WHEN l.amt < 0 THEN 'source' ELSE 'target' END, 0, NULL::text, NULL::text, NULL::date,
               NULL::uuid, a.id
        FROM lines l
        JOIN finance.accounts a ON a.status = 'active' AND a.id <> p_account_id
             AND (a.account_number = l.iban
                  -- Ein-/Auszahlung ohne Gegen-IBAN (Bondora-/Krypto-Boersen-Datei): das Verrechnungskonto dieses Kontos
                  OR (l.iban IS NULL AND l.sub_kind IN ('deposit', 'withdrawal')
                      AND a.id = (SELECT s.settlement_account_id FROM finance.accounts s WHERE s.id = p_account_id)))
        WHERE l.amt <> 0 AND (l.kind IS NULL OR l.kind = 'cash')
    ),
    hand AS (
        -- von Hand gebuchte Einzelbuchungen je Zeile. Nur bis period_end: eine spaeter datierte ist eher eine noch nicht abgebuchte
        -- Zahlung, und apply verschoebe ihr Datum unwiderruflich.
        SELECT l.idx, l.d, l.amt, t.id AS tx_id, t.transaction_date AS tx_date, t.description AS name
        FROM lines l
        JOIN finance.transactions t ON t.account_id = p_account_id
             AND t.recurring_payment_id IS NULL AND t.interest_period_end IS NULL AND t.holding_id IS NULL
             AND t.group_id IS NULL AND t.bank_statement_id IS NULL
             -- Allowlist von fn_book_transaction; eine dort neue Kategorie faellt hier sicher heraus (bleibt offen)
             AND t.category::text IN ('other', 'fee', 'interest')
             AND t.transaction_date > p_cut AND t.transaction_date <= p_period_end
             AND t.amount = l.amt AND abs(l.d - t.transaction_date) <= 5
        WHERE l.kind IS NULL OR l.kind IN ('cash', 'fee', 'interest')
    ),
    pairs AS (
        -- gemeinsames Mandat der Steuerzahlungen: herabstufen statt streichen, damit der Schluessel noch zaehlt, wenn eine andere
        -- Zeile die genauere Zahlung nimmt
        SELECT f.idx, CASE WHEN f.stage = 'A' AND abs(f.amt - f.expected) > 0.005 AND finance.fn_is_tax_payment(f.rp_id)
                                AND (EXISTS (SELECT 1 FROM hand h WHERE h.idx = f.idx)
                                     OR EXISTS (SELECT 1 FROM found g WHERE g.idx = f.idx AND g.rp_id <> f.rp_id AND g.stage IN ('A', 'B')
                                                  AND abs(g.amt - g.expected) <= 0.005 AND finance.fn_is_tax_payment(g.rp_id)))
                           THEN 'B' ELSE f.stage END AS stage,
               f.kind, f.ckey, f.rp_id, f.due, f.ipe, f.tx_id, f.d, f.amt, f.expected, f.name, f.side, f.ddiff, f.learn_mandate,
               f.learn_iban, f.tx_date, f.group_id, f.other_id
        FROM found f
    ),
    manual AS (
        -- Stufe 0 (Handbuchung): Zeilen mit starkem Treffer (schon gebucht, Schluessel, eigenes Konto) gehoeren dorthin und
        -- zaehlen fuer die Eindeutigkeit nicht mit; Stufe B (nur Betrag + Datum) schon, die Handbuchung gewinnt dann, weil
        -- der Nutzer die Zahlung selbst gebucht hat. Gleiche Betraege mehrfach bleiben offen (sonst still die falsche Zeile).
        SELECT h.idx, '0'::text AS stage, 'booked' AS kind, 't:' || h.tx_id AS ckey, NULL::int AS rp_id, NULL::date AS due,
               NULL::date AS ipe, h.tx_id, h.d, h.amt, h.amt AS expected, h.name, NULL::text AS side,
               abs(h.d - h.tx_date) AS ddiff, NULL::text AS learn_mandate, NULL::text AS learn_iban, h.tx_date,
               NULL::uuid AS group_id, NULL::int AS other_id
        FROM (SELECT x.*, count(*) OVER (PARTITION BY x.idx) AS per_line, count(*) OVER (PARTITION BY x.tx_id) AS per_tx
              FROM hand x
              WHERE NOT EXISTS (SELECT 1 FROM pairs p WHERE p.idx = x.idx AND p.stage IN ('0', 'A'))
                -- Uebertrag an ein eigenes Konto: die Handbuchung ist dieselbe Zahlung, ausser eine andere Zeile passt zu ihr
                AND NOT (EXISTS (SELECT 1 FROM pairs p WHERE p.idx = x.idx AND p.stage = 'T')
                         AND EXISTS (SELECT 1 FROM hand y WHERE y.tx_id = x.tx_id AND y.idx <> x.idx
                                     AND NOT EXISTS (SELECT 1 FROM pairs p WHERE p.idx = y.idx AND p.stage IN ('0', 'A', 'T'))))) h
        WHERE h.per_line = 1 AND h.per_tx = 1
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'line_idx', p.idx, 'stage', p.stage::text, 'kind', p.kind, 'ckey', p.ckey,
               'recurring_payment_id', p.rp_id, 'due_date', p.due, 'interest_period_end', p.ipe,
               'transaction_id', p.tx_id, 'group_id', p.group_id, 'other_account_id', p.other_id,
               'tx_date', p.tx_date, 'line_date', p.d, 'amount', p.amt, 'expected', round(p.expected, 2),
               'name', p.name, 'side', p.side, 'learn_mandate', CASE WHEN g.sure AND (k.rang IS NOT NULL OR v.andere = '{}') THEN p.learn_mandate END,
               'learn_iban', CASE WHEN g.sure THEN p.learn_iban END)
               || CASE WHEN p.kind = 'interest' THEN jsonb_build_object('interest_deviation', p.amt - round(p.expected, 2)) ELSE '{}'::jsonb END
               || CASE WHEN p.stage = 'T'
                       THEN jsonb_build_object('label', (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name)
                                                         FROM finance.accounts a WHERE a.id = p.other_id))
                       ELSE '{}'::jsonb END
             ORDER BY p.stage::text, abs(p.amt - p.expected), CASE WHEN p.stage = 'A' THEN k.rang ELSE (NOT n.hit)::int END, p.ddiff, p.idx, p.ckey), '[]'::jsonb)
    INTO v_pairs
    FROM (SELECT idx, stage::text AS stage, kind, ckey, rp_id, due, ipe, tx_id, d, amt, expected, name, side, ddiff,
                 learn_mandate, learn_iban, tx_date, group_id, other_id FROM pairs
          UNION ALL
          SELECT idx, stage, kind, ckey, rp_id, due, ipe, tx_id, d, amt, expected, name, side, ddiff,
                 learn_mandate, learn_iban, tx_date, group_id, other_id FROM manual) p
    CROSS JOIN LATERAL (SELECT EXISTS (SELECT 1 FROM named x WHERE x.idx = p.idx AND x.ckey = p.ckey) AS hit) n
    CROSS JOIN LATERAL (SELECT ARRAY(SELECT o.rp_id FROM pairs o WHERE o.idx = p.idx AND o.stage = p.stage AND o.rp_id <> p.rp_id
                                       AND abs(o.amt - o.expected) = abs(p.amt - p.expected)) AS andere) v
    CROSS JOIN LATERAL (SELECT CASE WHEN p.stage IN ('A', 'B') THEN (   -- in B nur fuers Lernen: dort ist der Empfaenger noch unbekannt
                            SELECT finance.fn_statement_key_rank(p.rp_id, n.hit, l.mkey, l.mkey_n > 1, l.cps, l.txt, v.andere)
                            FROM lines l WHERE l.idx = p.idx) END AS rang) k
    CROSS JOIN LATERAL (SELECT p.stage <> 'B' OR n.hit OR NOT EXISTS (
                            SELECT 1 FROM pairs o WHERE o.idx = p.idx AND o.stage::text = 'B' AND o.rp_id <> p.rp_id
                               AND abs(o.amt - o.expected) = abs(p.amt - p.expected)) AS sure) g;

    FOR v_pair IN SELECT e FROM jsonb_array_elements(v_pairs) e LOOP
        CONTINUE WHEN (v_pair->>'line_idx')::int = ANY(v_used_lines) OR (v_pair->>'ckey') = ANY(v_used_cands);
        v_used_lines := v_used_lines || (v_pair->>'line_idx')::int;
        v_used_cands := v_used_cands || (v_pair->>'ckey');
        v_matched := v_matched || (v_pair - 'ckey');
    END LOOP;
    v_matched := finance.fn_statement_tax_refund(p_account_id, p_cut, p_period_end, p_lines, v_matched);
    v_matched := finance.fn_statement_named(p_account_id, p_cut, p_period_end, p_lines, v_matched);
    v_matched := finance.fn_statement_retried(p_account_id, p_cut, p_period_end, p_lines, v_matched);
    v_matched := finance.fn_statement_combined(p_account_id, p_cut, p_period_end, p_lines, v_matched);
    v_matched := finance.fn_statement_other_day(p_account_id, p_cut, p_period_end, p_lines, v_matched);
    RETURN finance.fn_statement_match_result(p_cut, p_lines, v_matched);
END;
$$;

-- fn_statement_lines (READ, STABLE): Zeilen des Auszugs nach p_cut fuer die Zuordnung (alle fn_statement_match*-Schritte lesen hier).
--   RUECKGABE je Zeile: idx (Platz in p_lines ab 1), d, real_d (Buchungsdatum der Bank, sonst d), amt, iban (normalisiert),
--   mkey (Glaeubiger-ID|Mandat), kind (NULL = Geldbewegung), line (die ganze Zeile).
CREATE OR REPLACE FUNCTION finance.fn_statement_lines(p_cut date, p_lines jsonb)
RETURNS TABLE (idx int, d date, real_d date, amt numeric, iban text, mkey text, kind text, line jsonb) LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    SELECT (o.ord)::int, (o.l->>'date')::date, COALESCE((o.l->>'booking_date')::date, (o.l->>'date')::date),
           round((o.l->>'amount')::numeric, 2), finance.fn_normalize_account_number(o.l->>'counterparty_iban')::text,
           CASE WHEN NULLIF(trim(o.l->>'creditor_id'), '') IS NOT NULL AND NULLIF(trim(o.l->>'mandate_ref'), '') IS NOT NULL
                THEN upper(regexp_replace(o.l->>'creditor_id', '\s', '', 'g')) || '|'
                     || upper(regexp_replace(o.l->>'mandate_ref', '\s', '', 'g')) END,
           NULLIF(o.l->>'kind', ''), o.l
    FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) WITH ORDINALITY AS o(l, ord)
    WHERE (o.l->>'date')::date > p_cut;
END;
$$;

-- fn_statement_names (READ, IMMUTABLE): steht ein Wort aus dem Namen (ab vier Buchstaben) im Zeilentext p_text (klein geschrieben)?
CREATE OR REPLACE FUNCTION finance.fn_statement_names(p_name text, p_text text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT EXISTS (SELECT 1 FROM regexp_split_to_table(lower(p_name), '[\s,.;:/()_+&-]+') tok
                   WHERE length(tok) >= 4 AND position(tok IN p_text) > 0);
$$;
