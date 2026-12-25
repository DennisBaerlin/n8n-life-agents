import { defineReadTool } from '../../../../../../src/types.ts';

export default defineReadTool({
  description: 'Looks up a word in the demo archive (text of the tool file).',
  fields: { query: { type: 'string', required: true, description: 'The word (text of the tool file)' } },
  run: (i) => Promise.resolve({ ok: true, entry: `demo entry for ${i.query}` }),
});
