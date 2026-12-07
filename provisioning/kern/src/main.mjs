// main.mjs: Start des Dienstes provisioning/kern. Lädt alle erzeugten Agenten (src/gen/agents) und hört nur auf 127.0.0.1.
// Ein Agent mit offenen Teilen (missingParts, fehlendes Rollen-Passwort) wird nicht geladen: die Naht in n8n bekommt für ihn 404
// {ok:false, error:'unknown_agent'} und lässt dann den n8n-Agenten antworten, statt dass ein halber Agent läuft. Geheimnisse kommen nur aus der Umgebung, nie aus Argumenten.
// Umgebung (Namen wie in /etc/lifeagents/<pkg>.env und /etc/n8n/n8n.env):
//   KERN_PORT (8095, fest in agent.sub_dispatch_agent)   KERN_HOST (127.0.0.1)
//   DB_POSTGRESDB_HOST/_PORT/_DATABASE/_USER/_PASSWORD   Haupt-Zugang, derselbe wie die n8n-Credential "Postgres account"
//   <ROLLE>_PASSWORD                                     je enger Rolle der geladenen Agenten (rolesOf, z. B. CAREER_RO_PASSWORD)
//   ANTHROPIC_API_KEY, LLM_GATEWAY_URL (http://127.0.0.1:8090)   Claude nur über den Vorschalt-Dienst
//   TELEGRAM_BOT_TOKEN, TELEGRAM_API_URL (https://api.telegram.org)
//   OWNER_CHAT_ID, HOUSEHOLD_TIMEZONE (Europe/Berlin)
//   PAPERLESS_API_TOKEN                                  optional; ohne ihn antworten die Dokumenten-Werkzeuge "not_configured"
import { readdirSync } from 'node:fs';
import { makeAgentRunner, missingParts, rolesOf } from './agent.mjs';
import { makeDb } from './db.mjs';
import { makeHitl } from './hitl.mjs';
import { makeLlm } from './llm.mjs';
import { makeServer } from './server.mjs';
import { makeTelegram } from './telegram.mjs';
import { custom } from './tools/index.mjs';

const env = process.env;
function need(key) {
  if (!env[key]) { console.error(JSON.stringify({ event: 'kern_config_missing', key })); process.exit(1); }
  return env[key];
}
const log = (entry) => console.log(JSON.stringify({ at: new Date().toISOString(), ...entry }));

const port = Number(env.KERN_PORT || 8095);
const host = env.KERN_HOST || '127.0.0.1';
const pgBase = { host: env.DB_POSTGRESDB_HOST || '127.0.0.1', port: Number(env.DB_POSTGRESDB_PORT || 5432), database: need('DB_POSTGRESDB_DATABASE') };
const db = makeDb({ ...pgBase, user: need('DB_POSTGRESDB_USER'), password: need('DB_POSTGRESDB_PASSWORD') },
  (role) => {
    const password = env[`${role.toUpperCase()}_PASSWORD`];
    if (!password) throw new Error('role password missing');   // beim Laden geprüft (unten); nie den laufenden Dienst beenden
    return { ...pgBase, user: role, password };
  });
const llm = makeLlm({ baseUrl: env.LLM_GATEWAY_URL || 'http://127.0.0.1:8090', apiKey: need('ANTHROPIC_API_KEY') });
const tg = makeTelegram({ baseUrl: env.TELEGRAM_API_URL || 'https://api.telegram.org', token: need('TELEGRAM_BOT_TOKEN') });
const hitl = makeHitl({ db, tg, ownerChatId: Number(need('OWNER_CHAT_ID')), wakeBase: `http://127.0.0.1:${port}` });
// Platzhalter der n8n-Credential -> Kopfzeile; Form wie im Manifest des Pakets paperless (credentials, value_prefix).
const credentials = {};
if (env.PAPERLESS_API_TOKEN) credentials.__CRED_PAPERLESS_TOKEN__ = { name: 'Authorization', value: `Token ${env.PAPERLESS_API_TOKEN}` };
const runner = makeAgentRunner({ db, llm, hitl, tg, credentials, custom, timeZone: env.HOUSEHOLD_TIMEZONE || 'Europe/Berlin' });

const agents = new Map();
for (const file of readdirSync(new URL('./gen/agents/', import.meta.url)).filter((f) => f.endsWith('.gen.mjs'))) {
  const def = (await import(new URL(`./gen/agents/${file}`, import.meta.url))).default;
  const open = [...missingParts(def, { custom }),
    ...rolesOf(def).filter((role) => !env[`${role.toUpperCase()}_PASSWORD`]).map((role) => `${role.toUpperCase()}_PASSWORD`)];
  if (open.length) { log({ event: 'kern_agent_skipped', agent: def.name, open }); continue; }
  agents.set(def.id, def); agents.set(def.name, def);
}

const server = makeServer({ runner, hitl, agents, log });
server.listen(port, host, () => log({ event: 'kern_listening', host, port, agents: [...new Set([...agents.values()].map((a) => a.name))] }));
// Ein Lauf kann bis zu 30 Minuten auf Karten warten; die Standard-Grenzen von Node würden die Verbindung der Naht vorher kappen.
server.requestTimeout = 0; server.headersTimeout = 0; server.keepAliveTimeout = 0;
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => { server.close(); db.end().finally(() => process.exit(0)); });
}
