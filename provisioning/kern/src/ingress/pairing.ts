// Unbekannter Absender: mit „/start <Code>“ anmelden, sonst still; der Owner hört davon höchstens einmal je Stunde. Kein Schritt ruft ein Modell.
import { codeOf } from '../log.ts';
import type { JsonObject, Queryable } from '../types.ts';
import type { Incoming } from './message.ts';
import { once } from './queue.ts';
import type { IngressDeps } from './types.ts';

interface Waiting extends JsonObject { person_id: string; member_chat_id: string }
interface Claim extends Waiting { id: number; role: string | null; full_name: string | null }
type Paired = { pairing: 'staged'; claim: Claim } | { pairing: 'pending'; claim: Waiting } | { pairing: 'ok' | 'invalid' };

const codeIn = (text: string): string | undefined => /^\/start\s+(\S+)/.exec(text.trim())?.[1];

// Nach einem Abbruch kennt das System den neuen Owner schon; seine Nachricht gehört trotzdem noch hierher.
export const wasPairing = (x: Incoming): boolean => x.c.result?.pairing !== undefined;

export async function handleStranger(x: Incoming, d: IngressDeps): Promise<void> {
  const code = codeIn(x.m.text ?? '');
  await (code ? pair(code, x, d) : knock(x, d));
}

async function pair(challenge: string, { c, m, from, chatId, step }: Incoming, d: IngressDeps): Promise<void> {
  const who = { challenge, telegram_user_id: String(from.id), chat_id: chatId };
  const redeem = async (q: Queryable): Promise<Paired> => {
    // Erst als Einladung eines Mitglieds versuchen: Sie wird nur vorgemerkt, verbinden darf erst der Owner.
    const claim = await q.fn<Claim & { staged?: boolean; pending?: boolean }>('agent.fn_claim_pairing_challenge', { ...who, language_code: from.language_code ?? '' });
    if (claim.staged === true) return { pairing: 'staged', claim };
    // Noch ein Tipp auf denselben Link, während der Owner entscheidet: keine Ablehnung und keine zweite Karte.
    if (claim.pending === true) return { pairing: 'pending', claim };
    const owner = await q.one<{ person_id: string }>(`SELECT pp->>'person_id' AS person_id
      FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) pp
      WHERE c.name = 'family' AND pp->>'role' = 'owner' AND NOT (pp ? 'telegram_user_id' AND jsonb_typeof(pp->'telegram_user_id') <> 'null')
      ORDER BY pp->>'person_id' LIMIT 1`);
    const done = await q.fn<{ ok?: boolean }>('agent.fn_consume_pairing_challenge', { ...who, person_id: owner?.person_id ?? '' });
    return { pairing: done.ok === true ? 'ok' : 'invalid' };
  };
  // Ohne pairing: Beim ersten Versuch war der Absender noch bekannt, once gibt das Ergebnis eines anderen Schritts zurück. Eingelöst ist dann nichts.
  const r = await once<Paired | { pairing?: never }>(c, d.db, redeem).then((own) => (own.pairing ? own : d.db.tx('host', redeem))).catch((err: unknown): Paired => {
    // Die fn wirft, wenn es zum richtigen Code keine freie Person gibt; der Code bleibt dann offen.
    if (codeOf(err) !== 'db_p0001') throw err;
    return { pairing: 'invalid' };
  });
  step(`pairing_${r.pairing}`);
  if (r.pairing !== 'staged' && r.pairing !== 'pending') {
    const key = r.pairing === 'ok' ? 'core.orch.pairing_ok' : 'core.orch.pairing_invalid';
    await d.tg.sendText(chatId, (await d.texts({ chatId, keys: [key] })).text(key));
    return;
  }
  // Ohne gekoppelten Owner bräche der Sendefehler hier alles Weitere ab.
  if (r.pairing === 'staged' && d.ownerChatId) await askOwner(r.claim, d);
  // Ihr Chat ist noch keiner Person zugeordnet, darum die Sprache über die Einladung.
  const waiting = await d.db.as('host').one<{ t: string }>("SELECT core.fn_ui_text('core.orch.member_waiting', agent.fn_person_lang($1)->>'lang') AS t", [r.claim.person_id]);
  await d.tg.sendText(r.claim.member_chat_id, waiting!.t);
}

async function askOwner(claim: Claim, d: IngressDeps): Promise<void> {
  const roleKey = `core.enum.role.${claim.role ?? ''}`;
  const t = await d.texts({ keys: ['core.orch.invite_request', 'core.orch.invite_request_unnamed', 'core.orch.btn_confirm', 'core.orch.btn_reject', roleKey] });
  const role = t.has(roleKey) ? t.text(roleKey) : claim.role ?? '?';
  await d.tg.sendText(d.ownerChatId, claim.full_name ? t.fill('core.orch.invite_request', { name: claim.full_name, role }) : t.fill('core.orch.invite_request_unnamed', { role }),
    { unasked: true, buttons: [[{ text: t.text('core.orch.btn_confirm'), data: `confirm:${claim.id}` }, { text: t.text('core.orch.btn_reject'), data: `reject:${claim.id}` }]] });
}

async function knock({ c, from, step }: Incoming, d: IngressDeps): Promise<void> {
  // Ohne knock: Beim ersten Versuch war der Absender noch bekannt, sein Ergebnis gehört einem anderen Schritt.
  const r = await once<{ knock?: { notify?: boolean } }>(c, d.db, async (q) => ({ knock: (await q.one<{ r: { notify?: boolean } }>('SELECT agent.fn_register_knock($1::bigint) AS r', [from.id]))!.r }));
  step('knock');
  if (r.knock?.notify !== true || !d.ownerChatId) return;
  const t = await d.texts({ keys: ['core.orch.unknown_user', 'core.orch.btn_block'] });
  await d.tg.sendText(d.ownerChatId, t.fill('core.orch.unknown_user', { name: from.first_name || '?', uid: String(from.id) }),
    { unasked: true, buttons: [[{ text: t.text('core.orch.btn_block'), data: `block:${from.id}` }]] });
}
