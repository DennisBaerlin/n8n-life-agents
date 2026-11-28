-- ============================================================
-- fn_update_cmp (READ-ONLY, IMMUTABLE)
--   Vergleich Update-Ziel gegen installierte Version fuer Release-Karte und Runner. Das Ziel muss ein stabiles Tag sein
--   (Karten und Auftraege nennen nie ein Vorab-Tag, CHECK in core.update_requests); installiert darf zusaetzlich ein
--   Vorab-Tag sein. Gleiche Basis: das stabile Ziel liegt ueber dem Vorab-Stand (SemVer §11). Zwei Vorab-Tags vergleicht
--   die DB nie; das tut nur release_cmp auf dem Host. Stabil gegen stabil = core.fn_semver_cmp.
--   Eingabe: target text, installed text.
--   Rueckgabe: 1 (Ziel neuer) | 0 (gleich) | -1 (Ziel aelter) | NULL (Ziel nicht stabil oder installiert ohne Nummer).
--   plpgsql: ruft das in derselben Datei spaeter angelegte core.fn_version_base (erst zur Laufzeit gebunden).
--   Tests: tests/db/core/test_fn_update_cmp.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_update_cmp(target text, installed text)
RETURNS integer
LANGUAGE plpgsql
IMMUTABLE PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    vt int[] := (regexp_match(target, '^v([0-9]{1,6})\.([0-9]{1,6})\.([0-9]{1,6})$'))::int[];
    vi int[] := core.fn_version_base(installed);
BEGIN
    IF vt IS NULL OR vi IS NULL THEN RETURN NULL; END IF;
    IF vt > vi THEN RETURN 1; END IF;
    IF vt < vi THEN RETURN -1; END IF;
    RETURN CASE WHEN installed ~ '^v[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}$' THEN 0 ELSE 1 END;
END;
$$;

-- ============================================================
-- fn_version_base (READ-ONLY, IMMUTABLE)
--   Basis vX.Y.Z eines stabilen Tags oder eines Vorab-Tags vX.Y.Z-<vorab> (gleiche Form wie is_prerelease_tag in
--   provisioning/lib/common.sh) als int[3]; NULL fuer alles andere ('dev', 'dev-<rev>', leer, NULL).
--   Eingabe: t text.
--   Rueckgabe: int[] | NULL.
--   Tests: tests/db/core/test_fn_update_cmp.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_version_base(t text)
RETURNS int[]
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (m[1:3])::int[]
      FROM (SELECT regexp_match(t, '^v([0-9]{1,6})\.([0-9]{1,6})\.([0-9]{1,6})(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?$') AS m) x;
$$;
