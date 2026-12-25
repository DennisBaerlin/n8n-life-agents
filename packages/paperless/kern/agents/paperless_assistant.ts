// Dokumenten-Assistent: beantwortet Fragen aus den gespeicherten Papieren des Haushalts, nur lesend.
// Kein web_search: Dokumenttext darf nie zur Suchanfrage werden. Zwilling von
// packages/paperless/build/workflows/agent.paperless_assistant.ps1.
import { defineAgent } from '../../../../provisioning/kern/src/types.ts';

export default defineAgent({
  name: 'paperless_assistant',
  usageName: 'agent.paperless_assistant',
  model: { configKey: 'paperless_assistant', effort: 'low', maxTokens: 16000 },
  // Längster sinnvoller Weg: suchen, nachsuchen, lesen, fragen, antworten.
  maxIterations: 6,
  memory: { name: 'paperless_assistant', turns: 10 },
  gates: { packageActive: true, coreOnboarding: true },
  context: { agentName: 'paperless_assistant', manifest: true },
  tools: [
    {
      use: 'core:load_context', as: 'load_context',
      description: 'Fetch the full content of a lazy context document by name (see manifest in your system prompt), e.g. family to resolve who a household member is.',
      fieldHints: { context_name: 'Name of the lazy context document to load (must match an entry in the manifest)' },
    },
    { use: 'paperless:search_documents' },
    { use: 'paperless:get_document' },
    { use: 'paperless:ask_documents' },
  ],
});
