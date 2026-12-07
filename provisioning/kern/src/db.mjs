// db.mjs: PostgreSQL-Zugang des Kerns. Geschrieben wird über fn_* (DB ist das Gesetz); einzige Ausnahme ist das
// Gedächtnis (agent.mjs), das wie der n8n-Knoten Postgres Chat Memory direkt in dessen Tabelle schreibt.
// Je Rolle eine eigene Anmeldung, nie SET ROLE: core.fn_is_free_sql_session erkennt die Frei-SQL-Sitzung an session_user,
// und daran hängt, dass postgres_select keine persönlichen Daten lesen kann.
import pg from 'pg';

// config = Haupt-Zugang (wie die n8n-Credential "Postgres account"); roleConfig(role) = Anmeldung einer engen Rolle (<pkg>_ro, context_ro).
export function makeDb(config, roleConfig = (role) => ({ ...config, user: role, password: undefined })) {
  const pools = new Map([['', new pg.Pool(config)]]);
  function pool(role) {
    const key = role || '';
    if (!pools.has(key)) {
      if (!/^[a-z][a-z0-9_]*$/.test(key)) throw new Error('invalid role');
      pools.set(key, new pg.Pool({ ...roleConfig(key), max: 2 }));
    }
    return pools.get(key);
  }
  // Ohne Parameter nutzt der Treiber das einfache Protokoll: mehrere Anweisungen liefern mehrere Ergebnisse, es zählt das letzte.
  // discard: eigene Verbindung, die danach geschlossen wird. Für SQL, das das Modell schreibt (Frei-SQL): ein BEGIN ohne
  // Ende oder ein SET bliebe sonst an der Verbindung hängen und träfe die Gate-Abfragen des nächsten Laufs.
  async function many(sql, params = [], role = null, { discard = false } = {}) {
    if (!discard) {
      const res = await pool(role).query(sql, params);
      return (Array.isArray(res) ? res[res.length - 1] : res).rows || [];
    }
    const client = await pool(role).connect();
    try {
      const res = await client.query(sql, params);
      return (Array.isArray(res) ? res[res.length - 1] : res).rows || [];
    } finally { client.release(true); }
  }
  return {
    many,
    // Erste Zeile oder null. Objekte in params gehen als jsonb-Text (der Treiber serialisiert sie).
    one: async (sql, params = [], role = null) => (await many(sql, params, role))[0] ?? null,
    end: () => Promise.all([...pools.values()].map((p) => p.end())),
  };
}
