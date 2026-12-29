// Übersetzt die Knoten-Namen der Eingangs-Fälle (tests/agent/core/real_ingress_cases*.json) in das, was der Kern an ihrer Stelle tut.
// Beobachtet wird, was wirklich geschah: Schritte im Protokoll, Läufe in der Datenbank, Anfragen an Telegram und das Modell.
import type { LevelResult } from '../src/agent.ts';
import { splitHandover, stripMarkers } from '../src/ingress/markers.ts';
import type { Turn } from '../src/ingress/turn.ts';
import type { Json, JsonObject } from '../src/types.ts';
import { text } from './helpers.ts';
import type { TgCall } from './helpers.ts';

export interface SeenStep { kind: string; name: string | null; ref: string | null; ok: boolean | null; code: string | null; content: { input?: Json; result?: Json } | null }
export interface SeenRun { run_id: string; parent_run_id: string | null; name: string; chat_id: string | null; state: string; error_code: string | null; task: string | null; answered: boolean; steps: SeenStep[] }
// Ein Aufruf von finishTurn und was dabei an Telegram ging.
export interface Finish { runId: string; turn: Turn; result: LevelResult; calls: TgCall[] }
export interface Observed {
  // chat = wer schrieb oder tippte; data = Daten des Knopfs, '' bei einer Nachricht
  chat: string; owner: string; data: string;
  steps: { update_id: number; step: string }[];
  runs: SeenRun[]; finished: Finish[]; calls: TgCall[];
  models: { system: string; tools: string[] }[];
  reactions: JsonObject[]; followup: string | null; routerMemory: string | null;
}

// Ausgaben des Knotens, eine je Lauf; leer = er lief nicht.
type Probe = (o: Observed) => string[];

// ---- Anfragen an Telegram -------------------------------------------------------------------------------------------
type Button = { text?: string; callback_data?: string };
export function keyboard(c: TgCall): Button[][] | null {
  const raw = c.body.reply_markup;
  const markup = (typeof raw === 'string' ? JSON.parse(raw) : raw) as { inline_keyboard?: Button[][] } | undefined;
  return markup?.inline_keyboard ?? null;
}
export const buttons = (c: TgCall): string[] => (keyboard(c) ?? []).flat().map((b) => b.callback_data ?? '');
const words = (c: TgCall): string => String(c.body.text ?? c.body.caption ?? '');
const sent = (calls: readonly TgCall[], method = 'sendMessage'): TgCall[] => calls.filter((c) => c.method === method);
const plain = (calls: readonly TgCall[]): string[] => sent(calls).filter((c) => !keyboard(c)).map(words);
const withButton = (calls: readonly TgCall[], pattern: RegExp): string[] => sent(calls).filter((c) => buttons(c).some((b) => pattern.test(b))).map(words);
// Fester Satz des Katalogs, in welcher Sprache auch immer.
const saying = (calls: readonly TgCall[], ...keys: string[]): string[] => {
  const known = new Set(keys.flatMap((key) => ['de', 'en', 'ko'].map((lang) => text(key, lang))));
  return calls.map(words).filter((w) => known.has(w));
};

// ---- Bausteine --------------------------------------------------------------------------------------------------------
const step = (...names: string[]): Probe => (o) => o.steps.filter((s) => names.includes(s.step)).map((s) => s.step);
const tapped = (name: 'tap_fixed' | 'tap_registry', data: RegExp = /./): Probe => (o) => (data.test(o.data) ? step(name)(o) : []);
const finished = (o: Observed, ...modes: Turn['mode'][]): Finish[] => o.finished.filter((f) => modes.includes(f.turn.mode));
const agentOf = (o: Observed, f: Finish): string => o.runs.find((r) => r.run_id === f.runId)?.name ?? '';
const taskOf = (o: Observed, updateId: number): string => {
  const f = o.finished.find((x) => x.turn.update_id === updateId);
  return o.runs.find((r) => r.run_id === f?.runId)?.task ?? '';
};
const named = (o: Observed, name: string): SeenRun[] => o.runs.filter((r) => r.name === name);
// Knopf-Lauf eines Agenten, als Paket-Name des Falls: finance trifft finance und finance_advisor.
const tapRun = (mode: Turn['mode'], is: (agent: string) => boolean): Probe => (o) => finished(o, mode).map((f) => agentOf(o, f)).filter(is);
const refused = (runs: readonly SeenRun[], code: string): string[] => runs.filter((r) => r.steps.some((s) => s.name === 'refused' && s.code === code)).map((r) => r.name);
const thought = (runs: readonly SeenRun[]): string[] => runs.filter((r) => r.steps.some((s) => s.kind === 'model')).map((r) => r.name);
const tool = (o: Observed, name: string): SeenStep[] => o.runs.flatMap((r) => r.steps).filter((s) => s.kind === 'tool' && s.name === name);
const isNet = (s: SeenStep): boolean => s.ref?.startsWith('toolu_handover_') === true;
const router = (o: Observed): SeenStep[] => named(o, 'orchestrator').flatMap((r) => r.steps).filter((s) => s.kind === 'tool');
// Der eine Fach-Agent des Falls; der Verteiler bietet nur Agenten an.
const special = (o: Observed): Observed['models'] => o.models.filter((m) => !m.tools.some((t) => t.startsWith('Call_agent_')));
const guide = (household: boolean): Probe => (o) => (special(o).some((m) => m.tools.includes('postgres_select') === household) ? thought(named(o, 'guide')) : []);
const overview: Probe = (o) => withButton(o.calls, /^onboarding:_area:/);
const reply: Probe = (o) => finished(o, 'router', 'command').flatMap((f) => plain(f.calls));
const onButton = (o: Observed): boolean => step('tap_registry')(o).length > 0 && !o.finished.length;
const notices = (o: Observed, chat: string): TgCall[] => (onButton(o) ? sent(o.calls).filter((c) => String(c.body.chat_id) === chat) : []);
const edits = (method: string): Probe => (o) => sent(o.calls, method).map(words);

const NODES: Record<string, Probe> = {
  // runtime steht hier fest, denn im Dienst gibt es keinen Vermittler. Was dieser wirklich angibt, prüfen dieselben Fälle am Vermittler in
  // scripts/dev/real_ingress_test.ps1.
  'agent.sub_dispatch_agent > Start': (o) => o.runs.filter((r) => r.name !== 'orchestrator').map((r) => JSON.stringify({ agent: r.name, runtime: 'kern', chat_id: r.chat_id, task: r.task })),
  // Eingang. Der Kern unterscheidet im Protokoll nicht, welcher Filter griff.
  'Private chat?': step('filtered'),
  'Human message?': step('filtered'),
  'Answer group tap': step('ack_group'),
  'Message update?': step('recorded'),
  'Ingress record': step('recorded'),
  'Trigger normalize': (o) => o.steps.filter((s) => s.step === 'claimed').map((s) => taskOf(o, s.update_id)),
  'React heart': step('thanks'),
  'Reply card open': step('card_locked'),
  'Finish card lock': (o) => o.finished.filter((f) => o.runs.some((r) => r.run_id === f.runId && r.answered)).map((f) => f.runId),
  'Chat message normalization branch 1': (o) => o.steps.filter((s) => s.step === 'kind_text').map((s) => taskOf(o, s.update_id)),
  'Chat message normalization branch 2': (o) => o.steps.filter((s) => s.step === 'kind_voice').map((s) => taskOf(o, s.update_id)),
  'Chat message normalization document': (o) => named(o, 'orchestrator').map((r) => r.task ?? '').filter((t) => t.includes(' type=document')),
  'Chat message normalization photo': (o) => named(o, 'orchestrator').map((r) => r.task ?? '').filter((t) => t.includes(' type=photo')),
  'Claim seen reaction': (o) => o.reactions.filter((r) => r.kind === 'seen').map((r) => JSON.stringify(r)),
  'Transcribe voice': step('voice'),
  'Reply voice unavailable': (o) => (step('voice_failed')(o).length ? [plain(o.calls).join('\n')] : []),
  'Voice notify gate': step('voice_owner_note'),
  'Reply unsupported type': step('unsupported_type'),
  // Ein Sticker endet ohne eigenen Schritt: angenommen, aber kein Lauf und keine Nachricht.
  'Unsupported type?': (o) => (o.runs.length || sent(o.calls).length ? step('unsupported_type')(o) : step('claimed')(o)),
  // Befehle und Anmeldung
  'Send welcome new': step('welcome_new'),
  'Send welcome back': step('welcome_back'),
  'Send welcome member': step('welcome_member'),
  'Send help': step('help'),
  'Send help cb': tapped('tap_fixed', /^help:/),
  'Send onboarding menu': step('menu_onboarding'),
  'Send stale overview': (o) => (/^onboarding:(?!_area)/.test(o.data) ? overview(o) : []),
  'Send language picker': step('menu_language'),
  'Send member language picker': (o) => (o.data.startsWith('confirm:') ? withButton(o.calls, /^lang:/) : []),
  'Send persona picker': step('menu_persona'),
  'Send reminders menu': step('menu_reminders'),
  'Send reminders menu cb': (o) => (o.data.startsWith('rem:') ? withButton(o.calls, /^rem:/) : []),
  'Send cost report': step('menu_cost'),
  'Send open list': step('open_list'),
  'Reply member waiting': step('pairing_staged', 'pairing_pending'),
  'Resolve pairing target': step('pairing_staged'),
  // Verteiler und Antwort
  'Orchestrator agent': (o) => named(o, 'orchestrator').map((r) => r.task ?? ''),
  'Relay compose': (o) => finished(o, 'router').map((f) => f.calls.map(words).join('\n')),
  'Relay final': (o) => finished(o, 'router').map((f) => f.calls.map(words).join('\n')),
  'Handover check': (o) => finished(o, 'router').map((f) => f.runId),
  'Has text?': (o) => finished(o, 'router').map((f) => f.runId),
  'Run handover': (o) => router(o).filter(isNet).map((s) => String(s.name)),
  'Agent error reply': (o) => o.runs.filter((r) => r.state === 'failed').map((r) => String(r.error_code)),
  'Router memory signal': (o) => (/^(NO)?FRAME$/.test(o.routerMemory ?? '') ? [o.routerMemory!] : []),
  'Send a text message': reply,
  'Send a text message split': reply,
  'Send sticker': (o) => sent(o.calls, 'sendSticker').map((c) => JSON.stringify(c.body)),
  // Das „Gesehen“ einer Datei kommt vor dem Lauf und zählt hier nicht.
  'Send reaction': (o) => finished(o, 'router').flatMap((f) => sent(f.calls, 'setMessageReaction')).map((c) => JSON.stringify(c.body)),
  'Next step at send': (o) => finished(o, 'router').flatMap(({ result: r }) => (r.kind === 'done' && stripMarkers(r.output).nextStep ? [r.output] : [])),
  'Send with next step': (o) => finished(o, 'router').flatMap((f) => withButton(f.calls, /^(onboarding|plan):/)),
  'Send due prompt': (o) => withButton(o.calls, /^q:/),
  'Reply prompt missing': (o) => saying(finished(o, 'router').flatMap((f) => f.calls), 'core.orch.relay_empty'),
  // Knöpfe
  'Dispatch callback': step('tap_registry'),
  'Discard non-owner callback': step('tap_stranger'),
  'Run cron on': tapped('tap_fixed', /^cron_on:/),
  'Run cron off': tapped('tap_fixed', /^cron_off:/),
  'Run block knocker': tapped('tap_fixed', /^block:/),
  'Run unblock knocker': tapped('tap_fixed', /^unblock:/),
  'Answer dispatched cb': (o) => (onButton(o) && !o.data.startsWith('list:') ? edits('answerCallbackQuery')(o) : []),
  'Answer unknown onboarding cb': (o) => saying(sent(o.calls, 'answerCallbackQuery'), 'core.toast.area_unavailable'),
  'Mark tapped (dispatched)': (o) => (step('tap_registry')(o).length ? [...edits('editMessageText')(o), ...edits('editMessageCaption')(o)] : []),
  'Send registry reply': (o) => notices(o, o.chat).map(words),
  'Note for owner': step('owner_note'),
  'Send choice card': (o) => notices(o, o.chat).filter(keyboard).map(words),
  'Prompt card': (o) => (step('tap_registry')(o).length ? [...withButton(o.calls, /^q:/), ...sent(o.calls, 'sendPhoto').map(words)] : []),
  'Offer undo': (o) => withButton(o.calls, /^learn:undo:/),
  'Run onboarding cb': tapRun('onboarding', () => true),
  'Button handover reply': (o) => finished(o, 'advisor_net').map((f) => f.runId),
  // Nahm niemand die Abgabe an, sagt es schon der erste Lauf.
  'Relay prompt handover split': (o) => o.finished.filter((f) => f.turn.mode === 'advisor_net' || (f.turn.mode === 'advisor' && f.result.kind === 'done' && splitHandover(f.result.output, []).cut)).flatMap((f) => plain(f.calls)),
  'Relay prompt handover send choice': (o) => finished(o, 'advisor_net').flatMap((f) => withButton(f.calls, /^q:/)),
  'Run list as text': tapped('tap_registry', /^list:/),
  'Notify list text failed': (o) => (o.data.startsWith('list:') ? saying(o.calls, 'core.list.text_refused', 'core.list.text_unavailable', 'core.list.text_empty') : []),
  'Handoff text missing?': tapped('tap_registry', /^handoff:.*:text$/),
  'Notify handoff text failed': (o) => (o.data.startsWith('handoff:') ? saying(o.calls, 'core.orch.agent_unavailable') : []),
  'Set followup handover': (o) => (router(o).some(isNet) && o.followup ? [o.followup] : []),

  // Knoten in Unter-Abläufen: „<Ablauf> > <Knoten>“
  'core.sub_send_onboarding_menu > Send overview': overview,
  'core.sub_send_chat_prompt > Send card 2': (o) => withButton(o.calls, /^q:/),
  'core.sub_mark_tapped > Build mark': edits('editMessageText'),
  'core.sub_mark_tapped > Edit tapped caption': edits('editMessageCaption'),
  'agent.guide > Guide Agent': guide(true),
  'agent.guide > Guide Agent (personal)': guide(false),
  'agent.guide > postgres_select': (o) => tool(o, 'postgres_select').map((s) => JSON.stringify(s.content)),
  'agent.monitor > Monitor Agent': (o) => thought(named(o, 'monitor')),
  'agent.sub_dispatch_agent > Household only': (o) => refused(o.runs, 'household_only'),
  // Was der Router vom Fach-Agenten zurückbekam.
  'agent.sub_dispatch_agent > Kern answer': (o) => router(o).filter((s) => s.content?.result !== undefined).map((s) => JSON.stringify(s.content!.result)),
  'agent.sub_dispatch_agent > Run agent': (o) => thought(o.runs.filter((r) => r.name !== 'orchestrator')),
  // Erst der zweite Lauf zeigt, dass die Kette nach dem Knopf von selbst weiterlief; runtime steht fest wie oben beim Vermittler.
  'core.sub_handoff_next > Start': (o) => (o.data.startsWith('handoff:') ? o.runs.filter((r) => !r.parent_run_id).slice(1).map((r) => JSON.stringify({ agent: r.name, runtime: 'kern', task: r.task })) : []),
  'agent.tool_send_handoff_overview > Send overview': (o) => tool(o, 'tool_send_handoff_overview').map((s) => JSON.stringify(s.content)),
  'agent.tool_send_handoff_overview > Mark overview': (o) => tool(o, 'tool_send_handoff_overview').filter((s) => (s.content?.result as { sent?: boolean } | null)?.sent === true).map((s) => JSON.stringify(s.content)),
  'agent.tool_show_list > Send list': (o) => (tool(o, 'tool_show_list').length ? sent(o.calls).map(words) : []),
  'agent.tool_show_list > Send photo': (o) => (tool(o, 'tool_show_list').length ? sent(o.calls, 'sendPhoto').map(words) : []),
  'agent.tool_show_list > Send photo again': (o) => (tool(o, 'tool_show_list').length ? sent(o.calls, 'sendPhoto').slice(1).map(words) : []),
};

// Namen, die einen Agenten oder ein Paket tragen.
const FAMILIES: [RegExp, (name: string) => Probe][] = [
  [/^Call 'agent\.(\w+)'$/, (agent) => (o) => router(o).filter((s) => s.name === `Call_agent_${agent}` && !isNet(s)).map((s) => String(s.name))],
  [/^Run onboarding (\w+)$/, (pkg) => tapRun('onboarding', (a) => a === pkg || a.startsWith(`${pkg}_`))],
  [/^Run plan (\w+)$/, (pkg) => (o) => (o.data.startsWith('plan:') ? tapRun('advisor', (a) => a === `${pkg}_advisor`)(o) : [])],
  [/^Run prompt (\w+)$/, (pkg) => (o) => (o.data.startsWith('q:') ? tapRun('advisor', (a) => a === `${pkg}_advisor`)(o) : [])],
  [/^Run prompt (\w+) entry$/, (pkg) => (o) => (o.data.startsWith('q:') ? tapRun('advisor', (a) => a === pkg)(o) : [])],
  [/^Relay prompt (\w+) split$/, (pkg) => (o) => finished(o, 'advisor').filter((f) => agentOf(o, f).startsWith(pkg)).flatMap((f) => plain(f.calls))],
  [/^Set followup onboarding (\w+)$/, (pkg) => (o) => (finished(o, 'onboarding').length && o.followup?.startsWith(`agent.${pkg}`) ? [o.followup] : [])],
  [/^core\.sub_send_onboarding_menu > Send area (\w+)$/, (pkg) => (o) => (o.data === `onboarding:_area:${pkg}` ? sent(o.calls).map(words) : [])],
  [/^agent\.(\w+) > Start agent\.\1$/, (agent) => (o) => named(o, agent).map((r) => JSON.stringify({ task: r.task }))],
  [/^agent\.(\w+) > Build Agent Input$/, (agent) => (o) => (thought(named(o, agent)).length ? special(o).map((m) => m.system) : [])],
  [/^agent\.(\w+) > Household only$/, (agent) => (o) => refused(named(o, agent), 'household_only')],
];

export function probeOf(node: string): Probe | undefined {
  if (Object.hasOwn(NODES, node)) return NODES[node];
  for (const [pattern, make] of FAMILIES) {
    const name = pattern.exec(node)?.[1];
    if (name) return make(name);
  }
  return undefined;
}

export function outputs(node: string, o: Observed): string[] {
  const probe = probeOf(node);
  if (!probe) throw new Error(`Knoten ohne Eintrag in ingress_steps.ts: ${node}`);
  return probe(o);
}

export interface NodeNames { expected_sub?: string; expected_node?: string; expected_not_ran?: string[]; expected_not_node?: string; expect_node?: string; forbid_node?: string; diag_nodes?: string[]; together_node?: string; expected_node_runs?: Record<string, number> }
export const inSub = (c: NodeNames, node: string): string => (c.expected_sub ? `${c.expected_sub} > ${node}` : node);
// Alle Knoten, die ein Fall nennt.
export const nodesOf = (c: NodeNames): string[] => [
  ...[c.expected_node, ...(c.expected_not_ran ?? [])].filter((n) => n !== undefined).map((n) => inSub(c, n)),
  ...[c.expected_not_node, c.expect_node, c.forbid_node, c.together_node, ...(c.diag_nodes ?? []), ...Object.keys(c.expected_node_runs ?? {})].filter((n) => n !== undefined),
];
