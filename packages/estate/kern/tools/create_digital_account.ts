// Nur Fundorte, nie Passwörter. Ohne username zählt jedes Konto beim selben Anbieter als Dublette.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { enumLine, isYes, personLine, textLine } from '../lib/card.ts';
import { find, ownerPerson, refuse } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Add a NEW digital-estate account to the register WITHOUT any password. access_path, twofa_hint and seed_backup_location are LOCATION references only (where a password manager or backup lives), NEVER the secret itself. seed_backup_location is only valid for category crypto. Mark the key account (usually e-mail) that gates all other resets.',
  fields: {
    provider: { type: 'string', required: true, description: 'Provider/service name' },
    category: { type: 'string', required: true, description: 'email, social, cloud, finance, crypto, commerce, media or other' },
    owner_person: { type: 'string', description: 'Household member the account belongs to; empty for a shared account' },
    username: { type: 'string', description: 'Username/login (never the password)' },
    is_key_account: { type: 'string', description: 'true if this is the key account (e.g. e-mail) that gates other resets' },
    desired_action: { type: 'string', description: 'delete, memorialize, transfer or keep; empty if undecided' },
    access_path: { type: 'string', description: 'LOCATION reference for the access (e.g. password manager X, master in the safe) - never the password' },
    legacy_contact_status: { type: 'string', description: 'configured, not_configured or unavailable' },
    twofa_hint: { type: 'string', description: 'LOCATION of the 2FA device/backup codes - never the codes' },
    seed_backup_location: { type: 'string', description: 'For crypto only: LOCATION of the seed-phrase backup - never the seed phrase' },
    notes: { type: 'string', description: 'Free-text notes' },
  },
  action: 'the create_digital_account action',
  write: { fn: 'estate.fn_create_digital_account', role: 'estate_rw' },
  async params({ owner_person, ...entry }, ctx) {
    if ((await find(ctx, 'digital_account', entry.provider, entry.username)).hits >= 1) {
      return refuse(`A digital account for '${entry.provider}' with this username already exists. I will NOT create a duplicate. Use the update tool, or pass the exact username to distinguish two accounts at the same provider.`);
    }
    const who = await ownerPerson(ctx, owner_person, 'a shared account');
    if ('ok' in who) return who;
    return withCard({ chat_id: ctx.chatId, owner_person_id: who.id, ...entry }, who.name);
  },
  card: (p, _preview, person) => ({
    title: 'estate.hitl.create_digital_account', card_kind: 'create',
    lines: [
      textLine('estate.label.provider', p.provider),
      enumLine('estate.label.category', 'estate.enum.digital_category', p.category),
      textLine('estate.label.username', p.username, true),
      personLine('core.label.person', person, 'estate.value.household_shared'),
      { label: 'estate.label.key_account', kind: 'key', value: isYes(p.is_key_account) ? 'estate.value.key_account_yes' : 'estate.value.key_account_no' },
      enumLine('estate.label.death_action', 'estate.enum.digital_action', p.desired_action || 'open'),
      enumLine('estate.label.legacy_function', 'estate.enum.legacy_status', p.legacy_contact_status, true),
      // Fehlt der Zugangsweg, steht hier der Leer-Strich: die Lücke soll auffallen.
      textLine('estate.label.access_path', p.access_path),
      textLine('estate.label.twofa_location', p.twofa_hint, true),
      textLine('estate.label.seed_backup_location', p.seed_backup_location, true),
      textLine('estate.label.notes', p.notes, true),
    ],
  }),
  result: (r) => ({ digital_account_id: r.digital_account_id, is_key_account: r.is_key_account }),
});
