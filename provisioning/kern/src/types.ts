// Gemeinsame Typen des Kerns und die Definitions-Helfer für Pakete. Einzige Datei, die ein Paket (packages/<pkg>/kern/**)
// aus provisioning/kern einbinden darf; sie hängt deshalb von keinem Paket aus npm ab.
// Node 24 streicht nur die Typen: kein enum, kein namespace, keine Konstruktor-Felder (tsconfig erasableSyntaxOnly).
import type { Turn } from './ingress/turn.ts';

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
  | 'http_request' | 'db_error' | 'ingress_poll' | 'ingress_step' | 'ingress_error';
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
// default: steht im Schema und gilt, wenn das Modell das Feld auslässt oder leer lässt (checkInput). Ein Pflicht-Feld hat keine.
type FieldBase<V> = { description: string } & ({ required?: true; default?: undefined } | { required?: undefined; default: V });
export type Field =
  | (FieldBase<string> & { type: 'string'; enum?: readonly string[] })
  | (FieldBase<number> & { type: 'number' | 'integer' })
  | (FieldBase<boolean> & { type: 'boolean' });
export type Fields = { readonly [name: string]: Field };

type ValueOf<F extends Field> =
  F extends { type: 'string'; enum: readonly (infer E)[] } ? E
  : F extends { type: 'string' } ? string
  : F extends { type: 'number' | 'integer' } ? number
  : boolean;
type FilledKeys<F extends Fields> = { [K in keyof F]: F[K] extends { required: true } | { default: string | number | boolean } ? K : never }[keyof F];
// checkInput entfernt leere Kann-Felder ('' und null) vor dem Aufruf: ein optionales Feld ist gefüllt oder undefined, mit Vorgabe immer gefüllt.
export type InputOf<F extends Fields> =
  { [K in FilledKeys<F>]: ValueOf<F[K]> } & { [K in Exclude<keyof F, FilledKeys<F>>]?: ValueOf<F[K]> };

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
  // Platzhalter im Etikett, typisiert wie params; auch bei heading.
  label_params?: { [name: string]: CardValue };
  kind: 'text' | 'money' | 'date' | 'month' | 'number' | 'enum' | 'bool' | 'language' | 'key' | 'tpl' | 'removed' | 'list' | 'heading' | 'note' | 'raw' | 'body';
  value: CardValue;
  currency?: string;
  enum?: string;
  digits?: number;
  sign?: boolean;
  // money: Preis je Stück, unter 1 mit drei zählenden Stellen (core.fn_ui_money, p_unit).
  unit?: boolean;
  style?: 'long';
  params?: { [name: string]: CardValue };
  // Alter Wert, typisiert: im Text in Klammern hinter dem neuen, im Bild als graue Zeile.
  before?: CardValue;
  is_default?: boolean;
  label_fallback?: string;
  fallback?: string;
  object?: boolean;
  headline?: boolean;
  // Einzelheit: steht nur in der Text-Fassung.
  detail?: boolean;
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
  // Lage aus der Vorschau: Käme sie nach „Anpassen“ noch einmal, geht es einmal ohne Karte zurück ans Modell (agent.fn_claim_hitl_unchanged).
  // Nur, wo das Modell die Änderung selbst mitgeben kann.
  adjust_key?: string;
  // Fingerabdruck von Inhalt, den die Karte nicht zeigt: Ohne ihn gälte sie nach einer Änderung als dieselbe.
  content_key?: string;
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
// Bilder an einen Chat. candidates: der erste, der passt; ein zu hohes Bild führt zum nächsten. Die Knöpfe stehen nur am letzten Bild.
export interface PicturesOrder {
  chatId: string;
  lang: Lang;
  candidates: PictureCandidate[];
  // Unterschrift des letzten Bildes; ohne Angabe seine eigene aus PictureSpec.
  caption?: string;
  // Als Funktion, wenn die Beschriftung an der Zahl der Bilder hängt.
  buttons: InlineButton[][] | ((images: number) => InlineButton[][]);
  // Nachricht vor mehreren Bildern. Kommt sie nicht an, gehen die Bilder trotzdem hinaus.
  announce?(images: number): { text: string; button: InlineButton };

  // Abstand zwischen zwei Bildern.
  gapMs?: number;
}
// null = kein Bild oder nicht alle kamen an; dann schickt der Aufrufer seinen Text. Wirft nie.
export type SendPictures = (order: PicturesOrder) => Promise<{ ids: number[] } | null>;
// Fertige Nachricht aus der Datenbank. parts = derselbe Text in Stücken, b = fett, u = Adresse eines Links. picture = dieselbe Nachricht als Bild mit eigenen Knöpfen;
// text und buttons bleiben der Ersatz. note = Eintrag ins Gedächtnis von Berater und Verteiler, nur wenn sie ankam.
export interface ReadyMessage {
  text: string; parts?: { t?: string; b?: boolean; u?: string }[] | null; buttons?: InlineButton[][] | null;
  picture?: { template: string; lang?: Lang; data: JsonObject; caption?: string; buttons?: InlineButton[][] } | null; note?: { agent: string; msg: Json } | null;
}

// ---- Texte --------------------------------------------------------------------------------------------------------
// Rückgabe von core.fn_ui_texts_for.
export interface UiTexts { lang: Lang; locale: string; language_label?: string; t: { [key: string]: string } }

// Setzt typisierte Werte und Katalog-Texte für genau einen Empfänger. Wirft nie bei kaputten Werten (dann der Rohwert).
export interface Renderer {
  readonly lang: Lang;
  readonly locale: string;
  // Sprache für eine Anweisung ans Modell, z. B. „ko (한국어)“.
  readonly languageLabel: string;
  val(line: CardLine | CardValue): string;
  // Katalog-Text mit Platzhaltern; ein fehlender Parameter wird leer.
  fill(key: string, params?: Record<string, CardValue>): string;
  money(v: CardValue, currency?: string, sign?: boolean, digits?: number, unit?: boolean): string;
  date(v: CardValue): string;
  num(v: CardValue, digits?: number, sign?: boolean): string;
  month(v: CardValue, style?: string): string;
  // core.fn_ui_texts liefert für einen fehlenden Schlüssel den Schlüssel selbst; das zählt als „nicht vorhanden“.
  has(key: string | undefined): boolean;
  text(key: string): string;
  isEmpty(v: unknown): boolean;
  label(line: CardLine): string;
  // Teilsätze einer fn, mit Leerzeichen verbunden; leere fallen weg.
  msg(parts: Json): string;
  // Zeilen einer fn: null = Leerzeile, eine Liste = eine Zeile aus Teilsätzen.
  lines(rows: Json): string;
}
// Braucht jeder Renderer; texts lädt sie immer mit.
export const FORMAT_KEYS = ['core.fmt.empty', 'core.fmt.default_suffix', 'core.fmt.yes', 'core.fmt.no', 'core.fmt.removed'] as const;

export interface TextAccess {
  // Liest den Katalog in der Sprache von chatId, ohne chatId in der des Owners. doc = Struktur einer fn, deren Schlüssel mitkommen.
  texts(q: { chatId?: string; keys: readonly string[]; doc?: Json }): Promise<Renderer>;
  // Ohne Datenbank, für Texte, die in derselben Anweisung wie ein Merker kommen müssen.
  renderer(ui: UiTexts): Renderer;
}

// ---- Werkzeuge ----------------------------------------------------------------------------------------------------
export interface HttpRequest {
  method?: 'GET' | 'POST'; url: string; headers?: Record<string, string>; json?: Json; timeoutMs?: number; maxBytes?: number;
  // Ursprung aus einer Einstellung des Owners, nie aus einer Modell-Angabe: darf http und im Heimnetz sein. Muss der von url sein.
  trustedOrigin?: string;
  signal?: AbortSignal;
}
export interface HttpReply { status: number; contentType: string; body: Buffer; json<T = Json>(): T }
export interface HttpClient { request(req: HttpRequest): Promise<HttpReply> }

// Datei, die der Nutzer dem Bot geschickt hat. error ist ein englischer Satz fürs Modell; die Adresse mit dem Bot-Schlüssel steht nie darin.
// mime null = Name ohne Endung; dann entscheidet der Leser nach dem Inhalt.
export type FileReply = { ok: true; bytes: Buffer; mime: string | null } | { ok: false; error: string };
export interface TelegramFiles { fetch(fileId: string): Promise<FileReply> }

interface SecretAccess {
  // Zugangsdaten aus manifest.credentials.*.env des eigenen Pakets: beim Werkzeug dessen Paket, nicht das des Agenten. undefined = nicht
  // eingerichtet; ein nicht genannter Name wirft secret_not_declared. Der Wert gehört nie in Rückgabe, Protokoll oder Fehlermeldung.
  secret(name: string): string | undefined;
}

export interface ReadContext extends TextAccess, SecretAccess {
  readonly runId: string;
  readonly agent: string;
  readonly package: PackageName;
  readonly chatId: string;
  readonly sender: Sender;
  // Nachricht des Nutzers in diesem Lauf, wörtlich (agent.runs.task); nach dem Weitermachen dieselbe. Quelle für feste Eingaben
  // wie user_message, an denen eine fn prüft, ob ein Wert wirklich vom Nutzer kam.
  readonly task: string;
  readonly depth: number;
  // Nur an der Wurzel eines Laufs aus dem Eingang.
  readonly turn?: Turn;
  // Der Absender darf den Haushalt sehen. Nur bei einem Agenten mit noHousehold kann hier false stehen.
  readonly household: boolean;
  readonly db: { as(role: DbRole): Queryable; freeSql: Db['freeSql'] };
  readonly http: HttpClient;
  readonly files: TelegramFiles;
  readonly model: ModelClient;
  readonly log: Log;
  readonly signal: AbortSignal;
}
// Das geben Runner und Karten-Weg an den Werkzeug-Lauf; write bindet erst er.
export interface CallContext extends ReadContext { readonly tg: TelegramOut; readonly pictures: SendPictures }
// Nach einem Schreibvorgang und beim Senden: Nachricht an den Absender, dazu Folge-Daten, die ein Zeitplan ohnehin erneuert (Kurse). Eine
// Eingabe des Nutzers geht nie über write, sie stand nicht auf der Karte.
export interface AfterContext extends CallContext {
  // Eigener Schritt im Lauf-Protokoll. Ein ok:false der fn kommt als Wert zurück, ein technischer Fehler wirft write_failed.
  write(call: WriteCall, params: JsonObject): Promise<JsonObject>;
}

export type ToolRefusal = { ok: false; error: string; hint?: string; reason?: string; code?: string; candidates?: Json };

// Werte, die nur die Karte zeigt (Namen, alte Werte, Hinweise). Sie gehen nie in die fn, nie in PendingWrite.params, nie in einen Schritt und
// nie ins Protokoll; sichtbar sind sie nur in der fertigen Karte. Was gespeichert wird, liest die Karte aus params.
export interface WithCard<P extends JsonObject, C> extends OwnWrite { readonly kind: 'with_card'; readonly params: P; readonly card: C }
// Nur für diese Karte: eine Funktion aus alsoWrites statt write.fn und ihr Name in den Modell-Meldungen.
export interface OwnWrite { readonly fn?: FnName; readonly action?: string }
export function withCard<P extends JsonObject, C>(params: P, card: C, own: OwnWrite = {}): WithCard<P, C> { return { kind: 'with_card', params, card, ...own }; }
type ParamsOf<P extends JsonObject, C> = P | WithCard<P, C> | ToolRefusal;

// Statt der Karte: run sendet eine Rückfrage, solange es nichts zu bestätigen gibt. Gespeichert wird dabei nichts; das Ergebnis geht
// unverändert ans Modell.
export interface Instead { readonly kind: 'instead'; run(ctx: CallContext): Promise<JsonObject> }
export function instead(run: Instead['run']): Instead { return { kind: 'instead', run }; }

interface ToolBase<F extends Fields> {
  // Modell-Text, Englisch.
  description: string;
  fields: F;
  // Liest Auszug, Export oder Dokument: agent.run_steps hält vom Ergebnis und von jeder Schreib-Rückgabe nur ok und code. Das Modell bekommt alles.
  confidential?: true;
}
export interface ReadToolDef<F extends Fields = Fields> extends ToolBase<F> {
  kind: 'read';
  // Rolle mit eigener Anmeldung, die das Werkzeug braucht. Nur Auskunft: Fehlt die Anmeldung, meldet es der Start.
  role?: `${string}_ro`;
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
  // Satz hinter der Rückfrage nach „Anpassen“ und nach unveränderten Werten; beginnt mit einem Leerzeichen.
  adjustAskMore?: string;
  // Weitere Rückgabe-Felder bei jedem Ausgang ohne Ja; outcome wie bei release. Ein Fehler wird gemeldet und lässt sie weg.
  extra?(o: { input: InputOf<F>; params: P; outcome: string }): JsonObject;
  // Aufräumen nach jeder nicht bestätigten Karte (z. B. Plan-Aufgabe freigeben). Kein Schritt im Protokoll, ein Fehler ändert das
  // Ergebnis nicht. outcome wie in cancelledResult, dazu repeat_blocked, unchanged und owner_only.
  release?(o: { input: InputOf<F>; params: P; chatId: string; outcome: string }): { call: WriteCall; params: JsonObject } | null;
}

// Schreiben mit Karte. params läuft genau einmal. Nach dem Probelauf mischt der Kern einmal preview.effective hinein (Werte, die die
// fn selbst gesetzt hat, z. B. das Datum von heute); dieses eine Objekt geht in card, in die Datenbank und nach dem Ja in die fn.
export interface WriteToolDef<F extends Fields = Fields, P extends JsonObject = JsonObject, C = undefined> extends ToolBase<F> {
  kind: 'write';
  // Name der Aktion in den Modell-Meldungen, z. B. 'the record_job_match action'.
  action: string;
  write: WriteCall;
  // Weitere Funktionen unter derselben Rolle, die withCard statt write.fn nennen darf.
  alsoWrites?: readonly FnName[];
  // Schreibt keine Finanz- oder Personendaten, nur Arbeitsstände vor der Karte. Rückgabe mit ok:false = Ablehnung vor der Karte, die das
  // Modell korrigieren kann. again = Rückgabe von next, nur bei der zweiten Karte.
  params(input: InputOf<F>, ctx: ReadContext, again?: JsonObject): ParamsOf<P, C> | Instead | Promise<ParamsOf<P, C> | Instead>;
  // params = mit preview.effective gemischt; preview = Rückgabe von core.fn_dry_run (auch card_lines, card_approve_key); extra = zweite Angabe
  // von withCard. Kein Zugriff auf die Modell-Eingabe. null = sofort schreiben, ohne Karte und ohne Stufen-Prüfung; nur, wo auch der
  // n8n-Ablauf am Tor vorbeigeht.
  card(params: P, preview: JsonObject, extra: C): CardSummary | null;
  result(r: JsonObject, params: P): JsonObject;
  // Antwort ans Modell, wenn die fn nach dem Ja ablehnt; ohne Angabe {ok:false, reason}. Ein technischer Fehler geht nie hier durch.
  rejected?(r: JsonObject, params: P): JsonObject;
  cancel?: CancelRules<F, P>;
  // Läuft nach dem Commit. Eine Rückgabe ergänzt das Ergebnis (ok überschreibt sie nie); ein Fehler wird gemeldet und ändert es nicht.
  after?(params: P, r: JsonObject, ctx: AfterContext): Promise<JsonObject | void>;
  // Zweite Karte im selben Aufruf, höchstens eine. Gerufen nach „gespeichert“ (outcome approved) und nach jeder nicht bestätigten Karte
  // (outcome wie bei release), nie nach einer Absage der fn und nie nach card_failed. Ein Objekt geht als again in params; dessen Ergebnis
  // ersetzt das der ersten Karte, darum trägt again weiter, was das Modell davon noch wissen muss. result = Antwort zur ersten Karte.
  next?(o: { input: InputOf<F>; params: P; outcome: string; result: JsonObject }): JsonObject | null;
}
// Schreiben ohne Karte (offene Frage anlegen, Hinweis vertagen). noCard nennt den Grund; steht das Werkzeug in der
// approval_matrix, lehnt der Lader die Definition ab.
export interface ActionToolDef<F extends Fields = Fields, P extends JsonObject = JsonObject> extends ToolBase<F> {
  kind: 'action';
  noCard: string;
  write: WriteCall;
  params(input: InputOf<F>, ctx: ReadContext): P | ToolRefusal | Promise<P | ToolRefusal>;
  result(r: JsonObject, params: P): JsonObject;
  rejected?(r: JsonObject, params: P): JsonObject;
  after?(params: P, r: JsonObject, ctx: AfterContext): Promise<JsonObject | void>;
}
// Karte wie beim Schreiben, nach dem Ja wird gesendet statt gespeichert. Braucht eine Stufe in der approval_matrix.
export interface SendToolDef<F extends Fields = Fields, P extends JsonObject = JsonObject, C = undefined> extends ToolBase<F> {
  kind: 'send';
  action: string;
  params(input: InputOf<F>, ctx: ReadContext): ParamsOf<P, C> | Promise<ParamsOf<P, C>>;
  card(params: P, extra: C): CardSummary;
  // Liest den Inhalt erst hier, sendet ihn und gibt nur eine kleine Quittung zurück, nie den Inhalt: Sie steht im Lauf-Protokoll. Läuft
  // höchstens einmal, auch nach einem Fehler oder Neustart.
  send(params: P, ctx: AfterContext): Promise<JsonObject>;
  cancel?: CancelRules<F, P>;
}
// Sendet sofort und ohne Karte; das Ergebnis hängt vom Senden ab. noCard nennt den Grund; steht das Werkzeug in der approval_matrix, lehnt
// der Lader die Definition ab.
export interface SendNowToolDef<F extends Fields = Fields> extends ToolBase<F> {
  kind: 'send_now';
  noCard: string;
  // Rückgabe geht unverändert ans Modell, auch sent:false. Vermerke in der Datenbank nur über ctx.write.
  run(input: InputOf<F>, ctx: AfterContext): Promise<Json>;
}
export type ToolDef = ReadToolDef<any> | WriteToolDef<any, any, any> | ActionToolDef<any, any> | SendToolDef<any, any, any> | SendNowToolDef<any>;

export function defineReadTool<const F extends Fields>(def: Omit<ReadToolDef<F>, 'kind'>): ReadToolDef<F> {
  return { kind: 'read', ...def };
}
export function defineWriteTool<const F extends Fields, P extends JsonObject, C = undefined>(def: Omit<WriteToolDef<F, P, C>, 'kind'>): WriteToolDef<F, P, C> {
  return { kind: 'write', ...def };
}
export function defineActionTool<const F extends Fields, P extends JsonObject>(def: Omit<ActionToolDef<F, P>, 'kind'>): ActionToolDef<F, P> {
  return { kind: 'action', ...def };
}
export function defineSendTool<const F extends Fields, P extends JsonObject, C = undefined>(def: Omit<SendToolDef<F, P, C>, 'kind'>): SendToolDef<F, P, C> {
  return { kind: 'send', ...def };
}
export function defineSendNowTool<const F extends Fields>(def: Omit<SendNowToolDef<F>, 'kind'>): SendNowToolDef<F> {
  return { kind: 'send_now', ...def };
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
  // Kann-Felder des Werkzeugs, die dieser Agent immer schicken muss.
  must?: readonly string[];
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
  // Zusammenbau: prompt.ts.
  context: { agentName: string; audience?: string; manifest: boolean };
  // Wechselnder Teil des System-Prompts, dahinter steht nur die Sprachregel; nie Datum oder Uhrzeit (Zwischenspeicher des Anbieters).
  promptTail?(ctx: ReadContext): Promise<string>;
  tools: readonly (ToolBinding | AgentBinding)[];
  // Enge Fassung für Absender, die den Haushalt nicht sehen dürfen: nur diese Werkzeuge (Namen beim Modell), so viele Runden. Eine Schutz-Grenze:
  // Sie gilt auch, wenn die Prüfung scheitert, und nach einer Karte weiter.
  noHousehold?: { tools: readonly string[]; maxIterations: number };
  // Leere Antwort ist erlaubt (Berater: die Karte sagt schon alles).
  emptyOk?: boolean;
  // Text, der wie eine leere Antwort zählt: Die Schleife fragt einmal nach, danach gilt, was kommt.
  unusable?(text: string): boolean;
  // strict nur, solange alle Werkzeuge zusammen die Grenzen des Anbieters einhalten (20 Werkzeuge, 24 Kann-Felder).
  strictTools?: boolean;
  // Auftrag für einen Unter-Agenten; ohne Angabe die Nachricht wörtlich.
  childTask?(ctx: ReadContext, agent: string): string;
  // finish: Runden-Grenze und Modell-Fehler beenden den Lauf als done mit end.kind, der Alarm geht trotzdem hinaus. Eine KI-Pause, das Anhalten
  // und die Zeitgrenze bleiben Fehler. Eine leere Ausgabe bleibt leer, ohne Ersatztext: Was dann hinausgeht, entscheidet der Aufrufer.
  onLoopFailure?: 'fail' | 'finish';
  // Nach dem Ende der Schleife genau ein weiterer Unter-Lauf, danach kein Modell-Aufruf mehr. Nach einem anderen Ende als answer nur mit
  // onLoopFailure 'finish'.
  afterLoop?(ctx: ReadContext, end: LoopEnd): { agent: string; task: string } | null;
  // Text fürs eigene Gedächtnis, ohne Angabe die Antwort. Nach einem anderen Ende als answer steht dort nichts.
  memoryText?(end: LoopEnd, ctx: ReadContext): string | undefined | Promise<string | undefined>;
}
// text = letzte Antwort des Modells, sonst leer; steps immer vollständig.
export interface LoopEnd { kind: 'answer' | 'exhausted' | 'failed'; text: string; steps: StepNote[] }
export function defineAgent(def: AgentDef): AgentDef { return def; }

// ---- Zeitplan -----------------------------------------------------------------------------------------------------
export interface CronContext extends TextAccess, SecretAccess {
  readonly runId: string;
  readonly key: string;
  readonly package: PackageName;
  readonly dueAt: Date;
  readonly ownerChatId: string;
  readonly db: { as(role: DbRole): Queryable };
  readonly http: HttpClient;
  readonly model: ModelClient;
  readonly tg: TelegramOut;
  readonly pictures: SendPictures;
  readonly log: Log;
  readonly signal: AbortSignal;
  // Schickt die offene Frage dieses Chats, die core.fn_next_chat_prompt gerade nennt: ohne Angabe nur die wartende Meldung eines Pakets, mit
  // 'morning' die eben aufgerufene Frage. Wirft nie.
  duePrompt(chatId: string, kind?: 'notice' | 'morning'): Promise<{ sent: boolean; prompt_id: string | null }>;
  // true = Telegram hat sie angenommen. Wirft nie.
  sendReady(chatId: string, m: ReadyMessage): Promise<boolean>;
  // Schickt den nächsten offenen Schritt zum veröffentlichten Plan dieses Beraters. false = es kam nichts an. Wirft nie.
  rolloutNext(chatId: string, agent: string): Promise<boolean>;
  // Schreiben ohne Karte, mit Schritt im Lauf-Protokoll. Ein ok:false der fn kommt als Wert zurück, ein technischer Fehler wirft write_failed;
  // den Alarm dazu gibt nur der Zeitplaner.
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

// Dienst hinter einem Knopf (manifest.provides.services, Ablauf agent.<pkg>.sub_<name>): läuft, während der Chat frei bleibt. Was danach
// hinausgeht, entscheidet core.fn_tap_result aus dem Ergebnis.
export interface ServiceDef { timeoutS: number; run(ctx: CronContext, p: { chatId: string; args: JsonObject }): Promise<JsonObject> }
export function defineService(def: ServiceDef): ServiceDef { return def; }

// ---- Modell-Zugang ------------------------------------------------------------------------------------------------
// citations: Quellen der Web-Suche, Form des Anbieters.
export interface TextBlock { type: 'text'; text: string; citations?: unknown[] }
export interface ToolUseBlock { type: 'tool_use'; id: string; name: string; input: unknown }
export interface ToolResultBlock { type: 'tool_result'; tool_use_id: string; content: string; is_error?: boolean }
// Denkblöcke und Blöcke der Anbieter-Werkzeuge gehen unverändert zurück; der Kern liest nur type.
export interface OpaqueBlock { type: 'thinking' | 'redacted_thinking' | 'server_tool_use' | 'web_search_tool_result' | 'image' | 'document'; [key: string]: unknown }
export type ContentBlock = TextBlock | ToolUseBlock | ToolResultBlock | OpaqueBlock;
export interface Message { role: 'user' | 'assistant'; content: string | ContentBlock[] }

export interface ToolSchema {
  name: string;
  description: string;
  input_schema: { type: 'object'; properties: { [name: string]: { type: string; description: string; enum?: readonly string[]; default?: string | number | boolean } }; required: string[]; additionalProperties: false };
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
  // Ohne adaptives Nachdenken: beim Neuversuch nach einem 400 beim Weitermachen (Verlauf dann ohne Denkblöcke) und bei direkten Aufrufen, die
  // auch in n8n keins mitschicken.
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
// once = genau ein Versuch: für Meldungen, die lieber ausfallen als doppelt kommen.
// unasked = niemand wartet darauf: außerhalb des Erinnerungs-Fensters ohne Ton (docs/reference/ui.md Regel 23); silent geht vor.
// forceReply öffnet das Eingabefeld als Antwort auf diese Nachricht; Knöpfe gehen vor, Telegram nimmt nur eins von beiden.
export interface SendOptions { buttons?: InlineButton[][]; html?: boolean; silent?: boolean; unasked?: true; once?: true; forceReply?: true }
export interface TelegramOut {
  // Teilt über 3500 Zeichen an Absätzen; Knöpfe am letzten Teil. Rückgabe: Kennungen aller Teile.
  sendText(chatId: string, text: string, opts?: SendOptions): Promise<number[]>;
  sendPhoto(chatId: string, png: Buffer, opts?: SendOptions & { caption?: string }): Promise<number>;
  sendDocument(chatId: string, file: { name: string; mime: string; bytes: Buffer }, opts?: SendOptions & { caption?: string }): Promise<number>;
  sendSticker(chatId: string, webp: Buffer): Promise<number>;
  // Anzeige-Aufrufe werfen nie; false = Telegram hat abgelehnt oder war nicht erreichbar.
  react(chatId: string, messageId: number, emoji: string): Promise<boolean>;
  editText(chatId: string, messageId: number, html: string): Promise<boolean>;
  editCaption(chatId: string, messageId: number, html: string): Promise<boolean>;
  // Tauscht nur die Knöpfe, der Text bleibt.
  editButtons(chatId: string, messageId: number, buttons: InlineButton[][]): Promise<boolean>;
  answerCallback(callbackId: string, text?: string): Promise<boolean>;
  showThinking(chatId: string): Promise<boolean>;
}

// ---- Lauf ---------------------------------------------------------------------------------------------------------
export type RunKind = 'agent' | 'cron';
export type RunState = 'running' | 'waiting' | 'done' | 'failed' | 'expired';
export type StepKind = 'model' | 'tool' | 'card' | 'resume' | 'write_started' | 'write_finished' | 'error';
// telegram = Antwort an den Chat senden; poll = Aufrufer holt sie über POST /runs/<id>/collect.
export type Deliver = 'telegram' | 'poll';

// run_id vergibt der Aufrufer: Derselbe Auftrag mit derselben Kennung rechnet nur einmal. Fehlt sie, vergibt sie die Datenbank.
// turn und update_id kommen nur vom Eingang: turn verlangt deliver 'telegram', update_id bekommt nur der erste Lauf einer Nachricht.
export interface RunRequest { run_id?: string; agent: string; task: string; chat_id: string; deliver: Deliver; turn?: Turn; update_id?: number }
// Eine Werkzeug-Runde; id = tool_use_id, tool = Name beim Modell. Geht so auch ins Gedächtnis (agent.fn_memory_append).
export interface StepNote { id: string; tool: string; input: Json; result: Json; ok: boolean }

// end fehlt: Das Modell hat geantwortet.
export type RunOutcome =
  | { status: 'done'; run_id: string; output: string; steps: StepNote[]; end?: LoopEnd['kind'] }
  | { status: 'refused'; error: string; output?: string }
  | { status: 'parked'; run_id: string; token: string }
  | { status: 'failed'; run_id: string; code: string };
// Antwort, sobald die Lauf-Zeile steht. outcome null: den Lauf gab es schon. error: unknown_agent, run_id_conflict oder ein Fehlercode.
export type Opened =
  | { ok: true; run_id: string; outcome: Promise<RunOutcome> | null }
  | { ok: false; error: string };

// Was ein geparktes Werkzeug zum Weitermachen braucht (agent.runs.pending der untersten Ebene). Auch ein send-Werkzeug parkt als 'write':
// Die Prüfregeln der Datenbank kennen nur diese Art.
export interface PendingWrite {
  kind: 'write';
  tool: ToolKey;
  tool_use_id: string;
  // Schritt-Nummer der zweiten Karte desselben Aufrufs (<tool_use_id>:r2); fehlt sie, gilt tool_use_id.
  ref?: string;
  // Aus withCard, wenn nicht write.fn und action des Werkzeugs gelten.
  fn?: FnName;
  action?: string;
  input: JsonObject;
  // Endgültige Schreib-Werte: params() gemischt mit effective des Probelaufs.
  params: JsonObject;
  summary: CardSummary;
  tier: ApprovalTier;
  stage: CardStage;
  gate_id: string;
  // Dieselbe Karte wie vor dem Anpassen: Wer gefragt hat, sieht core.hitl.note_unchanged. Gespeichert, weil park.ts die Karte erst später baut.
  unchanged_hint?: true;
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
  // iterations = verbrauchte Runden, maxIterations = beim Start berechnete Grenze. household = Prüfung beim Start; fehlt es und hat der Agent
  // noHousehold, gilt die enge Fassung. final: Die Schleife war schon zu Ende, gewartet wird auf den Unter-Lauf aus afterLoop.
  snapshot: { system: string; model: string; iterations: number; maxIterations: number; household?: boolean; final?: Pick<LoopEnd, 'kind' | 'text'> };
  // Nur an der Wurzel, aus agent.runs.turn; agent.fn_run_park schreibt das Feld nicht.
  turn?: Turn;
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
  // Im Speicher gebaut statt aus einer Datei: Ein fehlender Unter-Agent kostet nur seine Bindung.
  built?: true;
}
export interface LoadedCron { key: string; package: PackageName; name: string; def: CronDef }
export interface LoadedService { key: ToolKey; package: PackageName; name: string; def: ServiceDef }
export interface DefinitionProblem { where: string; problem: string }
export interface Registry {
  agents: ReadonlyMap<string, LoadedAgent>;
  tools: ReadonlyMap<ToolKey, LoadedTool>;
  crons: ReadonlyMap<string, LoadedCron>;
  services: ReadonlyMap<ToolKey, LoadedService>;
  // Namen aus manifest.credentials.*.env; nur diese darf ein Paket lesen.
  secrets: ReadonlyMap<PackageName, ReadonlySet<string>>;
  problems: readonly DefinitionProblem[];
}
