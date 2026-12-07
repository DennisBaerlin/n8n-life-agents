// flow.mjs: führt einen aus n8n erzeugten Ablauf-Graphen aus (src/gen, Generator scripts/dev/build_kern.ps1 Get-GraphJs).
// Gedacht für Werkzeug-Abläufe und ihre Unter-Abläufe: gerichtete Graphen ohne Schleifen, Elemente fließen von Knoten zu Knoten.
// Wie n8n: ein Knoten läuft je Element, ein Knoten ohne Elemente läuft nicht, If/Switch teilen die Elemente auf ihre Ausgänge
// (erst Ausgang 0 bis zum Ende, dann der nächste). Rückgabe = Elemente des zuletzt gelaufenen Knotens.
// Bei uns anders als n8n: $('X').item nimmt das Element gleicher Position (hat der Knoten weniger, das letzte), keine Herkunfts-Verfolgung;
// Knoten mit mehreren Eingängen laufen je Eingang einmal. Die erzeugten Abläufe brauchen beides nicht.

const OPS = {
  equals: (a, b) => a === b, notEquals: (a, b) => a !== b,
  gt: (a, b) => a > b, gte: (a, b) => a >= b, lt: (a, b) => a < b, lte: (a, b) => a <= b,
  true: (a) => a === true, false: (a) => a === false,
  empty: (a) => a === undefined || a === null || a === '', notEmpty: (a) => !(a === undefined || a === null || a === ''),
  exists: (a) => a !== undefined && a !== null, notExists: (a) => a === undefined || a === null,
};

// Binärdaten (eine geholte Datei) reisen als nicht aufzählbares Feld am Element mit: unsichtbar für JSON und Ausdrücke,
// sichtbar für Code-Knoten in der n8n-Form item.binary.data und this.helpers.getBinaryDataBuffer.
const BIN = Symbol('binary'); const BIN_SOURCE = Symbol('source');
export function withBinary(json, file) { Object.defineProperty(json, BIN, { value: file, enumerable: false }); return json; }
function wrap(json) {
  if (!json || !json[BIN]) return { json };
  const binary = { data: json[BIN].meta };
  binary[BIN_SOURCE] = json[BIN];
  return { json, binary };
}
// Ein Code-Knoten reicht die Datei weiter, indem er das binary-Objekt seines Eingangs-Elements zurückgibt.
const unwrap = (r) => {
  if (!r || r.json === undefined) return r;
  return r.binary && r.binary[BIN_SOURCE] ? withBinary(r.json, r.binary[BIN_SOURCE]) : r.json;
};
const helpers = (json) => ({ helpers: { getBinaryDataBuffer: async () => (json && json[BIN] ? json[BIN].buffer : Buffer.alloc(0)) } });

async function withTries(node, fn) {
  let last;
  for (let i = 0; i < Math.max(1, node.tries || 1); i++) {
    try { return await fn(); } catch (err) { last = err; }
  }
  if (!node.failOpen) throw last;
  return { error: { message: String(last && last.message) } };
}

// deps: {db, llm, tg, hitl, workflows (Name -> Graph), workflowIds (n8n-ID -> Name), credentials (Platzhalter -> {name, value}), custom (Schlüssel "<ablauf>#<knoten>" -> Funktion), timeZone}
// ctx:  {runId, chatId} des Agenten-Laufs. start: Start-Daten des Ablaufs.
export async function runFlow(name, start, ctx, deps) {
  const graph = deps.workflows[name];
  if (!graph) throw new Error(`unknown workflow ${name}`);
  const out = {};        // Knoten-Name -> Elemente seines letzten Laufs
  let last = [];
  const $now = { toISODate: () => new Intl.DateTimeFormat('en-CA', { timeZone: deps.timeZone || 'Europe/Berlin' }).format(new Date()) };
  const $workflow = { name };

  function access(index) {
    return (node) => {
      const items = out[node] || [];
      const json = items.length ? items[Math.min(index, items.length - 1)] : {};
      return { item: { json }, first: () => ({ json: items[0] ?? {} }), all: () => items.map((j) => ({ json: j })), isExecuted: node in out };
    };
  }
  const val = (v, json, index) => (typeof v === 'function' ? v(access(index), undefined, json, $now, $workflow) : v);
  const test = (rule, json, index) => {
    const op = OPS[rule.op];
    if (!op) throw new Error(`unsupported operator ${rule.op}`);
    return op(val(rule.left, json, index), val(rule.right, json, index));
  };

  async function one(nodeName, node, json, index) {
    // Ein Schritt von Hand ersetzt den Knoten, auch einen übersetzten (z. B. Code, der n8n-Binärdaten liest).
    const own = deps.custom[`${name}#${nodeName}`];
    if (own) return [await withTries(node, () => own(json, ctx, deps, access(index)))];
    switch (node.type) {
      case 'start': case 'noop': return [json];
      case 'set': {
        const o = {};
        for (const [field, type, v] of node.fields) {
          const raw = val(v, json, index);
          if (type === 'boolean') o[field] = raw === true || raw === 'true';
          else if (type === 'number') o[field] = raw === null || raw === undefined || raw === '' ? null : Number(raw);
          else if (raw !== undefined) o[field] = raw;
        }
        return [o];
      }
      case 'pg': {
        let last;
        for (let i = 0; i < Math.max(1, node.tries || 1); i++) {
          try {
            const params = node.params ? [val(node.params, json, index)] : [];
            return await deps.db.many(val(node.query, json, index), params, node.role);
          } catch (err) { last = err; }
        }
        if (!node.failOpen) throw last;
        return [{ error: String(last && last.message) }];
      }
      case 'code': {
        const item = wrap(json);
        const r = await node.run.call(helpers(json), access(index), json, { item, first: () => item, all: () => [item] }, [item], $now);
        return [unwrap(Array.isArray(r) ? r[0] : r)];
      }
      case 'call': {
        const inputs = {};
        for (const [k, v] of Object.entries(node.inputs)) inputs[k] = val(v, json, index);
        // Ziel als Ausdruck = n8n-ID aus der Datenbank (Werkzeug-Verteiler); nur Abläufe der Agent-Definition sind erreichbar.
        const target = typeof node.workflow === 'function' ? (deps.workflowIds || {})[val(node.workflow, json, index)] : node.workflow;
        const run = async () => {
          if (!target) throw new Error('unknown workflow id');
          if (target === 'agent.tool_human_approval') {
            return [await deps.hitl.approve({ runId: ctx.runId, chatId: inputs.chat_id, tier: inputs.approval_tier, summary: inputs.summary })];
          }
          const hook = deps.custom[`call:${target}`];
          return hook ? [await hook(inputs, ctx, deps)] : runFlow(target, inputs, ctx, deps);
        };
        if (!node.wait) { run().catch(() => null); return [json]; }   // ohne Warten: Fehler dort stören diesen Ablauf nicht
        const r = await withTries(node, run);
        return Array.isArray(r) ? r : [r];
      }
      case 'http': {
        const body = node.body ? JSON.parse(val(node.body, json, index)) : undefined;
        return [await withTries(node, async () => {
          if (node.credential === 'anthropicApi') return deps.llm.messages(body, name);
          const headers = Object.fromEntries(node.headers.map(([k, v]) => [k, val(v, json, index)]));
          if (node.credentialId) {
            // Wortlaut wie n8n ohne hinterlegte Credential: die Abläufe erkennen den Fall am Wort "credential".
            const cred = (deps.credentials || {})[node.credentialId];
            if (!cred) throw new Error('Credential is not set up');
            headers[cred.name] = cred.value;
          }
          const url = new URL(val(node.url, json, index));
          for (const [k, v] of node.query) url.searchParams.set(k, String(val(v, json, index)));
          const res = await fetch(url, { method: node.method, headers: { ...(body === undefined ? {} : { 'content-type': 'application/json' }), ...headers },
            body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(node.timeout || 30000) });
          if (!res.ok && !node.neverError) throw new Error(`http_${res.status}`);
          if (!node.full) return res.json();
          const text = await res.text();
          let parsed = text;
          if (node.format !== 'text' && /json/i.test(res.headers.get('content-type') || '')) { try { parsed = JSON.parse(text); } catch { /* bleibt Text */ } }
          return { statusCode: res.status, headers: Object.fromEntries(res.headers), body: parsed };
        })];
      }
      case 'llm': {
        const key = val(node.modelKey, json, index);
        return [await withTries(node, async () => {
          const model = await deps.db.one('SELECT n8n_model_id AS id FROM agent.ai_models WHERE model_key = $1', [key]);
          if (!model) throw new Error('model_not_registered');
          const reply = await deps.llm.messages({ model: model.id, max_tokens: node.maxTokens, thinking: { type: 'adaptive' },
            output_config: { effort: node.effort }, messages: [{ role: 'user', content: String(val(node.text, json, index)) }] }, name);
          return { text: (reply.content || []).filter((b) => b.type === 'text').map((b) => b.text).join('') };
        })];
      }
      case 'tgSend':
        return [await withTries(node, async () => {
          const rows = node.buttons.map((row) => row.map((b) => ({ text: String(val(b.text, json, index)), callback_data: String(val(b.data, json, index)) })));
          return deps.tg.sendMessage(val(node.chatId, json, index), String(val(node.text, json, index)),
            rows.length ? { inline_keyboard: rows } : undefined, node.parseMode);
        })];
      case 'tgFile':
        return [await withTries(node, async () => {
          const file = await deps.tg.getFile(val(node.fileId, json, index));
          return withBinary({ file_path: file.path }, file);
        })];
      default: throw new Error(`no step for ${name}#${nodeName} (${node.kind})`);
    }
  }

  async function exec(nodeName, items) {
    const node = graph.nodes[nodeName];
    if (!node) throw new Error(`unknown node ${name}#${nodeName}`);
    let branches;
    if (node.type === 'if' || node.type === 'switch') {
      const rules = node.type === 'if' ? [node] : node.rules;
      branches = Array.from({ length: node.type === 'if' ? 2 : rules.length + (node.fallback ? 1 : 0) }, () => []);
      items.forEach((json, i) => {
        let hit = rules.findIndex((r) => test(r, json, i));
        if (hit === -1) hit = node.type === 'if' ? 1 : (node.fallback ? rules.length : -1);
        if (hit !== -1) branches[hit].push(json);
      });
      out[nodeName] = items;
    } else if (node.type === 'code' && node.mode === 'all' && !deps.custom[`${name}#${nodeName}`]) {
      const wrapped = items.map(wrap);
      const input = { all: () => wrapped, first: () => wrapped[0], item: wrapped[0] };
      const r = (await node.run.call(helpers(items[0]), access(0), items[0], input, wrapped, $now)) || [];
      out[nodeName] = (Array.isArray(r) ? r : [r]).map(unwrap);
      branches = [out[nodeName]];
    } else {
      const result = [];
      for (let i = 0; i < items.length; i++) result.push(...await one(nodeName, node, items[i], i));
      out[nodeName] = result;
      branches = [result];
    }
    last = out[nodeName];
    const next = graph.next[nodeName] || [];
    for (let b = 0; b < branches.length; b++) {
      if (!branches[b].length) continue;
      for (const target of next[b] || []) await exec(target, branches[b]);
    }
  }

  const startName = Object.keys(graph.nodes).find((n) => graph.nodes[n].type === 'start');
  out[startName] = [start];
  await exec(startName, [start]);
  return last;
}

// Knoten ohne Übersetzung oder mit unbekanntem Vergleich, für die kein Schritt von Hand hinterlegt ist: [ "<ablauf>#<knoten> (<art>)" ].
export function untranslated(workflows, custom) {
  const open = [];
  for (const [name, graph] of Object.entries(workflows)) {
    for (const [nodeName, node] of Object.entries(graph.nodes)) {
      if (custom[`${name}#${nodeName}`]) continue;
      if (node.type === 'custom') open.push(`${name}#${nodeName} (${node.kind})`);
      const rules = node.type === 'if' ? [node] : node.type === 'switch' ? node.rules : [];
      for (const r of rules) if (!OPS[r.op]) open.push(`${name}#${nodeName} (operator ${r.op})`);
    }
  }
  return open;
}
