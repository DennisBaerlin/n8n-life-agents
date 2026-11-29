-- ============================================================
-- core.fn_list_parts(VARIADIC p jsonb[]) (READ, IMMUTABLE) — Bausteine einer Listen-Karte v1 (§3.13)
--   Teile einer Zeile (Einzelheiten) ohne die NULL-Teile, als jsonb-Array; leer -> NULL (der Renderer zeigt dann nichts).
--   RUECKGABE: jsonb-Array | NULL
--   Tests: tests/db/finance/test_fn_list_card_insurances.sql (ueber die Listen-fns)
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_list_parts(VARIADIC p jsonb[])
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_agg(x ORDER BY o) FROM unnest(p) WITH ORDINALITY AS u(x, o)
     WHERE x IS NOT NULL AND x <> 'null'::jsonb
$$;

-- ============================================================
-- core.fn_list_group(p_key, p_label, p_rows, p_sum, p_sum_note, p_kid) (READ, IMMUTABLE) — eine Gruppe der Listen-Karte
--   count = Zahl der Zeilen (der Verteiler kuerzt die Zeilen, count bleibt). Ohne Zeilen -> NULL (Gruppe entfaellt).
--   RUECKGABE: {key, label, sum, sum_note, count, kid, rows} | NULL
--   Tests: tests/db/finance/test_fn_list_card_*.sql (ueber die Listen-fns)
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_list_group(p_key text, p_label jsonb, p_rows jsonb, p_sum jsonb DEFAULT NULL,
                                              p_sum_note jsonb DEFAULT NULL, p_kid boolean DEFAULT FALSE)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN COALESCE(jsonb_array_length(p_rows), 0) = 0 THEN NULL
           ELSE jsonb_build_object('key', p_key, 'label', p_label, 'sum', p_sum, 'sum_note', p_sum_note,
                                   'count', jsonb_array_length(p_rows), 'kid', p_kid, 'rows', p_rows) END
$$;

-- ============================================================
-- core.fn_list_count(p_one text, p_other text, p_n int) (READ, STABLE) — Anzahl mit Wort („1 Konto“, „5 Konten“)
--   Der Katalog kennt keine Plural-Regeln (§3.11): p_one fuer genau 1, sonst p_other (beide als volle Key-Literale, damit
--   locale_lint sie findet).
--   RUECKGABE: tpl {n}
--   Tests: tests/db/finance/test_fn_list_card_accounts.sql (ueber die Listen-fns)
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_list_count(p_one text, p_other text, p_n int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$   -- plpgsql: fn_ui_* liegen alphabetisch spaeter (late-bound)
BEGIN
    RETURN core.fn_ui_tpl(CASE WHEN p_n = 1 THEN p_one ELSE p_other END, jsonb_build_object('n', core.fn_ui_num(p_n)));
END;
$$;

-- ============================================================
-- core.fn_list_card_result(p_count, p_gaps, p_title, p_headline, p_note, p_groups, p_sum, p_sum_note) (READ) — Huelle v1
--   groups ohne NULL (leere Gruppen), Gruppen-Ueberschrift nur bei mehr als einer Gruppe (sonst label NULL; eine
--   einzige Kinder-Gruppe behaelt „Kinder“),
--   p_note und p_sum_note mit Kinder-Gruppe als „… (ohne Kinder)“ (core.list.without_kids), stamp = heute (Haushalts-Zeitzone).
--   p_sum (Geld) + p_sum_note (tpl, beginnt mit „zusammen“) = die Kopf-Summe getrennt vom Satz p_note, fuer die grosse
--   Zahl der Bild-Karte (die Vorlage enthaelt kein Wort und schneidet keine Zahl aus einem Satz); ohne p_sum beide NULL.
--   gaps bekommt total = Summe der Luecken-Zaehler.
--   RUECKGABE: {ok:true, v:1, count, gaps{..., total}, card:{title, headline, headline_note, sum, sum_note, groups, more:null, stamp}}
--   Tests: tests/db/finance/test_fn_list_card_*.sql (ueber die Listen-fns)
-- ============================================================
-- Signatur um p_sum/p_sum_note erweitert: die alte Fassung faellt, sonst bliebe sie als Ueberladung stehen.
DROP FUNCTION IF EXISTS core.fn_list_card_result(int, jsonb, jsonb, jsonb, jsonb, jsonb[]);
CREATE OR REPLACE FUNCTION core.fn_list_card_result(p_count int, p_gaps jsonb, p_title jsonb, p_headline jsonb,
                                                    p_note jsonb, p_groups jsonb[],
                                                    p_sum jsonb DEFAULT NULL, p_sum_note jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_groups jsonb := COALESCE((SELECT jsonb_agg(g ORDER BY o) FROM unnest(p_groups) WITH ORDINALITY AS u(g, o)
                                 WHERE g IS NOT NULL), '[]'::jsonb);
    v_kids   boolean := EXISTS (SELECT 1 FROM jsonb_array_elements(v_groups) g WHERE (g->>'kid')::boolean);
BEGIN
    IF jsonb_array_length(v_groups) = 1 AND NOT v_kids THEN
        v_groups := jsonb_set(v_groups, '{0,label}', 'null'::jsonb);
    END IF;
    RETURN jsonb_build_object('ok', true, 'v', 1, 'count', p_count,
        'gaps', COALESCE(p_gaps, '{}'::jsonb) || jsonb_build_object('total',
                    COALESCE((SELECT sum(value::int) FROM jsonb_each_text(COALESCE(p_gaps, '{}'::jsonb))), 0)),
        'card', jsonb_build_object(
            'title', p_title, 'headline', p_headline,
            'headline_note', CASE WHEN p_note IS NULL THEN NULL
                                  WHEN v_kids THEN core.fn_ui_tpl('core.list.without_kids', jsonb_build_object('note', p_note))
                                  ELSE p_note END,
            'sum', p_sum,
            'sum_note', CASE WHEN p_sum IS NULL OR p_sum_note IS NULL THEN NULL
                             WHEN v_kids THEN core.fn_ui_tpl('core.list.without_kids', jsonb_build_object('note', p_sum_note))
                             ELSE p_sum_note END,
            'groups', v_groups, 'more', NULL, 'stamp', core.fn_ui_date(core.fn_today())));
END;
$$;
