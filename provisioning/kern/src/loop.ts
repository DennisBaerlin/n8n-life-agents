// Werkzeug-Schleife eines Agenten: Modell fragen, ein Werkzeug ausführen, Ergebnis zurück, bis Text kommt oder eine Karte wartet.
// Von Hand statt mit dem Werkzeug-Läufer der Bibliothek: Ein Schreib-Werkzeug hält den Lauf an, und der Stand muss in die Datenbank.
// Der Verlauf wird nur verlängert, nie geändert: Die Signatur eines Denkblocks gilt nur für den Gesprächsanfang davor.
import { isPlainObject } from './check_input.ts';
import { codeOf } from './log.ts';
import { stepContent, type RunLog } from './runlog.ts';
import { KernError, type ContentBlock, type Json, type Log, type Message, type ModelClient, type ModelReply, type ModelRequest, type PendingWrite, type RunFrame, type StepNote, type ToolOutcome, type ToolResultBlock, type ToolSchema, type ToolUseBlock } from './types.ts';

export type LoopTool = { schema: ToolSchema; confidential?: boolean; run(input: unknown, toolUseId: string): Promise<ToolOutcome> };
export type LoopOutcome =
  | { kind: 'text'; text: string; notes: StepNote[] }
  | { kind: 'park'; request: PendingWrite; frames: RunFrame[]; history: Message[]; notes: StepNote[]; toolUseId: string; iterations: number }
  | { kind: 'exhausted'; notes: StepNote[] };

// Der Lauf darf nicht weiterrechnen, seine Zeilen bleiben 'running' (Ausgang eines Schreibvorgangs unklar oder Kern hält an).
// Ein Werkzeug, das einen Unter-Lauf in diesem Zustand hatte, reicht das so nach oben.
export class RunLeftOpen extends KernError {}

// Fehler des Modells samt den Runden davor: Ein Agent mit onLoopFailure 'finish' rechnet mit ihnen weiter.
export class ModelFailed extends KernError {
  readonly notes: StepNote[];
  constructor(code: string, notes: StepNote[], cause?: KernError) {
    super('model', code, { status: cause?.status ?? undefined, retryAfterS: cause?.retryAfterS ?? undefined, resumeAt: cause?.resumeAt, cause });
    this.notes = notes;
  }
}

const API_TOOL_NAME = /^[A-Za-z0-9_-]{1,128}$/;

// Schlüssel in der Ordnung von jsonb (Länge, dann Bytes). Der Verlauf einer wartenden Karte geht durch jsonb; ohne diese Ordnung
// käme die Eingabe eines Aufrufs davor umsortiert zurück und die Signatur späterer Denkblöcke passte nicht mehr.
function jsonbOrder(v: Json): Json {
  if (Array.isArray(v)) return v.map(jsonbOrder);
  if (!isPlainObject(v)) return v;
  const keys = Object.keys(v).sort((a, b) => Buffer.byteLength(a) - Buffer.byteLength(b) || Buffer.compare(Buffer.from(a), Buffer.from(b)));
  return Object.fromEntries(keys.map((k) => [k, jsonbOrder(v[k] ?? null)]));
}

// PostgreSQL speichert weder das Zeichen \u0000 noch halbe Ersatzzeichen (fremde Seite, Dokument, abgeschnittenes Emoji). Ohne diese
// Säuberung scheiterte das Protokoll und mit ihm der ganze Lauf.
export function storable(v: Json): Json {
  const raw = JSON.stringify(v) as string | undefined;
  if (raw === undefined || !/\\u(?:0000|d[89a-f])/.test(raw)) return v;
  const clean = (s: string): string => s.replaceAll('\0', '').toWellFormed();
  const walk = (x: Json): Json => {
    if (typeof x === 'string') return clean(x);
    if (Array.isArray(x)) return x.map(walk);
    return isPlainObject(x) ? Object.fromEntries(Object.entries(x).map(([k, y]) => [clean(k), walk(y ?? null)])) : x;
  };
  return walk(JSON.parse(raw) as Json);
}

// Was der Anbieter selbst schickt, aber beim Zurückspielen ablehnt: verstümmelter Werkzeug-Name, Eingabe ohne Objekt, leerer Text.
// Sonst bleibt die Antwort unverändert, Denkblöcke eingeschlossen.
function replayable(content: ContentBlock[]): ContentBlock[] {
  return content
    .filter((b) => b.type !== 'text' || (b as { text: string }).text.trim() !== '')
    .map((b) => {
      if (b.type === 'text') return storable(b as unknown as Json) as unknown as ContentBlock;
      if (b.type !== 'tool_use') return b;
      const use = b as ToolUseBlock;
      return { ...use, name: API_TOOL_NAME.test(use.name) ? use.name : 'invalid', input: isPlainObject(use.input) ? jsonbOrder(storable(use.input)) : {} };
    });
}

export function toolUses(content: Message['content']): ToolUseBlock[] {
  return typeof content === 'string' ? [] : content.filter((b): b is ToolUseBlock => b.type === 'tool_use');
}

// Antwort auf alle Aufrufe der letzten Nachricht: der eine bekommt sein Ergebnis, jeder weitere die Absage. Fehlte ein Ergebnis,
// lehnte der Anbieter das ganze Gespräch ab.
export function answerUses(uses: ToolUseBlock[], id: string, value: Json, isError: boolean): Message {
  return {
    role: 'user',
    content: uses.map((u): ToolResultBlock => {
      const mine = u.id === id;
      return {
        type: 'tool_result', tool_use_id: u.id, content: JSON.stringify(mine ? value : { ok: false, error: 'one_tool_per_turn' }),
        ...(mine && !isError ? {} : { is_error: true }),
      };
    }),
  };
}

export function noteOf(use: ToolUseBlock, value: Json, isError: boolean): StepNote {
  return { id: use.id, tool: use.name, input: use.input as Json, result: value, ok: !isError && !(isPlainObject(value) && value.ok === false) };
}

function withoutThinking(history: Message[]): Message[] {
  return history
    .map((m) => (typeof m.content === 'string' ? m : { ...m, content: m.content.filter((b) => b.type !== 'thinking' && b.type !== 'redacted_thinking') }))
    .filter((m) => m.content.length > 0);
}

function textOf(reply: ModelReply): string {
  return storable(reply.content.map((b) => (b.type === 'text' ? (b as { text: string }).text : '')).join('')) as string;
}

function endsWithToolResult(history: Message[]): boolean {
  const last = history.at(-1);
  return last?.role === 'user' && typeof last.content !== 'string' && last.content.some((b) => b.type === 'tool_result');
}

// isKnownTool: Der Name eines Fehlgriffs darf nur ins Protokoll, wenn es das Werkzeug gibt. Er könnte
// sonst ein Wort des Nutzers sein.
export async function runLoop(o: { model: ModelClient; request: Omit<ModelRequest, 'messages' | 'tools'>; tools: LoopTool[]; history: Message[]; emptyOk: boolean; unusable?: ((text: string) => boolean) | undefined;
  notes?: StepNote[]; startIteration?: number; maxIterations: number; run: RunLog; signal: AbortSignal; log?: Log; isKnownTool?: (name: string) => boolean }): Promise<LoopOutcome> {
  let history = [...o.history];
  const notes = [...(o.notes ?? [])];
  const schemas = o.tools.map((t) => t.schema);
  let request: Omit<ModelRequest, 'messages'> = { ...o.request, ...(schemas.length ? { tools: schemas } : {}), signal: o.signal };
  let mayDropThinking = o.startIteration !== undefined;
  let mayAskAgain = true;
  let pausedText = '';

  async function ask(): Promise<ModelReply> {
    for (;;) {
      o.signal.throwIfAborted();
      try {
        const reply = await o.model.create({ ...request, messages: history });
        const uses = toolUses(reply.content).length;
        await o.run.step({ kind: 'model', name: request.model, ok: true, ms: reply.ms, usage: reply.usage, content: { stop: reply.stop, tool_uses: uses, texts: reply.content.filter((b) => b.type === 'text').length } });
        return reply;
      } catch (err) {
        // Ein erreichtes Monatslimit und leeres Guthaben kommen auch als 400; dort hilft kein Neuversuch.
        if (mayDropThinking && err instanceof KernError && err.kind === 'model' && err.status === 400 && err.code !== 'spend_limit' && err.code !== 'credit_empty') {
          mayDropThinking = false;
          history = withoutThinking(history);
          request = { ...request, noThinking: true };
          continue;
        }
        throw err instanceof KernError && err.kind === 'model' ? new ModelFailed(err.code, notes, err) : err;
      }
    }
  }

  for (let i = o.startIteration ?? 0; i < o.maxIterations; i++) {
    const reply = await ask();
    let raw = textOf(reply);
    // Aufrufe zählen nur mit stop 'tool_use': Bei jedem anderen Ende kann die Eingabe abgeschnitten sein.
    const uses = reply.stop === 'tool_use' ? toolUses(replayable(reply.content)) : [];
    const cut = reply.stop !== 'tool_use' && toolUses(reply.content).length > 0;
    if (reply.stop === 'refusal') throw new ModelFailed('model_refusal', notes);
    if ((reply.stop === 'max_tokens' || reply.stop === 'model_context_window_exceeded') && (!raw.trim() || cut)) throw new ModelFailed('model_truncated', notes);
    if (cut) raw = '';
    const text = `${pausedText}${raw}`.trim();

    const useless = !text || (reply.stop === 'end_turn' && o.unusable?.(text) === true);
    if (!uses.length && useless && reply.stop !== 'pause_turn') {
      if (o.emptyOk || !mayAskAgain || endsWithToolResult(history)) return { kind: 'text', text, notes };
      mayAskAgain = false;
      i--;
      continue;
    }
    if (reply.stop === 'pause_turn') {
      pausedText += raw;
      const content = replayable(reply.content);
      if (content.length) history.push({ role: 'assistant', content });
      continue;
    }
    const use = uses[0];
    if (!use) return { kind: 'text', text, notes };
    pausedText = '';
    history.push({ role: 'assistant', content: replayable(reply.content) });

    const started = performance.now();
    const tool = o.tools.find((t) => t.schema.name === use.name);
    let value: Json;
    let isError = false;
    let code: string | undefined;
    if (!tool) {
      const name = o.isKnownTool?.(use.name) ? use.name : 'invalid';
      o.log?.('tool_miss', { run_id: o.run.runId, tool: name });
      value = { ok: false, error: 'unknown_tool', hint: 'Use only the tools offered to you.' };
      isError = true;
      code = 'unknown_tool';
      await o.run.step({ kind: 'tool', name, ref: refOf(use.id), ok: false, code, ms: 0 });
    } else {
      try {
        const outcome = await tool.run(use.input, use.id);
        if (outcome.kind === 'park') {
          return { kind: 'park', request: outcome.request, frames: outcome.frames, history, notes, toolUseId: use.id, iterations: i + 1 };
        }
        value = storable(outcome.value);
        isError = outcome.isError === true;
      } catch (err) {
        if (err instanceof RunLeftOpen || (err instanceof KernError && err.kind === 'run' && err.code === 'write_unknown')) throw err;
        o.signal.throwIfAborted();
        code = codeOf(err);
        o.log?.('tool_error', { run_id: o.run.runId, tool: use.name, code });
        await o.run.step({ kind: 'error', name: use.name, ref: refOf(use.id), code });
        value = { ok: false, error: 'tool_failed' };
        isError = true;
      }
      const note = noteOf(use, value, isError);
      notes.push(note);
      await o.run.step({ kind: 'tool', name: use.name, ref: refOf(use.id), ok: note.ok, ...(code ? { code } : {}), ms: Math.round(performance.now() - started), content: { input: note.input, result: stepContent(value, tool.confidential && !isError) } });
      o.log?.('tool_call', { run_id: o.run.runId, tool: use.name, ok: note.ok, ms: Math.round(performance.now() - started) });
    }
    history.push(answerUses(uses, use.id, value, isError));
  }
  return { kind: 'exhausted', notes };
}

// agent.run_steps.ref nimmt nur Kennungen; eine fremde Form darf den Lauf nicht beenden.
function refOf(id: string): string | undefined {
  return /^[A-Za-z0-9_:-]{1,120}$/.test(id) ? id : undefined;
}
