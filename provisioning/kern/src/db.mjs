// db.mjs: PostgreSQL-Zugang des Kerns. Jede Abfrage ruft eine fn_* mit einem jsonb-Parameter (DB ist das Gesetz).
// Durchstich: eine Verbindung als Test-Superuser. Im Ausbau je Paket ein Pool unter <pkg>_rw bzw. <pkg>_ro.
import pg from 'pg';

export function makeDb(config) {
  const pool = new pg.Pool(config);
  return {
    // Erste Zeile oder null. Objekte in params gehen als jsonb-Text (der Treiber serialisiert sie).
    async one(sql, params = []) {
      const res = await pool.query(sql, params);
      return res.rows[0] ?? null;
    },
    end: () => pool.end(),
  };
}
