-- ============================================================
-- fn_notify_commit (WRITE)
--   Schreibt einen beanspruchten Merker (p_source, p_key) nach erfolgreichem Senden fest. Rueckgabe: void.
--   p_ttl NULL = fuer immer (bis fn_notify_resolve/_reconcile); sonst meldet derselbe Merker nach dieser Zeit wieder.
--   Claim mit Frist (core.fn_should_notify ... '30 minutes') -> Senden -> diese fn ersetzt die Frist, der Schritt ist erledigt.
--   Scheitert das Senden, setzt core.fn_notify_resolve zurueck; stirbt der Lauf dazwischen, laeuft die Frist aus. Nur state='fired'.
--   SECURITY DEFINER (Muster core.fn_notify_resolve); Aufrufer laufen unter der Core-Host-Cred, kein Grant an Paket-Rollen.
--   Tests: tests/db/core/test_fn_notify_commit.sql
-- ============================================================
DROP FUNCTION IF EXISTS core.fn_notify_commit(text, text);   -- Signaturwechsel (p_ttl), sonst zwei Ueberladungen
CREATE OR REPLACE FUNCTION core.fn_notify_commit(p_source text, p_key text, p_ttl interval DEFAULT NULL)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    UPDATE core.notification_state
    SET expires_at = now() + p_ttl, updated_at = now()
    WHERE source = p_source AND key = p_key AND state = 'fired';
$$;

REVOKE ALL ON FUNCTION core.fn_notify_commit(text, text, interval) FROM public;
