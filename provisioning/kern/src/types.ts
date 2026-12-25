// Gemeinsame Typen des Kerns und die Definitions-Helfer für Pakete. Einzige Datei, die ein Paket (packages/<pkg>/kern/**)
// aus provisioning/kern einbinden darf; sie hängt deshalb von keinem Paket aus npm ab.
// Node 24 streicht nur die Typen: kein enum, kein namespace, keine Konstruktor-Felder (tsconfig erasableSyntaxOnly).

// ---- Werte --------------------------------------------------------------------------------------------------------
// undefined fällt beim Serialisieren weg: fehlender Schlüssel = Angabe fehlt.
export type JsonObject = { [key: string]: Json | undefined };
export type Json = string | number | boolean | null | Json[] | JsonObject;

export type PackageName = string;
export type Lang = string;
export type FnName = `${string}.fn_${string}`;
// host = Haupt-Zugang des Dienstes; jede andere Rolle hat eine eigene Anmeldung (nie SET ROLE: core.fn_is_free_sql_session
// prüft session_user).
export type DbRole = 'host' | 'core_ro' | 'context_ro' | `${string}_rw` | `${string}_ro`;

// ---- Fehler -------------------------------------------------------------------------------------------------------
export type ErrorKind = 'config' | 'db' | 'model' | 'telegram' | 'http' | 'card' | 'run' | 'definition';

// code ist ein fester Kurzname und darf ins Protokoll; message und cause gehen nie ans Modell und nie in einen Chat.
export class KernError extends Error {
  readonly kind: ErrorKind;
  readonly code: string;
  readonly status: number | null;
  readonly retryAfterS: number | null;
  readonly resumeAt: string | null;
  constructor(kind: ErrorKind, code: string, opts: { message?: string; status?: number; retryAfterS?: number; resumeAt?: string | null; cause?: unknown } = {}) {
    super(opts.message ?? `${kind}:${code}`, opts.cause === undefined ? undefined : { cause: opts.cause });
    this.name = 'KernError';
    this.kind = kind;
    this.code = code;
    this.status = opts.status ?? null;
    this.retryAfterS = opts.retryAfterS ?? null;
    this.resumeAt = opts.resumeAt ?? null;
  }
}

// Wertevorrat = CHECK core.llm_usage.err_code.
export type ModelErrorCode = 'spend_limit' | 'credit_empty' | 'auth' | 'overloaded' | 'upstream_error' | 'unreachable' | 'rate_limited' | 'other';

// ---- Protokoll-Zeilen ---------------------------------------------------------------------------------------------
export type LogEvent =
  | 'kern_start' | 'kern_ready' | 'kern_stop' | 'kern_config_error' | 'definition_problem'
  | 'run_start' | 'run_parked' | 'run_resumed' | 'run_finished' | 'run_failed' | 'run_recovered'
  | 'model_call' | 'model_error' | 'tool_call' | 'tool_error' | 'tool_miss'
  | 'card_opened' | 'card_sent' | 'card_text_fallback' | 'card_closed' | 'write_started' | 'write_finished' | 'write_failed'
  | 'telegram_retry' | 'telegram_error' | 'schedule_run' | 'schedule_skipped' | 'schedule_error' | 'error_notified' | 'error_notify_failed'
  | 'http_request' | 'db_error';
// Nur Kennungen, Zahlen und feste Codes; nie Texte von Nutzer, Modell oder Datenbank-Fehlern.
export type LogFields = { [key: string]: string | number | boolean | null | undefined };
export interface Log { (event: LogEvent, fields?: LogFields): void }

// ---- Datenbank ----------------------------------------------------------------------------------------------------
export interface Queryable {
  many<T extends object = JsonObject>(sql: string, params?: readonly unknown[]): Promise<T[]>;
  one<T extends object = JsonObject>(sql: string, params?: readonly unknown[]): Promise<T | null>;
  // SELECT <name>($1::jsonb) AS r; name wird gegen ^[a-z_]+\.fn_[a-z0-9_]+$ geprüft.
  fn<T = JsonObject>(name: FnName, params: JsonObject): Promise<T>;
}
export interface Db {
  as(role: DbRole): Queryable;
  tx<T>(role: DbRole, work: (q: Queryable) => Promise<T>): Promise<T>;
  // SQL aus Modell-Hand: nur *_ro, eigene Verbindung, danach verworfen.
  freeSql(role: `${string}_ro`, sql: string, opts?: { maxRows?: number }): Promise<Json[]>;
  hasRole(role: DbRole): boolean;
  ping(): Promise<void>;
  close(): Promise<void>;
}

// ---- Absender -----------------------------------------------------------------------------------------------------
// Aus agent.fn_resolve_sender, nie aus einer Modell-Angabe. Test-Sentinels (test_*) und unbekannte Chats: person_id null.
export interface Sender {
  chat_id: string;
  person_id: string | null;
  role: string | null;
  is_owner: boolean;
  lang: Lang;
}

// ---- Eingabe-Felder eines Werkzeugs -------------------------------------------------------------------------------
interface FieldBase { description: string; required?: true }
export type Field =
  | (FieldBase & { type: 'string'; enum?: readonly string[] })
  | (FieldBase & { type: 'number' | 'integer' })
  | (FieldBase & { type: 'boolean' });
export type Fields = { readonly [name: string]: Field };

type ValueOf<F extends Field> =
  F extends { type: 'string'; enum: readonly (infer E)[] } ? E
  : F extends { type: 'string' } ? string
  : F extends { type: 'number' | 'integer' } ? number
  : boolean;
type RequiredKeys<F extends Fields> = { [K in keyof F]: F[K] extends { required: true } ? K : never }[keyof F];
// checkInput entfernt leere Kann-Felder ('' und null) vor dem Aufruf: ein optionales Feld ist gefüllt oder undefined.
export type InputOf<F extends Fields> =
  { [K in RequiredKeys<F>]: ValueOf<F[K]> } & { [K in Exclude<keyof F, RequiredKeys<F>>]?: ValueOf<F[K]> };

// ---- Karte --------------------------------------------------------------------------------------------------------
// Dieselbe Struktur wie New-HitlSummary/New-HitlLine (scripts/build/lib/hitl.ps1); alle Texte sind Katalog-Keys.
export type CardKind = 'create' | 'change' | 'book' | 'delete' | 'end';
export type ApprovalTier = 'owner_info' | 'owner_approval' | 'owner_only' | 'self';
export type CardStage = 'owner' | 'member' | 'member_info' | 'co' | 'info' | 'self';
export type CardChoice = 'a' | 'e' | 'd';
export type CardOutcome = 'approved' | 'adjust' | 'declined' | 'expired';

export type CardValue = Json | undefined;
export interface CardLine {
  label?: string;
  kind: 'text' | 'money' | 'date' | 'month' | 'number' | 'enum' | 'bool' | 'language' | 'key' | 'tpl' | 'removed' | 'list' | 'heading' | 'note' | 'raw' | 'body';
  value: CardValue;
  currency?: string;
  enum?: string;
  digits?: number;
  sign?: boolean;
  style?: 'long';
  params?: { [name: string]: CardValue };
  before?: CardValue;
  is_default?: boolean;
  label_fallback?: string;
  fallback?: string;
  object?: boolean;
  headline?: boolean;
  tone?: 'info' | 'warn' | 'alert';
  // Zeile entfällt, wenn der Wert leer ist (sonst steht dort der Leer-Strich).
  omit_empty?: boolean;
}
export interface CardSummary {
  title: string;
  title_params?: { [name: string]: CardValue };
  card_kind: CardKind;
  symbol?: string;
  approve_key?: string;
  keep_key?: string;
  // Nur wenn das Modell einen Text je Aufruf neu formuliert (docs/reference/core.md *Wiederhol-Sperre*).
  repeat_key?: string;
  lines: CardLine[];
}

export interface CardButton { choice: CardChoice | 't'; text: string }
// Eine fertig übersetzte Karte für genau einen Empfänger.
export interface RenderedCard {
  lang: Lang;
  parts: string[];
  buttons: CardButton[][];
  choices: (CardChoice | 't')[];
  caption: string;
  picture: PictureCandidate[] | null;
  outcome: { a: string; e?: string; d: string };
}
export interface PictureSpec { template: string; data: JsonObject; caption: string }
export type PictureCandidate = PictureSpec[];

// ---- Werkzeuge ----------------------------------------------------------------------------------------------------
export interface HttpRequest { method?: 'GET' | 'POST'; url: string; headers?: Record<string, string>; json?: Json; timeoutMs?: number; maxBytes?: number }
export interface HttpReply { status: number; contentType: string; body: Buffer; json<T = Json>(): T }
export interface HttpClient { request(req: HttpRequest): Promise<HttpReply> }

export interface ReadContext {
  readonly runId: string;
  readonly agent: string;
  readonly package: PackageName;
  readonly chatId: string;
  readonly sender: Sender;
  // Nachricht des Nutzers in diesem Lauf, wörtlich (agent.runs.task); nach dem Weitermachen dieselbe. Quelle für feste Eingaben
  // wie user_message, an denen eine fn prüft, ob ein Wert wirklich vom Nutzer kam.
  readonly task: string;
  readonly depth: number;
  readonly db: { as(role: DbRole): Queryable; freeSql: Db['freeSql'] };
  readonly http: HttpClient;
  readonly model: ModelClient;
  readonly log: Log;
  readonly signal: AbortSignal;
}
// Nach einem Schreibvorgang: zusätzlich eine Nachricht an den Absender (Angebot mit Knopf).
export interface AfterContext extends ReadContext { readonly tg: TelegramOut }

export type ToolRefusal = { ok: false; error: string; hint?: string; reason?: string };

interface ToolBase<F extends Fields> {
  // Modell-Text, Englisch.
  description: string;
  fields: F;
}
export interface ReadToolDef<F extends Fields = Fields> extends ToolBase<F> {
  kind: 'read';
  run(input: InputOf<F>, ctx: ReadContext): Promise<Json>;
}
export interface WriteCall { fn: FnName; role: 'host' | `${string}_rw` }

// Weg einer nicht bestätigten Karte, soweit er vom Üblichen abweicht (Build-ToolCancelled, New-HandoffCancelBranch).
export interface CancelRules<F extends Fields = Fields, P extends JsonObject = JsonObject> {
  // Eintrage-Modus: der Aufruf gehört zu einer vereinbarten Plan-Aufgabe; das Modell sagt genau einen Satz ohne Frage.
  handoff?(input: InputOf<F>): boolean;
  // Dieselbe Antwort kann weitere Karten für andere Einträge bringen.
  handoffMore?: boolean;
  // Nach „Anpassen“ mit Notiz erst fragen, weil die Domain eine zweite Karte im selben Lauf aufhält.
  adjustAsks?: boolean;
  // Aufräumen nach jeder nicht bestätigten Karte (z. B. Plan-Aufgabe freigeben). Kein Schritt im Protokoll, ein Fehler ändert das
  // Ergebnis nicht. outcome wie in cancelledResult.
  release?(o: { input: InputOf<F>; params: P; chatId: string; outcome: string }): { call: WriteCall; params: JsonObject } | null;
}

// Schreiben mit Karte. params läuft genau einmal. Nach dem Probelauf mischt der Kern einmal preview.effective hinein (Werte, die die
// fn selbst gesetzt hat, z. B. das Datum von heute); dieses eine Objekt geht in card, in die Datenbank und nach dem Ja in die fn.
export interface WriteToolDef<F extends Fields = Fields, P extends JsonObject = JsonObject> extends ToolBase<F> {
  kind: 'write';
  // Name der Aktion in den Modell-Meldungen, z. B. 'the record_job_match action'.
  action: string;
  write: WriteCall;
  // Nur lesend. Rückgabe mit ok:false = Ablehnung vor der Karte, die das Modell korrigieren kann.
  params(input: InputOf<F>, ctx: ReadContext): P | ToolRefusal | Promise<P | ToolRefusal>;
  // params = mit preview.effective gemischt; preview = Rückgabe von core.fn_dry_run (auch card_lines, card_approve_key).
  // Kein Zugriff auf die Modell-Eingabe.
  card(params: P, preview: JsonObject): CardSummary;
  result(r: JsonObject): JsonObject;
  cancel?: CancelRules<F, P>;
  // Läuft nach dem Commit; ein Fehler hier wird protokolliert und ändert das Ergebnis nicht.
  after?(params: P, r: JsonObject, ctx: AfterContext): Promise<void>;
}
// Schreiben ohne Karte (offene Frage anlegen, Hinweis vertagen). noCard nennt den Grund; steht das Werkzeug in der
// approval_matrix, lehnt der Lader die Definition ab.
export interface ActionToolDef<F extends Fields = Fields, P extends JsonObject = JsonObject> extends ToolBase<F> {
  kind: 'action';
  noCard: string;
  write: WriteCall;
  params(input: InputOf<F>, ctx: ReadContext): P | ToolRefusal | Promise<P | ToolRefusal>;
  result(r: JsonObject): JsonObject;
  after?(params: P, r: JsonObject, ctx: AfterContext): Promise<void>;
}
export type ToolDef = ReadToolDef<any> | WriteToolDef<any, any> | ActionToolDef<any, any>;

export function defineReadTool<const F extends Fields>(def: Omit<ReadToolDef<F>, 'kind'>): ReadToolDef<F> {
  return { kind: 'read', ...def };
}
export function defineWriteTool<const F extends Fields, P extends JsonObject>(def: Omit<WriteToolDef<F, P>, 'kind'>): WriteToolDef<F, P> {
  return { kind: 'write', ...def };
}
export function defineActionTool<const F extends Fields, P extends JsonObject>(def: Omit<ActionToolDef<F, P>, 'kind'>): ActionToolDef<F, P> {
  return { kind: 'action', ...def };
}

// ---- Agent --------------------------------------------------------------------------------------------------------
export type ToolKey = `${string}:${string}`;
export interface ToolBinding {
  // '<pkg>:<name>': eigenes Werkzeug, 'core:<alias>' oder Dienst eines fremden Pakets (docs/package-contract.md §5.1).
  use: ToolKey;
  // Name, den das Modell sieht; ohne Angabe 'tool_<name>'.
  as?: string;
  description?: string;
  // Überschreibt die Beschreibung einzelner Felder für diesen Agenten.
  fieldHints?: { [field: string]: string };
  // Feste Werte: das Modell sieht diese Felder nicht.
  fixed?: { [field: string]: Json } | ((ctx: ReadContext) => { [field: string]: Json });
}
export interface AgentBinding { agent: string; as?: string; description?: string }
export type Effort = 'low' | 'medium' | 'high';

export interface AgentDef {
  name: string;
  // Kennung der Kostenmessung (core.llm_usage.wf), dieselbe wie heute der Workflow-Name.
  usageName: string;
  model: { configKey: string; effort: Effort; maxTokens: number };
  // Als Funktion einmal beim Start aus der Nachricht berechnet (z. B. mehr Runden bei mehreren Anhängen); gilt auch nach einer Karte.
  maxIterations: number | ((task: string) => number);
  // Eigenes Gedächtnis agent.<memory.name>_chat_memory. turns = contextWindowLength der n8n-Fassung: gelesen werden die letzten
  // 2 * turns Zeilen, Werkzeug-Runden zählen mit. null = keins.
  memory: { name: string; turns: number } | null;
  // Die Kinder-Sicht ist kein Schalter: sie gilt immer (LoadedAgent.audience).
  gates: { packageActive: boolean; coreOnboarding: boolean };
  // Eigenes Tor des Pakets nach den gemeinsamen und vor dem Modell. Ein Text (aus dem Katalog) beendet den Lauf mit dieser Antwort.
  refuse?(ctx: ReadContext): Promise<string | null>;
  // Zusammenbau wie agent.tool_load_context.
  context: { agentName: string; audience?: string; manifest: boolean };
  // Wechselnder Teil am Ende des System-Prompts; nie Datum oder Uhrzeit (Zwischenspeicher des Anbieters).
  promptTail?(ctx: ReadContext): Promise<string>;
  tools: readonly (ToolBinding | AgentBinding)[];
  // Leere Antwort ist erlaubt (Berater: die Karte sagt schon alles).
  emptyOk?: boolean;
  // strict nur, solange alle Werkzeuge zusammen die Grenzen des Anbieters einhalten (20 Werkzeuge, 24 Kann-Felder).
  strictTools?: boolean;
}
export function defineAgent(def: AgentDef): AgentDef { return def; }

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
export interface CronContext {
  readonly runId: string;
  readonly key: string;
  readonly package: PackageName;
  readonly dueAt: Date;
  readonly db: { as(role: DbRole): Queryable };
  readonly http: HttpClient;
  readonly model: ModelClient;
  readonly tg: TelegramOut;
  readonly log: Log;
  readonly signal: AbortSignal;
  // Schreiben ohne Karte, mit Schritt im Lauf-Protokoll. Ein ok:false der fn kommt als Wert zurück.
  write(call: WriteCall, params: JsonObject): Promise<JsonObject>;
}
export type CronResult = { [name: string]: number | boolean };
export interface CronDef {
  // Schlüssel in config.schedule des Pakets.
  scheduleKey: string;
  // Schlüssel in config.cron_enable; null = kein Schalter (nur Paket aktiv).
  enableKey: string | null;
  timeoutS: number;
  run(ctx: CronContext): Promise<CronResult>;
}
export function defineCron(def: CronDef): CronDef { return def; }

// ---- Modell-Zugang ------------------------------------------------------------------------------------------------
export interface TextBlock { type: 'text'; text: string }
export interface ToolUseBlock { type: 'tool_use'; id: string; name: string; input: unknown }
export interface ToolResultBlock { type: 'tool_result'; tool_use_id: string; content: string; is_error?: boolean }
// Denkblöcke und Blöcke der Anbieter-Werkzeuge gehen unverändert zurück; der Kern liest nur type.
export interface OpaqueBlock { type: 'thinking' | 'redacted_thinking' | 'server_tool_use' | 'web_search_tool_result' | 'image' | 'document'; [key: string]: unknown }
export type ContentBlock = TextBlock | ToolUseBlock | ToolResultBlock | OpaqueBlock;
export interface Message { role: 'user' | 'assistant'; content: string | ContentBlock[] }

export interface ToolSchema {
  name: string;
  description: string;
  input_schema: { type: 'object'; properties: { [name: string]: { type: string; description: string; enum?: readonly string[] } }; required: string[]; additionalProperties: false };
  strict?: boolean;
}
export interface ModelRequest {
  usageName: string;
  model: string;
  system: string;
  messages: Message[];
  maxTokens: number;
  tools?: ToolSchema[];
  effort?: Effort;
  // Neuversuch nach einem 400 beim Weitermachen: ohne adaptives Nachdenken (Verlauf dann ohne Denkblöcke).
  noThinking?: boolean;
  // JSON-Schema der Antwort für direkte Aufrufe (Bewerter, Bild-Auswertung).
  outputSchema?: JsonObject;
  webSearch?: { maxUses: number };
  signal?: AbortSignal;
}
export interface Usage {
  input_tokens: number;
  cache_creation_input_tokens: number;
  ephemeral_1h_input_tokens: number;
  cache_read_input_tokens: number;
  output_tokens: number;
  web_search_requests: number;
}
export type StopReason = 'end_turn' | 'tool_use' | 'max_tokens' | 'stop_sequence' | 'pause_turn' | 'refusal' | 'model_context_window_exceeded' | 'none' | 'other';
export interface ModelReply { content: ContentBlock[]; stop: StopReason; usage: Usage; ms: number }
export interface ModelClient {
  // Wirft KernError kind 'model' mit einem ModelErrorCode.
  create(req: ModelRequest): Promise<ModelReply>;
  close(): Promise<void>;
}

// ---- Telegram -----------------------------------------------------------------------------------------------------
export interface InlineButton { text: string; data?: string; url?: string }
export interface SendOptions { buttons?: InlineButton[][]; html?: boolean; silent?: boolean }
export interface TelegramOut {
  // Teilt über 3500 Zeichen an Absätzen; Knöpfe am letzten Teil. Rückgabe: Kennungen aller Teile.
  sendText(chatId: string, text: string, opts?: SendOptions): Promise<number[]>;
  sendPhoto(chatId: string, png: Buffer, opts?: SendOptions & { caption?: string }): Promise<number>;
  sendDocument(chatId: string, file: { name: string; mime: string; bytes: Buffer }, opts?: SendOptions & { caption?: string }): Promise<number>;
  sendSticker(chatId: string, webp: Buffer): Promise<number>;
  react(chatId: string, messageId: number, emoji: string): Promise<void>;
  editText(chatId: string, messageId: number, html: string): Promise<void>;
  editCaption(chatId: string, messageId: number, html: string): Promise<void>;
  answerCallback(callbackId: string, text?: string): Promise<void>;
  showThinking(chatId: string): Promise<void>;
}

// ---- Lauf ---------------------------------------------------------------------------------------------------------
export type RunKind = 'agent' | 'cron';
export type RunState = 'running' | 'waiting' | 'done' | 'failed' | 'expired';
export type StepKind = 'model' | 'tool' | 'card' | 'resume' | 'write_started' | 'write_finished' | 'error';
// telegram = Antwort an den Chat senden; poll = Aufrufer holt sie über GET /runs/<id>.
export type Deliver = 'telegram' | 'poll';

export interface RunRequest { agent: string; task: string; chat_id: string; deliver: Deliver }
// Eine Werkzeug-Runde; id = tool_use_id, tool = Name beim Modell. Geht so auch ins Gedächtnis (agent.fn_memory_append).
export interface StepNote { id: string; tool: string; input: Json; result: Json; ok: boolean }

export type RunOutcome =
  | { status: 'done'; run_id: string; output: string; steps: StepNote[] }
  | { status: 'refused'; error: string; output?: string }
  | { status: 'parked'; run_id: string; token: string }
  | { status: 'failed'; run_id: string; code: string };

// Was ein geparktes Schreib-Werkzeug zum Weitermachen braucht (agent.runs.pending der untersten Ebene).
export interface PendingWrite {
  kind: 'write';
  tool: ToolKey;
  tool_use_id: string;
  input: JsonObject;
  // Endgültige Schreib-Werte: params() gemischt mit effective des Probelaufs.
  params: JsonObject;
  summary: CardSummary;
  tier: ApprovalTier;
  stage: CardStage;
  gate_id: string;
}
// Darüber liegende Ebenen warten auf ihren Unter-Agenten.
export interface PendingAgent { kind: 'agent'; tool_use_id: string; agent: string }
export type Pending = PendingWrite | PendingAgent;

// Eine Ebene der geparkten Kette. snapshot hält den Gesprächsanfang fest: die Signatur eines Denkblocks gilt nur für ihn.
export interface RunFrame {
  run_id: string;
  agent: string;
  depth: number;
  // Kommt beim Weitermachen aus agent.runs.task; agent.fn_run_park schreibt das Feld nicht.
  task: string;
  // iterations = verbrauchte Runden, maxIterations = beim Start berechnete Grenze.
  snapshot: { system: string; model: string; iterations: number; maxIterations: number };
  history: Message[];
  notes: StepNote[];
  pending: Pending;
}

export type ToolOutcome =
  | { kind: 'result'; value: Json; isError?: boolean }
  | { kind: 'park'; request: PendingWrite; frames: RunFrame[] };

// ---- Geladene Pakete ----------------------------------------------------------------------------------------------
export interface LoadedTool { key: ToolKey; package: PackageName; name: string; workflow: string; def: ToolDef; tier: ApprovalTier | null }
// Aufgelöste Bindung. Bei einem Dienst eines fremden Pakets ist tool eine Kopie mit Beschreibung und Feldern aus dessen Manifest;
// tool.key bleibt der Schlüssel der Werkzeug-Datei (darüber findet commit die Definition nach der Karte wieder).
export interface LoadedBinding { binding: ToolBinding; tool: LoadedTool }
export interface LoadedAgent {
  package: PackageName;
  def: AgentDef;
  routerDescription: string;
  // provides.agents[].audience; fehlt die Angabe: adults.
  audience: 'all' | 'adults';
  // Reihenfolge wie def.tools; eine AgentBinding bleibt, wie sie ist.
  tools: readonly (LoadedBinding | AgentBinding)[];
}
export interface LoadedCron { key: string; package: PackageName; name: string; def: CronDef }
export interface DefinitionProblem { where: string; problem: string }
export interface Registry {
  agents: ReadonlyMap<string, LoadedAgent>;
  tools: ReadonlyMap<ToolKey, LoadedTool>;
  crons: ReadonlyMap<string, LoadedCron>;
  problems: readonly DefinitionProblem[];
}
