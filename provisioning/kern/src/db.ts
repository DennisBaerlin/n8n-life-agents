// PostgreSQL-Zugang des Kerns. Je Rolle ein eigener Pool mit eigener Anmeldung, nie SET ROLE: core.fn_is_free_sql_session erkennt die
// Frei-SQL-Sitzung an session_user. Geschrieben wird nur über fn_*(jsonb) (Queryable.fn).
import pg from 'pg';
import { KernError } from './types.ts';
import type { Db, DbRole, FnName, Json, JsonObject, Log, Queryable } from './types.ts';

export interface DbConfig {
  host: string; port: number; database: string; user: string; password?: string; timeZone: string;
  // Fehlt das Passwort, ist hasRole(role) false.
  rolePassword(role: string): string | undefined;
  // Nur Tests: Rolle ohne Passwort erlaubt.
  trust?: boolean;
}

const HOST_CONNECTIONS = 10;
const ROLE_CONNECTIONS = 4;
const FREE_SQL_ROWS = 200;
const FN_NAME = /^[a-z_]+\.fn_[a-z0-9_]+$/;
const ROLE_NAME = /^(host|[a-z][a-z0-9_]*_r[ow])$/;

// Beträge, große Zahlen, Datum und Zeit bleiben der Text der Datenbank: Number verlöre Nachkommastellen, Date verschöbe die Zeitzone.
const { builtins } = pg.types;
const AS_TEXT = new Set<number>([builtins.INT8, builtins.NUMERIC, builtins.DATE, builtins.TIME, builtins.TIMETZ, builtins.TIMESTAMP, builtins.TIMESTAMPTZ, builtins.INTERVAL]);
// Die Array-Typen dazu: int8[], numeric[], date[], timestamp[], timestamptz[], interval[]. Gelesen wie text[] (1009).
const AS_TEXT_ARRAY = new Set<number>([1016, 1231, 1182, 1115, 1185, 1187]);
const TEXT_ARRAY = 1009;
const types: pg.CustomTypesConfig = {
  getTypeParser: ((oid: number, format?: 'text' | 'binary') => {
    if (AS_TEXT.has(oid)) return (value: string) => value;
    return pg.types.getTypeParser(AS_TEXT_ARRAY.has(oid) ? TEXT_ARRAY : oid, format as 'text');
  }) as typeof pg.types.getTypeParser,
};

// Nur der SQLSTATE verlässt diese Datei: detail und message der Datenbank enthalten die abgelehnte Zeile im Klartext.
function dbError(err: unknown): KernError {
  if (err instanceof KernError) return err;
  const code = err instanceof pg.DatabaseError && err.code ? `db_${err.code.toLowerCase()}` : 'db_unreachable';
  return new KernError('db', code, { cause: err });
}

export function makeDb(config: DbConfig, log: Log): Db {
  if (!/^[A-Za-z0-9_+/-]+$/.test(config.timeZone)) throw new KernError('config', 'invalid_household_timezone');
  const pools = new Map<string, pg.Pool>();
  let closing: Promise<void> | null = null;

  const hasRole = (role: DbRole): boolean =>
    ROLE_NAME.test(role) && (role === 'host' || config.trust === true || config.rolePassword(role) !== undefined);

  function fail(role: string, err: unknown): KernError {
    const e = dbError(err);
    if (e !== err) log('db_error', { role, code: e.code });
    return e;
  }

  function pool(role: DbRole): pg.Pool {
    if (closing) throw new KernError('db', 'db_closed');
    if (!hasRole(role)) throw new KernError('definition', 'role_missing');
    let p = pools.get(role);
    if (!p) {
      const host = role === 'host';
      p = new pg.Pool({
        host: config.host, port: config.port, database: config.database,
        user: host ? config.user : role,
        password: host ? config.password : config.rolePassword(role),
        max: host ? HOST_CONNECTIONS : ROLE_CONNECTIONS,
        application_name: 'kern', options: `-c TimeZone=${config.timeZone}`,
        connectionTimeoutMillis: 10_000, keepAlive: true, types,
      });
      // Eine ruhende Verbindung, die abreißt, meldet sich hier; ohne Empfänger endete der Prozess.
      p.on('error', (err) => { fail(role, err); });
      pools.set(role, p);
    }
    return p;
  }

  type Run = (sql: string, params: readonly unknown[]) => Promise<pg.QueryResult>;
  function queryable(role: DbRole, run: Run): Queryable {
    async function many<T extends object>(sql: string, params: readonly unknown[] = []): Promise<T[]> {
      try {
        return (await run(sql, params)).rows as T[];
      } catch (err) { throw fail(role, err); }
    }
    return {
      many,
      one: async <T extends object>(sql: string, params?: readonly unknown[]) => (await many<T>(sql, params))[0] ?? null,
      async fn<T>(name: FnName, params: JsonObject): Promise<T> {
        if (!FN_NAME.test(name)) throw new KernError('definition', 'fn_name_invalid');
        const [row] = await many<{ r: T }>(`SELECT ${name}($1::jsonb) AS r`, [JSON.stringify(params)]);
        return row!.r;
      },
    };
  }

  // Verbindung für mehrere Anweisungen. Ohne eigenen Empfänger beendete ein Abriss während der Arbeit den Prozess; den Fehler selbst
  // meldet die nächste Anweisung.
  // discard: die Verbindung wird danach in jedem Fall geschlossen.
  async function withClient<T>(role: DbRole, discard: boolean, work: (c: pg.PoolClient) => Promise<T>): Promise<T> {
    let client: pg.PoolClient;
    try { client = await pool(role).connect(); } catch (err) { throw fail(role, err); }
    const ignore = () => {};
    client.on('error', ignore);
    let usable = true;
    try {
      return await work(client);
    } catch (err) {
      try { await client.query('ROLLBACK'); } catch { usable = false; }
      throw err;
    } finally {
      client.off('error', ignore);
      client.release(discard || !usable);
    }
  }

  return {
    hasRole,
    as: (role) => queryable(role, (sql, params) => pool(role).query(sql, params as unknown[])),
    tx: (role, work) => withClient(role, false, async (client) => {
      const q = queryable(role, (sql, params) => client.query(sql, params as unknown[]));
      await q.many('BEGIN');
      const value = await work(q);
      let end: pg.QueryResult;
      try { end = await client.query('COMMIT'); } catch (err) { throw fail(role, err); }
      // Hat work einen Datenbank-Fehler verschluckt, macht PostgreSQL aus COMMIT ein ROLLBACK, ohne einen Fehler zu melden.
      if (end.command !== 'COMMIT') throw new KernError('db', 'db_25p02');
      return value;
    }),
    freeSql: (role, sql, opts = {}) => {
      const maxRows = opts.maxRows ?? FREE_SQL_ROWS;
      if (!/^[a-z][a-z0-9_]*_ro$/.test(role)) return Promise.reject(new KernError('definition', 'role_not_readonly'));
      if (!Number.isInteger(maxRows) || maxRows < 1) return Promise.reject(new KernError('definition', 'max_rows_invalid'));
      // Verworfen, weil ein set_config aus Modell-Hand sonst an der Verbindung hängen bliebe.
      return withClient(role, true, async (client) => {
        try {
          await client.query('BEGIN READ ONLY');
          // Cursor im erweiterten Protokoll: PostgreSQL nimmt nur genau eine lesende Anweisung an, und FETCH holt nie das ganze Ergebnis.
          await client.query({ text: `DECLARE kern_free NO SCROLL CURSOR FOR ${sql}`, queryMode: 'extended' } as pg.QueryConfig);
          const { rows } = await client.query(`FETCH ${maxRows + 1} FROM kern_free`);
          return rows.slice(0, maxRows) as Json[];
        } catch (err) { throw fail(role, err); }
      });
    },
    async ping() { await queryable('host', (sql, params) => pool('host').query(sql, params as unknown[])).many('SELECT 1'); },
    close() {
      closing ??= Promise.all([...pools.values()].map((p) => p.end())).then(() => {});
      return closing;
    },
  };
}
