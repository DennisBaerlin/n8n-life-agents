-- ============================================================
-- fn_subscription_words (READ, IMMUTABLE — Wortlisten des Abo-Ueberblicks: Gebuehren-Wort und Pflicht-Ausgabe)
-- finance.fn_fee_word(p_name text) (READ, IMMUTABLE) — traegt der Name einer Zahlung ein Gebuehren-Wort?
--   Abo-Ueberblick (finance.fn_subscription_overview): Kette mit Gebuehren-Wort = Zeile unter „Gebuehren“, nie unter „Abos“.
--   Woerter (Gross/Klein egal, am Wortanfang): Kontofuehrung, Kontopreis, Kontomodell, Grundpreis, Kartenentgelt,
--   Kartengebuehr, Jahresgebuehr, Jahrespreis Karte, Depotentgelt, Verwahrentgelt, Entgelt.
--   RUECKGABE: boolean (NULL-Name -> false)
-- finance.fn_subscription_excluded(p_name text) (READ, IMMUTABLE) — Pflicht-Ausgabe, die nie als Abo oder Gebuehr zaehlt
--   Woerter am Wortanfang: Miete, Nebenkosten, Hausgeld, Strom, Wasser, Heizung, Kita, Schule, Rundfunk, Finanzamt, Steuer,
--   Unterhalt; als ganzes Wort: Gas, Hort (sonst traefe „Gastro-Abo“ oder „Hortensien-Abo“); „versicherung“ auch mitten im Wort
--   (Hausratversicherung): eine nur als Dauerauftrag erfasste Versicherung ist kein Abo.
--   RUECKGABE: boolean (NULL-Name -> false)
--   Wortgrenze von Hand ([^a-zäöüß]): \m/\M von PostgreSQL behandeln Umlaute je nach Locale nicht als Buchstaben.
--   Tests: tests/db/finance/test_fn_subscription_words.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_fee_word(p_name text)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(lower(p_name) ~ ('(^|[^a-zäöüß])(kontoführung|kontopreis|kontomodell|grundpreis|kartenentgelt|kartengebühr'
                                     || '|jahresgebühr|jahrespreis karte|depotentgelt|verwahrentgelt|entgelt)'), false);
$$;
REVOKE ALL ON FUNCTION finance.fn_fee_word(text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_subscription_excluded(p_name text)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(lower(p_name) ~ ('(^|[^a-zäöüß])(miete|nebenkosten|hausgeld|strom|wasser|heizung|kita|schule|rundfunk'
                                     || '|finanzamt|steuer|unterhalt|(gas|hort)([^a-zäöüß]|$))') OR lower(p_name) LIKE '%versicherung%', false);
$$;
REVOKE ALL ON FUNCTION finance.fn_subscription_excluded(text) FROM public;
