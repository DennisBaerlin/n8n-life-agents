// server.mjs: HTTP-Eingang des Kerns, nur im Verbund unter 127.0.0.1 erreichbar (kein Zugang von außen, wie der Vorschalt-Dienst).
//   POST /agent/run   {workflow_id | agent, task, chat_id, call_depth} -> Rückgabe des Agenten ({output} | {ok:false, ...})
//                     Aufrufer ist die Naht in agent.sub_dispatch_agent, wenn der Schalter runtime.<paket> auf kern steht.
//   POST /hitl/wake   ?run=<lauf>&stage=<stufe>  weckt eine wartende Karte (resume_url der Karte, gerufen von core.sub_hitl_tap);
//                     trägt keine Wahl, der Wartende liest sie aus der Datenbank.
//   GET  /health      {ok, agents}
// Ein Fehler im Lauf antwortet 500 {ok:false, error:'kern_failed'}: protokolliert wird nur der Fehlername, nie Inhalt.
import http from 'node:http';

function readJson(req, limit = 1024 * 1024) {
  return new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => { size += c.length; if (size > limit) { reject(new Error('body_too_large')); req.destroy(); } else chunks.push(c); });
    req.on('end', () => { try { resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {}); } catch { reject(new Error('invalid_json')); } });
    req.on('error', reject);
  });
}

// agents: Map Kennung (n8n-Workflow-ID oder Agent-Name) -> erzeugte Definition.
export function makeServer({ runner, hitl, agents, log = () => {} }) {
  const send = (res, status, body) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
  return http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://kern');
    try {
      if (req.method === 'GET' && url.pathname === '/health') return send(res, 200, { ok: true, agents: [...new Set([...agents.values()].map((a) => a.name))] });
      if (req.method === 'POST' && url.pathname === '/hitl/wake') {
        return send(res, 200, { ok: true, woken: hitl.wake(url.searchParams.get('run'), url.searchParams.get('stage')) });
      }
      if (req.method === 'POST' && url.pathname === '/agent/run') {
        const body = await readJson(req);
        const def = agents.get(String(body.workflow_id || '')) || agents.get(String(body.agent || ''));
        if (!def) return send(res, 404, { ok: false, error: 'unknown_agent' });
        const { steps: _steps, ...result } = await runner.run(def, { task: body.task, chat_id: body.chat_id, call_depth: body.call_depth });
        return send(res, 200, result);
      }
      return send(res, 404, { ok: false, error: 'not_found' });
    } catch (err) {
      log({ event: 'kern_failed', path: url.pathname, error: String(err && err.name) });
      return send(res, 500, { ok: false, error: 'kern_failed' });
    }
  });
}
