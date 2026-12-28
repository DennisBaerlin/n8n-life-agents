import { defineAgent } from '../../../../../../src/types.ts';

export default defineAgent({
  name: 'demo_router',
  usageName: 'agent.demo_router',
  model: { configKey: 'demo_router', effort: 'low', maxTokens: 512 },
  maxIterations: 4,
  memory: { name: 'demo_router', turns: 4 },
  gates: { packageActive: true, coreOnboarding: false },
  context: { agentName: 'demo_router', manifest: false },
  tools: [{ agent: 'demo_agent' }, { use: 'demo_svc:lookup' }],
});
