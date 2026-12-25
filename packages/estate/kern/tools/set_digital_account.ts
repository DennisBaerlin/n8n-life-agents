import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { boolLine, enumLine, textLine } from '../lib/card.ts';
import { findOne } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Change an existing digital-estate account (partial update). Identify it by provider (add username to disambiguate). NEVER a password - only location references. seed_backup_location stays valid only when the effective category is crypto.',
  fields: {
    provider: { type: 'string', required: true, description: 'Current provider name to identify the account' },
    username: { type: 'string', description: 'Optional username filter to disambiguate' },
    new_provider: { type: 'string', description: 'New provider name' },
    new_username: { type: 'string', description: 'New username' },
    new_category: { type: 'string', description: 'New category' },
    is_key_account: { type: 'string', description: 'true or false' },
    desired_action: { type: 'string', description: 'delete, memorialize, transfer or keep' },
    access_path: { type: 'string', description: 'LOCATION reference for the access - never the password' },
    legacy_contact_status: { type: 'string', description: 'configured, not_configured or unavailable' },
    twofa_hint: { type: 'string', description: 'LOCATION of 2FA - never the codes' },
    seed_backup_location: { type: 'string', description: 'For crypto only: LOCATION of the seed backup - never the seed phrase' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the set_digital_account action',
  write: { fn: 'estate.fn_set_digital_account', role: 'estate_rw' },
  async params({ provider, username, ...change }, ctx) {
    const hit = await findOne(ctx, 'digital_account', provider, username, { what: 'account', ask: 'Ask which one (add the username), or check the provider.' });
    if ('ok' in hit) return hit;
    return withCard({ chat_id: ctx.chatId, digital_account_id: hit.id, ...change }, provider);
  },
  card: (p, _preview, provider) => ({
    title: 'estate.hitl.set_digital_account', card_kind: 'change',
    lines: [
      textLine('estate.label.account', provider),
      textLine('estate.label.new_provider', p.new_provider, true),
      textLine('estate.label.new_username', p.new_username, true),
      enumLine('estate.label.new_category', 'estate.enum.digital_category', p.new_category, true),
      boolLine('estate.label.key_account', p.is_key_account),
      enumLine('estate.label.death_action', 'estate.enum.digital_action', p.desired_action, true),
      enumLine('estate.label.legacy_function', 'estate.enum.legacy_status', p.legacy_contact_status, true),
      textLine('estate.label.access_path', p.access_path, true),
      textLine('estate.label.twofa_location', p.twofa_hint, true),
      textLine('estate.label.seed_backup_location', p.seed_backup_location, true),
      textLine('estate.label.notes', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ digital_account_id: r.digital_account_id }),
});
