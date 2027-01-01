-- ============================================================
-- fn_statement_prepare (READ, STABLE) -- Vorschau eines Kontoauszugs (Monats-Check)
--   Die eine Rechen-Adresse fuer Karte und Buchung: fn_apply_bank_statement ruft sie unter Lock erneut auf und bucht
--   nur, wenn der fingerprint gleich ist (Plan/Apply-Muster; sonst stale_preview). Rechnet alles in der DB — das LLM
--   liefert nur die gedruckten Rohwerte.
--   Eingabe jsonb: account_number (gedruckt, Leerzeichen egal) oder account_name (Nutzer-Zuordnung nach
--   account_unknown; dann wird die gedruckte Nummer gelernt), currency, period_start, period_end, opening_balance,
--   closing_balance, lines:[{date, amount (signiert), counterparty, counterparty_iban, creditor_id, mandate_ref, purpose}].
--   Ablauf:
--     1. Konto (fn_resolve_account_by_number bzw. Name), buchbar, Waehrung, Zeitraum nicht in der Zukunft, nicht schon
--        bestaetigt (fn_account_confirmed_until >= period_end -> already_covered mit covered_until + useful_from = ab wann ein
--        Auszug weiterhilft), Saldo-Probe Anfang + Summe = Ende (0,00).
--     2. Schnitt cut = spaetester bestaetigter Tag: GREATEST(period_start-1, fn_account_confirmed_until).
--        Zeilen bis cut stecken im bestaetigten Saldo und werden ignoriert (Ueberlappung ok). drift = Stand laut
--        Auszug am cut - Systemstand am cut (Abweichung vor dem Zeitraum, separat gebucht und auf der Karte gewarnt;
--        Datei mit Owner-Saldo: s. Bank-Export-Datei).
--     3. fn_statement_match; Anreicherung: Sparplan -> Stueck = Betrag / Kurs (market_prices +-3 Tage, Depot-Waehrung;
--        sonst pending = Rest), Kredit -> fn_get_loan_payment_split muss ok sein, Transfer -> dieselben Pruefungen wie bei
--        einem freien Uebertrag (s. u.; sonst blocked = Rest), Plan-Anpassung nur fuer einfache Dauerauftraege
--        und Beitraege von Versicherung/Vorsorge (ohne Kredit/Sparplan/Sparziel, nicht aus Stufe C, nur am Kopf der
--        Kette = keine geplante kuenftige Aenderung) beim 2. gleichen Ist-Betrag bzw. Angebot bei der
--        1. abweichenden Einnahme (fn_statement_plan_change); die Kartenzeile nennt bisher -> neu.
--        Zins mit anderem Betrag (matched.interest_deviation) steht unter "Anderer Betrag als geplant".
--        Vorher nimmt fn_statement_returned Zahlungen heraus, die auf diesem Auszug zurueckkamen: returned[] (open = Termin
--        bleibt offen, nicht in missing) und returned_earlier[] (schon gebucht: nur Hinweis, storniert wird nichts).
--     4. missing = alle offenen Vorkommen mit Faelligkeit <= period_end-10 ohne Zeile = exakt das, was der Abgleich
--        ueberspringt (auch vor dem Zeitraum oder aus einer Luecke; juengere bleiben offen — eine Abbuchung am 30. kann
--        am 2. kommen). Teil des fingerprint. never_seen:true (nur dann gesetzt) = erstes Fehlen eines Auftrags, den der
--        Nutzer selbst einrichten muss (fn_bank_setup_kind), der nie lief (fn_recurring_never_ran) und den noch kein
--        Auszug uebersprungen hat; die Karte fragt je solcher Kette einmal, ob er bei der Bank eingerichtet ist.
--     5. lump = Endsaldo - (Systemstand am period_end + drift + Summe der neuen Buchungen auf diesem Konto + schon
--        gebuchte Stufe-0-Treffer mit Buchungsdatum nach period_end, die apply aufs Zeilendatum verschiebt) = die eine
--        Abgleichsbuchung (DB-Differenz, nicht Summe der Restzeilen: deckt auch Fremdbuchungen ab; Name s. Rest-Label).
--     6. card_lines = die Kartenzeilen als Struktur (core.fn_ui_tpl/money/date; das Gate rendert je Empfaenger), geordnet von fn_statement_card_focus.
--   unmatched_out/_in = Summe der nicht erkannten Geldzeilen (Alltags-Schaetzung); erkannte, nur nicht buchbare Zeilen
--   (blocked[], savings_plan_pending[]) zaehlen dort nie, stecken aber im Rest. oneoff_out = Teil von unmatched_out aus
--   Einzelzeilen ab oneoff_threshold (finance.everyday_oneoff_eur in Kontowaehrung; ohne Kurs NULL und oneoff_out 0).
--   expenses[] (ab expense_threshold, nur Geld-Konten) = diese Einzelzeilen fuer Karte und Speicher (fn_statement_expenses).
--   RUECKGABE (je Kontoname ein Anzeigename *label, Kandidaten {id, name, label}; Karte/reason nur er, nie im fingerprint): {ok:true, account_id, account_name, account_label, currency, period_start, period_end, opening_balance, closing_balance,
--   cut, stmt_at_cut, drift, gap, matched[], already_booked[], blocked[], savings_plan_pending[], missing[],
--   unknown_mandates[], card_bills[] (fn_statement_card_bill), plan_adjustments[], plan_suggestions[] (nicht auf der Karte), learn[], learned_account_number, line_count, matched_count, unmatched_out,
--   unmatched_in, oneoff_out, oneoff_threshold, expenses[], expense_threshold, lump, pending_settled, export_gap, card_lines[], fingerprint}
--   plus moved_legs, learned_accounts, iban_ambiguous, rest_other, rest_unexplained, open_difference (weder erklaert noch vom letzten Export bekannt), on_the_way, rest_kind, difference_candidates,
--   interest_correction, interest_lines, interest_booked, interest_skips, legacy_returns, legacy_return_label,
--   pool_unassigned (je s. u.), source (file|printed), balance_source (owner|printed)
--   | {ok:false, code, reason, ...}
--   account_unknown (Nummern-Pfad) traegt zusaetzlich balance_verified und - nur wenn die Saldo-Probe stimmt und der
--   Zeitraum abgeschlossen ist - closing_balance, balance_date (= period_end), currency: Startsaldo fuer ein neues Konto
--   (fn_create_account opening_balance + opening_balance_date; derselbe Auszug ist danach already_covered).
--   codes: invalid_statement, account_unknown (+candidates), account_ambiguous, not_bookable, currency_mismatch
--   (Bank-Export: nur Zeilen, die gebucht wuerden oder nach period_end liegen; aeltere fremde Zeilen sperren nicht),
--   period_in_future, already_covered, already_imported, balance_check_failed (+difference), unreadable (IBAN-foermige
--   Kopf-Nummer mit falscher Pruefziffer: verlesen, nie ein neues Konto). already_covered und
--   already_imported tragen account_id und balance_verified (Saldo-Probe Anfang + Zeilen = Ende; Bank-Export: false):
--   die Dauerauftrags-Erkennung (fn_import_stage_recurring) laeuft auch auf einem bestaetigten Monat und braucht beides.
--   Bank-Export-Datei (source:'file', Bank-Import-Modul): Eingabe {source, account_name (optional), closing_balance = Kontostand laut App jetzt
--   (Pflicht; mit user_message = Auftrag des Werkzeugs nur, wenn in der aktuellen Nachricht genannt, fn_stated_amount, sonst closing_balance_required), table:{rows} = Raster des Lesers}. Rueckgabe value_origin (statement|file|message; Karte: fn_ui_value_origin). fn_bank_export_load liest den Export (kein LLM, Leser fn_bank_export_normalize); das Konto waehlt
--   fn_bank_export_resolve_account (Konto-Waechter: export_account_mismatch, ohne Namen Vorauswahl nach Bank-Profil;
--   closing_balance_required/no_starting_point tragen account_name); Zeitraum =
--   Schnitt+1 bis gestern (Schnitt = last_reconciled_at bzw. opening_balance_date, sonst no_starting_point); Stand am
--   period_end = closing_balance - Summe der Zeilen danach; Anfang = bestaetigter Stand am Schnitt (last_reconciled_balance,
--   sonst Systemstand am Anlagetag; keine Saldo-Probe; drift = nur Systemaenderungen vor dem Schnitt seit der
--   Bestaetigung). Was App-Stand und Export nicht gemeinsam erklaeren (meist vorgemerkte Kartenzahlungen), steckt im Rest
--   am period_end, nie am Schnitt (export_gap, apply speichert ihn); Karte: Rest-Zeile "darin noch vorgemerkt" (< 0) bzw. Hinweis
--   _settled (> 0 direkt nach einem Abgleich mit Vormerkung), statement_export_starts_late (Export beginnt nach
--   Schnitt+1: evtl. fehlen Zeilen). pending_settled (>= 0) = Teil des Rests, der eine damals vorgemerkte und jetzt
--   gebuchte Zahlung ausgleicht (hoechstens damalige Vormerkung, Luecke, gebuchte Abgaenge): eigene Kartenzeile, die
--   Rest-Zeile zeigt lump - pending_settled. Spaete Zeilen (Referenz-Hash im letzten CSV-Zeitraum nicht gesehen) zaehlen mit Datum
--   Schnitt+1. Sparplan-Treffer mit exakter Stueckzahl (shares_estimated false). Wertpapier-Zeilen ohne Treffer: Stufe 0
--   gegen gebuchte Trades (fn_statement_trades_booked: jede Buchung deckt eine Zeile), sonst trades[] (apply bucht fn_book_stock_buy/_sell/fn_book_dividend bzw. eine
--   reward-Buchung; kind reward = Staking, amount 0, je Muenze eine Kartenzeile), nicht buchbar ->
--   corporate[] (fn_statement_corporate): Splits, neue Kennungen und Abspaltungen der Datei; apply bucht sie in Datums-Folge mit trades[].
--   trades_blocked[] (covered_by_takeover, before_takeover, takeover_day_unclear, corporate_action_after, corporate_action_named, oversell, security_unknown, not_bookable); unknown-Zeilen des Exports -> export_unknown[].
--   Steuer auf Kauf/Verkauf = eigene Buchung (trades[].tax, nie im Rest); Verkaufs-Check zaehlt
--   Sparplan-Kaeufe und Kaeufe dieses Exports mit; Verkauf/Dividende einer erst im Export gekauften Position wird gebucht;
--   neue Position nur ins eine Depot der passenden Art (Krypto ohne ISIN -> crypto_depot); App-Kontostand ueber fn_parse_numeric_or_null.
--   share_changes[] (fn_statement_replace_shares): gebuchte Kaeufe, deren Stueckzahl die Datei genauer nennt; ok -> apply ersetzt sie.
--   already_booked mit link true + recurring_payment_id, due_date, plan_name = von Hand eingetragener Kauf, den apply einer
--   Sparplan-Ausfuehrung zuordnet (fn_statement_link_savings; auf der Karte und im fingerprint).
--   Zusaetzliche codes: export_profile_unknown, export_invalid, closing_balance_required (keine Karte), no_starting_point,
--   multiple_sub_accounts, export_account_mismatch (+bank, account_name, candidates). Zusaetzliche Rueckgabe: owner_balance, after_period,
--   trades, trades_blocked, export_unknown, late_count, seen_refs (Hashes fuer finance.statement_seen_refs).
--   Bank-Import-Modul (Transfers zwischen eigenen Konten, alle Wege): matched kind transfer (Stufe T, other_account_id)
--   -> apply bucht fn_book_transfer; nicht buchbar -> blocked[].reason not_bookable | currency_mismatch | pending_pair
--   oder hand_booked (schon erfasst: fn_statement_transfer_known, +-5 Tage) | partner_reconciled (Gegenkonto
--   mehr als 5 Tage nach dem Zeilendatum abgeglichen); bis 5 Tage -> matched.partner_date = dessen Abgleich+1 (unterwegs).
--   moved_legs[] = Transfer-Beine dieses Kontos aus den letzten 5 Tagen, die der Auszug eines anderen Kontos oder der Chat gebucht
--   hat und die hier keine Zeile haben (unterwegs) -> zaehlen nicht zum Stand am period_end, apply setzt period_end+1.
--   Beides steht auf der Karte (Abschnitt "Unterwegs"). Rest-Label = rest_kind (Texte: finance.label.statement_*):
--   nicht cash other_diff; mit offenen Ein- und Ausgaengen rest_net; Rest > 0 unexplained_in; Rest < 0 ohne Zeile und
--   gesperrten Posten unexplained_out; Rest < 0 ohne offene Abgaenge, aber mit erklaertem Teil oder Eingang rest_net; offene
--   Abgaenge plus Teil neben der Export-Luecke rest_net; sonst everyday (mit Sonderausgabe everyday_oneoff). Steht davor ein Block mit Ueberschrift, beginnt der
--   Schlussteil (Zinskorrektur, Hinweise, Rest) mit der Ueberschrift statement_other_heading, sonst keine. Unter der
--   Rest-Zeile flache "darin"-Zeilen (offene Eingaenge, offene Ausgaenge, noch vorgemerkt, Uebriges), die zusammen genau
--   den Rest ergeben (ab zwei Teilen); after_period als Zeile unter dem App-Stand. Luecke < 0 ohne offene Abgaenge: Hinweis
--   statement_export_gap_unexplained (statement_export_starts_late hat Vorrang).
--   Deckt ein Eintrag bis zum Schnitt und vor dem Dateibeginn eine Zeile, koennte ein Kauf der Datei ein zweiter sein: ein
--   Hinweis je Position und Art nennt den fruehesten solchen Eintrag und jeden Tag, der gemeint sein kann
--   (finance.note.statement_trade_before_file, bei mehreren Tagen statement_trades_before_file).
--   Haushaltsweiter Hinweis: aktive Versicherungen ohne Beitrag (finance.note.statement_insurance_premium_missing mit
--   den Namen), ausserhalb des fingerprint.
--   Startbetrag des Gegenkontos (fn_opening_balance_reason): Stufe T/P/L mit Zeile im Startbetrag des Gegenkontos ->
--   matched.other_in_opening (kein partner_lump, kein partner_fee, im fingerprint), apply bucht nur das Bein dieses Kontos, Gebuehr
--   auf diesem Konto bleibt in der Gruppe; Karte statement_transfer_in_opening. Dauerauftrag -> blocked.reason partner_in_opening
--   (+ other_account_id, other_account_name, other_account_label), Karte statement_partner_in_opening.
--   Sammelbetrag des Gegenkontos (fn_statement_partner_lump): vor jedem Transfer die Rest-Aggregate des
--   Gegenkontos pruefen. exact -> matched.partner_lump (+ leg, book_date), Karte statement_lump_offset, apply verrechnet.
--   possible -> blocked.reason partner_lump_possible (+ partner_lump), Karte statement_partner_lump_possible, kein Transfer: beide
--   Staende bleiben wie auf ihren Auszuegen.
--   rest_other = Rest ohne pending_settled - unmatched_in - unmatched_out (blockierte Zeilen, Vormerkungen, Fremdbuchungen).
--   rest_unexplained = rest_other ohne das, was die Karte erklaert (Vormerkung, nicht gebuchte Zeilen): eine echte Abweichung.
--   rest_kind = die Bezeichnung des Rests auf der Karte (everyday|everyday_oneoff|rest_net|unexplained_in|unexplained_out|other_diff); der Agent liest sie.
--   difference_candidates = fn_statement_diff_candidates fuer rest_unexplained, drift, Rest, export_gap (ohne die Stufe-0-Treffer
--   dieses Auszugs, nicht im fingerprint).
--   Pool-Regel (Profil counterparty_pattern, Bondora, Krypto-Boerse): Geldzeile an/von einem Anbieter-Sammelkonto -> Konto des
--   Profils (Kontoart default_account_type),
--   nur buchbar und am Zeilendatum nicht abgeglichen (Eingang: Verrechnungskonto bzw. gleicher Inhaber ohne anderes
--   Verrechnungskonto, Gebuehr-Bein partner_fee beim Profil-Konto; Ausgang: Referenz = Kontonummer als ganzes Wort im
--   Verwendungszweck). Genau eine Zeile mit zwei Kandidaten: Eingabe transfer_account (Kontoname laut Nutzer, 'none' =
--   keins); fehlt sie oder passt sie zu keinem -> {ok:false, code:'transfer_choice_required', candidates[2] ({id, name,
--   label}, nach id; die Wahl nimmt Name oder Anzeigename), amount, date} ohne Karte (der Agent fragt, Muster account_ambiguous; die Karte zeigt danach die Zuordnung; Export ohne gedruckten Stand: reason erbittet in derselben Frage den Stand, der Folgeaufruf prueft ihn erneut).
--   Sonst (mehrere solche Zeilen, 0 oder 3+ Kandidaten, 'none') Rest + Hinweis (pool_unassigned = Anzahl).
--   IBAN-Lernen (Abschnitt 3a2): eine lernbare Gegen-IBAN (fn_iban_strict, keinem Konto gehoerend, kein
--   Dauerauftrags-Schluessel, nicht die eigene) wird genau einem eigenen cash-Konto ohne Nummer zugeordnet - ueber einen
--   getroffenen Dauerauftrags-Transfer an dieses Konto (Regel 2) oder ueber den Gegenpart-Namen (fn_match_household_holder,
--   Regel 1: eine Person -> nur ihre Konten, mehrere -> nur Haushaltskonten). Offene Zeilen dieser IBAN -> matched kind
--   transfer stage L. RUECKGABE learned_accounts[{account_id, account_name, account_label, account_number}] (Apply speichert per
--   fn_set_account, Karten-Notiz iban_learned_other) und iban_ambiguous[{account_number, conflict, candidates[{id, name, label}]}] (2+ Kandidaten oder
--   Konflikt mit conflict=true, Karten-Hinweis iban_learn_ambiguous bzw. iban_learn_conflict, nichts angenommen). Gedruckter Auszug eines unbekannten Kontos:
--   Eingabe account_holder -> account_unknown traegt owner_person (Name) bzw. owner_joint (Vorschlag fuer fn_create_account).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_prepare(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_lines    JSONB := COALESCE(p->'lines', '[]'::jsonb);
    v_ps       DATE;
    v_pe       DATE;
    v_open     NUMERIC;
    v_close    NUMERIC;
    v_acct     finance.accounts%ROWTYPE;   v_label TEXT;   -- v_label: Anzeigename von v_acct
    v_res      RECORD;
    v_learn_no TEXT;
    v_reason   TEXT;
    v_sum      NUMERIC;
    v_balance_ok BOOLEAN;
    v_cut      DATE;
    v_stmt_cut NUMERIC;
    v_drift    NUMERIC;
    v_gap      BOOLEAN;
    v_match    JSONB;
    v_m        JSONB;
    v_head     INT;
    v_kind     TEXT;
    v_plan     finance.savings_plans%ROWTYPE;
    v_price    NUMERIC;
    v_pccy     TEXT;
    v_shares   NUMERIC;
    v_split    JSONB;
    v_loan     finance.loans%ROWTYPE;
    v_other    INT;
    v_change   JSONB;      -- fn_statement_plan_change
    v_to_book  JSONB := '[]'::jsonb;
    v_booked   JSONB := '[]'::jsonb;
    v_blocked  JSONB := '[]'::jsonb;
    v_pending  JSONB := '[]'::jsonb;
    v_adjust   JSONB := '[]'::jsonb;
    v_learn    JSONB := '[]'::jsonb;
    v_missing  JSONB;
    v_unknown  JSONB;
    v_out      NUMERIC;
    v_in       NUMERIC;
    v_oneoff   NUMERIC;                -- einmalige Grossausgaben (Teil von v_out), Abschnitt 3d
    v_oo_thr   NUMERIC;                -- deren Grenze in Kontowaehrung (NULL = ohne Kurs)
    v_exp      JSONB;                  -- groessere Einzelausgaben (fn_statement_expenses), dieselbe Zeilenmenge
    v_s_end    NUMERIC;
    v_book_sum NUMERIC := 0;
    v_redate_sum NUMERIC := 0;
    v_lump     NUMERIC;
    v_card     JSONB := '[]'::jsonb;
    v_fp       TEXT;
    -- Bank-Export-Datei
    v_file      BOOLEAN := COALESCE(p->>'source', '') = 'file';
    v_norm     JSONB;
    v_owner    NUMERIC;
    v_after    NUMERIC := 0;
    v_prev     finance.bank_statements%ROWTYPE;
    v_line     JSONB;
    v_idx      INT;
    v_hold     RECORD;
    v_hcount   INT;
    v_depot    INT;
    v_tx_id    INT;
    v_tx_date  DATE;
    v_tx_amt   NUMERIC;
    v_paired   JSONB := '[]'::jsonb;   -- fn_statement_trades_booked
    v_avail    NUMERIC;
    v_tamt     NUMERIC;
    v_ttax     NUMERIC;
    v_trades   JSONB := '[]'::jsonb;
    v_tblocked JSONB := '[]'::jsonb;
    v_file_unk  JSONB := '[]'::jsonb;
    -- Bank-Import-Modul
    v_moved    JSONB := '[]'::jsonb;
    v_partner_at DATE;
    v_printed_file BOOLEAN := false;   -- Datei mit gedrucktem Endstand (Profil printed_balance)
    v_app_open NUMERIC;                 -- v_export_gap ohne den Teil, der die vorige Vormerkung ausgleicht
    v_export_gap NUMERIC := 0;         -- Owner-Saldo-Datei: App-Stand - (Stand am Schnitt + Exportzeilen), steckt im Rest
    v_starts_late BOOLEAN;             -- Luecke, aber der Export beginnt nach Schnitt+1 (evtl. fehlende Zeilen)
    v_gap_settles BOOLEAN;             -- positive Luecke direkt nach einem Abgleich mit Vormerkung
    v_settled  NUMERIC := 0;           -- Teil des Rests = Ausgleich vorgemerkter Zahlungen des vorigen Abgleichs (>= 0)
    v_rest     NUMERIC;                -- Rest ohne diesen Ausgleich (Kartenzeile; apply: rest_inflow/rest_outflow)
    v_export_from DATE;                -- fruehestes Datum im Export (beginnt er nach Schnitt+1, fehlen evtl. Zeilen)
    v_int_lines NUMERIC := 0;          -- Summe der Zinszeilen (interest_line) im Zeitraum
    v_int_booked NUMERIC := 0;         -- Summe der Scheduler-Zinsbuchungen im Zeitraum
    v_int_corr NUMERIC := 0;           -- Zinskorrektur = Zeilen - gebucht (eine Buchung)
    v_legacy   NUMERIC := 0;           -- Summe der Kleinbetraege (legacy_return, eine Buchung)
    v_int_skips JSONB := '[]'::jsonb;  -- offene Zins-Vorkommen <= period_end (apply ueberspringt sie)
    v_legacy_label TEXT;
    v_pool_pr  JSONB;                  -- Profil mit counterparty_pattern (Pool-Regel)
    v_pool_c   JSONB;                  -- Kandidaten-Konten des Profils
    v_pool_pick JSONB;                 -- gewaehlte Kandidaten einer Zeile
    v_pool     JSONB := '[]'::jsonb;   -- Pool-Treffer (kind transfer, Stufe P)
    v_pool_amb JSONB := '[]'::jsonb;   -- Pool-Zeilen ohne Zuordnung (bleiben im Rest)
    v_learn_accts JSONB := '[]'::jsonb; -- IBAN-Lernen: [{account_id, account_name, account_label, account_number}] (Apply speichert)
    v_learn_amb JSONB := '[]'::jsonb;   -- IBAN-Lernen ohne Annahme: [{account_number, conflict, candidates[{id, name, label}]}] (Karten-Hinweis)
    v_learn_hits JSONB := '[]'::jsonb;  -- Zeilen, die ueber eine gelernte IBAN als Transfer gebucht werden (Stufe L)
    v_holder   JSONB;                   -- Kontoinhaber des Auszugs (account_unknown) laut fn_match_household_holder
    v_tfee     NUMERIC;                 -- Gebuehr einer Auszahlungs-Zeile (Profil)
    v_leg      NUMERIC;                 -- erwartetes Bein auf dem Gegenkonto (signiert)
    v_same     BOOLEAN;                 -- Gegenkonto hat dieselbe Waehrung
    v_plump    JSONB;                   -- fn_statement_partner_lump je Transfer-Zeile
    v_lump_used JSONB := '{}'::jsonb;   -- in dieser Vorschau schon Verrechnetes je Gegen-Auszug und Quelle
    v_rest_other NUMERIC;               -- Rest ohne offene Ein-/Ausgaenge (Rueckgabe)
    v_rest_pend  NUMERIC := 0;          -- Rest-Teil "noch vorgemerkt" (Export-Luecke mit offenen Abgaengen, nur Karte)
    v_rest_parts JSONB := '[]'::jsonb;  -- "darin …"-Zeilen: Teile, die zusammen genau v_rest ergeben
    v_unexplained NUMERIC;              -- Teil davon, den weder eine Zeile noch die Karte erklaert (Rueckgabe + Kandidaten)
    v_open_diff NUMERIC := 0;
    v_on_way NUMERIC := 0;
    v_candidates JSONB;                 -- Buchungen mit gleichem Betrag wie eine Abweichung
    v_known    TEXT;                    -- fn_statement_transfer_known
    v_sh_chg   JSONB := '[]'::jsonb;    -- fn_statement_replace_shares
    v_corp     JSONB := '{"actions":[],"card":[],"handled":[]}'::jsonb;   -- fn_statement_corporate
    v_returned JSONB;                   -- fn_statement_returned
    v_bill     JSONB;                   -- fn_statement_card_bill
    v_kept     JSONB;                   -- davon die gesperrten Sparplan-Kaeufe (bank_statements.kept_open)
    v_keep     JSONB;                   -- Termine, die offen bleiben: Ruecklastschriften und gesperrte Sparplan-Kaeufe
    v_in_opening BOOLEAN;               -- Zeile liegt im Startbetrag des Gegenkontos (Stufe T/P/L)
    v_explained NUMERIC;                -- Teil des Rests, den gesperrte Posten und Steuer-/Kapitalmassnahmen-Zeilen erklaeren
    v_rest_label TEXT;                  -- Bezeichnung des Rests auf der Karte
    v_real_date DATE;                   -- echter Buchungstag der Zeile (spaete Export-Zeile: vor dem verschobenen Zeilendatum)
    v_cur_date DATE;                    -- frueheste zaehlende Export-Zeile in fremder Waehrung
BEGIN
    -- ---------- 1a. Broker-CSV: Export normieren, Zeitraum = nach dem bestaetigten Tag bis gestern ----------
    --   Kein gedruckter Saldo: der Owner nennt den Kontostand aus der App (Pflicht, nie ein errechneter Saldo als
    --   bestaetigt). Stand am period_end = Owner-Zahl - Summe der Zeilen danach (Teil-Tag-Export bis heute). Anfang
    --   = bestaetigter Stand am Schnitt (s. u.), die Saldo-Probe entfaellt (fester Leser, keine Lesefehler).
    --   Spaete Zeilen: Datum im Zeitraum des letzten CSV-Abgleichs, Referenz dort nicht gesehen -> Datum = Schnitt+1.
    IF v_file THEN
        -- die geteilte Lade-Sequenz (fn_bank_export_load): Leser, Konto-Waechter (Datei-Profil
        -- gegen Konto-Profil, ohne Namen Vorauswahl nach Bank), ein Sub-Konto je Datei (multiple_sub_accounts)
        v_norm := finance.fn_bank_export_load(p);
        IF (v_norm->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_norm;
        END IF;
        SELECT * INTO v_acct FROM finance.accounts WHERE id = (v_norm->>'account_id')::int; v_label := finance.fn_account_label(v_acct.emoji, v_acct.account_type, v_acct.name);
        IF (v_norm->>'printed_balance')::boolean THEN
        -- Profil mit gedrucktem Endstand (Bondora): Zeitraum + Anfangs-/Endstand aus der Datei = gedruckter Auszug
        -- (balance_source printed, kein Owner-Saldo). Zinszeilen (interest_line) und Kleinbetraege (legacy_return)
        -- laufen nicht durch die Zuordnung: sie werden je als eine Summe gebucht (Schritt 3c).
        v_printed_file := true;
        v_ps    := (v_norm->'statement'->>'period_start')::date;
        v_pe    := (v_norm->'statement'->>'period_end')::date;
        v_open  := (v_norm->'statement'->>'opening_balance')::numeric;
        v_close := (v_norm->'statement'->>'closing_balance')::numeric;
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'date', (r->>'date')::date, 'amount', (r->>'cash_amount')::numeric,
                   'kind', CASE WHEN r->>'kind' = 'interest' THEN 'interest_line'
                                WHEN r->>'sub_kind' = 'legacy_return' THEN 'legacy_return' ELSE r->>'kind' END,
                   'sub_kind', r->>'sub_kind', 'transfer_fee', r->'transfer_fee',
                   'purpose', COALESCE(r->>'purpose', r->>'name'), 'name', r->>'name', 'row_no', r->'row_no', 'reason', r->>'reason')
                 ORDER BY (r->>'date')::date, (r->>'row_no')::int), '[]'::jsonb)
        INTO v_lines
        FROM jsonb_array_elements(v_norm->'rows') r;
        SELECT COALESCE(sum((l->>'amount')::numeric), 0) INTO v_sum FROM jsonb_array_elements(v_lines) l;
        v_balance_ok := (v_open + v_sum = v_close);
        ELSE
        IF finance.fn_account_confirmed_until(v_acct.id) IS NULL
           AND round(finance.fn_parse_numeric_or_null(p, 'closing_balance', true), 2) IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'no_starting_point', 'account_name', v_acct.name, 'account_label', v_label,
                'reason','The account "' || v_label || '" has no confirmed balance date yet - confirm its balance once '
                       || '(tool_reconcile_account), then send the export again.');
        END IF;
        v_pe  := core.fn_today() - 1;
        v_cut := finance.fn_account_confirmed_until(v_acct.id);
        -- vor der Saldo-Pflicht: eine Datei, die nichts Neues bringen kann, fragt nie nach dem Kontostand
        IF v_cut >= v_pe THEN
            RETURN jsonb_build_object('ok', false, 'code', 'already_covered', 'account_name', v_acct.name, 'account_label', v_label,
                'account_id', v_acct.id, 'balance_verified', false,
                'covered_until', v_cut, 'useful_from', v_cut + 1,
                'reason', 'The balance of "' || v_label || '" is already confirmed up to ' || v_cut
                       || '; only a statement reaching ' || (v_cut + 1) || ' or later helps.');
        END IF;
        -- so, wie der Nutzer ihn nennt ("1.234,56", "1234.56 EUR"): die eine Adresse fuer freie Geld-Eingaben
        v_owner := round(finance.fn_parse_numeric_or_null(p, 'closing_balance', true), 2);
        IF v_owner IS NULL OR (p ? 'user_message' AND NOT finance.fn_stated_amount(v_owner, p->>'user_message')) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'closing_balance_required', 'account_name', v_acct.name, 'account_label', v_label,
                'reason', CASE WHEN v_owner IS NULL THEN 'The export has no balance' ELSE 'The balance is not in the current message (one from an earlier message or in words does not count)' END
                       || ' - ask the user for the current balance of "' || v_label || '" exactly as the bank app shows it right now, in digits, then call again. Ask only that, never explain why an earlier amount does not count.');
        END IF;
        v_ps  := LEAST(v_cut + 1, v_pe);
        SELECT * INTO v_prev FROM finance.bank_statements
        WHERE account_id = v_acct.id AND balance_source = 'owner' ORDER BY period_end DESC LIMIT 1;
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'date', GREATEST((r->>'date')::date, v_cut + 1), 'booking_date', (r->>'date')::date,
                   'late', (r->>'date')::date <= v_cut,
                   'amount', (r->>'cash_amount')::numeric, 'counterparty', r->>'counterparty',
                   'counterparty_iban', r->>'counterparty_iban', 'purpose', COALESCE(r->>'purpose', r->>'name'),
                   'kind', r->>'kind', 'isin', r->>'isin', 'symbol', r->>'symbol', 'name', r->>'name',
                   'sub_kind', r->>'sub_kind', 'transfer_fee', r->'transfer_fee', 'shares', r->'shares', 'gross', r->'gross', 'fee', r->'fee', 'tax', r->'tax', 'row_no', r->'row_no', 'ext_ref', r->>'ext_ref',
                   'reason', r->>'reason')
                 -- je Tag Kauf vor Ertrag vor Verkauf: ein Ertrag vor dem ersten Kauf legt keine leere Position an, ein
                 -- Verkauf desselben Tages sieht ihn (Oversell-Pruefung, Storno in umgekehrter Folge)
                 ORDER BY GREATEST((r->>'date')::date, v_cut + 1), (r->>'kind' = 'sell'), (r->>'kind' = 'reward'), (r->>'row_no')::int), '[]'::jsonb)
        INTO v_lines
        FROM jsonb_array_elements(v_norm->'rows') r
        WHERE ((r->>'date')::date > v_cut AND (r->>'date')::date <= v_pe)
           OR (r->>'ext_ref' IS NOT NULL AND (r->>'date')::date <= v_cut
               AND (v_prev.id IS NOT NULL AND (r->>'date')::date BETWEEN v_prev.period_start AND v_prev.period_end
                    -- Storno oder Kapitalmassnahme mit altem Buchungstag, von der Bank erst nach dem Abgleich geschrieben
                    OR ((r->>'reported')::date > v_cut AND (r->>'category' = 'CORPORATE_ACTION' OR r->>'type' LIKE '%\_CANCELLED')))
               AND NOT EXISTS (SELECT 1 FROM finance.statement_seen_refs s
                               WHERE s.account_id = v_acct.id AND s.ref_hash = r->>'ext_ref'));
        SELECT COALESCE(sum((r->>'cash_amount')::numeric), 0) INTO v_after
        FROM jsonb_array_elements(v_norm->'rows') r WHERE (r->>'date')::date > v_pe;
        SELECT COALESCE(sum((l->>'amount')::numeric), 0) INTO v_sum FROM jsonb_array_elements(v_lines) l;
        v_close := v_owner - v_after;
        -- Anfang = bestaetigter Stand am Schnitt, nie aus App-Stand - Zeilen zurueckgerechnet:
        -- der drift (Schritt 2) zeigt dann nur noch, was im System seit der Bestaetigung vor dem Schnitt dazukam. Die
        -- Luecke App-Stand - (Anfang + Exportzeilen) (meist vorgemerkte Kartenzahlungen: die App zieht sie schon ab, der
        -- Export enthaelt sie erst nach der Buchung) faellt in den Rest am period_end, nie an den bestaetigten Schnitt
        -- (Muster YNAB/Actual: Abgleich-Korrektur am Abgleichtag), und steht als Hinweis auf der Karte.
        v_open  := CASE WHEN v_acct.last_reconciled_at = v_cut AND v_acct.last_reconciled_balance IS NOT NULL
                        THEN v_acct.last_reconciled_balance
                        ELSE finance.fn_get_balance_as_of(v_acct.id, v_cut) END;   -- Startsaldo: Stand am Anlagetag
        v_export_gap := v_close - v_sum - v_open;
        SELECT min((r->>'date')::date) INTO v_export_from FROM jsonb_array_elements(v_norm->'rows') r;
        v_balance_ok := true;
        END IF;
        SELECT COALESCE(jsonb_agg(u ORDER BY (u->>'row_no')::int), '[]'::jsonb) INTO v_file_unk
        FROM jsonb_array_elements(v_norm->'unknown_rows') u
        WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l WHERE (l->>'row_no')::int = (u->>'row_no')::int);
        -- Fremde Waehrung sperrt nur, wo sie zaehlt: Zeilen, die gebucht wuerden (v_lines samt spaeten Zeilen), und Zeilen
        -- nach period_end (v_after rechnet sie in den Stand). Eine Zeile vor dem bestaetigten Tag aendert nichts. Leser
        -- ohne Waehrung je Zeile: die Liste der Datei entscheidet.
        SELECT min((r->>'date')::date) INTO v_cur_date
        FROM jsonb_array_elements(v_norm->'rows') r
        WHERE r->>'currency' IS NOT NULL AND r->>'currency' <> v_acct.currency
          AND ((r->>'date')::date > v_pe
               OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l WHERE (l->>'row_no')::int = (r->>'row_no')::int));
        IF v_cur_date IS NOT NULL
           OR (NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_norm->'rows') r WHERE r->>'currency' IS NOT NULL)
               AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_norm->'currencies') c WHERE c <> v_acct.currency)) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'currency_mismatch',
                'reason', 'The export contains amounts in another currency than the account "' || v_label
                       || '" (' || v_acct.currency || ')' || COALESCE(', first on ' || v_cur_date, '') || '.');
        END IF;
    ELSE
    -- ---------- 1. Rohwerte + Konto (gedruckter Auszug) ----------
    BEGIN
        v_ps    := (p->>'period_start')::date;
        v_pe    := (p->>'period_end')::date;
        v_open  := round((p->>'opening_balance')::numeric, 2);
        v_close := round((p->>'closing_balance')::numeric, 2);
        PERFORM (l->>'date')::date, (l->>'amount')::numeric FROM jsonb_array_elements(v_lines) l;
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_statement',
            'reason', 'The statement data is incomplete or unreadable (period, balances or a line date/amount).');
    END;
    IF v_ps IS NULL OR v_pe IS NULL OR v_open IS NULL OR v_close IS NULL OR v_ps > v_pe
       OR jsonb_typeof(v_lines) <> 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l
                  WHERE (l->>'date') IS NULL OR (l->>'amount') IS NULL OR (l->>'date')::date > v_pe) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_statement',
            'reason', 'The statement data is incomplete (period, opening/closing balance, or a line outside the period).');
    END IF;
    -- Saldo-Probe einmal rechnen: Gate fuer den Startsaldo eines neuen Kontos (account_unknown) und balance_check_failed.
    SELECT COALESCE(sum(round((l->>'amount')::numeric, 2)), 0) INTO v_sum FROM jsonb_array_elements(v_lines) l;
    v_balance_ok := (v_open + v_sum = v_close);

    -- eine IBAN-foermige Kopf-Nummer mit falscher Pruefziffer ist verlesen, kein neues Konto -> unreadable statt account_unknown (nie ein Konto mit falscher IBAN); ein genannter Kontoname gilt.
    IF NOT finance.fn_iban_valid(p->>'account_number') AND NULLIF(trim(p->>'account_name'), '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unreadable', 'candidates', (SELECT r.candidates FROM finance.fn_resolve_account_by_number(p->>'account_number') r),
            'reason', 'The account IBAN on the statement could not be read reliably (check digits do not match) - ask the user which of the candidates it is (similar = the number is almost the same) and call again with account_name, or ask for the PDF from online banking.');
    END IF;

    IF NULLIF(trim(p->>'account_name'), '') IS NOT NULL THEN
        SELECT * INTO v_res FROM finance.fn_resolve_account(trim(p->>'account_name'), NULL, TRUE);
        IF v_res.hit_count <> 1 THEN
            RETURN jsonb_build_object('ok', false, 'code', CASE WHEN v_res.hit_count = 0 THEN 'account_unknown' ELSE 'account_ambiguous' END,
                'reason', 'No unique active account named "' || trim(p->>'account_name') || '".',
                'candidates', v_res.candidates);
        END IF;
        SELECT * INTO v_acct FROM finance.accounts WHERE id = v_res.id; v_label := finance.fn_account_label(v_acct.emoji, v_acct.account_type, v_acct.name);
        v_learn_no := CASE WHEN finance.fn_iban_valid(p->>'account_number') THEN finance.fn_normalize_account_number(p->>'account_number') END;
        IF v_learn_no IS NOT NULL AND (v_acct.account_number IS NOT NULL OR EXISTS (
               SELECT 1 FROM finance.accounts a WHERE a.account_number = v_learn_no AND a.status = 'active')) THEN
            v_learn_no := NULL;   -- schon bekannt oder bei einem anderen Konto vergeben -> nichts lernen
        END IF;
    ELSE
        SELECT * INTO v_res FROM finance.fn_resolve_account_by_number(p->>'account_number');
        IF v_res.id IS NULL THEN
            -- Neues Konto: den gedruckten Endsaldo + Stichtag mitgeben, damit das Konto in
            -- einem Schritt mit Saldo angelegt wird - aber nur, wenn die Saldo-Probe stimmt und der Zeitraum
            -- abgeschlossen ist (nie einen verlesenen oder vorlaeufigen Saldo als Startsaldo anbieten).
            v_balance_ok := v_balance_ok AND v_pe <= core.fn_today();   -- gleiche Grenze wie fn_create_account
            -- gedruckter Kontoinhaber -> Vorschlag fuer den Inhaber des neuen Kontos (die Karte von
            -- tool_create_account zeigt ihn zur Bestaetigung; Banken drucken bei Gemeinschaftskonten oft nur einen Namen)
            v_holder := finance.fn_match_household_holder(p->>'account_holder');
            RETURN jsonb_build_object('ok', false,
                'code', CASE WHEN v_res.hit_count > 1 THEN 'account_ambiguous' ELSE 'account_unknown' END,
                'reason', 'No account with the printed account number is known yet - ask the user which account this statement belongs to.',
                'account_number', finance.fn_normalize_account_number(p->>'account_number'),
                'candidates', v_res.candidates,
                'balance_verified', v_balance_ok)
                || CASE WHEN v_balance_ok THEN jsonb_build_object(
                       'closing_balance', v_close,
                       'balance_date', v_pe,
                       'currency', COALESCE(finance.fn_normalize_currency(NULLIF(p->>'currency', '')), 'EUR'))
                   ELSE '{}'::jsonb END
                || CASE WHEN NOT (v_holder->>'matched')::boolean THEN '{}'::jsonb
                        WHEN (v_holder->>'joint')::boolean THEN jsonb_build_object('owner_joint', true)
                        ELSE jsonb_build_object('owner_joint', false, 'owner_person',
                                 (SELECT hp.full_name FROM core.fn_household_persons() hp
                                  WHERE hp.person_id = v_holder->>'owner_person_id')) END;
        END IF;
        SELECT * INTO v_acct FROM finance.accounts WHERE id = v_res.id; v_label := finance.fn_account_label(v_acct.emoji, v_acct.account_type, v_acct.name);
    END IF;
    END IF;   -- Ende gedruckter Auszug (1.)

    v_reason := finance.fn_bookable_account_reason(v_acct.id);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_bookable', 'reason', v_reason);
    END IF;
    IF NOT v_file AND NULLIF(p->>'currency', '') IS NOT NULL AND upper(p->>'currency') <> v_acct.currency THEN
        RETURN jsonb_build_object('ok', false, 'code', 'currency_mismatch',
            'reason', 'The statement is in ' || upper(p->>'currency') || ' but the account "' || v_label
                   || '" is kept in ' || v_acct.currency || '.');
    END IF;
    IF v_pe > core.fn_today() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'period_in_future',
            'reason', 'The statement period ends in the future (' || v_pe || ').');
    END IF;
    IF v_acct.last_reconciled_at IS NOT NULL AND v_acct.last_reconciled_at >= v_pe THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_covered', 'account_name', v_acct.name, 'account_label', v_label,
            'account_id', v_acct.id, 'balance_verified', v_balance_ok,
            'covered_until', v_acct.last_reconciled_at, 'useful_from', v_acct.last_reconciled_at + 1,
            'reason', 'The balance of "' || v_label || '" is already confirmed up to ' || v_acct.last_reconciled_at
                   || ' - this statement adds nothing new; only a statement reaching ' || (v_acct.last_reconciled_at + 1)
                   || ' or later helps.');
    END IF;
    IF EXISTS (SELECT 1 FROM finance.bank_statements WHERE account_id = v_acct.id AND period_end = v_pe) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_imported', 'account_id', v_acct.id, 'account_name', v_acct.name,
            'account_label', v_label, 'balance_verified', v_balance_ok,
            'reason', 'A statement for "' || v_label || '" ending ' || v_pe || ' was already imported.');
    END IF;

    IF NOT v_balance_ok THEN
        RETURN jsonb_build_object('ok', false, 'code', 'balance_check_failed',
            'difference', v_close - (v_open + v_sum),
            'reason', 'Opening balance plus all lines does not give the closing balance (difference '
                   || (v_close - (v_open + v_sum)) || ') - a line was probably misread.');
    END IF;

    -- ---------- 2. Schnitt + Abweichung vor dem Zeitraum ----------
    v_cut := GREATEST(v_ps - 1, finance.fn_account_confirmed_until(v_acct.id));
    IF v_cut >= v_pe THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_covered', 'account_name', v_acct.name, 'account_label', v_label,
            'account_id', v_acct.id, 'balance_verified', v_balance_ok,
            'covered_until', v_cut, 'useful_from', v_cut + 1,
            'reason', 'The balance of "' || v_label || '" is already confirmed up to ' || v_cut
                   || '; only a statement reaching ' || (v_cut + 1) || ' or later helps.');
    END IF;
    SELECT v_open + COALESCE(sum(round((l->>'amount')::numeric, 2)), 0) INTO v_stmt_cut
    FROM jsonb_array_elements(v_lines) l WHERE (l->>'date')::date <= v_cut;
    v_drift := v_stmt_cut - finance.fn_get_balance_as_of(v_acct.id, v_cut);
    v_gap   := v_acct.last_reconciled_at IS NOT NULL AND v_acct.last_reconciled_at < v_ps - 1;

    -- ---------- 3. Zuordnung + Anreicherung ----------
    IF v_file AND NOT v_printed_file THEN   -- Wertpapier-Zeilen, die eine vorhandene Buchung schon deckt (jede Buchung einmal)
        v_corp   := finance.fn_statement_corporate(v_acct.id, v_norm->'rows', v_lines, v_cut);
        v_lines  := v_corp->'lines';
        v_paired := v_corp->'pairs';
        v_sh_chg := v_corp->'share_changes';
        SELECT COALESCE(jsonb_agg(u ORDER BY o), '[]'::jsonb) INTO v_file_unk
        FROM jsonb_array_elements(v_file_unk) WITH ORDINALITY AS x(u, o) WHERE NOT v_corp->'handled' @> jsonb_build_array(u->'row_no');
    END IF;
    v_returned := finance.fn_statement_returned(v_acct.id, v_cut, v_pe, v_lines);
    v_lines := finance.fn_card_bill_mark(v_acct.id, v_cut, v_pe, v_returned->'lines');
    v_match := finance.fn_statement_match_corrected(v_acct.id, v_cut, v_pe, finance.fn_statement_lines_covered(v_lines, COALESCE(v_corp->'covered', v_paired), v_cut), p);   -- Eingabe payment_corrections, codes correction_*
    IF v_match ? 'code' THEN RETURN v_match; END IF;
    -- unmatched_out/in + oneoff_out rechnet ein SELECT am Ende (Abschnitt 3d) aus der finalen unmatched-Liste

    -- ---------- 3a. Pool-Regel (Anbieter mit Sammelkonto, z. B. Bondora) ----------
    --   Eine noch offene Geldzeile, deren Gegenpart-Name zum counterparty_pattern eines Profils passt. Kandidaten = aktive,
    --   buchbare Konten dieses Profils (fn_bank_export_account_profile, Kontoart = default_account_type des Profils: Bondora
    --   P2P, Krypto-Boerse das Geld-Konto) in der Kontowaehrung, die am Zeilendatum noch
    --   nicht abgeglichen sind (deren eigener Auszug haette die Bewegung schon gepaart oder im Rest - nie doppelt).
    --   Eingang (Auszahlung, der Anbieter zahlt nur auf das verifizierte Konto): das Konto, dessen Verrechnungskonto dieses
    --   Konto ist, sonst eines desselben Inhabers (nie Haushalt) ohne anderes Verrechnungskonto -> Transfer + Gebuehr-Bein
    --   (Profil withdrawal_fee) beim Profil-Konto. Ausgang (Einzahlung): Referenz = Kontonummer als ganzes Wort im
    --   Verwendungszweck, sonst alle Kandidaten. Genau ein Kandidat -> Transfer. Genau eine Zeile mit zwei Kandidaten:
    --   ohne transfer_account -> code transfer_choice_required (der Agent fragt, Muster account_ambiguous); mit Namen eines
    --   der beiden -> Transfer; 'none' -> Rest; anderer Name -> erneut transfer_choice_required. Mehrere solche Zeilen oder
    --   0/3+ Kandidaten (bei vorhandenen Profil-Konten): Rest + Hinweis (pool_unassigned). Die Zeilen laufen danach durch
    --   dieselben Pruefungen wie Stufe T (buchbar, Waehrung, pending_pair).
    FOR v_line, v_idx IN SELECT e, (o)::int FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS x(e, o)
                         WHERE (o)::int IN (SELECT (u)::int FROM jsonb_array_elements_text(v_match->'unmatched') u)
                           AND (e->>'kind' IS NULL OR e->>'kind' = 'cash') AND (e->>'amount')::numeric <> 0 LOOP
        SELECT pr INTO v_pool_pr FROM jsonb_array_elements(finance.fn_bank_export_profiles()) pr
        WHERE pr ? 'counterparty_pattern' AND COALESCE(v_line->>'counterparty', '') ~* (pr->>'counterparty_pattern') LIMIT 1;
        CONTINUE WHEN v_pool_pr IS NULL;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('account_id', a.id, 'name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name), 'number', a.account_number,
                   'settles_here', a.settlement_account_id = v_acct.id,
                   'same_owner_free', a.owner_person_id = v_acct.owner_person_id AND a.settlement_account_id IS NULL,
                   'usable', finance.fn_bookable_account_reason(a.id) IS NULL
                             AND (finance.fn_reconciled_reason(a.id, (v_line->>'date')::date) IS NULL
                                  -- im Startbetrag: nur das eigene Bein, das abgeglichene Konto bleibt unberuehrt
                                  OR finance.fn_opening_balance_reason(a.id, COALESCE((v_line->>'booking_date')::date, (v_line->>'date')::date)) IS NOT NULL))
                 ORDER BY a.id), '[]'::jsonb)
        INTO v_pool_c
        FROM finance.accounts a
        WHERE a.status = 'active' AND a.account_type::text = v_pool_pr->>'default_account_type' AND a.id <> v_acct.id
          AND a.currency = v_acct.currency
          AND finance.fn_bank_export_account_profile(a.id) = v_pool_pr->>'key';
        CONTINUE WHEN jsonb_array_length(v_pool_c) = 0;   -- kein Konto dieses Anbieters im Haushalt: normale Zeile
        SELECT COALESCE(jsonb_agg(c), '[]'::jsonb) INTO v_pool_c FROM jsonb_array_elements(v_pool_c) c WHERE (c->>'usable')::boolean;
        IF (v_line->>'amount')::numeric > 0 THEN
            v_pool_pick := COALESCE(
                (SELECT jsonb_agg(c) FROM jsonb_array_elements(v_pool_c) c WHERE (c->>'settles_here')::boolean),
                (SELECT jsonb_agg(c) FROM jsonb_array_elements(v_pool_c) c WHERE (c->>'same_owner_free')::boolean),
                '[]'::jsonb);
        ELSE
            v_pool_pick := COALESCE(
                (SELECT jsonb_agg(c) FROM jsonb_array_elements(v_pool_c) c
                 WHERE c->>'number' IS NOT NULL
                   -- ganzes Wort (Leerraum-getrennt, Satzzeichen am Rand egal); kein Regex aus der Kontonummer
                   AND (c->>'number') IN (SELECT btrim(t, '.,;:()[]{}"''') FROM regexp_split_to_table(upper(COALESCE(v_line->>'purpose', '')), '[[:space:]]+') t)),
                v_pool_c);
        END IF;
        v_line := v_line || jsonb_build_object('line_idx', v_idx, 'pool_fee',
                      CASE WHEN (v_line->>'amount')::numeric > 0 THEN (v_pool_pr->>'withdrawal_fee')::numeric END);
        IF jsonb_array_length(v_pool_pick) = 1 THEN
            v_pool := v_pool || jsonb_build_object('line', v_line, 'pick', v_pool_pick->0);
        ELSE
            v_pool_amb := v_pool_amb || jsonb_build_object('line_idx', v_idx, 'amount', round((v_line->>'amount')::numeric, 2),
                                                           'date', v_line->>'date', 'line', v_line, 'candidates', v_pool_pick);
        END IF;
    END LOOP;
    -- Wahl des Nutzers: nur bei genau einer Zeile mit zwei Kandidaten (nie eine Antwort fuer mehrere Zahlungen)
    IF (SELECT count(*) FROM jsonb_array_elements(v_pool_amb) a WHERE jsonb_array_length(a->'candidates') = 2) = 1 THEN
        SELECT a INTO v_m FROM jsonb_array_elements(v_pool_amb) a WHERE jsonb_array_length(a->'candidates') = 2;
        IF lower(btrim(COALESCE(p->>'transfer_account', ''))) <> 'none' THEN
            SELECT c INTO v_pool_pr FROM jsonb_array_elements(v_m->'candidates') c
            WHERE NULLIF(btrim(p->>'transfer_account'), '') IS NOT NULL
              AND (finance.fn_name_matches(c->>'name', btrim(p->>'transfer_account'), false) OR finance.fn_name_matches(c->>'name', finance.fn_account_name_without_emoji(p->>'transfer_account'), false))   -- Name oder Anzeigename
            ORDER BY (c->>'account_id')::int LIMIT 1;
            IF v_pool_pr IS NULL THEN
                RETURN jsonb_build_object('ok', false, 'code', 'transfer_choice_required',
                    'candidates', (SELECT jsonb_agg(jsonb_build_object('id', c->'account_id', 'name', c->>'name', 'label', c->>'label') ORDER BY (c->>'account_id')::int) FROM jsonb_array_elements(v_m->'candidates') c),
                    'amount', v_m->'amount', 'date', v_m->'date',
                    'reason', 'A payment of ' || (v_m->>'amount') || ' on ' || (v_m->>'date') || ' '
                           || CASE WHEN (v_m->>'amount')::numeric < 0 THEN 'to' ELSE 'from' END
                           || ' a provider''s shared account fits two accounts ('
                           || (SELECT string_agg(c->>'label', ' / ' ORDER BY (c->>'account_id')::int) FROM jsonb_array_elements(v_m->'candidates') c)
                           || ') - ask the user which one it belongs to (or none)' || CASE WHEN v_owner IS NULL THEN ', then call again with transfer_account' ELSE ' and, in the same question, for the current balance of "' || v_label || '" exactly as the bank app shows it, because each new message must state it again, then call again with transfer_account and closing_balance' END
                           || CASE WHEN NULLIF(btrim(p->>'transfer_account'), '') IS NOT NULL
                                   THEN ' (the given "' || btrim(p->>'transfer_account') || '" is neither of them)' ELSE '' END || '.');
            END IF;
            v_pool := v_pool || jsonb_build_object('line', v_m->'line', 'pick', v_pool_pr);
            SELECT COALESCE(jsonb_agg(a), '[]'::jsonb) INTO v_pool_amb FROM jsonb_array_elements(v_pool_amb) a
            WHERE (a->>'line_idx')::int <> (v_m->>'line_idx')::int;
        END IF;
    END IF;
    -- zugeordnete Pool-Zeilen -> Treffer (kind transfer, Stufe P)
    SELECT COALESCE(jsonb_agg(jsonb_build_object('line_idx', (x->'line'->>'line_idx')::int, 'stage', 'P', 'kind', 'transfer',
               'other_account_id', (x->'pick'->>'account_id')::int, 'name', x->'pick'->>'name', 'label', x->'pick'->>'label',
               'line_date', x->'line'->>'date', 'amount', round((x->'line'->>'amount')::numeric, 2),
               'expected', round((x->'line'->>'amount')::numeric, 2),
               'side', CASE WHEN (x->'line'->>'amount')::numeric < 0 THEN 'source' ELSE 'target' END)
               || CASE WHEN (x->'line'->>'pool_fee')::numeric > 0
                       THEN jsonb_build_object('partner_fee', (x->'line'->>'pool_fee')::numeric) ELSE '{}'::jsonb END), '[]'::jsonb)
    INTO v_pool
    FROM jsonb_array_elements(v_pool) x;
    v_match := jsonb_set(jsonb_set(v_match, '{matched}', (v_match->'matched') || v_pool), '{unmatched}',
                   COALESCE((SELECT jsonb_agg(u) FROM jsonb_array_elements(v_match->'unmatched') u
                             WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pool) x WHERE (x->>'line_idx')::int = (u #>> '{}')::int)), '[]'::jsonb));

    -- ---------- 3a2. IBAN-Lernen: eigenes Konto ohne IBAN aus einer Ueberweisung erkennen ----------
    --   Lernbar = fn_iban_strict, gehoert keinem Konto (jeder Status), kein Dauerauftrags-Schluessel und keine Zeile an einen
    --   Dauerauftrag an Dritte, nicht die Kopf-IBAN bzw. Nummer des Auszugskontos. Kandidat = aktives, buchbares cash-Konto ohne Nummer, gleiche Waehrung, nicht dieses.
    --   Regel 2 (Vorlauf): Zeile trifft einen Dauerauftrags-Transfer an einen Kandidaten und ihr Gegenpart passt zu dessen
    --   Inhaber (Haushaltskonto: beliebige Mitglieder) -> Paar (IBAN, Konto). Regel 1: offene Geldzeilen je IBAN, alle
    --   Gegenparts = dieselben Mitglieder (fn_match_household_holder); eine Person -> nur ihre Konten, mehrere ->
    --   nur Haushaltskonten; genau ein Kandidat -> Paar. Konflikt (eine IBAN -> zwei Konten, ein Konto <- zwei IBANs) ->
    --   kein Paar, Hinweis; 2+ Kandidaten -> Hinweis; 0 / fremder Name -> nichts. Offene Zeilen mit einer Paar-IBAN ->
    --   matched kind transfer, stage L (danach dieselben Pruefungen wie Stufe T; gelernt wird auch, wenn sie blockiert).
    --   Gelernt wird nur im Apply (fn_set_account), der fingerprint deckt die Paare ab.
    --   Der Name waehlt nur den Vorschlag, die IBAN bleibt der Schluessel (Stufe T); kein
    --   Gegenbuchungs-Beleg (Actual/YNAB), weil nur groessere Ausgaben einzeln gespeichert werden (statement_expenses); Bestaetigung = die Karte.
    WITH ll AS (
        SELECT (o.ord)::int AS idx, n.iban, o.l->>'counterparty' AS cp, (o.l->>'amount')::numeric AS amt,
               (o.l->>'date')::date AS d,
               (o.ord)::int IN (SELECT (u)::int FROM jsonb_array_elements_text(v_match->'unmatched') u)
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pool_amb) a WHERE (a->>'line_idx')::int = (o.ord)::int)
               AND (o.l->>'kind' IS NULL OR o.l->>'kind' = 'cash') AND (o.l->>'amount')::numeric <> 0
               AND COALESCE(o.l->>'sub_kind', '') NOT IN ('deposit', 'withdrawal') AS open
        FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS o(l, ord)
        CROSS JOIN LATERAL (SELECT finance.fn_normalize_account_number(o.l->>'counterparty_iban') AS iban) n
        WHERE (o.l->>'date')::date > v_cut AND finance.fn_iban_strict(n.iban)
          AND n.iban IS DISTINCT FROM v_acct.account_number
          AND n.iban IS DISTINCT FROM finance.fn_normalize_account_number(p->>'account_number')
          AND NOT EXISTS (SELECT 1 FROM finance.accounts a WHERE a.account_number = n.iban)
          AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_keys k WHERE k.key_type = 'counterparty_iban' AND k.key_value = n.iban)
          -- IBAN einer Zeile, die einen Dauerauftrag an einen Dritten trifft (lernt sie evtl. gerade als Schluessel): nie
          -- ein eigenes Konto (sonst beanspruchten spaeter Stufe A und Stufe T dieselbe Zeile)
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m
                          JOIN finance.recurring_payments r ON r.id = (m->>'recurring_payment_id')::int AND r.target_account_id IS NULL
                          WHERE m->>'kind' = 'recurring'
                            AND finance.fn_normalize_account_number(v_lines->((m->>'line_idx')::int - 1)->>'counterparty_iban') = n.iban)
    ),
    hm AS (   -- Namensabgleich je Gegenpart einmal
        SELECT DISTINCT ON (cp) cp, finance.fn_match_household_holder(cp) AS h FROM ll ORDER BY cp
    ),
    cand AS (
        SELECT a.id, a.name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label, a.owner_person_id FROM finance.accounts a
        WHERE a.status = 'active' AND a.account_type::text = 'cash' AND a.id <> v_acct.id AND a.account_number IS NULL
          AND a.currency = v_acct.currency AND finance.fn_bookable_account_reason(a.id) IS NULL
    ),
    r2 AS (
        SELECT DISTINCT ll.iban, c.id AS acct
        FROM ll
        JOIN jsonb_array_elements(v_match->'matched') m ON (m->>'line_idx')::int = ll.idx AND m->>'kind' = 'recurring'
        JOIN finance.recurring_payments r ON r.id = (m->>'recurring_payment_id')::int AND r.target_account_id IS NOT NULL
        JOIN cand c ON c.id = CASE WHEN r.account_id = v_acct.id THEN r.target_account_id ELSE r.account_id END
        JOIN hm x ON x.cp IS NOT DISTINCT FROM ll.cp
        WHERE (x.h->>'matched')::boolean AND (c.owner_person_id IS NULL OR x.h->'person_ids' ? c.owner_person_id)
    ),
    g1 AS (
        SELECT ll.iban, bool_and((x.h->>'matched')::boolean) AS allm, count(DISTINCT x.h->'person_ids') AS nsets,
               min((x.h->'person_ids')::text)::jsonb AS pids
        FROM ll JOIN hm x ON x.cp IS NOT DISTINCT FROM ll.cp
        WHERE ll.open AND ll.iban NOT IN (SELECT iban FROM r2)
        GROUP BY ll.iban
    ),
    c1 AS (
        -- eine Person -> nur ihre Konten (nie ein Haushaltskonto: ihr eigenes, nicht erfasstes Konto bekaeme sonst dessen
        -- Platz); mehrere Namen -> nur Haushaltskonten
        SELECT g.iban, jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'label', c.label) ORDER BY c.id) AS cands
        FROM g1 g JOIN cand c
          ON (jsonb_array_length(g.pids) = 1 AND c.owner_person_id = g.pids->>0)
          OR (jsonb_array_length(g.pids) >= 2 AND c.owner_person_id IS NULL)
        WHERE g.allm AND g.nsets = 1
        GROUP BY g.iban
    ),
    pairs AS (
        SELECT iban, acct FROM r2
        UNION SELECT iban, (cands->0->>'id')::int FROM c1 WHERE jsonb_array_length(cands) = 1
    ),
    judged AS (
        SELECT p.iban, p.acct,
               count(*) OVER (PARTITION BY p.iban) = 1 AND count(*) OVER (PARTITION BY p.acct) = 1 AS good
        FROM pairs p
    )
    SELECT COALESCE((SELECT jsonb_agg(jsonb_build_object('account_id', j.acct, 'account_name', a.name, 'account_label', finance.fn_account_label(a.emoji, a.account_type, a.name), 'account_number', j.iban)
                                      ORDER BY j.acct)
                     FROM judged j JOIN finance.accounts a ON a.id = j.acct WHERE j.good), '[]'::jsonb),
           COALESCE((SELECT jsonb_agg(x.e ORDER BY x.e->>'account_number') FROM (
               SELECT jsonb_build_object('account_number', c1.iban, 'conflict', false,
                          'candidates', (SELECT jsonb_agg(e ORDER BY e->>'name') FROM jsonb_array_elements(c1.cands) e)) AS e
               FROM c1 WHERE jsonb_array_length(c1.cands) >= 2
               UNION ALL
               -- Konflikt: diese IBAN und eine andere wollen dasselbe Konto (bzw. sie wuerde zwei Konten zugeordnet)
               SELECT jsonb_build_object('account_number', j.iban, 'conflict', true, 'candidates', jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name)) ORDER BY a.name))
               FROM judged j JOIN finance.accounts a ON a.id = j.acct WHERE NOT j.good GROUP BY j.iban) x), '[]'::jsonb),
           COALESCE((SELECT jsonb_agg(jsonb_build_object('line_idx', ll.idx, 'stage', 'L', 'kind', 'transfer',
                                          'other_account_id', j.acct, 'name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name), 'line_date', ll.d,
                                          'amount', round(ll.amt, 2), 'expected', round(ll.amt, 2),
                                          'side', CASE WHEN ll.amt < 0 THEN 'source' ELSE 'target' END) ORDER BY ll.idx)
                     FROM ll JOIN judged j ON j.iban = ll.iban AND j.good JOIN finance.accounts a ON a.id = j.acct
                     WHERE ll.open), '[]'::jsonb)
    INTO v_learn_accts, v_learn_amb, v_learn_hits;
    v_match := jsonb_set(jsonb_set(v_match, '{matched}', (v_match->'matched') || v_learn_hits), '{unmatched}',
                   COALESCE((SELECT jsonb_agg(u) FROM jsonb_array_elements(v_match->'unmatched') u
                             WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_learn_hits) x WHERE (x->>'line_idx')::int = (u #>> '{}')::int)), '[]'::jsonb));
    v_bill  := finance.fn_statement_card_bill(v_acct.id, v_cut, v_pe, v_lines, v_match);   -- nach allen Zuordnungen: gefragt wird nur, was keiner kennt
    v_lines := v_bill->'lines';
    v_match := v_bill->'match';

    FOR v_m IN SELECT e FROM jsonb_array_elements(v_match->'matched') e LOOP
        v_other := NULL;   -- je Runde neu (der Sparplan-Zweig setzt es nicht; nie den Wert der Vorrunde weitertragen)
        v_real_date := COALESCE((v_lines->((v_m->>'line_idx')::int - 1)->>'booking_date')::date, (v_m->>'line_date')::date);
        IF v_m->>'kind' = 'booked' THEN
            -- Transfer (Gruppe oder Dauerauftrag) ohne Gebuehr-Bein, die Zeile traegt sie (Partnerkonto zuerst importiert):
            -- apply bucht sie als eigene Buchung dieses Auszugs nach, nie in die fremde Gruppe (expected <> amount nur hier)
            IF (v_lines->((v_m->>'line_idx')::int - 1)->>'transfer_fee')::numeric > 0 AND (v_m->>'amount')::numeric <> (v_m->>'expected')::numeric THEN
                v_m := v_m || jsonb_build_object('fee_add', (v_m->>'expected')::numeric - (v_m->>'amount')::numeric);
                v_book_sum := v_book_sum - (v_m->>'fee_add')::numeric;
            END IF;
            v_booked := v_booked || v_m;
            CONTINUE;
        END IF;
        v_kind := v_m->>'kind';
        IF v_kind = 'transfer' THEN
            -- Ad-hoc-Transfer (Stufe T): nur buchbar, wenn das Gegenkonto buchbar ist, dieselbe Waehrung hat, kein noch
            -- offener Transfer mit ihm +-5 Tage existiert (nie zweimal: die Bank zeigt einen anderen Betrag als die
            -- Buchung) und es am Zeilendatum nicht abgeglichen ist (sonst doppelt dort). Sonst blocked = Rest.
            -- Unterwegs: ist das Gegenkonto hoechstens 5 Tage nach dem Zeilendatum abgeglichen (dessen Auszug kam
            -- zuerst, das Geld kam dort erst danach an), zaehlt sein Bein ab dem Tag nach seinem Abgleich
            -- (partner_date); sonst stimmte dessen bestaetigter Stand nicht und der Folgeauszug buchte es doppelt.
            v_other := (v_m->>'other_account_id')::int;
            SELECT last_reconciled_at INTO v_partner_at FROM finance.accounts WHERE id = v_other;
            -- Bein des Gegenkontos (Transfer = Betrag - Gebuehr) und: steckt es schon in dessen Rest? (fn_statement_partner_lump)
            v_tfee := COALESCE((v_lines->((v_m->>'line_idx')::int - 1)->>'transfer_fee')::numeric, 0);
            v_leg  := -sign((v_m->>'amount')::numeric) * (abs((v_m->>'amount')::numeric) - v_tfee);
            v_in_opening := finance.fn_opening_balance_reason(v_other, v_real_date) IS NOT NULL;
            v_known := finance.fn_statement_transfer_known(v_acct.id, v_other, v_cut, (v_m->>'line_date')::date, v_leg, v_match->'matched', 5);
            v_plump := CASE WHEN NOT v_in_opening THEN finance.fn_statement_partner_lump(v_other, (v_m->>'line_date')::date, v_leg, v_lump_used) END;
            v_reason := CASE
                WHEN finance.fn_bookable_account_reason(v_other) IS NOT NULL THEN 'not_bookable'
                WHEN (SELECT currency FROM finance.accounts WHERE id = v_other) <> v_acct.currency THEN 'currency_mismatch'
                WHEN v_known IS NOT NULL THEN v_known
                WHEN v_in_opening THEN NULL
                WHEN v_plump->>'match' = 'possible' THEN 'partner_lump_possible'
                WHEN v_plump->>'match' IS DISTINCT FROM 'exact'
                     AND finance.fn_reconciled_reason(v_other, (v_m->>'line_date')::date) IS NOT NULL
                     AND v_partner_at - (v_m->>'line_date')::date > 5 THEN 'partner_reconciled'
            END;
            IF v_reason IS NOT NULL THEN
                -- erkannt, nur nicht buchbar -> Rest, aber nie Alltag (ein Uebertrag an ein spaeter angelegtes
                -- eigenes Konto blaehte sonst die Alltags-Schaetzung auf); gilt fuer alle blocked/pending
                v_blocked := v_blocked || (v_m || jsonb_build_object('reason', v_reason)
                             || CASE WHEN v_reason = 'partner_lump_possible' THEN jsonb_build_object('partner_lump', v_plump) ELSE '{}'::jsonb END);
                CONTINUE;
            END IF;
            IF v_in_opening THEN
                -- das Gegenbein steckt im Startbetrag des Gegenkontos: apply bucht nur das Bein dieses Kontos, nichts dort
                v_m := (v_m - 'partner_fee') || jsonb_build_object('other_in_opening', true, 'opening_date', v_real_date);
            ELSE
                v_m := v_m || finance.fn_statement_partner_fields(v_other, (v_m->>'line_date')::date, v_leg, v_plump);
                v_lump_used := finance.fn_statement_lump_used(v_lump_used, v_plump, v_leg);
            END IF;
            -- Auszahlung mit Gebuehr (Profil, z. B. Bondora 1 EUR): Transfer = Betrag - Gebuehr, Gebuehr als eigenes Bein
            IF v_tfee > 0 THEN
                v_m := v_m || jsonb_build_object('fee', v_tfee);
            END IF;
        ELSIF v_kind = 'recurring' THEN
            v_head := finance.fn_recurring_lineage_head((v_m->>'recurring_payment_id')::int);
            SELECT * INTO v_plan FROM finance.savings_plans WHERE recurring_payment_id = v_head;
            IF FOUND AND v_lines->((v_m->>'line_idx')::int - 1)->>'shares' IS NOT NULL THEN
                -- Broker-CSV: exakte Stueck + Kurs aus dem Export (Stueckpreis aus dem Kurswert, Karte = Buchung)
                v_kind   := 'savings_plan';
                v_line   := v_lines->((v_m->>'line_idx')::int - 1);
                v_shares := (v_line->>'shares')::numeric;
                v_m := v_m || jsonb_build_object('kind', 'savings_plan', 'shares', v_shares,
                         'price_per_share', finance.fn_unit_price_from_total((v_line->>'gross')::numeric, v_shares),
                         'order_fee', COALESCE((v_line->>'fee')::numeric, 0), 'shares_estimated', false);
            ELSIF FOUND THEN
                v_kind := 'savings_plan';
                SELECT mp.price, mp.currency INTO v_price, v_pccy
                FROM finance.market_prices mp
                WHERE mp.symbol = v_plan.symbol AND abs(mp.as_of - (v_m->>'line_date')::date) <= 3
                  AND NOT finance.fn_split_since(v_plan.depot_id, v_plan.isin, v_plan.symbol, LEAST(mp.as_of, (v_m->>'line_date')::date))
                ORDER BY abs(mp.as_of - (v_m->>'line_date')::date), mp.as_of DESC LIMIT 1;
                IF v_price IS NOT NULL AND v_pccy IS DISTINCT FROM (SELECT currency FROM finance.accounts WHERE id = v_plan.depot_id) THEN
                    -- Stueckpreis ungerundet umrechnen (Cent-Rundung machte 0.20 USD zu 0.19 EUR) und auf die
                    -- Spaltenpraezision 8 runden, wie fn_book_stock_buy (Karte = Buchung)
                    v_price := CASE WHEN (SELECT currency FROM finance.accounts WHERE id = v_plan.depot_id) = 'EUR'
                                    THEN round(finance.fn_to_eur_unrounded(v_price, v_pccy, (v_m->>'line_date')::date), 8) END;
                END IF;
                IF v_price IS NULL OR v_price <= 0 THEN
                    v_pending := v_pending || v_m;
                    CONTINUE;
                END IF;
                v_shares := trunc(abs((v_m->>'amount')::numeric) / v_price, 8);
                v_m := v_m || jsonb_build_object('kind', 'savings_plan', 'shares', v_shares, 'price_per_share', v_price,
                         'order_fee', abs((v_m->>'amount')::numeric) - round(v_shares * v_price, 2), 'shares_estimated', true);
            ELSE
                SELECT * INTO v_loan FROM finance.loans WHERE recurring_payment_id = v_head;
                IF FOUND THEN
                    v_kind := 'loan';
                    v_split := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id', v_loan.id,
                        'payment_amount', abs((v_m->>'amount')::numeric), 'payment_date', v_m->>'line_date',
                        'due_date', v_m->>'due_date', 'recurring_payment_id', v_m->>'recurring_payment_id'));
                    IF (v_split->>'ok')::boolean IS DISTINCT FROM true THEN
                        v_blocked := v_blocked || v_m;
                        CONTINUE;
                    END IF;
                    v_m := v_m || jsonb_build_object('kind', 'loan');
                END IF;
                SELECT CASE WHEN r.account_id = v_acct.id THEN r.target_account_id ELSE r.account_id END INTO v_other
                FROM finance.recurring_payments r WHERE r.id = (v_m->>'recurring_payment_id')::int;
                -- Transfer im Startbetrag des Gegenkontos: nie doppelt dort, kein Einzelbein zu einem Dauerauftrag -> Rest + Grund
                IF v_other IS NOT NULL AND finance.fn_opening_balance_reason(v_other, v_real_date) IS NOT NULL THEN
                    v_blocked := v_blocked || (v_m || jsonb_build_object('reason', 'partner_in_opening', 'other_account_id', v_other)
                    || (SELECT jsonb_build_object('other_account_name', a.name, 'other_account_label', finance.fn_account_label(a.emoji, a.account_type, a.name)) FROM finance.accounts a WHERE a.id = v_other));
                    CONTINUE;
                END IF;
                -- Uebertrag: dieselben Pruefungen wie oben beim freien, apply bucht aber den Termin (fn_statement_book_transfer)
                IF v_other IS NOT NULL THEN
                    v_m := v_m || (SELECT jsonb_build_object('other_account_id', a.id, 'other_account_name', a.name,
                                          'other_account_label', finance.fn_account_label(a.emoji, a.account_type, a.name)) FROM finance.accounts a WHERE a.id = v_other);
                    SELECT last_reconciled_at INTO v_partner_at FROM finance.accounts WHERE id = v_other;
                    v_leg   := -(v_m->>'amount')::numeric;
                    v_same  := (SELECT currency FROM finance.accounts WHERE id = v_other) = v_acct.currency;
                    v_known := finance.fn_statement_transfer_known(v_acct.id, v_other, v_cut, (v_m->>'line_date')::date, v_leg, v_match->'matched', 5, true);
                    v_plump := CASE WHEN v_same THEN finance.fn_statement_partner_lump(v_other, (v_m->>'line_date')::date, v_leg, v_lump_used, true) END;
                    v_reason := CASE WHEN v_known IS NOT NULL THEN v_known
                        WHEN v_plump->>'match' = 'possible' THEN 'partner_lump_possible'
                        WHEN v_plump IS NULL AND finance.fn_reconciled_reason(v_other, (v_m->>'line_date')::date) IS NOT NULL
                             AND (v_partner_at - (v_m->>'line_date')::date > 5 OR NOT v_same) THEN 'partner_reconciled' END;
                    IF v_reason IS NOT NULL THEN
                        v_blocked := v_blocked || (v_m || jsonb_build_object('reason', v_reason)
                             || CASE WHEN v_reason = 'partner_lump_possible' THEN jsonb_build_object('partner_lump', v_plump) ELSE '{}'::jsonb END);
                        CONTINUE;
                    END IF;
                    v_m := v_m || finance.fn_statement_partner_fields(v_other, (v_m->>'line_date')::date, v_leg, v_plump);
                    v_lump_used := finance.fn_statement_lump_used(v_lump_used, v_plump, v_leg);
                END IF;
                -- Plan-Anpassung: Quelle, kein Transfer; Versicherung/Vorsorge ja (Beitrag steht nur an der Kette, der
                -- Split haengt den Besitzer um), Sparziel nein (seine Rate leitet fn_savings_goal_funding ab)
                -- nur am Kopf: ein Glied mit Nachfolger traegt schon eine Aenderung (finance_recurring_payments_predecessor_uq)
                IF v_kind = 'recurring' AND v_m->>'side' = 'source' AND v_other IS NULL
                   AND (v_m->>'recurring_payment_id')::int = v_head
                   AND v_m->>'stage' IS DISTINCT FROM 'C' AND NOT v_m ? 'combined'
                   AND abs((v_m->>'amount')::numeric - (v_m->>'expected')::numeric) > 0.005
                   AND NOT EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.recurring_payment_id = v_head) THEN
                    v_m := v_m || jsonb_build_object('adjust_head', v_head);   -- Kandidat; entschieden nach der Schleife
                END IF;
            END IF;
            IF v_m->>'learn_mandate' IS NOT NULL THEN
                v_learn := v_learn || jsonb_build_object('recurring_payment_id', (v_m->>'recurring_payment_id')::int,
                    'key_type', 'sepa_mandate', 'key_value', v_m->>'learn_mandate');
            END IF;
            IF v_m->>'learn_iban' IS NOT NULL THEN
                v_learn := v_learn || jsonb_build_object('recurring_payment_id', (v_m->>'recurring_payment_id')::int,
                    'key_type', 'counterparty_iban', 'key_value', v_m->>'learn_iban');
            END IF;
        END IF;
        v_to_book := v_to_book || v_m;
        v_book_sum := v_book_sum + (v_m->>'amount')::numeric;
    END LOOP;

    -- ---------- 3c. Datei mit gedrucktem Endstand: Zins + Kleinbetraege als je eine Summe ----------
    --   Zins: Korrektur = Summe der Zinszeilen - Summe der Scheduler-Zinsbuchungen im Zeitraum (Stufe 0 je Tag waere
    --   falsch sortiert und liesse Tage ohne Zeile offen); die offenen Scheduler-Vorkommen bis period_end werden
    --   uebersprungen (der Auszug kennt den echten Zins, sonst buchte der Cron sie spaeter zusaetzlich).
    --   Kleinbetraege (legacy_return): eine Buchung "other" mit dem Profil-Label. Beides nie in unmatched/Rest.
    IF v_printed_file THEN
        SELECT COALESCE(sum((l->>'amount')::numeric) FILTER (WHERE l->>'kind' = 'interest_line'), 0),
               COALESCE(sum((l->>'amount')::numeric) FILTER (WHERE l->>'kind' = 'legacy_return'), 0)
        INTO v_int_lines, v_legacy
        FROM jsonb_array_elements(v_lines) l
        WHERE (l->>'date')::date > v_cut AND l->>'kind' IN ('interest_line', 'legacy_return');
        SELECT COALESCE(sum(t.amount), 0) INTO v_int_booked
        FROM finance.transactions t
        WHERE t.account_id = v_acct.id AND t.interest_period_end IS NOT NULL
          AND t.transaction_date > v_cut AND t.transaction_date <= v_pe;
        v_int_corr := v_int_lines - v_int_booked;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('interest_period_end', o.period_end) ORDER BY o.period_end), '[]'::jsonb)
        INTO v_int_skips
        FROM finance.fn_interest_due_open(v_pe) o
        WHERE o.account_id = v_acct.id AND o.period_end > v_cut AND o.period_end <= v_pe;
        v_legacy_label := v_norm->>'legacy_return_label';
        v_book_sum := v_book_sum + v_int_corr + v_legacy;
    END IF;

    -- ---------- 3b. Broker-CSV: Wertpapier-Zeilen ohne Dauerauftrags-Treffer ----------
    --   Position = Holding eines Depots mit diesem Verrechnungskonto (ISIN, Krypto per Symbol). Stufe 0: die Buchung, die
    --   fn_statement_trades_booked dieser Zeile zuordnet -> already_booked; ein freier Kauf kann dabei eine offene
    --   Sparplan-Ausfuehrung erledigen (fn_statement_link_savings).
    --   Sonst bucht apply aus den Export-Werten (Kurs aus dem Kurswert via fn_unit_price_from_total) -> trades.
    --   Nicht buchbar (trades_blocked): bis zum Tag einer Bestandsuebernahme derselben Position
    --   (fn_holding_takeover_reason), Verkauf ueber den Bestand (oversell), unbekannte
    --   Position bei Verkauf/Dividende bzw. kein eindeutiges Depot beim Kauf (security_unknown), Stueckpreis unter
    --   5e-9 bzw. Betrag unter 1 Cent (not_bookable, fn_trade_amount_reason).
    --   Kauf/Verkauf buchen genau den Export-Betrag (Kurswert +- Gebuehr, centgenau), der Kurs ist daraus abgeleitet.
    --   Ertrag (reward, Staking): Stueck-Zugang ohne Geld (amount 0), neue Position wie beim Kauf; Doppelungen verhindern
    --   Stichtag und statement_seen_refs. Die Karte zeigt je Muenze eine Summe.
    --   Wertpapier-Geldfluesse (Kauf/Verkauf/Dividende/Steuer/Kapitalmassnahme) zaehlen nie in unmatched_out/in.
    IF v_file THEN
        FOR v_line, v_idx IN SELECT e, (o)::int FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS x(e, o)
                             WHERE (o)::int IN (SELECT (u)::int FROM jsonb_array_elements_text(v_match->'unmatched') u) LOOP
            CONTINUE WHEN v_line->>'kind' NOT IN ('buy', 'sell', 'dividend', 'reward');

            SELECT count(*) OVER () AS n, h.id, h.account_id AS depot_id, h.shares, h.name, h.symbol INTO v_hold
            FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
            WHERE d.settlement_account_id = v_acct.id AND d.status = 'active'
              AND (upper(h.isin) = v_line->>'isin'
                   OR (v_line->>'isin' IS NULL AND h.isin IS NULL AND upper(h.symbol) = upper(v_line->>'symbol')))
            ORDER BY h.id LIMIT 1;
            v_hcount := COALESCE(v_hold.n, 0);
            v_hold.shares := v_hold.shares + (SELECT COALESCE(sum((c->>'new')::numeric - (c->>'old')::numeric), 0) FROM jsonb_array_elements(v_sh_chg) c
                                              WHERE (c->>'ok')::boolean AND (c->>'holding_id')::int = v_hold.id);

            SELECT (b->>'transaction_id')::int, (b->>'tx_date')::date, (b->>'amount')::numeric INTO v_tx_id, v_tx_date, v_tx_amt
            FROM jsonb_array_elements(v_paired) b
            WHERE (b->>'row_no')::int = (v_line->>'row_no')::int
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_booked) k WHERE k->'transaction_id' = b->'transaction_id');
            IF v_tx_id IS NOT NULL THEN
                v_booked := v_booked || jsonb_build_object('kind', 'booked', 'trade', true, 'line_idx', v_idx,
                    'transaction_id', v_tx_id, 'tx_date', v_tx_date, 'line_date', v_line->>'date',
                    'amount', v_tx_amt, 'name', COALESCE(v_hold.name, v_line->>'name'));
                CONTINUE;
            END IF;

            v_reason := COALESCE(v_line->>'blocked', CASE WHEN v_hcount = 1 THEN finance.fn_holding_takeover_reason(v_hold.id, v_line->>'kind', (v_line->>'booking_date')::date) END);
            v_depot := v_hold.depot_id;
            -- frueherer Kauf derselben Position in diesem Export (gebuchter Sparplan-Treffer oder Kauf aus trades[]):
            -- Stueck fuer den Verkaufs-Check; ohne Holding bucht apply Verkauf/Dividende auf die dann angelegte Position
            SELECT COALESCE(sum((v_lines->((m->>'line_idx')::int - 1)->>'shares')::numeric), 0) INTO v_avail
            FROM jsonb_array_elements(v_to_book) m
            WHERE m->>'kind' = 'savings_plan'
              AND (m->>'line_date')::date <= (v_line->>'date')::date
              AND (v_lines->((m->>'line_idx')::int - 1)->>'isin' = v_line->>'isin'
                   OR (v_line->>'isin' IS NULL AND v_lines->((m->>'line_idx')::int - 1)->>'isin' IS NULL
                       AND upper(v_lines->((m->>'line_idx')::int - 1)->>'symbol') = upper(v_line->>'symbol')));
            SELECT v_avail
                   + COALESCE(sum((x->>'shares')::numeric) FILTER (WHERE x->>'kind' IN ('buy', 'reward', 'corporate_action')), 0)
                   - COALESCE(sum((x->>'shares')::numeric) FILTER (WHERE x->>'kind' = 'sell'), 0)
            INTO v_avail FROM jsonb_array_elements(v_trades || (v_corp->'actions')) x
            WHERE x->>'isin' = v_line->>'isin' AND (x->>'kind' <> 'corporate_action' OR (x->>'date')::date <= (v_line->>'date')::date)
               OR (v_line->>'isin' IS NULL AND x->>'isin' IS NULL AND upper(x->>'symbol') = upper(v_line->>'symbol'));
            v_line := finance.fn_statement_sell_all(v_line, v_hold.id, COALESCE(v_hold.shares, 0) + v_avail, v_trades || v_to_book || (v_corp->'actions'));
            IF v_reason IS NOT NULL THEN NULL;   -- steckt im uebernommenen Bestand
            ELSIF v_hcount > 1 THEN
                v_reason := 'security_unknown';
            ELSIF v_line->>'kind' IN ('buy', 'reward') THEN
                IF v_hcount = 0 THEN
                    -- neue Position: das eine aktive Depot dieses Verrechnungskontos der passenden Art (Krypto ohne ISIN)
                    SELECT CASE WHEN count(*) = 1 THEN min(d.id) END INTO v_depot
                    FROM finance.accounts d WHERE d.settlement_account_id = v_acct.id AND d.status = 'active'
                      AND d.account_type::text = CASE WHEN v_line->>'isin' IS NULL THEN 'crypto_depot' ELSE 'stocks_depot' END;
                    IF v_depot IS NULL THEN v_reason := 'security_unknown'; END IF;
                END IF;
            ELSIF v_hcount = 0 AND v_avail <= 0 THEN
                v_reason := 'security_unknown';
            ELSIF v_line->>'kind' = 'sell' AND COALESCE(v_hold.shares, 0) + v_avail < (v_line->>'shares')::numeric THEN
                v_reason := 'oversell';
            ELSIF v_line->>'kind' = 'dividend' AND (v_line->>'amount')::numeric <= 0 THEN
                v_reason := 'security_unknown';
            END IF;
            IF v_reason IS NOT NULL THEN
                v_tblocked := v_tblocked || jsonb_build_object('line_idx', v_idx, 'kind', v_line->>'kind', 'reason', v_reason,
                    'name', COALESCE(v_line->>'name', v_line->>'isin', v_line->>'symbol'), 'amount', (v_line->>'amount')::numeric,
                    'shares', (v_line->>'shares')::numeric, 'line_date', v_line->>'date');
                CONTINUE;
            END IF;

            -- Kauf/Verkauf ohne Steuer (die Buch-fns kennen keine), die einbehaltene Steuer als eigene Buchung (tax);
            -- Dividende netto (amount = Cash-Wirkung inkl. Steuer). Kauf/Verkauf = Kurswert +- Gebuehr exakt (apply
            -- uebergibt den Betrag als cost_basis_total bzw. total_credited; ein Kurs * Stueck verfehlte ihn um Cent).
            v_price := CASE WHEN v_line->>'kind' IN ('buy', 'sell')
                            THEN finance.fn_unit_price_from_total((v_line->>'gross')::numeric, (v_line->>'shares')::numeric) END;
            v_tamt := CASE v_line->>'kind'
                WHEN 'buy'    THEN -((v_line->>'gross')::numeric + COALESCE((v_line->>'fee')::numeric, 0))
                WHEN 'sell'   THEN (v_line->>'gross')::numeric - COALESCE((v_line->>'fee')::numeric, 0)
                WHEN 'reward' THEN 0
                ELSE (v_line->>'amount')::numeric END;
            IF finance.fn_statement_trade_unbookable(v_line) THEN
                v_tblocked := v_tblocked || jsonb_build_object('line_idx', v_idx, 'kind', v_line->>'kind', 'reason', 'not_bookable',
                    'name', COALESCE(v_line->>'name', v_line->>'isin', v_line->>'symbol'), 'amount', (v_line->>'amount')::numeric,
                    'line_date', v_line->>'date');
                CONTINUE;
            END IF;
            v_ttax := CASE WHEN v_line->>'kind' IN ('buy', 'sell') THEN round(COALESCE((v_line->>'tax')::numeric, 0), 2) ELSE 0 END;
            v_trades := v_trades || jsonb_build_object('line_idx', v_idx, 'kind', v_line->>'kind',
                'holding_id', CASE WHEN v_hcount = 1 THEN v_hold.id END, 'depot_id', v_depot,
                'isin', v_line->>'isin', 'symbol', COALESCE(v_hold.symbol, v_line->>'symbol'),
                'name', COALESCE(v_hold.name, v_line->>'name', v_line->>'symbol'),
                'shares', CASE WHEN v_line->>'kind' <> 'dividend' THEN (v_line->>'shares')::numeric END,
                'price_per_share', v_price,
                'order_fee', CASE WHEN v_line->>'kind' IN ('buy', 'sell') THEN (v_line->>'fee')::numeric END,
                'tax', v_ttax, 'date', v_line->>'date', 'amount', v_tamt);
            v_book_sum := v_book_sum + v_tamt + v_ttax;
        END LOOP;
        v_booked := finance.fn_statement_link_savings(v_acct.id, v_booked, v_to_book || v_blocked || v_pending, v_pe);
    END IF;

    -- Schon gebuchte Zahlung mit Buchungsdatum nach dem Auszugsende (z. B. am 02.10. bestaetigt, laut Auszug am 30.09.
    -- abgegangen): apply verschiebt sie auf das Zeilendatum; hier zaehlt sie schon zum Stand am period_end, sonst landete
    -- sie zusaetzlich im Rest (doppelt). fn_statement_match liefert nur verschiebbare (kein Bein-Konto abgeglichen).
    SELECT COALESCE(sum(COALESCE(b->>'expected', b->>'amount')::numeric), 0) INTO v_redate_sum   -- gebuchter Betrag (ohne nachgebuchte Gebuehr)
    FROM jsonb_array_elements(v_booked) b WHERE (b->>'tx_date')::date > v_pe;
    -- Monatsgrenze (Spiegelbild): ein Transfer-Bein dieses Kontos aus den letzten 5 Tagen des Zeitraums, das der Auszug eines
    -- anderen Kontos oder der Chat gebucht hat und zu dem dieser Auszug keine Zeile hat, ist unterwegs (z. B. am 30.09. bei
    -- Bondora abgegangen, am 02.10. bei der Bank angekommen) -> apply verschiebt es auf period_end+1; es zaehlt nicht
    -- zum Stand am period_end (sonst Rest jetzt + zweiter Transfer im Folgemonat). Nicht, wenn der App-Stand es schon enthaelt:
    -- die App zieht einen Auftrag sofort ab, die Datei zeigt ihn spaeter. Was von der Luecke nur die Vormerkung des vorigen
    -- Exports ausgleicht (dessen Zahlung jetzt als Zeile kam), zaehlt dabei nicht mit: der volle Betrag der Bank, v_lines fuehrt von
    -- einer Kreditkartenabrechnung nur noch den Rest.
    v_app_open := v_export_gap - CASE WHEN v_prev.period_end = v_cut AND v_prev.export_gap < 0
        THEN LEAST(-v_prev.export_gap, COALESCE((SELECT -sum((l->>'amount')::numeric) FROM jsonb_array_elements(v_returned->'lines') l WHERE (l->>'amount')::numeric < 0), 0))
        ELSE 0 END;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('transaction_id', t.id, 'amount', t.amount, 'tx_date', t.transaction_date,
               'name', t.description) ORDER BY t.id), '[]'::jsonb)
    INTO v_moved
    FROM finance.transactions t
    WHERE t.account_id = v_acct.id AND t.group_id IS NOT NULL AND t.category::text IN ('transfer', 'fee')
      AND t.transaction_date > v_cut AND t.transaction_date BETWEEN v_pe - 5 AND v_pe
      AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s WHERE s.id = t.bank_statement_id AND s.account_id = v_acct.id)
      AND NOT (sign(v_app_open) = sign(t.amount) AND abs(v_app_open) >= abs(t.amount))
      -- eine Kreditrate hat auf dem Kreditkonto keinen eigenen Auszug, der sie dort zeigte
      AND EXISTS (SELECT 1 FROM finance.transactions o JOIN finance.accounts oa ON oa.id = o.account_id
                  WHERE o.group_id = t.group_id AND o.account_id <> v_acct.id AND oa.account_type::text <> 'loan')
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_booked) b WHERE (b->>'group_id')::uuid = t.group_id)
      -- eine Zeile dazu gibt es doch (anderer Betrag -> pending_pair, zaehlt im Rest): das Bein bleibt, sonst doppelt
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_blocked) b
                      WHERE b->>'reason' IN ('pending_pair', 'hand_booked') AND abs((b->>'line_date')::date - t.transaction_date) <= 5
                        AND EXISTS (SELECT 1 FROM finance.transactions o WHERE o.group_id = t.group_id
                                    AND o.account_id = (b->>'other_account_id')::int));
    SELECT v_redate_sum - COALESCE(sum((x->>'amount')::numeric), 0) INTO v_redate_sum FROM jsonb_array_elements(v_moved) x;

    -- ---------- 3d. Alltags-Aggregat: unmatched_out/in + einmalige Grossausgaben (ein SELECT, eine Zeilenmenge) ----------
    --   Zeilen = finale unmatched-Liste (Pool-/Lern-Treffer sind dort schon raus; blocked/pending waren nie drin: erkannt,
    --   nur nicht buchbar -> Rest, aber kein Alltag), ohne Wertpapier-Geldfluesse (Datei) und ohne Zins-/Kleinbetrags-
    --   Zeilen der gedruckten Datei. Je Zeile auf Cent gerundet (wie fn_statement_match) -> oneoff_out >= unmatched_out.
    --   Grenze in Kontowaehrung zum period_end; ohne Kurs oder 0 keine Grenze -> nichts einmalig.
    v_oo_thr := finance.fn_config_eur_in_currency('everyday_oneoff_eur', v_acct.currency, v_pe);
    IF v_oo_thr <= 0 THEN v_oo_thr := NULL; END IF;   -- 0 (bzw. auf 0,00 gerundet) waere "alles einmalig" -> keine Regel
    SELECT COALESCE(sum(u.amt) FILTER (WHERE u.amt < 0), 0),
           COALESCE(sum(u.amt) FILTER (WHERE u.amt > 0), 0),
           COALESCE(sum(u.amt) FILTER (WHERE u.amt < 0 AND v_oo_thr IS NOT NULL AND abs(u.amt) >= v_oo_thr), 0),
           jsonb_agg(u.l ORDER BY u.o) FILTER (WHERE u.amt < 0)
    INTO v_out, v_in, v_oneoff, v_exp
    FROM (SELECT round((l->>'amount')::numeric, 2) AS amt, l, o
          FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS x(l, o)
          WHERE (o)::int IN (SELECT (u)::int FROM jsonb_array_elements_text(v_match->'unmatched') u)
            AND (l->>'date')::date > v_cut
            AND NOT (v_file AND COALESCE(l->>'kind', '') IN ('buy', 'sell', 'dividend', 'reward', 'tax', 'corporate'))
            AND NOT (v_printed_file AND COALESCE(l->>'kind', '') IN ('interest_line', 'legacy_return'))) u;
    v_exp := finance.fn_statement_expenses(v_exp, CASE WHEN v_acct.account_type::text = 'cash' THEN v_acct.currency END, v_pe);

    -- ---------- 4. fehlende Zahlungen, unbekannte Mandate ----------
    v_kept := finance.fn_statement_blocked_dues(v_acct.id, v_lines, v_pe);
    v_keep := (v_returned->'returned') || v_kept || (v_bill->'keep');
    SELECT COALESCE(jsonb_agg(jsonb_build_object('recurring_payment_id', o.recurring_payment_id, 'name', r.name,
               'due_date', o.due_date,
               'amount', CASE WHEN r.account_id = v_acct.id
                              THEN COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount)
                              ELSE abs(r.amount) END)
               || CASE WHEN finance.fn_bank_setup_kind(r.id) IS NOT NULL AND finance.fn_recurring_never_ran(r.id)
                        AND NOT EXISTS (SELECT 1 FROM finance.bank_statements b, jsonb_array_elements(b.skipped) s
                                        WHERE (s->>'recurring_payment_id')::int IN (SELECT finance.fn_recurring_lineage(r.id)))
                       THEN '{"never_seen": true}'::jsonb ELSE '{}'::jsonb END
               ORDER BY o.due_date, r.name), '[]'::jsonb)
    INTO v_missing
    FROM finance.fn_reconcile_open_due(v_acct.id, v_pe) o   -- dieselbe Menge, die der Abgleich ueberspringt (eine Adresse)
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    WHERE o.recurring_payment_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_to_book || v_blocked || v_pending || v_booked || v_keep) b
                      WHERE (b->>'recurring_payment_id')::int = o.recurring_payment_id
                        AND (b->>'due_date')::date = o.due_date);
    v_change := finance.fn_statement_plan_change(v_to_book, v_missing, v_acct.currency);
    v_adjust := v_change->'adjustments';

    v_unknown := finance.fn_statement_unknown_mandates(v_acct.id, v_lines, v_match);

    -- ---------- 5. Rest als DB-Differenz ----------
    v_s_end := finance.fn_get_balance_as_of(v_acct.id, v_pe);
    v_lump  := v_close - (v_s_end + v_drift + v_book_sum + v_redate_sum);
    -- Ausgleich vorgemerkter Zahlungen (Export mit App-Stand): eine positive Luecke direkt nach einem Export-Abgleich mit
    -- Vormerkung (dessen export_gap < 0, Schnitt = dessen period_end) = Zahlungen, die damals vorgemerkt im Rest steckten
    -- und jetzt im Export stehen. Bleibt so eine Zeile ohne Treffer, hebt sie die Luecke im Rest auf (Rest 0, nichts zu
    -- tun). Trifft sie einen Dauerauftrag/Transfer/Trade, wird sie gebucht und der Rest gleicht mit + aus: dieser Teil
    -- (hoechstens die damalige Vormerkung und die jetzt gebuchten Abgaenge) ist weder Eingang noch Ausgabe ->
    -- pending_settled, eigene Kartenzeile; apply nimmt ihn aus rest_inflow/rest_outflow heraus.
    v_starts_late := v_export_gap <> 0 AND (v_export_from IS NULL OR v_export_from > v_cut + 1);
    v_gap_settles := v_export_gap > 0 AND NOT v_starts_late AND v_prev.period_end = v_cut AND v_prev.export_gap < 0;
    IF v_gap_settles THEN
        SELECT LEAST(v_export_gap, -v_prev.export_gap, COALESCE(-sum(LEAST((x->>'amount')::numeric, 0)), 0))
        INTO v_settled FROM jsonb_array_elements(v_to_book || v_trades) x;
    END IF;
    v_rest := v_lump - v_settled;
    v_rest_other := v_rest - v_in - v_out;
    -- Was davon weder eine Zeile noch die Karte erklaert (Vormerkung, nicht gebuchte Zeilen, Steuer-/Kapitalmassnahmen-Zeilen,
    -- Rueckgabe einer Abbuchung von vor dem Schnitt):
    -- nur das ist eine Abweichung, nach der der Agent suchen soll (etwa eine Buchung, die der Auszug nicht kennt).
    SELECT COALESCE((SELECT sum((b->>'amount')::numeric) FROM jsonb_array_elements(v_blocked || v_pending || v_tblocked) b), 0)
           + COALESCE((SELECT sum(round((l->>'amount')::numeric, 2)) FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS x(l, o)
                       WHERE (o)::int IN (SELECT (u)::int FROM jsonb_array_elements_text(v_match->'unmatched') u)
                         AND (l->>'date')::date > v_cut AND COALESCE(l->>'kind', '') IN ('tax', 'corporate')), 0)
           - COALESCE((SELECT sum((b->>'amount')::numeric) FROM jsonb_array_elements(v_returned->'returned') b WHERE b->>'line_idx' IS NULL), 0)
    INTO v_explained;
    v_unexplained := v_rest_other - (v_export_gap - v_settled) - v_explained;
    -- Fuer den Nutzer offen: Rest ohne Erklaerung samt Export-Luecke, ohne den Teil, den der vorige Export schon abgezogen hat (beides verrechnet
    -- sich: von Hand gebucht und in der Datei noch nicht da = erklaert). Fehlt hoechstens so viel, wie abging, ist es unterwegs (v_on_way).
    v_open_diff := v_unexplained + COALESCE(v_export_gap, 0) - CASE WHEN v_gap_settles THEN LEAST(v_export_gap, -v_prev.export_gap) ELSE 0 END;
    IF v_open_diff < 0 AND v_export_gap < 0 AND v_export_gap >= v_out AND NOT v_starts_late THEN
        v_on_way := GREATEST(v_open_diff, v_export_gap);
        v_open_diff := v_open_diff - v_on_way;
    END IF;
    -- Alltagsausgaben nur, wenn offene Abgaenge (mit Export-Luecke) den Rest erklaeren; Toleranz wegen ungerundeter Summen.
    v_rest_label := CASE
        WHEN v_acct.account_type::text <> 'cash' THEN 'finance.label.statement_other_diff'
        WHEN v_in > 0 AND v_out < 0 THEN 'finance.label.statement_rest_net'
        WHEN v_rest > 0 THEN 'finance.label.statement_unexplained_in'
        WHEN v_out = 0 AND v_rest < 0 AND v_in = 0 AND abs(v_explained) < 0.005 THEN 'finance.label.statement_unexplained_out'
        WHEN v_out = 0 AND v_rest < 0 THEN 'finance.label.statement_rest_net'
        WHEN v_out < 0 AND abs(v_rest_other - (v_export_gap - v_settled)) >= 0.005 THEN 'finance.label.statement_rest_net'
        WHEN v_oneoff < 0 THEN 'finance.label.statement_everyday_oneoff'
        ELSE 'finance.label.statement_everyday' END;
    -- Buchungen mit gleichem Betrag wie eine Abweichung (Lese-Hilfe des Agenten, nicht auf der Karte), ohne Stufe-0-Treffer.
    v_candidates := finance.fn_statement_diff_candidates(v_acct.id, jsonb_build_array(
        jsonb_build_object('for', 'unexplained', 'amount', v_unexplained),
        jsonb_build_object('for', 'drift', 'amount', v_drift),
        jsonb_build_object('for', 'rest', 'amount', v_rest),
        jsonb_build_object('for', 'export_gap', 'amount', v_export_gap)), v_ps, v_pe,
        ARRAY(SELECT (b->>'transaction_id')::int FROM jsonb_array_elements(v_booked) b WHERE b->>'transaction_id' IS NOT NULL));

    -- ---------- 6. Kartenzeilen (Struktur, je Empfaenger gerendert) ----------
    v_card := jsonb_build_array(
        core.fn_ui_tpl('finance.tpl.statement_period', jsonb_build_object('from', core.fn_ui_date(v_ps), 'to', core.fn_ui_date(v_pe)))
            || jsonb_build_object('label', 'finance.label.statement_period'))
        || CASE WHEN v_file AND NOT v_printed_file THEN jsonb_build_array(
               finance.fn_ui_value_origin(core.fn_ui_money(v_owner, v_acct.currency), CASE WHEN p ? 'user_message' THEN 'message' END, core.fn_today()) || jsonb_build_object('label', 'finance.label.statement_owner_balance'))
               -- Buchungen nach dem Zeitraum gehoeren zum App-Stand, nicht zum Rest -> Zeile direkt darunter
               || CASE WHEN v_after <> 0 THEN jsonb_build_array(
                      core.fn_ui_money(v_after, v_acct.currency, true) || jsonb_build_object('label', 'finance.label.statement_after_period'))
                  ELSE '[]'::jsonb END
               -- Luecke App-Stand/Export: Export beginnt nach Schnitt+1 -> evtl. fehlende Zeilen (Warnung); < 0 mit offenen Abgaengen -> Vormerkung,
               -- eigene "darin"-Zeile am Rest; > 0 nach einem Export-Abgleich -> steckt im letzten Rest; < 0 ohne offene Abgaenge -> eigener Hinweis
               || CASE WHEN v_starts_late
                       THEN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_export_starts_late',
                            'params', jsonb_build_object('amount', core.fn_ui_money(abs(v_export_gap), v_acct.currency),
                                                         'date', core.fn_ui_date(v_cut))))
                       WHEN (v_export_gap < 0 AND v_out = 0) OR (v_export_gap >= 0 AND v_gap_settles)
                       THEN jsonb_build_array(jsonb_build_object('kind', 'note',
                            'value', CASE WHEN v_export_gap < 0 THEN 'finance.note.statement_export_gap_unexplained'
                                          ELSE 'finance.note.statement_export_gap_settled' END,
                            'params', jsonb_build_object('amount', core.fn_ui_money(
                                CASE WHEN v_export_gap < 0 THEN -v_export_gap
                                     ELSE LEAST(v_export_gap, -v_prev.export_gap) END, v_acct.currency))))
                       ELSE '[]'::jsonb END
           ELSE jsonb_build_array(
               core.fn_ui_money(v_open, v_acct.currency) || jsonb_build_object('label', 'finance.label.statement_opening'),
               finance.fn_ui_value_origin(core.fn_ui_money(v_close, v_acct.currency), CASE WHEN v_printed_file THEN 'file' END, v_pe) || jsonb_build_object('label', 'finance.label.statement_closing')) END;
    IF v_drift <> 0 THEN
        v_card := v_card || jsonb_build_array(
            core.fn_ui_money(v_drift, v_acct.currency) || jsonb_build_object('label', 'finance.label.statement_drift'),
            jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_drift'));
    END IF;
    IF jsonb_array_length(v_to_book) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_matched'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    CASE WHEN m->>'kind' = 'savings_plan' AND NOT (m->>'shares_estimated')::boolean
                         THEN core.fn_ui_tpl('finance.tpl.statement_savings_plan_row_exact', jsonb_build_object('name', m->>'name',
                                  'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                                  'shares', core.fn_ui_num((m->>'shares')::numeric, 8),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         WHEN m->>'kind' = 'savings_plan'
                         THEN core.fn_ui_tpl('finance.tpl.statement_savings_plan_row', jsonb_build_object('name', m->>'name',
                                  'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                                  -- geschaetzte Stueckzahl: Wert genau, Anzeige 2 Stellen (gerundet nur im Renderer)
                                  'shares', jsonb_build_object('kind', 'number', 'value', (m->>'shares')::numeric, 'digits', 2, 'sign', false),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         WHEN m ? 'partner_fee'   -- Pool-Eingang: die Gebuehr bucht das Gegenkonto (Karte = Buchung)
                         THEN core.fn_ui_tpl('finance.tpl.statement_partner_fee_row', jsonb_build_object('name', COALESCE(m->>'label', m->>'name'),
                                  'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                                  'fee', core.fn_ui_money((m->>'partner_fee')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         WHEN m ? 'fee'   -- Auszahlung mit Gebuehr: Transfer und Gebuehr getrennt (Karte = Buchung)
                         THEN core.fn_ui_tpl('finance.tpl.statement_transfer_fee_row', jsonb_build_object('name', COALESCE(m->>'label', m->>'name'),
                                  'amount', core.fn_ui_money((m->>'amount')::numeric + (m->>'fee')::numeric, v_acct.currency),
                                  'fee', core.fn_ui_money((m->>'fee')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         WHEN m->>'learn_mandate' IS NOT NULL OR m->>'learn_iban' IS NOT NULL
                         THEN core.fn_ui_tpl('finance.tpl.statement_matched_row_new', jsonb_build_object('name', m->>'name',
                                  'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         ELSE core.fn_ui_tpl('finance.tpl.statement_matched_row', jsonb_build_object('name', CASE WHEN m->>'kind' LIKE 'interest%' THEN core.fn_ui_tpl('finance.label.interest') ELSE to_jsonb(COALESCE(m->>'label', m->>'name')) END,
                                  'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date(COALESCE(m->>'booked_on', m->>'line_date')::date))) END)
                  ORDER BY (m->>'line_date')::date, m->>'name') FROM jsonb_array_elements(v_to_book) m)
            || finance.fn_card_bill_notes(v_bill->'bills', v_acct.currency) || finance.fn_statement_match_notes(v_to_book, v_acct.currency);
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_to_book) m
               WHERE m->>'kind' <> 'savings_plan' AND abs((m->>'amount')::numeric - (m->>'expected')::numeric) > 0.005) THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_changed'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_changed_row', jsonb_build_object('name', CASE WHEN m->>'kind' = 'interest' THEN core.fn_ui_tpl('finance.label.interest') ELSE to_jsonb(m->>'name') END,
                        'amount', core.fn_ui_money(abs((m->>'amount')::numeric), v_acct.currency),
                        'planned', core.fn_ui_money(abs((m->>'expected')::numeric), v_acct.currency)))) ORDER BY m->>'name')
                FROM jsonb_array_elements(v_to_book) m
                WHERE m->>'kind' <> 'savings_plan' AND abs((m->>'amount')::numeric - (m->>'expected')::numeric) > 0.005);
    END IF;
    IF jsonb_array_length(v_adjust) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_plan_adjust'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_plan_adjust_row', jsonb_build_object('name', a->>'name',
                        'amount', core.fn_ui_money(abs((a->>'amount')::numeric), v_acct.currency),
                        'planned', core.fn_ui_money(abs((a->>'planned')::numeric), v_acct.currency),
                        'date', core.fn_ui_date((a->>'eff_from')::date)))) ORDER BY a->>'name')
                FROM jsonb_array_elements(v_adjust) a);
    END IF;
    v_card := v_card || (v_change->'card_lines');
    IF jsonb_array_length(v_booked) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_booked'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    CASE WHEN m ? 'fee_add'   -- Gebuehr wird in die schon gebuchte Gruppe nachgebucht
                         THEN core.fn_ui_tpl('finance.tpl.statement_transfer_fee_row', jsonb_build_object('name', m->>'name',
                                  'amount', core.fn_ui_money((m->>'expected')::numeric, v_acct.currency),
                                  'fee', core.fn_ui_money((m->>'fee_add')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((m->>'line_date')::date)))
                         WHEN m ? 'link'   -- von Hand eingetragener Kauf, der ab jetzt als Sparplan-Ausfuehrung zaehlt
                         THEN finance.fn_statement_link_text(m, v_acct.currency)
                         ELSE core.fn_ui_tpl('finance.tpl.statement_matched_row', jsonb_build_object('name', m->>'name',
                        'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((m->>'line_date')::date))) END) ORDER BY (m->>'line_date')::date)
                FROM jsonb_array_elements(v_booked) m);
    END IF;
    -- Ob die eigene Bankzeile eines Eintrags von vor dem Dateibeginn davor liegt, zeigt diese Datei nicht. Im Zweifel nicht buchen,
    -- aber sagen, auch wenn dieser Check keine der Zeilen abhakt (Zeilen von heute); darum die Tage aus der ganzen Datei und
    -- die Ueberschrift, die sonst der Block darueber setzt
    v_card := v_card || COALESCE((
        SELECT CASE WHEN jsonb_array_length(v_booked) > 0 THEN '[]'::jsonb
                    ELSE jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_booked')) END
            || jsonb_agg(jsonb_build_object('kind', 'note',
                   'value', CASE WHEN cardinality(n.days) > 1 THEN 'finance.note.statement_trades_before_file'
                                 ELSE 'finance.note.statement_trade_before_file' END,
                   'params', jsonb_build_object('name', n.name, 'booked', core.fn_ui_date(n.booked))
                       || CASE WHEN cardinality(n.days) > 1
                               THEN jsonb_build_object('dates', jsonb_build_object('kind', 'list', 'value',
                                        (SELECT jsonb_agg(core.fn_ui_date(x) ORDER BY x) FROM unnest(n.days) x)))
                               ELSE jsonb_build_object('date', core.fn_ui_date(n.days[1])) END) ORDER BY n.booked, n.name)
        FROM (SELECT COALESCE(h.name, min(r->>'name')) AS name, min(t.transaction_date) AS booked,
                     array_agg(DISTINCT (r->>'date')::date) AS days
              FROM jsonb_array_elements(v_paired) b
              CROSS JOIN LATERAL jsonb_array_elements(NULLIF(b->'doubt_rows', 'null')) d
              JOIN jsonb_array_elements(v_norm->'rows') r ON r->'row_no' = d
              JOIN finance.transactions t ON t.id = (b->>'transaction_id')::int
              JOIN finance.depot_holdings h ON h.id = t.holding_id
              GROUP BY h.id, h.name, t.category) n), '[]'::jsonb);
    -- Unterwegs (Karte = Buchung): Beine, die apply in einen anderen Monat legt (moved_legs: dieses Konto ab
    -- period_end+1; partner_date: das Bein beim Gegenkonto ab dem Tag nach dessen Abgleich)
    IF jsonb_array_length(v_moved) > 0 OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_to_book) m WHERE m ? 'partner_date') THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_in_transit'))
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_in_transit_row', jsonb_build_object('name', x->>'name',
                        'amount', core.fn_ui_money((x->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date(v_pe + 1)))) ORDER BY (x->>'transaction_id')::int)
                FROM jsonb_array_elements(v_moved) x), '[]'::jsonb)
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_in_transit_row', jsonb_build_object('name', COALESCE(m->>'label', m->>'name'),
                        'amount', core.fn_ui_money(-(m->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((m->>'partner_date')::date)))) ORDER BY (m->>'line_idx')::int)
                FROM jsonb_array_elements(v_to_book) m WHERE m ? 'partner_date'), '[]'::jsonb);
    END IF;
    v_card := v_card || finance.fn_statement_missing_card(v_missing, v_ps, v_cut, v_drift, v_acct.currency);
    IF jsonb_array_length(v_blocked || v_pending) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_not_booked'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_matched_row', jsonb_build_object('name', COALESCE(m->>'label', m->>'name'),
                        'amount', core.fn_ui_money((m->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((m->>'line_date')::date)))) ORDER BY (m->>'line_date')::date)
                FROM jsonb_array_elements(v_blocked || v_pending) m);
    END IF;
    -- Sammelbetrag des Gegenkontos: verrechnet (Karte = Buchung) bzw. unklar (Daten statt Vermutung)
    v_card := v_card
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_lump_offset',
                         'params', jsonb_build_object('amount', core.fn_ui_money(abs((m->>'leg')::numeric), v_acct.currency),
                                                      'account', COALESCE(m->>'other_account_label', m->>'label'))) ORDER BY (m->>'line_idx')::int)
                     FROM jsonb_array_elements(v_to_book) m WHERE m ? 'partner_lump'), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_partner_lump_possible',
                         'params', jsonb_build_object('amount', core.fn_ui_money(abs((m->>'amount')::numeric), v_acct.currency),
                                                      'account', COALESCE(m->>'other_account_label', m->>'label'))) ORDER BY (m->>'line_idx')::int)
                     FROM jsonb_array_elements(v_blocked) m WHERE m->>'reason' = 'partner_lump_possible'), '[]'::jsonb)
        -- Startbetrag des Gegenkontos: nur das Bein dieses Kontos gebucht bzw. Dauerauftrag nicht gebucht (Daten statt Vermutung)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_transfer_in_opening',
                         'params', jsonb_build_object('amount', core.fn_ui_money(abs((m->>'amount')::numeric) - COALESCE((m->>'fee')::numeric, 0), v_acct.currency),
                                                      'account', m->>'label')) ORDER BY (m->>'line_idx')::int)
                     FROM jsonb_array_elements(v_to_book) m WHERE m ? 'other_in_opening'), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_partner_in_opening',
                         'params', jsonb_build_object('amount', core.fn_ui_money(abs((m->>'amount')::numeric), v_acct.currency),
                                                      'account', m->>'other_account_label')) ORDER BY (m->>'line_idx')::int)
                     FROM jsonb_array_elements(v_blocked) m WHERE m->>'reason' = 'partner_in_opening'), '[]'::jsonb)
        || finance.fn_statement_exception_notes(jsonb_build_object('blocked', v_blocked, 'share_changes', v_sh_chg) || (v_returned - 'lines'), v_acct.currency);
    IF jsonb_array_length(v_unknown) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_unknown'))
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_matched_row', jsonb_build_object('name', u->>'name',
                        'amount', core.fn_ui_money((u->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((u->>'date')::date)))))
                FROM jsonb_array_elements(v_unknown) u);
    END IF;
    -- Broker-CSV: Wertpapier-Buchungen aus dem Export, nicht buchbare Wertpapier-Zeilen, unbekannte Export-Zeilen
    IF jsonb_array_length(v_trades) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_trades'))
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    CASE WHEN x->>'kind' = 'dividend'
                         THEN core.fn_ui_tpl('finance.tpl.statement_dividend_row', jsonb_build_object('name', x->>'name',
                                  'amount', core.fn_ui_money((x->>'amount')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((x->>'date')::date)))
                         ELSE core.fn_ui_tpl('finance.tpl.statement_trade_row', jsonb_build_object(
                                  'what', CASE x->>'kind' WHEN 'buy' THEN core.fn_ui_tpl('finance.tpl.statement_trade_buy', '{}'::jsonb)
                                                          ELSE core.fn_ui_tpl('finance.tpl.statement_trade_sell', '{}'::jsonb) END,
                                  'name', x->>'name',
                                  'shares', core.fn_ui_num((x->>'shares')::numeric, 8),
                                  'amount', core.fn_ui_money((x->>'amount')::numeric, v_acct.currency),
                                  'date', core.fn_ui_date((x->>'date')::date))) END) ORDER BY (x->>'date')::date, (x->>'line_idx')::int)
                FROM jsonb_array_elements(v_trades) x WHERE x->>'kind' <> 'reward'), '[]'::jsonb)
            -- Ertraege: eine Summenzeile je Muenze (Staking schreibt taeglich/woechentlich, Einzelzeilen fuellten die Karte)
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_trade_reward', jsonb_build_object('name', s.name,
                        'shares', core.fn_ui_num(s.shares, 8), 'count', s.n,
                        'from', core.fn_ui_date(s.d_from), 'to', core.fn_ui_date(s.d_to)))) ORDER BY s.name)
                FROM (SELECT x->>'name' AS name, sum((x->>'shares')::numeric) AS shares, count(*) AS n,
                             min((x->>'date')::date) AS d_from, max((x->>'date')::date) AS d_to
                      FROM jsonb_array_elements(v_trades) x WHERE x->>'kind' = 'reward' GROUP BY x->>'name') s), '[]'::jsonb)
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_trade_tax_row', jsonb_build_object('name', x->>'name',
                        'amount', core.fn_ui_money((x->>'tax')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((x->>'date')::date)))) ORDER BY (x->>'date')::date, (x->>'line_idx')::int)
                FROM jsonb_array_elements(v_trades) x WHERE (x->>'tax')::numeric <> 0), '[]'::jsonb);
    END IF;
    IF jsonb_array_length(v_tblocked) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_trades_blocked'))
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_trade_blocked_row', jsonb_build_object('name', x->>'name',
                        'amount', core.fn_ui_money((x->>'amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((x->>'line_date')::date),
                        'why', finance.fn_statement_trade_reason_text(x->>'reason'))))
                  ORDER BY (x->>'line_date')::date, (x->>'line_idx')::int)
                FROM jsonb_array_elements(v_tblocked) x WHERE x->>'kind' <> 'reward'), '[]'::jsonb)
            -- gesperrte Ertraege wie gebuchte: eine Summe je Muenze und Grund, ohne Euro-Betrag (es gibt keinen)
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    core.fn_ui_tpl('finance.tpl.statement_trade_reward_blocked_row', jsonb_build_object('name', s.name,
                        'shares', core.fn_ui_num(s.shares, 8), 'count', s.n,
                        'why', finance.fn_statement_trade_reason_text(s.reason)))) ORDER BY s.name, s.reason)
                FROM (SELECT x->>'name' AS name, x->>'reason' AS reason, sum((x->>'shares')::numeric) AS shares, count(*) AS n
                      FROM jsonb_array_elements(v_tblocked) x WHERE x->>'kind' = 'reward' GROUP BY 1, 2) s), '[]'::jsonb);
    END IF;
    v_card := v_card || (v_corp->'card');
    IF jsonb_array_length(v_file_unk) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_export_unknown'))
            -- Grund in Laien-Worten, wo der Leser ihn kennt (ein Key je Grund); sonst nur Art und Betrag
            || (SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value',
                    CASE WHEN u->>'reason' IN ('crypto_transfer', 'not_completed', 'foreign_currency')
                    THEN core.fn_ui_tpl('finance.tpl.statement_export_unknown_why_row', jsonb_build_object(
                        'name', COALESCE(u->>'name', u->>'type'), 'type', u->>'type',
                        'date', core.fn_ui_date((u->>'date')::date),
                        'why', CASE u->>'reason'
                                   WHEN 'crypto_transfer' THEN core.fn_ui_tpl('finance.tpl.statement_export_reason_crypto_transfer', '{}'::jsonb)
                                   WHEN 'not_completed' THEN core.fn_ui_tpl('finance.tpl.statement_export_reason_not_completed', '{}'::jsonb)
                                   ELSE core.fn_ui_tpl('finance.tpl.statement_export_reason_foreign_currency', '{}'::jsonb) END))
                    ELSE core.fn_ui_tpl('finance.tpl.statement_export_unknown_row', jsonb_build_object(
                        'name', COALESCE(u->>'name', u->>'type'), 'type', u->>'type',
                        'amount', core.fn_ui_money((u->>'cash_amount')::numeric, v_acct.currency),
                        'date', core.fn_ui_date((u->>'date')::date))) END) ORDER BY (u->>'row_no')::int)
                FROM jsonb_array_elements(v_file_unk) u);
    END IF;
    -- Schlussteil: steht davor ein Block mit Ueberschrift, bekommt er eine eigene, sonst liest ein Laie ihn als Teil davon.
    -- Bewusst neutral ("Alles andere"): der Rest wird mitgebucht, "offen" waere nach dem Bestaetigen falsch.
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_card) c WHERE c->>'kind' = 'heading') THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_other_heading'));
    END IF;
    -- Datei mit gedrucktem Endstand: Zinskorrektur (Zinsen laut Auszug vs. geschaetzt), Kleinbetraege, Skips
    IF v_printed_file AND (v_int_lines <> 0 OR v_int_booked <> 0) THEN
        v_card := v_card || jsonb_build_array(
            core.fn_ui_money(v_int_corr, v_acct.currency, true) || jsonb_build_object('label', 'finance.label.statement_interest_correction'),
            jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl('finance.tpl.statement_interest_correction_row', jsonb_build_object(
                'lines', core.fn_ui_money(v_int_lines, v_acct.currency), 'booked', core.fn_ui_money(v_int_booked, v_acct.currency)))));
    END IF;
    IF jsonb_array_length(v_int_skips) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_interest_skips',
                      'params', jsonb_build_object('count', jsonb_array_length(v_int_skips))));
    END IF;
    IF v_legacy <> 0 THEN
        v_card := v_card || jsonb_build_array(
            core.fn_ui_money(v_legacy, v_acct.currency, true) || jsonb_build_object('label', 'finance.label.statement_legacy_returns'));
    END IF;
    -- Pool-Zeilen ohne Zuordnung (keine, zwei ohne Wahl, mehrere Kandidaten): bleiben im Rest
    IF jsonb_array_length(v_pool_amb) > 0 THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_pool_unassigned',
                      'params', jsonb_build_object('count', jsonb_array_length(v_pool_amb))));
    END IF;
    -- Ein-/Auszahlung ohne Gegenkonto (die Datei nennt keins): ohne Verrechnungskonto bleibt sie im Rest
    IF v_acct.settlement_account_id IS NULL AND EXISTS (
           SELECT 1 FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS o(l, ord)
           WHERE (o.ord)::int IN (SELECT (x)::int FROM jsonb_array_elements_text(v_match->'unmatched') x)
             AND o.l->>'sub_kind' IN ('deposit', 'withdrawal')) THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_no_settlement', 'params', jsonb_build_object('account', v_label)));
    END IF;
    -- Teile des Rests: offene Eingaenge, offene Ausgaenge, noch vorgemerkt (Export-Luecke < 0 bei offenen Abgaengen),
    -- Uebriges = Rest minus diese (nicht gebucht oder nicht erklaerbar). Nur Teile <> 0 und
    -- nur bei mindestens zwei Teilen (sonst ist die Rest-Zeile selbst der eine Teil).
    IF v_file AND NOT v_printed_file AND NOT v_starts_late AND v_export_gap < 0 AND v_out < 0 THEN
        v_rest_pend := v_export_gap;
    END IF;
    SELECT CASE WHEN count(*) >= 2 THEN jsonb_agg(core.fn_ui_money(x.amt, v_acct.currency) || jsonb_build_object('label', x.lbl) ORDER BY x.ord)
                ELSE '[]'::jsonb END
      INTO v_rest_parts
      FROM (VALUES (1, 'finance.label.statement_rest_in', v_in), (2, 'finance.label.statement_rest_out', v_out),
                   (3, 'finance.label.statement_rest_pending', v_rest_pend),
                   (4, 'finance.label.statement_rest_other', v_rest - v_in - v_out - v_rest_pend)) AS x(ord, lbl, amt)
     WHERE abs(x.amt) >= 0.005;
    -- Rest = eine Buchung; die Karte zeigt den Ausgleich vorgemerkter Zahlungen (v_settled) getrennt vom echten Rest
    v_card := v_card
        || CASE WHEN v_settled > 0 THEN jsonb_build_array(core.fn_ui_money(v_settled, v_acct.currency)
               || jsonb_build_object('label', 'finance.label.statement_pending_settled')) ELSE '[]'::jsonb END
        -- Bezeichnung s. v_rest_label; aus mehreren Teilen folgen flache "darin"-Zeilen, die zusammen genau v_rest ergeben
        || CASE WHEN v_settled = 0 OR v_rest <> 0 THEN jsonb_build_array(
               core.fn_ui_money(v_rest, v_acct.currency) || jsonb_build_object('label', v_rest_label)) || v_rest_parts
           ELSE '[]'::jsonb END
        || (v_exp->'card_lines') || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_lump'));
    -- die IBAN, die dieser Auszug dem Konto beibringt, steht sichtbar auf der Karte (Kontrolle durch den Nutzer)
    IF v_learn_no IS NOT NULL THEN
        v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.iban_learned',
                      'params', jsonb_build_object('iban', v_learn_no)));
    END IF;
    -- IBAN-Lernen: je gelerntem Konto eine Notiz (Kontrolle durch den Nutzer), je unklarer IBAN ein Hinweis
    v_card := v_card
        || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.iban_learned_other',
                         'params', jsonb_build_object('iban', x->>'account_number', 'account', x->>'account_label'))
                         ORDER BY (x->>'account_id')::int)
                     FROM jsonb_array_elements(v_learn_accts) x), '[]'::jsonb)
        || COALESCE((SELECT jsonb_agg(CASE WHEN (x->>'conflict')::boolean
                         THEN jsonb_build_object('kind', 'note', 'value', 'finance.note.iban_learn_conflict',
                                  'params', jsonb_build_object('iban', x->>'account_number',
                                                'account', (SELECT string_agg(c->>'label', ', ' ORDER BY c->>'name') FROM jsonb_array_elements(x->'candidates') c)))
                         ELSE jsonb_build_object('kind', 'note', 'value', 'finance.note.iban_learn_ambiguous',
                                  'params', jsonb_build_object('iban', x->>'account_number',
                                                'accounts', (SELECT string_agg(c->>'label', ', ' ORDER BY c->>'name') FROM jsonb_array_elements(x->'candidates') c))) END
                         ORDER BY x->>'account_number')
                     FROM jsonb_array_elements(v_learn_amb) x), '[]'::jsonb);
    -- Versicherungen ohne Beitrag (haushaltsweit): der Auszug zeigt ihn oft. Bucht nichts -> nicht im fingerprint.
    v_card := v_card
        || COALESCE((SELECT jsonb_build_array(jsonb_build_object('kind', 'note',
                         'value', 'finance.note.statement_insurance_premium_missing',
                         'params', jsonb_build_object('names', string_agg(i.name, ', ' ORDER BY i.name))))
                     FROM finance.active_insurances i WHERE i.recurring_payment_id IS NULL
                     HAVING count(*) > 0), '[]'::jsonb);
    -- Beginnt die Datei zu spaet, nennt schon die Warnung die Luecke; was darueber hinaus offen ist, steht eigens da
    v_card := finance.fn_statement_card_focus(v_card, jsonb_build_object('currency', v_acct.currency, 'matched', v_to_book, 'trades', v_trades,
        'rest', round(v_lump, 2), 'on_the_way', round(v_on_way, 2), 'open', round(v_open_diff - CASE WHEN v_starts_late THEN v_export_gap ELSE 0 END, 2),
        'after', CASE WHEN v_moved = '[]'::jsonb AND (SELECT balance FROM finance.account_balances WHERE account_id = v_acct.id) - v_s_end = v_redate_sum THEN v_after ELSE 0 END, 'owner', v_owner, 'balance', CASE WHEN v_file AND NOT v_printed_file AND v_after = 0 THEN core.fn_ui_money(v_owner, v_acct.currency) ELSE core.fn_ui_tpl('finance.tpl.statement_balance_on', jsonb_build_object('amount', core.fn_ui_money(v_close, v_acct.currency), 'date', core.fn_ui_date(v_pe))) END));

    v_fp := md5(regexp_replace(jsonb_build_object('a', v_acct.id, 'c', v_cut, 'd', v_drift, 's', v_s_end, 'l', v_lump,   -- *label faellt vor dem Hash weg: neues Zeichen = gleiche Lage
                  'b', (SELECT jsonb_agg(jsonb_build_array(m->>'kind', m->>'recurring_payment_id', m->>'due_date',
                               m->>'interest_period_end', m->>'line_idx', m->>'amount', m->>'other_account_id', m->>'partner_date',
                               m->'partner_lump', m->'other_in_opening', m->'shares', m->'price_per_share'))
                        FROM jsonb_array_elements(v_to_book) m),
                  'u', (SELECT jsonb_agg(m->'partner_lump') FROM jsonb_array_elements(v_blocked) m WHERE m ? 'partner_lump'),
                  'o', v_moved, 'z', jsonb_build_array(v_int_corr, v_legacy, v_int_skips),
                  'f', (SELECT jsonb_agg(COALESCE(m->'fee', m->'fee_add', m->'partner_fee')) FROM jsonb_array_elements(v_to_book || v_booked) m
                        WHERE m ? 'fee' OR m ? 'fee_add' OR m ? 'partner_fee'),
                  'q', v_pool_amb, 'e', v_exp - 'card_lines', 'e1', v_oo_thr,
                  'p', v_adjust, 'k', v_learn, 'n', v_learn_no, 'n2', v_learn_accts, 'n3', v_learn_amb,
                  'm', v_missing, 'g', v_returned - 'lines', 'h', v_sh_chg, 't', v_trades, 'w', v_corp->'actions', 'x', v_tblocked,
                  'r', (SELECT jsonb_agg(jsonb_build_array(b->>'transaction_id', b->>'line_date', b->'link', b->'recurring_payment_id', b->'due_date'))
                        FROM jsonb_array_elements(v_booked) b WHERE (b->>'tx_date')::date > v_pe OR b ? 'link'))::text, '"[a-z_]*label": "(\\.|[^"\\])*"', '', 'g'));

    RETURN jsonb_build_object('ok', true,
        'account_id', v_acct.id, 'account_name', v_acct.name, 'account_label', v_label, 'currency', v_acct.currency,
        'period_start', v_ps, 'period_end', v_pe, 'opening_balance', v_open, 'closing_balance', v_close,
        'cut', v_cut, 'stmt_at_cut', v_stmt_cut, 'drift', v_drift, 'gap', v_gap,
        'matched', v_to_book, 'already_booked', v_booked, 'blocked', v_blocked, 'savings_plan_pending', v_pending,
        'moved_legs', v_moved,
        'missing', v_missing, 'unknown_mandates', v_unknown, 'plan_adjustments', v_adjust, 'plan_suggestions', v_change->'suggestions', 'learn', v_learn,
        'learned_account_number', v_learn_no,
        'learned_accounts', v_learn_accts, 'iban_ambiguous', v_learn_amb,
        'line_count', jsonb_array_length(v_lines),
        'matched_count', jsonb_array_length(v_to_book) + jsonb_array_length(v_booked),
        'unmatched_out', v_out, 'unmatched_in', v_in, 'oneoff_out', v_oneoff, 'oneoff_threshold', v_oo_thr,
        'lump', v_lump, 'pending_settled', v_settled, 'rest_other', v_rest_other, 'rest_unexplained', v_unexplained,
        'rest_kind', replace(split_part(v_rest_label, '.', 3), 'statement_', ''),
        'difference_candidates', v_candidates,
        'export_gap', CASE WHEN v_file AND NOT v_printed_file THEN v_export_gap END,
        'card_lines', v_card, 'fingerprint', v_fp,
        'source', CASE WHEN v_file THEN 'file' ELSE 'printed' END,
        'balance_source', CASE WHEN v_file AND NOT v_printed_file THEN 'owner' ELSE 'printed' END,
        'interest_correction', v_int_corr, 'interest_lines', v_int_lines, 'interest_booked', v_int_booked,
        'interest_skips', v_int_skips, 'legacy_returns', v_legacy, 'legacy_return_label', v_legacy_label,
        'pool_unassigned', jsonb_array_length(v_pool_amb)) || jsonb_build_object('open_difference', round(v_open_diff, 2), 'on_the_way', round(v_on_way, 2), 'share_changes', v_sh_chg, 'returned', v_returned->'returned', 'keep_open', v_keep, 'kept_open', v_kept, 'card_bills', v_bill->'bills', 'returned_earlier', v_returned->'earlier', 'expenses', v_exp->'expenses', 'expense_threshold', v_exp->'threshold', 'value_origin', CASE WHEN NOT v_file THEN 'statement' WHEN v_printed_file THEN 'file' WHEN p ? 'user_message' THEN 'message' END)
        || CASE WHEN v_file THEN jsonb_build_object(
               'owner_balance', v_owner, 'after_period', v_after, 'file_from', v_export_from,
               'trades', v_trades, 'corporate', v_corp->'actions', 'trades_blocked', v_tblocked, 'export_unknown', v_file_unk,
               'late_count', (SELECT count(*) FROM jsonb_array_elements(v_lines) l WHERE (l->>'late')::boolean),
               'seen_refs', (SELECT COALESCE(jsonb_agg(DISTINCT l->>'ext_ref'), '[]'::jsonb)
                             -- ein noch offener Vorgang (not_completed) gilt nie als gesehen: kommt er spaeter abgeschlossen
                             -- mit derselben Kennung, zaehlt er als spaete Zeile statt still zu fehlen
                             FROM jsonb_array_elements(v_lines) l WHERE l->>'ext_ref' IS NOT NULL
                               AND l->>'reason' IS DISTINCT FROM 'not_completed'))
           ELSE '{}'::jsonb END;
END;
$$;
