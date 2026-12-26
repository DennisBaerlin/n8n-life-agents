// Der Verteiler als Agent. Er entsteht beim Start aus den Manifesten: Welche Agenten es gibt und wofür, steht nur dort.
import type { AgentDef } from '../types.ts';
import { compose, COMPOSE_KEYS, composeInput } from './compose.ts';
import { runtimeFlags } from './flags.ts';
import { saidNothing } from './markers.ts';
import { netRun, netTask, previousReply } from './net.ts';
import type { ManifestView } from './types.ts';

export function routerAgent(m: ManifestView): AgentDef {
  return {
    name: 'orchestrator',
    usageName: 'agent.orchestrator.main_route',
    model: { configKey: 'orchestrator', effort: 'low', maxTokens: 16000 },
    maxIterations: 6,
    memory: { name: 'orchestrator', turns: 10 },
    gates: { packageActive: false, coreOnboarding: false },
    context: { agentName: 'orchestrator', manifest: false },
    promptTail: (ctx) => runtimeFlags(ctx, m),
    tools: m.routed.map((a) => ({ agent: a.name, description: a.description })),
    childTask: (ctx, agent) => ctx.task + previousReply(ctx.turn?.previous, agent),
    // Kein emptyOk: Sonst fragte die Schleife nach einer leeren Antwort nicht noch einmal.
    unusable: saidNothing,
    onLoopFailure: 'finish',
    afterLoop(ctx, end) {
      const run = netRun(end, ctx.turn?.has_file === true, m);
      return run && { agent: run.agent, task: netTask(run, ctx) };
    },
    memoryText: async (end, ctx) => compose(composeInput(end, m, await ctx.texts({ chatId: ctx.chatId, keys: COMPOSE_KEYS }))).memory ?? undefined,
  };
}
