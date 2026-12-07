// kern.mjs: ein Telegram-Update von Eingang bis Antwort, ohne n8n.
//   Nachricht -> Absender prüfen (agent.fn_resolve_sender) -> Router (wählt genau einen Spezialisten) ->
//   Spezialist (Werkzeug-Schleife) -> Antwort des Spezialisten wörtlich an den Nutzer.
//   Knopf-Tipp hitl:<token>:<wahl> -> agent.fn_tap_hitl_card -> weckt die wartende Karte.
// Durchstich-Grenzen (stehen im Plan, Abschnitt 7): kein Abholen von Telegram (Updates kommen als Aufruf), kein
// Gesprächs-Gedächtnis, keine Eingangs-Bündelung, keine Befehle, kein Koppeln unbekannter Absender, nur der Knopf-Präfix
// hitl, Instruktionen aus den Paket-Dateien statt aus agent.core_contexts, festes Modell statt core.config.
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { runLoop } from './llm.mjs';
import { makeHitl } from './hitl.mjs';
import recordJobMatch from './tools/career/record_job_match.mjs';

// Agenten als Daten: Name (wie im Manifest), Instruktions-Datei, Werkzeuge.
const AGENTS = [
  { name: 'career_advisor', pkg: 'career', context: 'career_advisor_instructions.md', tools: [recordJobMatch] },
];

export function makeKern({ db, llm, tg, repoRoot, model = 'claude-mock', hitlWaitMs }) {
  const hitl = makeHitl({ db, tg, ...(hitlWaitMs ? { waitMs: hitlWaitMs } : {}) });
  const read = (pkg, file) => readFileSync(join(repoRoot, 'packages', pkg, 'contexts', file), 'utf8');
  const global = read('core', 'global_instructions.md');
  const routerSystem = `${global}\n\n${read('core', 'orchestrator_agent_instructions.md')}`;
  const systems = new Map(AGENTS.map((a) => [a.name, `${global}\n\n${read(a.pkg, a.context)}`]));

  async function runAgent(agent, userText, ctx) {
    return runLoop({ llm, model, system: systems.get(agent.name), tools: agent.tools, userText, ctx });
  }

  async function onMessage(msg) {
    if (!msg.chat || msg.chat.type !== 'private' || typeof msg.text !== 'string') return { ignored: 'not_private_text' };
    const sender = (await db.one('SELECT agent.fn_resolve_sender($1::bigint) AS r', [msg.from.id])).r;
    if (!sender.found) return { ignored: 'unknown_sender' };   // kein Modell-Aufruf, keine Antwort
    const ctx = { runId: `kern-${randomUUID()}`, sender, db, tg, hitl };
    let specialist = null;
    // Router: je Agent ein Werkzeug Call_agent_<name>_. Der Spezialist bekommt die Nutzer-Nachricht wörtlich,
    // nicht die Zusammenfassung des Routers (wie New-AgentCall im Orchestrator).
    const routes = AGENTS.map((agent) => ({
      name: `Call_agent_${agent.name}_`,
      description: `Hand the user message to agent.${agent.name}.`,
      input_schema: { type: 'object', properties: { task: { type: 'string' } }, required: [], additionalProperties: false },
      async run() {
        specialist = await runAgent(agent, msg.text, ctx);
        return { ok: true, answer: specialist.text };
      },
    }));
    const router = await runLoop({ llm, model, system: routerSystem, tools: routes, userText: msg.text, ctx });
    const answer = specialist ? specialist.text : router.text;
    if (answer) await tg.sendMessage(sender.chat_id, answer);
    return { runId: ctx.runId, answer, steps: [...router.steps, ...(specialist ? specialist.steps : [])] };
  }

  async function onCallback(cb) {
    if (!String(cb.data || '').startsWith('hitl:')) { await tg.answerCallbackQuery(cb.id); return { ignored: 'unknown_prefix' }; }
    const r = await hitl.onTap({ data: cb.data, chatId: cb.from.id, chatType: cb.message && cb.message.chat ? cb.message.chat.type : '' });
    await tg.answerCallbackQuery(cb.id, r.ok ? undefined : r.toast);
    return { tap: r };
  }

  return {
    handleUpdate: (update) => (update.callback_query ? onCallback(update.callback_query) : onMessage(update.message || {})),
    openCards: () => hitl.openCount(),
  };
}
