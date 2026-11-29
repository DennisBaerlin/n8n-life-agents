// Prueft die Korrektur memory-revive-ai-message an der echten n8n-Datei memoryManagement.js (Agent V3, nodes-langchain).
// Aufruf: node memory_revive_cases.js <pfad zu dist/utils/agent-execution/memoryManagement.js>
// Ausgabe: je Fall PASS/FAIL <id>; Exit = Anzahl FAIL. Laeuft ohne n8n-Prozess und ohne Netz.
// Fall: eine fruehere Werkzeug-Runde kommt aus den Ausfuehrungs-Metadaten serialisiert zurueck ({lc, kwargs} statt AIMessage);
// die Postgres-Chat-Memory ruft beim Speichern toDict() je Nachricht und bricht sonst mit "message.toDict is not a function" ab.
'use strict';
const Module = require('module');
const path = require('path');

const file = require('fs').realpathSync(path.resolve(process.argv[2]));
const req = Module.createRequire(file);
const { AIMessage } = req('@langchain/core/messages');
const mm = require(file);

const toolCall = { id: 'toolu_a', name: 'Call_agent_finance_', args: { task: 'x' }, type: 'tool_call' };
const live = new AIMessage({ content: [{ type: 'tool_use', id: 'toolu_a', name: 'Call_agent_finance_', input: { task: 'x' } }], tool_calls: [toolCall] });
const serialized = JSON.parse(JSON.stringify(live));   // so liefert n8n sie aus den Metadaten: {lc:1, type:'constructor', id:[…], kwargs:{…}}
const step = (log) => ({ action: { tool: 'Call_agent_finance_', toolInput: { task: 'x' }, toolCallId: 'toolu_a', messageLog: log }, observation: '[{"output":"ok"}]' });

// Attrappe der Postgres-Chat-Memory: addMessages ruft toDict() je Nachricht wie @langchain/community PostgresChatMessageHistory.
const memory = () => {
  const saved = [];
  return { saved, chatHistory: { addMessages: async (ms) => { for (const m of ms) saved.push(m.toDict()); } }, saveContext: async () => {} };
};

const cases = [
  { id: 'serialisierte_runde_wird_aimessage', run: async () => {
      const out = mm.buildMessagesFromSteps([step([serialized])]);
      return (out[0] instanceof AIMessage && typeof out[0].toDict === 'function') ? '' : `erste Nachricht ist ${out[0] && out[0].constructor ? out[0].constructor.name : typeof out[0]}`;
    } },
  { id: 'werkzeug_aufruf_bleibt', run: async () => {
      const out = mm.buildMessagesFromSteps([step([serialized])]);
      const calls = out[0] && out[0].tool_calls;
      return (Array.isArray(calls) && calls[0] && calls[0].id === 'toolu_a') ? '' : `tool_calls verloren: ${JSON.stringify(calls)}`;
    } },
  { id: 'echte_aimessage_unveraendert', run: async () => {
      const out = mm.buildMessagesFromSteps([step([live])]);
      return out[0] === live ? '' : 'echte AIMessage wurde ersetzt';
    } },
  { id: 'speichern_zwei_runden_ohne_abbruch', run: async () => {
      const m = memory();
      try { await mm.saveToMemory('frage', 'antwort', m, [step([serialized]), step([live])]); }
      catch (e) { return `Abbruch: ${e.message}`; }
      return m.saved.length >= 4 ? '' : `nur ${m.saved.length} Nachrichten gespeichert`;
    } },
];

(async () => {
  let failed = 0;
  for (const c of cases) {
    let problem;
    try { problem = await c.run(); } catch (e) { problem = `Ausnahme: ${e.message}`; }
    if (problem) failed++;
    console.log(problem ? `FAIL ${c.id}: ${problem}` : `PASS ${c.id}`);
  }
  process.exit(failed);
})();
