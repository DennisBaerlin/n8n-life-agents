// Dienst hinter einem Knopf: Recht, Fehler, Anhalten. Den ganzen Weg mit einem echten Dienst geht test/finance_crons.test.ts.
import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { textAccess } from '../src/card_text.ts';
import { makeTapped } from '../src/tapped.ts';
import type { TappedDeps } from '../src/tapped.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, JsonObject, LoadedService, SendOptions, ServiceDef, ToolKey } from '../src/types.ts';
import { collectLog, freshDb, household, OWNER, text } from './helpers.ts';

const { db, admin, drop } = await freshDb();
after(drop);
await household(admin);
const FAILED = text('core.open.run_failed');
const CHAT = String(OWNER);

async function press(run: ServiceDef['run'], o: { service?: string; may?: boolean; timeoutS?: number; signal?: AbortSignal } = {}) {
  const sent: string[] = [];
  const alerts: string[] = [];
  const loaded: LoadedService = { key: 'demo:find', package: 'demo', name: 'find', def: { timeoutS: o.timeoutS ?? 5, run } };
  const buttons: unknown[] = [];
  const tg = { sendText: async (_chat: string, body: string, opts?: SendOptions) => { sent.push(body); if (opts?.buttons?.length) buttons.push(opts.buttons); return [1]; }, sendHtml: async (_chat: string, body: string) => { sent.push(body); return [1]; } };
  const d = {
    registry: { services: new Map<ToolKey, LoadedService>([['demo:find', loaded]]) }, db, tg, log: collectLog().log, ...textAccess(db.as('host')),
    services: { allow: async () => (o.may === false ? { ok: false, error: 'not_permitted', hint: 'x' } : { ok: true }) },
    alert: async (where: string, err: unknown) => { alerts.push(`${where} ${(err as KernError).code}`); },
    context: (_job: unknown, _run: string, _due: Date, signal: AbortSignal) => ({ db, tg, model: {}, signal, write: async () => ({}) }) as unknown as CronContext,
  } as unknown as TappedDeps;
  const reserved = () => admin.one<{ held: boolean }>("SELECT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'tap_run' AND state = 'fired') AS held");
  await admin.many('DELETE FROM agent.runs');
  await admin.many("DELETE FROM core.notification_state WHERE source = 'tap_run'");
  await admin.many("SELECT core.fn_morning_reserve('tap_run', $1)", [`${CHAT}:k1`]);
  let failure: unknown = null;
  await makeTapped(d).runTapped(CHAT, { service: o.service ?? 'demo:find', args: { id: 7 }, tap: 'k1' }, o.signal ?? new AbortController().signal).catch((err: unknown) => { failure = err; });
  return { sent, buttons, alerts, failure, held: (await reserved())!.held, runs: await admin.many<JsonObject>('SELECT kind, name, state, error_code FROM agent.runs') };
}

test('Der Dienst bekommt Chat und Angaben des Knopfs; seine Zeilen gehen hinaus, der Knopf ist wieder frei', async () => {
  const asked: unknown[] = [];
  const r = await press(async (_ctx, p) => { asked.push(p); return { ok: true, lines: ['Eins', { kind: 'tpl', value: 'core.open.toast_gone', params: {} }] }; });
  assert.deepEqual(asked, [{ chatId: CHAT, args: { id: 7 } }]);
  assert.deepEqual(r, { sent: [`Eins\n\n${text('core.open.toast_gone')}`], buttons: [], alerts: [], failure: null, held: false, runs: [{ kind: 'cron', name: 'demo.find', state: 'done', error_code: null }] });
});

test('Wer tippt, bekommt immer eine Antwort: Absage, unbekannter Dienst, Fehler und Zeitgrenze enden im selben Satz', async () => {
  const never = async (): Promise<JsonObject> => assert.fail('lief');
  const boom = async (): Promise<JsonObject> => { throw new KernError('http', 'http_timeout'); };
  const hang = (): Promise<JsonObject> => new Promise(() => {});
  for (const [name, run, o, alerts, code] of [
    ['kein Recht', never, { may: false }, [], undefined], ['unbekannt', never, { service: 'demo:nope' }, ['demo:nope service_unknown'], undefined],
    ['Fehler', boom, {}, ['demo:find http_timeout'], 'http_timeout'], ['zu langsam', hang, { timeoutS: 1 }, ['demo:find run_timeout'], 'run_timeout'], ['Unsinn', async () => ({ ok: true }), {}, [], null],
  ] as const) {
    const r = await press(run, o);
    assert.deepEqual([r.sent, r.alerts, r.failure, r.held, r.runs.map((x) => x.error_code)], [[FAILED], alerts, null, false, code === undefined ? [] : [code]], name);
  }
});

test('Bereitgelegte Frage: Sie geht als Frage hinaus, mit ihren Knöpfen, statt einer Antwort-Zeile', async () => {
  await admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_kern_cb', 'core')");
  const { id } = (await admin.one<{ id: string }>(`INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
    VALUES ($1, 'kern_erika', 'agent.rat', 'kern', 'queued', '{"lines": [{"kind": "text", "text": "Welcher Kurs?"}]}', '[{"key": "yes", "label": "Ja"}]') RETURNING id`, [CHAT]))!;
  const r = await press(async () => ({ ok: true, prompt_id: Number(id) }));
  assert.deepEqual([r.sent, r.alerts, r.failure, r.held], [['Welcher Kurs?'], [], null, false]);
  assert.deepEqual(r.buttons, [[[{ text: 'Ja', data: `q:${id}:yes` }]]]);
});

test('Hält der Dienst an, geht nichts hinaus, und der Tipp bleibt offen für den nächsten Start', async () => {
  const stop = new AbortController();
  const r = await press(() => { stop.abort(new KernError('run', 'stopped')); return new Promise(() => {}); }, { signal: stop.signal });
  assert.deepEqual([r.sent, r.alerts, (r.failure as KernError).code, r.held], [[], [], 'stopped', true]);
});
