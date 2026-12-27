// Aus dem Ende des Verteiler-Laufs wird die Antwort: Was die Spezialisten sagten, geht wörtlich hinaus, der Verteiler gibt nur Signale.
// Reihenfolge der Regeln wie im Knoten „Relay compose“ des n8n-Verteilers; die Zwillings-Probe im Test vergleicht beide.
import type { JsonObject, LoopEnd, Renderer, StepNote } from '../types.ts';
import { choiceAgents } from './manifest_view.ts';
import { splitHandover, stripMarkers } from './markers.ts';
import type { ManifestView } from './types.ts';

// Texte, die compose braucht; der Aufrufer lädt sie vorher.
export const COMPOSE_KEYS = ['core.orch.agent_unavailable', 'core.orch.handover_open', 'core.orch.handover_part', 'core.orch.relay_empty', 'core.orch.step_limit'] as const;

// Länger passt eine Antwort nicht samt Knöpfen in eine Nachricht.
export const MAX_CHOICE_TEXT = 3800;
// Wer außer dem Verteiler selbst den nächsten Einrichtungs-Schritt anbieten darf.
const NEXT_STEP_AGENT = 'guide';

// net = Ergebnis des Laufs aus afterLoop; er steht nicht mehr in end.steps. emptyOk = Berater, choiceAgents = wer Knöpfe anbieten darf.
export interface ComposeInput {
  end: LoopEnd; net: StepNote | null; netFailed: boolean;
  specialists: readonly string[]; emptyOk: ReadonlySet<string>; choiceAgents: ReadonlySet<string>; t: Pick<Renderer, 'text'>;
}
export interface Composed {
  body: string; replyOk: boolean; silent: boolean;
  // Leere Antwort eines Beraters: Die fällige Karte sagt es.
  awaitPrompt: boolean;
  // Abgegeben, und niemand übernahm.
  open: boolean;
  signal: 'FRAME' | 'NOFRAME' | null; mood: 'LOVE' | 'CHEER' | 'RELIEF' | 'FUN' | null; reactOnly: boolean;
  // answerAgent = wer zuletzt antwortete; schwieg ein Berater nur, dieser.
  hasParts: boolean; choices: string[] | null; choiceAgent: string | null; nextMarker: boolean; answerAgent: string | null;
  // Fürs Gedächtnis des Verteilers; null nach einem Fehler.
  memory: string | null;
}

// Aus dem Ende des Verteiler-Laufs. Antwort und Gedächtnis müssen dieselbe Eingabe sehen, darum rechnen finishTurn und memoryText beide hiermit.
export function composeInput(end: LoopEnd, m: ManifestView, t: ComposeInput['t']): ComposeInput {
  const net = end.steps.findLast((s) => s.id.startsWith('toolu_handover_')) ?? null;
  return {
    end: { ...end, steps: end.steps.filter((s) => s !== net) }, net, netFailed: !!net && (!net.ok || !!(net.result as JsonObject | null)?.error),
    specialists: m.routed.map((a) => a.name), emptyOk: new Set(m.routed.filter((a) => a.emptyOk).map((a) => a.name)), choiceAgents: choiceAgents(m), t,
  };
}

const agentOf = (tool: string): string => tool.replace(/^Call_+agent_/, '').replace(/_+$/, '');
const outputOf = (s: StepNote): string => { const o = (s.result as JsonObject | null)?.output; return typeof o === 'string' ? o.trim() : ''; };
// Leer und trotzdem gültig: Der Berater hat eine Karte vorgeschlagen.
const validEmpty = (s: StepNote): boolean => { const r = s.result as JsonObject | null; return s.ok && typeof r?.output === 'string' && !r.error && r.ok !== false; };

// Fester Text, wenn niemand eine Abgabe übernahm; rests = was darin schon beantwortet sein kann.
export function openText(rests: readonly string[], t: ComposeInput['t']): string {
  const said = rests.filter(Boolean);
  return said.length ? `${t.text('core.orch.handover_part')}\n${said.join('\n\n')}` : t.text('core.orch.handover_open');
}

interface Part { agent: string; text: string; hand: boolean; marked: boolean; choices: string[] | null }

export function compose(i: ComposeInput): Composed {
  const { t } = i;
  const own = splitHandover(i.end.text.trim(), i.specialists);
  const router = stripMarkers(own.text);
  const raw = router.text;
  // Nach einem Fehler des Verteilers gilt nur noch, was das Datei-Netz brachte.
  const steps = i.end.kind === 'answer' ? i.end.steps : [];

  const [first = '', ...more] = raw.split('\n');
  const afterFirst = more.join('\n').trim();
  const signal = (/^\W*(NOFRAME|FRAME)\b/i.exec(raw)?.[1]?.toUpperCase() ?? null) as Composed['signal'];
  const words = first.split(/[^A-Za-z]+/).filter(Boolean).map((w) => w.toUpperCase());
  const signalLine = signal !== null && words[0] === signal && (words.length === 1 || (words.length === 2 && /^(LOVE|CHEER|RELIEF|FUN)$/.test(words[1]!)));
  const isReact = !steps.length && /^\W*REACT\b/i.test(first);
  const mood = (isReact || (signalLine && signal === 'FRAME') ? /\b(LOVE|CHEER|RELIEF|FUN)\b/i.exec(first)?.[1]?.toUpperCase() ?? null : null) as Composed['mood'];

  const hands: { cut: boolean; rest: string }[] = [];
  const parts = new Map<string, Part>();
  let quietAdvisor: string | null = null;
  let noReply = false;
  const take = (agent: string, output: string, empty: boolean): void => {
    const h = splitHandover(output, i.specialists);
    if (h.hand) hands.push({ cut: h.cut, rest: h.cut ? h.rest : h.sentence });
    // Eine Abgabe überschreibt keine Antwort desselben Spezialisten.
    if (h.cut && parts.get(agent)?.hand === false) return;
    const s = stripMarkers(h.hand ? h.sentence : output);
    // Neben einer Abgabe ist NO_REPLY keine Antwort.
    if (!h.hand && s.noReply) noReply = true;
    if (!s.text) {
      if (!h.hand && empty && i.emptyOk.has(agent)) quietAdvisor = agent;
      return;
    }
    // Neu einreihen: Es zählt die letzte Antwort, und zwar an ihrer Stelle.
    parts.delete(agent);
    parts.set(agent, { agent, text: s.text, hand: h.hand, marked: s.nextStep && agent === NEXT_STEP_AGENT, choices: i.choiceAgents.has(agent) ? s.choices : null });
  };
  for (const s of steps) take(agentOf(s.tool), outputOf(s), validEmpty(s));
  let netRest = '';
  if (i.net) {
    const agent = agentOf(i.net.tool);
    const output = outputOf(i.net) || (i.netFailed ? t.text('core.orch.agent_unavailable') : '');
    const h = splitHandover(output, i.specialists);
    if (h.cut) netRest = h.rest;
    else take(agent, h.hand ? h.text : output, true);
  }
  if (!steps.length && own.cut) hands.push(own);

  const answered = quietAdvisor !== null || noReply || [...parts.values()].some((p) => !p.hand);
  const open = !answered && hands.some((h) => h.cut);
  // Übernahm jemand, fällt jeder Satz „Das gebe ich weiter“ weg, sonst bleibt der erste.
  let kept = answered;
  const said = open ? [] : [...parts.values()].filter((p) => { if (!p.hand) return true; const keep = !kept; kept = true; return keep; });
  const last = said.at(-1);

  let body = '';
  let replyOk = true;
  if (open) {
    body = openText([...hands.map((h) => h.rest), netRest], t);
    replyOk = false;
  } else if (said.length) body = said.map((p) => p.text).join('\n\n');
  else if (quietAdvisor || noReply) body = '';
  else if (isReact) {
    body = afterFirst;
    replyOk = body !== '' || mood !== null;
  } else if (!steps.length && raw && !(signalLine && !afterFirst)) body = raw;
  else {
    // Nie Text des Verteilers neben einem Werkzeug: Er könnte Zahlen erfinden.
    body = t.text(i.end.kind === 'exhausted' ? 'core.orch.step_limit' : 'core.orch.relay_empty');
    replyOk = false;
  }

  const choices = replyOk && body.length <= MAX_CHOICE_TEXT ? last?.choices ?? null : null;
  const silent = noReply && !said.length && quietAdvisor === null;
  return {
    body, replyOk, silent, awaitPrompt: quietAdvisor !== null && !said.length, open, signal: silent ? 'NOFRAME' : signal, mood, reactOnly: isReact && body === '' && mood !== null,
    hasParts: said.length > 0, choices, choiceAgent: choices ? last!.agent : null,
    nextMarker: !choices && replyOk && body !== '' && (last ? last.marked : !steps.length && router.nextStep), answerAgent: last?.agent ?? quietAdvisor,
    // Lief jemand, nur das Signal: Eine eigene Fassung ahmte der Verteiler sonst nach.
    memory: i.end.kind !== 'answer' ? null : steps.length || i.net ? (signal === 'FRAME' ? 'FRAME' : 'NOFRAME') : open ? body : raw,
  };
}
