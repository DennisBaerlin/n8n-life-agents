// llm.mjs: Claude-Zugang (POST /v1/messages) und die manuelle Werkzeug-Schleife.
// Manuell statt SDK-Werkzeug-Läufer: jedes Schreib-Werkzeug wartet auf eine Bestätigungs-Karte.
// Der Kern setzt selbst, was heute der Vorschalt-Dienst (provisioning/llm_gateway) nachträgt: Cache-Haltepunkte
// am letzten Werkzeug und am Ende des System-Prompts, ein Werkzeug je Antwort.
import http from 'node:http';
import https from 'node:https';

export class LlmError extends Error {
  constructor(status) { super('llm_http_' + status); this.status = status; }
}

// POST ohne Zeitgrenze: das eingebaute fetch bricht nach 300 s ohne Antwort-Kopf ab, eine lange Antwort ohne Streaming
// (hohe Denkstufe) braucht länger. Die Grenze setzt der Aufrufer (Naht in n8n, 30 Minuten).
function post(url, headers, body) {
  const target = new URL(url);
  const lib = target.protocol === 'https:' ? https : http;
  return new Promise((resolve, reject) => {
    const req = lib.request(target, { method: 'POST', headers: { ...headers, 'content-length': Buffer.byteLength(body) } }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, text: Buffer.concat(chunks).toString('utf8') }));
      res.on('error', reject);
    });
    req.on('error', reject);
    req.end(body);
  });
}

export function makeLlm({ baseUrl, apiKey }) {
  return {
    // workflow = Kennung für die Kostenmessung des Vorschalt-Dienstes (Kopfzeile x-lifeagents-workflow, geht nie an Anthropic).
    async messages(body, workflow) {
      const res = await post(baseUrl + '/v1/messages', { 'content-type': 'application/json', 'x-api-key': apiKey,
        'anthropic-version': '2023-06-01', ...(workflow ? { 'x-lifeagents-workflow': workflow } : {}) }, JSON.stringify(body));
      // Nur der Status: Fehlertexte können Eingabe-Stücke zitieren und gehören in kein Protokoll.
      if (res.status < 200 || res.status >= 300) throw new LlmError(res.status);
      return JSON.parse(res.text);
    },
  };
}

// Prüft eine Werkzeug-Eingabe gegen das flache Objekt-Schema des Werkzeugs. strict: true erzwingt das Schema schon
// bei Claude; diese Prüfung fängt eine Attrappe oder einen Anbieter ohne strict ab. Rückgabe: Fehlertext oder null.
export function checkInput(schema, input) {
  if (input === null || typeof input !== 'object' || Array.isArray(input)) return 'input must be an object';
  const props = schema.properties || {};
  for (const key of schema.required || []) {
    if (input[key] === undefined || input[key] === null || input[key] === '') return `missing required field ${key}`;
  }
  for (const [key, value] of Object.entries(input)) {
    if (!props[key]) return `unknown field ${key}`;
    if (value !== null && typeof value !== props[key].type) return `field ${key} must be ${props[key].type}`;
  }
  return null;
}

// Eine Schleife bis zur Textantwort. tools: [{name, description, input_schema, run(input, ctx)}].
// history = frühere Runden als [{role, content}] (Gedächtnis); effort schaltet adaptives Denken mit dieser Tiefe ein.
// Rückgabe {text, steps}, bei erschöpften Runden {text:'', steps, exhausted:true}; steps = das Lauf-Protokoll dieser Schleife (Werkzeug, Eingabe, Ergebnis).
// Ein Werkzeug-Fehler geht als is_error ans Modell; nur ein Anbieter-Fehler bricht die Schleife ab.
export async function runLoop({ llm, model, system, tools, userText, ctx, history = [], effort, workflow, maxIterations = 6, maxTokens = 2048 }) {
  const toolDefs = tools.map((t, i) => ({
    name: t.name, description: t.description, input_schema: t.input_schema, strict: true,
    ...(i === tools.length - 1 ? { cache_control: { type: 'ephemeral', ttl: '1h' } } : {}),
  }));
  const messages = [...history, { role: 'user', content: userText }];
  const steps = [];
  for (let i = 0; i < maxIterations; i++) {
    const reply = await llm.messages({
      model, max_tokens: maxTokens,
      ...(effort ? { thinking: { type: 'adaptive' }, output_config: { effort } } : {}),
      system: [{ type: 'text', text: system, cache_control: { type: 'ephemeral', ttl: '1h' } }],
      tools: toolDefs,
      tool_choice: { type: 'auto', disable_parallel_tool_use: true },
      messages,
    }, workflow);
    const blocks = Array.isArray(reply.content) ? reply.content : [];
    const uses = blocks.filter((b) => b.type === 'tool_use');
    if (reply.stop_reason !== 'tool_use' || uses.length === 0) {
      return { text: blocks.filter((b) => b.type === 'text').map((b) => b.text).join('').trim(), steps };
    }
    // Die Antwort unverändert zurückspielen: Denkblöcke samt Signatur müssen vor ihrem tool_use stehen bleiben.
    messages.push({ role: 'assistant', content: blocks });
    const results = [];
    for (const use of uses) {
      const tool = tools.find((t) => t.name === use.name);
      let result; let isError = false;
      const bad = tool ? checkInput(tool.input_schema, use.input) : `unknown tool ${use.name}`;
      if (bad) { result = { ok: false, reason: bad }; isError = true; }
      else {
        try { result = await tool.run(use.input, ctx); }
        catch (err) { result = { ok: false, reason: 'tool_failed' }; isError = true; steps.push({ tool: use.name, error: String(err && err.message) }); }
      }
      steps.push({ tool: use.name, input: use.input, result });
      results.push({ type: 'tool_result', tool_use_id: use.id, content: JSON.stringify(result), ...(isError ? { is_error: true } : {}) });
    }
    messages.push({ role: 'user', content: results });
  }
  return { text: '', steps, exhausted: true };
}
