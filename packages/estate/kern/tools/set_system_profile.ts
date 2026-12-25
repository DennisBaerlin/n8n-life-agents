// Eine Zeile je Haushalt; nur Fundorte, nie der Schlüssel selbst.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import { textLine } from '../lib/card.ts';

export default defineWriteTool({
  description: 'Record or update the household SYSTEM PROFILE: where the OFFLINE copy of the backup key is kept, where the system runs, and how to reach admin/restore help. LOCATION references ONLY - NEVER the backup key, a password or any secret. One household record (partial update). This is the emergency info a survivor needs to reach or restore the system if it is down.',
  fields: {
    backup_key_location: { type: 'string', description: 'LOCATION of the OFFLINE copy of the backup key (e.g. envelope in the safe) - NEVER the key itself' },
    system_location: { type: 'string', description: 'Where the system runs (host/provider/location)' },
    admin_access: { type: 'string', description: 'How to reach admin/restore help (a person/contact) - no passwords' },
    restore_hint: { type: 'string', description: 'Pointer to the restore procedure/documentation' },
    notes: { type: 'string', description: 'Free-text notes (references only, no secrets)' },
  },
  action: 'the set_system_profile action',
  write: { fn: 'estate.fn_set_system_profile', role: 'estate_rw' },
  params: (i, ctx) => ({ chat_id: ctx.chatId, ...i }),
  card: (p) => ({
    title: 'estate.hitl.set_system_profile', card_kind: 'change',
    lines: [
      textLine('estate.label.system_location', p.system_location, true),
      textLine('estate.label.admin_access', p.admin_access, true),
      textLine('estate.label.backup_key_location', p.backup_key_location, true),
      textLine('estate.label.restore_hint', p.restore_hint, true),
      textLine('estate.label.hints', p.notes, true),
      { kind: 'note', value: 'core.note.unchanged_fields' },
    ],
  }),
  result: (r) => ({ created: r.created }),
});
