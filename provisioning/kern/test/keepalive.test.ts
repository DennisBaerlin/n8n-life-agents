import assert from 'node:assert/strict';
import { test } from 'node:test';
import { makeKeepAlive, type KeepAliveBody } from '../src/keepalive.ts';

const MIN = 60_000;
function setup(hours = 24) {
  let t = 1_000_000_000_000;
  const sent: { wf: string; body: KeepAliveBody }[] = [];
  let answer: () => Promise<boolean> = () => Promise.resolve(true);
  const keep = makeKeepAlive({ hours, now: () => t, send: (wf, body) => { sent.push({ wf, body }); return answer(); } });
  return { keep, sent, forward: (ms: number) => { t += ms; }, reply: (f: () => Promise<boolean>) => { answer = f; } };
}
const body = (system = 'S') => ({
  model: 'm', max_tokens: 900, system: [{ type: 'text', text: system, cache_control: { type: 'ephemeral', ttl: '1h' } }], tools: [{ name: 'a' }],
  thinking: { type: 'adaptive' }, cache_control: { type: 'ephemeral' }, messages: [{ role: 'user', content: 'geheim' }],
});

test('wärmt erst nach 55 Minuten, ohne Verlauf und mit max_tokens 0', async () => {
  const s = setup();
  s.keep.remember('agent.x', { ...body(), messages: [{ role: 'user', content: 'früher' }], max_tokens: 1 });
  s.keep.remember('agent.x', body());
  s.forward(54 * MIN); await s.keep.tick();
  assert.equal(s.sent.length, 0);
  s.forward(MIN); await s.keep.tick();
  assert.equal(s.sent.length, 1);
  const { messages, ...rest } = s.sent[0]!.body;
  const { messages: _m, cache_control: _c, max_tokens: _x, ...prefix } = body();
  assert.deepEqual(rest, { ...prefix, max_tokens: 0 });
  assert.deepEqual(messages, [{ role: 'user', content: 'keep-alive' }]);
  assert.equal(JSON.stringify(s.sent).includes('geheim'), false);
  await s.keep.tick();
  assert.equal(s.sent.length, 1, 'frisch gewärmt');
  s.keep.stop();
});

test('endet nach der Frist seit der letzten echten Nutzung und nach einem Fehler', async () => {
  const s = setup(2);
  s.keep.remember('agent.x', body());
  for (let i = 0; i < 6; i++) { s.forward(55 * MIN); await s.keep.tick(); }
  assert.equal(s.sent.length, 2, 'nur innerhalb von zwei Stunden');
  s.keep.remember('agent.x', body());
  s.reply(() => Promise.reject(new Error('weg')));
  s.forward(55 * MIN); await s.keep.tick();
  s.forward(55 * MIN); await s.keep.tick();
  assert.equal(s.sent.length, 3, 'nach dem Fehler verworfen');
  s.keep.stop();
});

test('höchstens 16 Einträge, der am längsten ungenutzte weicht; gleicher Anfang zählt einmal', async () => {
  const s = setup();
  for (let i = 0; i < 16; i++) { s.keep.remember('agent.x', body(`S${i}`)); s.forward(1); }
  s.keep.remember('agent.x', { ...body('S0'), messages: [], max_tokens: 5 });
  s.forward(1);
  s.keep.remember('agent.x', body('S16'));
  s.forward(56 * MIN); await s.keep.tick();
  const systems = s.sent.map((c) => (c.body.system as { text: string }[])[0]!.text);
  assert.equal(systems.length, 16);
  assert.equal(systems.includes('S0'), true);
  assert.equal(systems.includes('S1'), false);
  s.keep.stop();
});

test('kein zweiter Ruf, solange der erste läuft; 0 Stunden = aus', async () => {
  const s = setup();
  let release: (v: boolean) => void = () => {};
  s.reply(() => new Promise((r) => { release = r; }));
  s.keep.remember('agent.x', body());
  s.forward(55 * MIN);
  const first = s.keep.tick();
  s.keep.remember('agent.x', body());
  s.forward(55 * MIN);
  await s.keep.tick();
  assert.equal(s.sent.length, 1);
  release(true); await first;
  s.keep.stop();

  const off = setup(0);
  off.keep.remember('agent.x', body());
  off.forward(55 * MIN); await off.keep.tick();
  assert.equal(off.sent.length, 0);
});
