import { postgresSelect } from '../lib/postgres_select.ts';

// guide und monitor setzen beim Binden je eine eigene Beschreibung.
export default postgresSelect({
  role: 'core_ro',
  description: 'Run read-only SELECT queries (role core_ro: in the schemas `agent` and `core` only an allowlist of tables is readable - a permission error means the table is not readable for you, do not retry it; the schema of every installed package is readable). Views are narrow: SELECT * if unsure of columns. On a query error you receive it back - correct and retry. No write access.',
});
