// services.test.mjs: Werkzeuge anderer Pakete im Kern. Der Berater ruft die Dokumenten-Werkzeuge des Pakets paperless über
// den erzeugten Werkzeug-Verteiler (agent.sub_dispatch_tool): dieselbe Berechtigungs-Prüfung core.fn_resolve_service wie in
// n8n, das Ziel kommt als n8n-ID aus core.services. Gegenspieler ist eine Paperless-Attrappe in dieser Datei.
// Alle Werte sind erfunden.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { makeAgentRunner } from '../src/agent.mjs';
import { makeHitl } from '../src/hitl.mjs';
import { custom } from '../src/tools/index.mjs';
import careerAdvisor from '../src/gen/agents/career_advisor.gen.mjs';
import { OWNER, setup } from './helpers.mjs';

const PAPERLESS_PORT = 8110;
const search = (x) => ({ match: `Kern-Test ${x}: such meinen Vertrag`, per_run: true,
  calls: [{ tool: 'tool_search_documents', args: { query: 'Kern-Test Data Analyst', limit: 5 } }], final: `Antwort ${x} des Beraters.` });

let env; let paperless; const seen = [];
const runWith = (credentials) => makeAgentRunner({ db: env.db, llm: env.llm, tg: env.tg, credentials, custom,
  hitl: makeHitl({ db: env.db, tg: env.tg, ownerChatId: OWNER }) });
const ask = async (x, credentials = {}) => {
  const result = await runWith(credentials).run(careerAdvisor, { task: `Kern-Test ${x}: such meinen Vertrag, bitte.`, chat_id: String(OWNER), call_depth: '1' });
  assert.equal(result.output, `Antwort ${x} des Beraters.`);
  return result.steps.find((s) => s.tool === 'tool_search_documents').result;
};
let restore = async () => {};

before(async () => {
  env = await setup(['N', 'S', 'K'].map(search), { llmPort: 8108, tgPort: 8109 });
  paperless = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://paperless');
    seen.push({ path: url.pathname, query: Object.fromEntries(url.searchParams), auth: req.headers.authorization || null });
    res.writeHead(req.headers.authorization === 'Token test' ? 200 : 401, { 'content-type': 'application/json' });
    res.end(JSON.stringify(url.pathname === '/api/documents/'
      ? { count: 1, results: [{ id: 900599, title: 'Kern-Test Data Analyst', created: null, correspondent: null, document_type: null, tags: [], __search_hit__: { highlights: 'Kern-Test', score: 1 } }] }
      : { count: 0, results: [] }));
  });
  await new Promise((r) => paperless.listen(PAPERLESS_PORT, '127.0.0.1', r));
});
after(async () => { if (paperless) paperless.close(); await restore(); if (env) await env.stop(); });

test('N: Paket der Dokumente nicht nutzbar -> der Verteiler antwortet mit ok:false und Hinweis, kein Aufruf nach außen', async () => {
  const result = await ask('N');
  assert.equal(result.ok, false); assert.equal(typeof result.hint, 'string');
  assert.equal(seen.length, 0);
});

test('S und K: Paket aktiv -> Suche läuft mit Zugangs-Kopf und Such-Parametern; ohne hinterlegten Zugang not_configured', async () => {
  const service = await env.db.one("SELECT workflow_id, package, permission FROM core.services WHERE name = 'paperless:search_documents'");
  const registry = await env.db.one("SELECT status FROM core.package_registry WHERE package = 'paperless'");
  const url = await env.db.one("SELECT value FROM core.config WHERE package = 'paperless' AND category = 'general' AND key = 'paperless_url'");
  restore = async () => {
    if (service) await env.db.one("UPDATE core.services SET workflow_id = $1, package = $2, permission = $3 WHERE name = 'paperless:search_documents'", [service.workflow_id, service.package, service.permission]);
    else await env.db.one("DELETE FROM core.services WHERE name = 'paperless:search_documents'");
    if (registry) await env.db.one("UPDATE core.package_registry SET status = $1 WHERE package = 'paperless'", [registry.status]);
    else await env.db.one("DELETE FROM core.package_registry WHERE package = 'paperless'");
    if (url) await env.db.one("UPDATE core.config SET value = $1 WHERE package = 'paperless' AND category = 'general' AND key = 'paperless_url'", [url.value]);
    else await env.db.one("DELETE FROM core.config WHERE package = 'paperless' AND category = 'general' AND key = 'paperless_url'");
  };
  const id = Object.keys(careerAdvisor.workflowIds).find((k) => careerAdvisor.workflowIds[k] === 'agent.paperless.tool_search_documents');
  await env.db.one(`INSERT INTO core.services (name, workflow_id, package, permission) VALUES ('paperless:search_documents', $1, 'paperless', 'adults_only')
    ON CONFLICT (name) DO UPDATE SET workflow_id = EXCLUDED.workflow_id, package = EXCLUDED.package, permission = EXCLUDED.permission`, [id]);
  await env.db.one("INSERT INTO core.package_registry (package, version, status) VALUES ('paperless', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active'");
  if (url) await env.db.one("UPDATE core.config SET value = $1 WHERE package = 'paperless' AND category = 'general' AND key = 'paperless_url'", [`http://127.0.0.1:${PAPERLESS_PORT}/`]);
  else await env.db.one("INSERT INTO core.config (category, key, value, package) VALUES ('general', 'paperless_url', $1, 'paperless')", [`http://127.0.0.1:${PAPERLESS_PORT}/`]);

  const found = await ask('S', { __CRED_PAPERLESS_TOKEN__: { name: 'Authorization', value: 'Token test' } });
  assert.equal(found.ok, true, JSON.stringify(found));
  assert.match(JSON.stringify(found), /Kern-Test Data Analyst/);
  const call = seen.find((s) => s.path === '/api/documents/');
  assert.equal(call.auth, 'Token test');
  assert.equal(call.query.query, 'Kern-Test Data Analyst'); assert.equal(call.query.page_size, '5');

  const before = seen.length;
  const missing = await ask('K');
  assert.equal(missing.ok, false); assert.equal(missing.error, 'not_configured');
  assert.equal(seen.length, before, 'ohne Zugang geht keine Anfrage hinaus');
});
