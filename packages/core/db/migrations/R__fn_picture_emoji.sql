-- ============================================================
-- core.fn_picture_emoji() (READ, IMMUTABLE) — Zeichen, fuer die der Bild-Maler ein Bild mitliefert
--   GENERIERT von scripts/dev/build_card_renderer.ps1 aus packages/core/build/cards/emoji.txt, nie hand-editieren.
--   Waechter: jedes Zeichen jeder <pkg>.fn_*_emoji_choices()/fn_*_symbol_choices() steht hier (sonst fehlte es im Bild).
--   RUECKGABE: text[] (Schreibweise wie emoji.txt, mit VS16 wo die Datei es traegt)
--   Tests: tests/db/core/test_fn_picture_emoji.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_picture_emoji()
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['⚖️','❤️','🌟','🌱','🌴','🍀','🎁','🎓','🎯','🏛️','🏠','🏡','🏢','🏦','🐷','🐾','👛','👶','💎','💰','💳','💶','💸','💼','📈','📊','📜','🔒','🔧','🔹','🚗','🛋️','🛒','🛟','🛡️','🤝','🤲','🧾','🩹','🩺']::text[];
$$;
