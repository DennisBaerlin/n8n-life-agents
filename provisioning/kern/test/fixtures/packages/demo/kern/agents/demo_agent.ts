import { defineAgent } from '../../../../../../src/types.ts';

export default defineAgent({
  name: 'demo_agent',
  usageName: 'agent.demo_agent',
  model: { configKey: 'demo_agent', effort: 'low', maxTokens: 1024 },
  maxIterations: 8,
  memory: { name: 'demo_agent', turns: 6 },
  gates: { packageActive: true, coreOnboarding: true },
  context: { agentName: 'demo_agent', manifest: false },
  tools: [{ use: 'demo:list_notes' }, { use: 'demo:note_info' }, { use: 'demo:note_approval' }, { use: 'demo:note_owner' }, { use: 'demo:note_self' }],
});
