-- ============================================================
-- finance.fn_bank_initials(p_bank text) (READ, IMMUTABLE) — Bank-Kuerzel auf der Konto-Kachel der Mini-App
--   Zwei oder mehr tragende Woerter (finance.fn_bank_words) -> je erster Buchstabe der ersten zwei; ein Wort bis drei
--   Zeichen -> ganz (NWB, K24); ein laengeres Wort -> die ersten zwei. Immer gross, hoechstens drei Zeichen. Bei
--   Kredit-Konten ist die Bank der Kreditgeber, auch eine Person. Der Chat zeigt kein Kuerzel (Text kann nichts
--   ueberlagern). plpgsql, weil fn_bank_words erst weiter unten in dieser Datei entsteht.
--   RUECKGABE: text oder NULL (keine Bank, nur Rechtsform)
--   Tests: tests/db/finance/test_fn_bank_initials.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_initials(p_bank text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    w text[] := finance.fn_bank_words(p_bank);
BEGIN
    RETURN CASE WHEN cardinality(w) >= 2 THEN upper(left(w[1], 1) || left(w[2], 1))
                WHEN cardinality(w) = 1 AND char_length(w[1]) <= 3 THEN upper(w[1])
                WHEN cardinality(w) = 1 THEN upper(left(w[1], 2)) END;
END;
$$;

-- ============================================================
-- finance.fn_bank_words(p_bank text) (READ, IMMUTABLE) — tragende Woerter eines Banknamens
--   Trenner Leerraum und Bindestrich; Satzzeichen fallen aus dem Wort, Rechtsform-Woerter (AG, SE, eG, GmbH, KG, KGaA,
--   N.V., S.A., Co., und, &) ganz weg. Grundlage des Kuerzels und der Pruefung „Kontoname nennt die Bank schon"
--   (finance.fn_app_account_value).
--   RUECKGABE: text[] in Reihenfolge, leer bei NULL/leer/nur Rechtsform
--   Tests: tests/db/finance/test_fn_bank_initials.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_words(p_bank text)
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(array_agg(x.w ORDER BY x.o), '{}'::text[])
      FROM (SELECT regexp_replace(t.w, '[^[:alnum:]]', '', 'g') AS w, t.o
              FROM regexp_split_to_table(COALESCE(p_bank, ''), '[[:space:]-]+') WITH ORDINALITY AS t(w, o)) x
     WHERE x.w <> '' AND lower(x.w) NOT IN ('ag', 'se', 'eg', 'gmbh', 'kg', 'kgaa', 'nv', 'sa', 'co', 'und');
$$;
