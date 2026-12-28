import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Delete a digital-estate account from the register. Identify it by provider (add username to disambiguate).',
  fields: {
    provider: { type: 'string', required: true, description: 'Provider name to identify the account' },
    username: { type: 'string', description: 'Optional username filter to disambiguate' },
  },
  action: 'the delete_digital_account action',
  write: { fn: 'estate.fn_delete_digital_account', role: 'estate_rw' },
  async params(i, ctx) {
    const hit = await findOne(ctx, 'digital_account', i.provider, i.username, { what: 'account', ask: 'Ask which one (add the username), or check the provider.' });
    if ('ok' in hit) return hit;
    return { chat_id: ctx.chatId, provider: i.provider, username: i.username };
  },
  card: (p) => ({
    title: 'estate.hitl.delete_digital_account', card_kind: 'delete',
    lines: [
      textLine('estate.label.provider', p.provider),
      textLine('estate.label.username', p.username, true),
      { kind: 'note', value: 'estate.note.entry_deleted' },
    ],
  }),
  result: (r) => ({ action: r.action, digital_account_id: r.digital_account_id }),
});
