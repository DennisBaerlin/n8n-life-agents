// Zugang zu Claude: eine Anfrage, eine Antwort, eine Zeile Nutzung. Setzt selbst, was im n8n-Betrieb das Gateway nachträgt
// (Cache-Marken, ein Werkzeug je Antwort, Fehler-Codes). Spricht nie über das Gateway, sonst zählte jede Anfrage doppelt.
// Fehlertexte des Anbieters können Eingabe-Stücke zitieren: Ins Protokoll gehen nur Code und Status.
import Anthropic, { APIConnectionError, APIError } from '@anthropic-ai/sdk';
import { makeKeepAlive, type KeepAliveBody } from './keepalive.ts';
import { emptyUsage, makeUsageWriter } from './usage.ts';
import { KernError, type ContentBlock, type Db, type Log, type ModelClient, type ModelErrorCode, type ModelReply, type ModelRequest, type StopReason, type Usage } from './types.ts';

const ANTHROPIC = 'https://api.anthropic.com';
const TIMEOUT_MS = 10 * 60_000;
const STOP_REASONS: readonly StopReason[] = ['end_turn', 'tool_use', 'max_tokens', 'stop_sequence', 'pause_turn', 'refusal', 'model_context_window_exceeded'];
const RESUME_RE = /regain access on (\d{4}-\d{2}-\d{2}) at (\d{2}):(\d{2}) UTC/;

// Inhalte gehen nur an Anthropic; Loopback ist der Weg der Attrappe.
function checkedBaseUrl(baseUrl: string): string {
  const url = URL.canParse(baseUrl) ? new URL(baseUrl) : null;
  const plain = url !== null && url.username === '' && url.password === '' && url.pathname === '/' && url.search === '' && url.hash === '';
  const loopback = url !== null && (url.protocol === 'http:' || url.protocol === 'https:') && ['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname);
  if (!url || !plain || !(url.origin === ANTHROPIC || loopback)) throw new KernError('config', 'model_url_not_allowed');
  return url.origin;
}

function fieldsOf(v: unknown): { [key: string]: unknown } {
  return typeof v === 'object' && v !== null ? v as { [key: string]: unknown } : {};
}

// Reihenfolge und Muster = classifyUpstreamError in provisioning/llm_gateway/server.js: Monatslimit und leeres Guthaben sind nur am
// Text erkennbar. body = Fehler-Umschlag {type:'error', error:{type, message, details}}. Ohne Status und ohne Art: nicht erreicht.
export function classifyModelError(status: number | null, body: unknown): { code: ModelErrorCode; resumeAt: string | null } {
  const e = fieldsOf(fieldsOf(body).error);
  const type = typeof e.type === 'string' ? e.type : '';
  const message = typeof e.message === 'string' ? e.message : '';
  const detail = fieldsOf(e.details).error_code;
  const s = status ?? 0;
  let code: ModelErrorCode = 'other';
  if (detail === 'enforced_spend_limit_reached' || /You have reached your (specified )?(workspace )?API usage limits/.test(message)) code = 'spend_limit';
  else if (type === 'billing_error' || s === 402 || /credit balance is too low/i.test(message)) code = 'credit_empty';
  else if (type === 'authentication_error' || s === 401) code = 'auth';
  else if (type === 'overloaded_error' || s === 529) code = 'overloaded';
  else if (type === 'rate_limit_error' || s === 429) code = 'rate_limited';
  else if (type === 'api_error' || type === 'timeout_error' || s >= 500) code = 'upstream_error';
  else if (status === null && type === '') code = 'unreachable';
  const m = code === 'spend_limit' ? RESUME_RE.exec(message) : null;
  return { code, resumeAt: m ? `${m[1]}T${m[2]}:${m[3]}:00Z` : null };
}

function toUsage(u: Partial<Anthropic.Usage> | null | undefined): Usage {
  return {
    ...emptyUsage(),
    input_tokens: u?.input_tokens ?? 0,
    cache_creation_input_tokens: u?.cache_creation_input_tokens ?? 0,
    ephemeral_1h_input_tokens: u?.cache_creation?.ephemeral_1h_input_tokens ?? 0,
    cache_read_input_tokens: u?.cache_read_input_tokens ?? 0,
    output_tokens: u?.output_tokens ?? 0,
    web_search_requests: u?.server_tool_use?.web_search_requests ?? 0,
  };
}

// extras = Cache-Marken und tool_choice; beides nur für Anfragen mit eigenen Werkzeugen (Denk-Schleife über denselben Anfang).
// Ein Einmal-Aufruf schriebe einen Eintrag, den nie jemand liest.
function buildBody(req: ModelRequest, mode: { extras: boolean; strict: boolean }): Anthropic.MessageStreamParams {
  const own = req.tools ?? [];
  const hour = { type: 'ephemeral', ttl: '1h' } as const;
  const tools: Anthropic.ToolUnion[] = own.map((t, i) => {
    const { strict, ...rest } = t;
    return { ...rest, ...(strict && mode.strict ? { strict: true } : {}), ...(mode.extras && i === own.length - 1 ? { cache_control: hour } : {}) } as Anthropic.Tool;
  });
  if (req.webSearch) tools.push({ type: 'web_search_20260209', name: 'web_search', max_uses: req.webSearch.maxUses });
  const output = { ...(req.effort ? { effort: req.effort } : {}), ...(req.outputSchema ? { format: { type: 'json_schema' as const, schema: req.outputSchema } } : {}) };
  return {
    model: req.model,
    max_tokens: req.maxTokens,
    ...(req.noThinking ? {} : { thinking: { type: 'adaptive' as const } }),
    ...(Object.keys(output).length ? { output_config: output } : {}),
    // Ein leerer System-Text ist beim Anbieter ein Fehler.
    ...(req.system.trim() ? { system: [{ type: 'text' as const, text: req.system, ...(mode.extras ? { cache_control: hour } : {}) }] } : {}),
    ...(tools.length ? { tools } : {}),
    ...(mode.extras ? { tool_choice: { type: 'auto' as const, disable_parallel_tool_use: true }, cache_control: { type: 'ephemeral' as const } } : {}),
    messages: req.messages as unknown as Anthropic.MessageParam[],
  };
}

interface Failure { status: number | null; code: ModelErrorCode; resumeAt: string | null; text: string }
function failureOf(err: unknown): Failure {
  if (err instanceof APIError && !(err instanceof APIConnectionError)) {
    const status = typeof err.status === 'number' ? err.status : null;
    return { status, ...classifyModelError(status, err.error), text: JSON.stringify(err.error) ?? '' };
  }
  // Abgerissener Datenstrom: Die Bibliothek reicht den Netzfehler als Ursache weiter. Ohne Ursache ist es ein unlesbarer Inhalt.
  const lost = err instanceof APIConnectionError || (err instanceof Error && err.cause !== undefined);
  return { status: null, code: lost ? 'unreachable' : 'other', resumeAt: null, text: '' };
}

export function makeModel(cfg: { baseUrl: string; apiKey: string; keepAliveHours: number }, deps: { db: Db; log: Log }): ModelClient {
  // logLevel und openTelemetry fest aus: Über Umgebungs-Variablen eingeschaltet, schrieben sie Inhalte und Kopfzeilen mit.
  const client = new Anthropic({ baseURL: checkedBaseUrl(cfg.baseUrl), apiKey: cfg.apiKey, authToken: null, maxRetries: 2, timeout: TIMEOUT_MS, logLevel: 'off', openTelemetry: false });
  const usage = makeUsageWriter(deps);
  const keepAlive = makeKeepAlive({ hours: cfg.keepAliveHours, send: warm });

  function note(row: { usageName: string; model: string; keepalive: boolean; status: number | null; err: ModelErrorCode | null; usage: Usage; ms: number }): void {
    usage.add({ wf: row.usageName, model: row.model, keepalive: row.keepalive, status: row.status ?? 0, err: row.err, ...row.usage });
    deps.log(row.err ? 'model_error' : 'model_call', { wf: row.usageName, model: row.model, keepalive: row.keepalive, status: row.status, code: row.err, ms: row.ms, ...row.usage });
  }

  // Ohne Datenstrom: Der Anbieter lehnt max_tokens 0 zusammen mit stream ab.
  async function warm(usageName: string, body: KeepAliveBody): Promise<boolean> {
    const started = performance.now();
    const model = String(body.model);
    try {
      const reply = await client.messages.create(body as unknown as Anthropic.MessageCreateParamsNonStreaming);
      note({ usageName, model, keepalive: true, status: 200, err: null, usage: toUsage(reply.usage), ms: Math.round(performance.now() - started) });
      return true;
    } catch (err) {
      const f = failureOf(err);
      note({ usageName, model, keepalive: true, status: f.status, err: f.code, usage: emptyUsage(), ms: Math.round(performance.now() - started) });
      return false;
    }
  }

  async function create(req: ModelRequest): Promise<ModelReply> {
    const started = performance.now();
    const own = (req.tools ?? []).length > 0;
    const mode = { extras: own, strict: (req.tools ?? []).some((t) => t.strict) };
    for (;;) {
      req.signal?.throwIfAborted();
      const body = buildBody(req, mode);
      const stream = client.messages.stream(body, req.signal ? { signal: req.signal } : undefined);
      try {
        const message = await stream.finalMessage();
        const ms = Math.round(performance.now() - started);
        const reply: ModelReply = {
          // Reines JSON: Die Bibliothek hängt eigene Eigenschaften an die Blöcke.
          content: JSON.parse(JSON.stringify(message.content)) as ContentBlock[],
          stop: message.stop_reason === null ? 'none' : STOP_REASONS.find((s) => s === message.stop_reason) ?? 'other',
          usage: toUsage(message.usage), ms,
        };
        note({ usageName: req.usageName, model: req.model, keepalive: false, status: 200, err: null, usage: reply.usage, ms });
        // Nur ein Anfang, der mit Marken angenommen wurde, liegt im Zwischenspeicher.
        if (mode.extras && !req.noThinking) keepAlive.remember(req.usageName, body as unknown as KeepAliveBody);
        return reply;
      } catch (err) {
        const partial = toUsage(stream.currentMessage?.usage);
        if (req.signal?.aborted) {
          note({ usageName: req.usageName, model: req.model, keepalive: false, status: null, err: null, usage: partial, ms: Math.round(performance.now() - started) });
          throw req.signal.reason;
        }
        const f = failureOf(err);
        if (f.status === 400 && f.code === 'other') {
          if (mode.extras && /cache_control|tool_choice|disable_parallel_tool_use/.test(f.text)) { mode.extras = false; mode.strict = false; continue; }
          if (mode.strict && /strict|schema|grammar/i.test(f.text)) { mode.strict = false; continue; }
        }
        note({ usageName: req.usageName, model: req.model, keepalive: false, status: f.status, err: f.code, usage: partial, ms: Math.round(performance.now() - started) });
        throw new KernError('model', f.code, { ...(f.status === null ? {} : { status: f.status }), resumeAt: f.resumeAt, cause: err });
      }
    }
  }

  return {
    create,
    async close() { keepAlive.stop(); await usage.flush(); },
  };
}
