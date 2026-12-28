import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';

export default defineWriteTool({
  action: 'the invite_household_member action',
  description: 'Issue a member invitation (OWNER ONLY). When the household owner wants an EXISTING family member to use the bot from their own Telegram ("invite my daughter Lisa", "lade meine Tochter ein", "Partner einladen"), call this with the person name. Returns a one-time deep link the owner shares out-of-band; the member redeems it and the owner confirms by button before access becomes active. NOT for capturing NEW people (that is onboarding via tool_set_household_facts), and the tool itself rejects non-owner callers.',
  fields: {
    person_name: { type: 'string', required: true, description: 'Name of the existing household member to invite (first name or full name as stored in the family facts)' },
  },
  write: { fn: 'agent.fn_invite_household_member', role: 'host' },
  params: (input, ctx) => ({ chat_id: ctx.chatId, person_name: input.person_name }),
  // Der Probelauf prüft Owner und Person und nennt sie. Sein Code ist zurückgerollt und gilt nie.
  card: (_p, preview) => ({
    title: 'core.hitl.invite_household_member', card_kind: 'create',
    lines: [
      { label: 'core.label.person', kind: 'text', value: preview.full_name },
      { label: 'core.label.role', kind: 'enum', enum: 'core.enum.role', value: preview.role },
      { kind: 'note', value: 'core.note.invite_link' },
    ],
  }),
  result: (r) => ({ person: r.full_name, role: r.role, expires_at: r.expires_at }),
  async after(_p, r, ctx) {
    const row = await ctx.db.as('host').one<{ bot: string }>('SELECT core.fn_app_bot_username() AS bot');
    return { deep_link: `https://t.me/${row!.bot}?start=${r.challenge}` };
  },
});
