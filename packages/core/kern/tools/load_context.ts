// Kontext-Dokument nach Namen, gerendert von core.fn_fetch_context. Persönliche Dokumente und die Kinder-Sicht hängen allein an ctx.chatId.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';
import { readRefusal } from '../lib/postgres_select.ts';

export default defineReadTool({
  role: 'context_ro',
  description: 'Fetch the full content of a lazy context document by name (see manifest in your system prompt).',
  fields: { context_name: { type: 'string', required: true, description: 'Name of the lazy context document to load (must match an entry in the manifest)' } },
  async run(input, ctx) {
    try {
      const row = await ctx.db.as('context_ro').one<{ content: string }>('SELECT content FROM core.fn_fetch_context($1, $2)', [input.context_name, ctx.chatId]);
      return row ? { content: row.content } : { ok: false, error: 'No context document with this name is available for this user. Use a name from the manifest.' };
    } catch (err) { return readRefusal(err); }
  },
});
