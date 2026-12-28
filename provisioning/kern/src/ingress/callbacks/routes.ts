// Übrige Folgen von Registry-Knöpfen: Antwort auf eine offene Frage, Eintragen, „Als Text zeigen“ und Nachschau in der KI-Pause.
import { probeModel } from '../../../../../packages/core/kern/lib/llm_probe.ts';
import { listSenders } from '../../../../../packages/core/kern/lib/send_lists.ts';
import type { SendAccess } from '../../../../../packages/core/kern/lib/send_lists.ts';
import { KernError } from '../../types.ts';
import type { ModelClient } from '../../types.ts';
import { sendDuePrompt } from '../due_prompt.ts';
import { choiceAgents } from '../manifest_view.ts';
import type { ManifestView } from '../types.ts';
import type { Result, Route, Tap } from './dispatch.ts';
import { handoffRoute } from './handoff.ts';

// Sender, die nicht zum Eingang gehören. Fehlt einer, bekommt der Nutzer denselben Satz wie nach einem gescheiterten Versuch.
export interface RouteSenders {
  // ok false: abgelehnt, etwa wegen der Rolle
  list?(p: { package: string; list: string; chatId: string }): Promise<{ ok: boolean; sent: boolean; count?: number; reason?: string }>;
  // Liste der vereinbarten Einträge samt [Jetzt eintragen]
  handoffText?(p: { domain: string; chatId: string }): Promise<{ sent: boolean }>;
  llmProbe?(chatId: string): Promise<void>;
}

async function answered(t: Tap, r: Result): Promise<string | undefined> {
  const { then, rollout, continue: next, force_reply: note } = r as Result & { then?: string; rollout?: boolean; continue?: { agent?: string; text?: string; as?: string } | null; force_reply?: { text?: string } };
  let sent = false;
  await t.soft('prompt_card', async () => { ({ sent } = await sendDuePrompt(t.chatId, {
    replied: false, runStartedAt: '', sendNext: then === 'text' ? 'text' : then === 'next' ? 'true' : 'false', agent: '', ...(note?.text ? { noteText: note.text } : {}),
  }, t.d)); });
  const agent = then === 'continue' ? next?.agent?.replace(/^agent\./, '') : undefined;
  // Der Tipp hat den Plan in Kraft gesetzt oder in der Morgen-Nachricht den nächsten Schritt verlangt: Ohne weitere Frage kommt er gleich.
  if (!agent && rollout === true && !sent) await t.soft('plan_rollout', () => t.d.menus.rolloutNext({ chatId: t.chatId, footerKey: '', skip: false, agent: r.domain ? adviserOf(t.d.manifests, String(r.domain)) : next?.agent ?? '', runStartedAt: t.runAt }));
  if (!agent || !choiceAgents(t.d.manifests).has(agent)) return undefined;
  return t.run({ agent, mode: 'advisor', task: next?.text ?? '', tapTask: true, ...(next?.as === 'task' ? {} : { language: false }) });
}

// Mit „agent.“ davor, wie ihn die Datenbank kennt.
function adviserOf(m: ManifestView, domain: string): string {
  const found = [...m.advisors.values()].find((a) => a.domain === domain && a.planStep);
  return found ? `agent.${found.agent}` : '';
}

const tell = (t: Tap, where: string, chatId: string, key: string): Promise<void> => t.soft(where, async () => t.d.tg.sendText(chatId, await t.text(key)));

export const makeRoutes = (s: RouteSenders = {}): readonly Route[] => [
  handoffRoute,
  { prefix: 'q', accepts: () => true, run: answered },
  // Plan-Knopf, während eine Frage des Beraters wartet, oder eine Frage aus der Liste „Offen“: Sie kommt ohne Lauf.
  ...['plan', 'open'].map((prefix): Route => ({ prefix, accepts: (r) => r.then === 'next' || r.rollout === true, run: answered })),
  {
    prefix: 'list', accepts: (r) => r.route === 'list',
    async run(t, r) {
      let key = s.list ? 'core.list.text_refused' : 'core.list.text_unavailable';
      await t.soft('list_text', async () => {
        const o = await s.list?.({ package: String(r.package), list: String(r.list), chatId: t.uid });
        if (o?.sent) key = '';
        else if (o?.ok) key = !o.count && o.reason !== 'send_failed' ? 'core.list.text_empty' : 'core.list.text_unavailable';
      });
      if (key) await tell(t, 'list_text_failed', t.uid, key);
      return undefined;
    },
  },
  {
    prefix: 'handoff', accepts: (r) => r.route === 'handoff_text',
    async run(t, r) {
      let sent = false;
      await t.soft('handoff_text', async () => { sent = (await s.handoffText?.({ domain: String(r.domain), chatId: t.chatId }))?.sent === true; });
      if (!sent) await tell(t, 'handoff_text_failed', t.chatId, 'core.orch.agent_unavailable');
      return undefined;
    },
  },
  {
    prefix: 'llm', accepts: (r) => r.route === 'llm_probe',
    async run(t) {
      await t.soft('llm_probe', () => { if (!s.llmProbe) throw new KernError('definition', 'llm_probe_missing'); return s.llmProbe(t.uid); });
      return undefined;
    },
  },
];

// Mit allen Sendern des Grundpakets, wie im Dienst.
export const coreRoutes = (d: SendAccess & { model: ModelClient }): readonly Route[] =>
  makeRoutes({ ...listSenders(d), llmProbe: async (chatId) => { await probeModel(d, 'button', chatId); } });
