// Bilder senden: Auswahl, Mal-Budget, Ankündigung, Knöpfe nur am letzten Bild, sonst null für die Text-Fassung. Dazu derselbe
// Weg aus einem Zeitplan heraus. Die Karten prüft park.test.ts, die offene Frage ingress_deliver.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import fxRates from '../../../packages/finance/kern/crons/refresh_fx_rates.ts';
import { paintSettings, sendPictures } from '../src/pictures.ts';
import type { PictureDeps } from '../src/pictures.ts';
import { sendReady } from '../src/ready.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, Db, HttpRequest, JsonObject, PicturesOrder, PictureSpec, Queryable, SendOptions } from '../src/types.ts';
import { cronBench } from './cron_bench.ts';
import { collectLog, freshDb, household, mocks, OWNER } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
before(async () => {
  const started = await Promise.all([freshDb(), mocks()]);
  ({ db, admin, drop } = started[0]);
  m = started[1];
  await household(admin);
});
after(async () => { await m?.stop(); await drop?.(); });

const spec = (id: string, part = ''): PictureSpec => ({ template: 'list', data: { id, part }, caption: `Satz ${id}` });
const two = [spec('a', 'Bild 1 von 2'), spec('b', 'Bild 2 von 2')];
type Sent = (string | string[][] | undefined)[];
// tooTall, fails: Bilder, die nicht passen oder nicht gelingen; refuse: Telegram nimmt diese Unterschrift nicht.
async function run(order: Partial<PicturesOrder>, o: { tooTall?: string[]; fails?: string[]; refuse?: string; budget?: string } = {}) {
  const [sent, painted]: [Sent[], { id: string; ms: number; theme: string }[]] = [[], []];
  const { log, rows } = collectLog();
  const said = (kind: string, text: string, opts: SendOptions = {}): void => {
    if (o.refuse === text) throw new KernError('telegram', 'tg_400', { status: 400 });
    sent.push([kind, text, opts.buttons?.map((r) => r.map((b) => b.text)), ...(opts.once ? ['once'] : [])]);
  };
  const d = { db: { as: () => ({ one: async () => ({ theme: 'dark', on: 'false', confirm: '1', paint: o.budget ?? '20000', images: '2' }) }) }, log, painterUrl: 'http://painter.invalid',
    tg: { sendText: async (_c: string, text: string, opts: SendOptions) => { said('text', text, opts); return [1]; }, sendPhoto: async (_c: string, _png: Buffer, opts: SendOptions & { caption: string }) => { said('photo', opts.caption, opts); return 10 + sent.length; } },
    http: { request: async (req: HttpRequest) => {
      const { data, theme } = req.json as { data: { id: string }; theme: string };
      painted.push({ id: data.id, ms: req.timeoutMs!, theme });
      const reason = o.tooTall?.includes(data.id) ? 'too_tall' : o.fails?.includes(data.id) ? 'paint_failed' : null;
      return { status: reason ? 422 : 200, contentType: '', body: Buffer.from('png'), json: () => ({ reason }) };
    } } } as unknown as PictureDeps;
  const result = await sendPictures(d, { chatId: '1', lang: 'de', candidates: [two], buttons: (n) => [[{ text: `Knopf ${n}`, data: 'x' }]], announce: (n) => ({ text: `${n} Bilder folgen`, button: { text: 'Alles als Text', data: 'y' } }), ...order });
  return { result, sent, painted, reasons: rows.map((r) => r.fields.reason) };
}

test('Bild-Folge: Ankündigung nur vor mehreren, Knöpfe nur am letzten; das erste Bild darf das ganze Budget nutzen, jedes weitere 8,5 s', async () => {
  const many = await run({ gapMs: 1 });
  assert.deepEqual(many.sent, [['text', '2 Bilder folgen', [['Alles als Text']], 'once'], ['photo', 'Satz a', undefined], ['photo', 'Satz b', [['Knopf 2']]]]);
  assert.deepEqual([many.result, many.reasons], [{ ids: [12, 13] }, []]);
  assert.deepEqual(many.painted.map((p) => [p.id, p.ms > 8_500, p.theme]), [['a', true, 'dark'], ['b', false, 'dark']]);
  assert.equal(many.painted[1]!.ms, 8_500);
  assert.deepEqual((await run({ candidates: [[spec('eins')]], caption: 'Eigener Satz', buttons: [[{ text: 'Fest', data: 'x' }]] })).sent, [['photo', 'Eigener Satz', [['Fest']]]]);
  const deaf = await run({}, { refuse: '2 Bilder folgen' });
  assert.deepEqual([deaf.sent.length, deaf.reasons], [2, []], 'ohne Ankündigung gehen die Bilder trotzdem hinaus');
});

test('Kein Bild oder nicht alle angenommen: null und ein Grund im Protokoll', async () => {
  const cases: [Partial<PicturesOrder>, Parameters<typeof run>[1], reason: string, sent: number][] = [
    [{}, { fails: ['b'] }, 'paint_failed', 0], [{}, { tooTall: ['a'] }, 'too_tall', 0], [{}, { budget: '0' }, 'switched_off', 0],
    [{ candidates: [[...two, spec('c', 'Bild 3 von 3')]] }, {}, 'too_tall', 0],   // mehr als max_images
    [{ candidates: [[spec('a'), spec('b')]] }, {}, 'part_missing', 0], [{}, { refuse: 'Satz b' }, 'tg_400', 2],
  ];
  for (const [order, o, reason, sent] of cases) {
    const r = await run(order, o);
    assert.deepEqual([r.result, r.reasons, r.sent.length], [null, [reason], sent], reason);
  }
});

test('Fertige Nachricht: Ohne Einstellung oder ohne Maler kommt der Text; vermerkt wird sie nur, wenn Telegram sie annahm', async () => {
  const ready = async (o: { settings?: Error; refuse?: boolean }) => {
    const [sent, noted]: [string[], string[]] = [[], []];
    const { log, rows } = collectLog();
    const d = { log, painterUrl: 'http://painter.invalid', http: { request: async () => { throw new KernError('http', 'http_unreachable'); } },
      db: { as: () => ({ one: async () => { if (o.settings) throw o.settings; return { theme: 'light', on: 'true', confirm: '1', paint: '20000', images: '2' }; }, fn: async (name: string) => { noted.push(name); return { ok: true }; } }) },
      tg: { sendPhoto: async () => assert.fail('kein Bild'), sendText: async (_c: string, text: string) => { if (o.refuse) throw new KernError('telegram', 'tg_403', { status: 403 }); sent.push(text); return [1]; } } } as unknown as PictureDeps;
    const m = { text: 'a < b', picture: { template: 'list', lang: 'de', data: { id: 'a' }, caption: 'Zeile' }, note: { agent: 'agent.finance_advisor', msg: { key: 'k' } } } as unknown as Parameters<typeof sendReady>[1];
    const code = await sendReady('1', m, d).then(() => null, (err: KernError) => err.code);
    return { code, sent, noted: noted.length > 0, reasons: rows.map((r) => r.fields.reason).filter(Boolean), settings: await paintSettings(d, 'paint') };
  };
  const away = await ready({});
  assert.deepEqual([away.code, away.sent, away.noted, away.reasons], [null, ['a < b'], true, ['unreachable']]);
  const missing = await ready({ settings: new Error('cards.theme fehlt') });
  assert.deepEqual([missing.code, missing.sent, missing.noted, missing.reasons, missing.settings.budgetMs], [null, ['a < b'], true, ['switched_off'], 0]);
  const refused = await ready({ refuse: true });
  assert.deepEqual([refused.code, refused.sent, refused.noted], ['tg_403', [], false]);
});

test('Im Zeitplan: ctx.pictures und ctx.duePrompt gehen durch den echten Zugang; nach der Zeitgrenze geht nichts mehr hinaus', async (t) => {
  const painter = await startRecorder();
  t.after(() => painter.stop());
  const b = cronBench({ db, admin }, m, { painter });
  const seen: unknown[] = [];
  let work: (ctx: CronContext) => Promise<void> = async (ctx) => {
    seen.push(await ctx.pictures({ chatId: ctx.ownerChatId, lang: 'de', candidates: [[spec('zeitplan')]], buttons: [[{ text: 'Als Text zeigen', data: 'docs:text:x' }]] }));
    seen.push((await ctx.duePrompt(ctx.ownerChatId)).sent, (await ctx.duePrompt(ctx.ownerChatId)).sent);
  };
  t.mock.method(fxRates, 'run', async (ctx: CronContext) => { await work(ctx); return {}; });
  const queue = () => admin.many(`INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options) VALUES ($1, 'kern_erika', 'agent.rat', 'kern', 'queued', $2::jsonb, '[{"key": "yes", "label": "Ja"}]')`,
    [String(OWNER), JSON.stringify({ lines: [{ kind: 'text', text: 'Fällige Frage?' }] })]);
  await b.reset();
  await admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_handle_kern', 'finance')");
  await queue();
  const r = await b.run('finance.refresh_fx_rates');
  const chat = String(OWNER);
  assert.deepEqual(r.sent.map(({ method, text, buttons }) => [method, text, buttons.flat().map(([label]) => label)]), [['sendPhoto', 'Satz zeitplan', ['Als Text zeigen']], ['sendMessage', 'Fällige Frage?', ['Ja']]]);
  assert.deepEqual([r.sent.every((s) => s.chat === chat), r.painted.map((p) => (p.data as JsonObject).id), r.ran], [true, ['zeitplan'], true]);
  assert.deepEqual([(seen[0] as { ids: number[] }).ids.length, seen[1], seen[2]], [1, true, false]);

  await admin.many('DELETE FROM agent.chat_prompts');
  await queue();
  let late: Promise<void> = Promise.resolve();
  const limit = fxRates.timeoutS;
  fxRates.timeoutS = 1;
  t.after(() => { fxRates.timeoutS = limit; });
  // Die Grenze fällt zwischen das erste und das zweite Bild.
  work = (ctx) => (late = (async () => {
    const asked = new Promise<{ sent: boolean }>((resolve) => { ctx.signal.addEventListener('abort', () => { resolve(ctx.duePrompt(ctx.ownerChatId)); }); });
    assert.equal(await ctx.pictures({ chatId: ctx.ownerChatId, lang: 'de', candidates: [two], buttons: [], gapMs: 1_500 }), null);
    assert.equal((await asked).sent, false);
  })());
  const end = await b.run('finance.refresh_fx_rates');
  const before = m.tgCalls().length;
  await late;
  assert.deepEqual([end.code, end.sent.filter((s) => s.method === 'sendPhoto').map((s) => s.text), end.painted.length, m.tgCalls().length - before], ['run_timeout', ['Satz a'], 2, 0]);
  assert.equal((await admin.one<{ status: string }>('SELECT status FROM agent.chat_prompts'))!.status, 'queued', 'die Frage kommt beim nächsten Mal');
});
