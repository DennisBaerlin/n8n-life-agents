// agent.mjs: ein Lauf eines Paket-Agenten ohne n8n, Zwilling des Ablaufs agent.<name> (Gate-Kette New-AdvisorGateChain,
// Prompt aus der Datenbank, Gedächtnis, Werkzeug-Schleife). Abfragen, Prompt-Zusammenbau, Werkzeug-Beschreibungen und
// Karten kommen aus der erzeugten Definition (src/gen/agents); von Hand steht hier nur die Reihenfolge.
// Eingabe und Rückgabe wie der n8n-Agent: {task, chat_id, call_depth} -> {output} | {ok:false, error} | {ok:false, output},
// dazu steps (Lauf-Protokoll; der Server entfernt es vor der Antwort).
// Bei uns anders als n8n: das Gedächtnis hält nur Frage und Antwort als Text (n8n legt je nach Lauf auch Werkzeug-Runden
// ab); beide lesen und schreiben dieselbe Tabelle, ein Wechsel des Schalters behält so die letzten Runden.
import { randomUUID } from 'node:crypto';
import { runLoop } from './llm.mjs';
import { makeScope } from './n8n_shim.mjs';
import { runFlow, untranslated } from './flow.mjs';

// Tabelle wie der n8n-Knoten Postgres Chat Memory sie anlegt; der DDL-Wächter agent.fn_chat_memory_guard_ddl hängt den Trigger an.
async function memoryRead(db, { table, window }, sessionId) {
  await db.one(`CREATE TABLE IF NOT EXISTS ${table} (id SERIAL PRIMARY KEY, session_id VARCHAR(255) NOT NULL, message JSONB NOT NULL)`);
  const rows = await db.many(`SELECT message FROM ${table} WHERE session_id = $1 ORDER BY id DESC LIMIT $2`, [sessionId, window * 2]);
  const history = [];
  for (const { message } of rows.reverse()) {
    const role = message.type === 'human' ? 'user' : message.type === 'ai' ? 'assistant' : null;
    const text = typeof message.content === 'string' ? message.content
      : Array.isArray(message.content) ? message.content.filter((b) => b && b.type === 'text').map((b) => b.text).join('') : '';
    if (!role || !text.trim()) continue;
    const last = history[history.length - 1];
    // Die API verlangt wechselnde Rollen: gleiche Rollen hintereinander (leere Antwort dazwischen) werden zusammengezogen.
    if (last && last.role === role) last.content += `\n\n${text}`;
    else history.push({ role, content: text });
  }
  while (history.length && history[0].role !== 'user') history.shift();
  return history;
}
async function memoryWrite(db, { table }, sessionId, userText, answer) {
  const row = (type, content) => ({ type, content, additional_kwargs: {}, response_metadata: {} });
  await db.one(`INSERT INTO ${table} (session_id, message) VALUES ($1, $2::jsonb)`, [sessionId, row('human', userText)]);
  if (answer) await db.one(`INSERT INTO ${table} (session_id, message) VALUES ($1, $2::jsonb)`, [sessionId, row('ai', answer)]);
}

// Werkzeuge eines Agenten: Lese-Werkzeuge (Postgres) laufen direkt aus der Definition, Ablauf-Werkzeuge über den
// Ablauf-Läufer (src/flow.mjs); dazu zählen die Werkzeuge anderer Pakete, die der erzeugte Werkzeug-Verteiler vermittelt.
// Was dem Kern für diesen Agenten noch fehlt: Knoten ohne Übersetzung und ohne Schritt von Hand.
export function missingParts(def, { custom = {} } = {}) { return untranslated(def.workflows, custom); }
// Enge Datenbank-Rollen, unter denen dieser Agent liest (jede braucht eine eigene Anmeldung, src/db.mjs).
export function rolesOf(def) {
  const nodes = [...Object.values(def.reads), def.context.pg, ...def.tools.map((t) => t.pg),
    ...Object.values(def.workflows).flatMap((g) => Object.values(g.nodes).filter((n) => n.type === 'pg'))];
  return [...new Set(nodes.map((n) => n && n.role).filter(Boolean))].sort();
}
// Ab dieser Laufzeit startet kein Werkzeug mehr (also auch keine neue Karte): die Naht in n8n wartet 30 Minuten auf die
// Antwort, ein Lauf mit mehreren langsam bestätigten Karten käme sonst nach der Grenze an und ginge verloren.
const RUN_MS = 25 * 60000;
function buildTools(def, start, deps) {
  return def.tools.map((tool) => {
    const properties = {}; const required = [];
    for (const f of tool.fields) { properties[f.name] = { type: f.type, description: f.description }; if (f.required) required.push(f.name); }
    return {
      name: tool.name, description: tool.description,
      input_schema: { type: 'object', properties, required, additionalProperties: false },
      async run(input, ctx) {
        if (Date.now() > ctx.deadline) return { ok: false, error: 'time_over', hint: 'This turn has run too long. Do not call more tools; tell the user what is done and what is still open.' };
        const scope = makeScope({ [def.start]: start }, input, deps.timeZone);
        if (tool.pg) {
          const rows = await scope.pg(deps.db, { ...tool.pg, failOpen: true }, {}, { discard: true });
          return rows.length === 1 && rows[0].error ? { error: rows[0].error } : rows;
        }
        // Start-Daten des Werkzeug-Ablaufs = seine Eingaben, wie der Agent sie bindet (Modell-Felder, feste Werte, chat_id).
        const toolStart = {};
        for (const [key, v] of Object.entries(tool.inputs)) toolStart[key] = scope.value(v);
        const items = await runFlow(tool.workflow, toolStart, ctx, { ...deps, workflows: def.workflows, workflowIds: def.workflowIds });
        return items.length === 1 ? items[0] : items;
      },
    };
  });
}

export function makeAgentRunner({ db, llm, hitl, tg, credentials = {}, custom = {}, timeZone = 'Europe/Berlin', runMs = RUN_MS }) {
  const deps = { db, llm, hitl, tg, credentials, custom, timeZone };

  async function run(def, { task, chat_id: chatId, call_depth: callDepth }) {
    if ((Number(callDepth) || 0) >= 2) return { ok: false, error: 'max_call_depth' };
    const start = { task, chat_id: chatId, call_depth: callDepth };
    const scope = makeScope({ [def.start]: start }, {}, timeZone);
    const read = async (name) => scope.put(name, (await scope.pg(db, def.reads[name]))[0]);

    if ((await read('Package active read')).active === false) return { ok: false, error: 'package_inactive' };
    if ((await read('Core onboarding read')).core_complete === false) return { ok: false, output: scope.value(def.coreOnboardingText) };

    const model = await db.one(
      'SELECT m.n8n_model_id AS id FROM agent.ai_models m WHERE m.model_key = core.fn_config_require($1, $2, $3)',
      [def.package, 'model', def.model.configKey]);
    if (!model) throw new Error('model_not_registered');
    for (const name of Object.keys(def.reads)) if (!(name in scope.nodes)) await read(name);
    scope.put('Load Agent Context', (await db.many(def.context.pg.query, [JSON.stringify(def.context.args)]))[0]);
    const system = scope.value(def.systemPrompt);

    const sessionId = String(chatId);
    const history = await memoryRead(db, def.memory, sessionId);
    const ctx = { runId: `kern-${randomUUID()}`, chatId, db, llm, tg, hitl, deadline: Date.now() + runMs };
    const loop = await runLoop({
      llm, model: model.id, system, tools: buildTools(def, start, deps), userText: String(task ?? ''), ctx, history,
      effort: def.model.effort, workflow: def.workflow, maxIterations: def.maxIterations, maxTokens: def.model.maxTokens,
    });
    if (loop.exhausted) return { ok: false, error: 'max_iterations', steps: loop.steps };
    await memoryWrite(db, def.memory, sessionId, String(task ?? ''), loop.text);
    return { output: loop.text, steps: loop.steps };
  }

  return { run };
}
