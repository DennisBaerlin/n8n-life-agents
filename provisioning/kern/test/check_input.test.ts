import assert from 'node:assert/strict';
import { test } from 'node:test';
import { boundFields, checkInput, toolSchema } from '../src/check_input.ts';
import { defineReadTool, KernError, type Fields, type LoadedTool } from '../src/types.ts';

const fields = {
  title: { type: 'string', required: true, description: 'Title' },
  amount: { type: 'number', description: 'Amount' },
  count: { type: 'integer', description: 'Count' },
  urgent: { type: 'boolean', description: 'Urgent' },
  kind: { type: 'string', enum: ['a', 'b'], description: 'Kind' },
} as const satisfies Fields;
const tool: LoadedTool = {
  key: 'demo:x', package: 'demo', name: 'x', workflow: 'agent.demo.tool_x', tier: null,
  def: defineReadTool({ description: 'Tool text', fields, run: () => Promise.resolve(null) }),
};
const ok = (input: unknown, fixed = {}) => {
  const r = checkInput(fields, input, fixed);
  assert.equal(r.ok, true, JSON.stringify(r));
  return r.ok ? r.input : {};
};
const reason = (input: unknown, fixed = {}) => {
  const r = checkInput(fields, input, fixed);
  assert.equal(r.ok, false, JSON.stringify(r));
  return r.ok ? '' : r.reason;
};

test('Schema: Pflicht, Auswahl, keine Zusatzfelder, strict nur auf Wunsch', () => {
  const s = toolSchema('tool_x', tool, { use: 'demo:x' }, false);
  assert.deepEqual(s, {
    name: 'tool_x', description: 'Tool text',
    input_schema: {
      type: 'object', additionalProperties: false, required: ['title'],
      properties: {
        title: { type: 'string', description: 'Title' }, amount: { type: 'number', description: 'Amount' }, count: { type: 'integer', description: 'Count' },
        urgent: { type: 'boolean', description: 'Urgent' }, kind: { type: 'string', description: 'Kind', enum: ['a', 'b'] },
      },
    },
  });
  assert.equal(toolSchema('tool_x', tool, { use: 'demo:x' }, true).strict, true);
});

test('Vorgabe: steht im Schema, ist nicht Pflicht und gilt für jedes ausgelassene oder leere Feld, auch 0 und false', () => {
  const given = {
    limit: { type: 'number', default: 5, description: 'Limit' }, price: { type: 'number', default: 0, description: 'Price' },
    open: { type: 'boolean', default: false, description: 'Open' }, area: { type: 'string', enum: ['a', 'b'], default: 'b', description: 'Area' },
  } as const satisfies Fields;
  const def = defineReadTool({ description: 'Tool text', fields: given, run: ({ limit, price, open, area }) => Promise.resolve([limit + price, open, area.length]) });
  const s = toolSchema('tool_x', { ...tool, def }, { use: 'demo:x' }, false).input_schema;
  assert.deepEqual(s.required, []);
  assert.deepEqual(s.properties.price, { type: 'number', description: 'Price', default: 0 });
  assert.deepEqual(s.properties.area, { type: 'string', description: 'Area', enum: ['a', 'b'], default: 'b' });
  const all = { limit: 5, price: 0, open: false, area: 'b' };
  for (const input of [{}, { limit: null, area: '' }]) assert.deepEqual(checkInput(given, input, {}), { ok: true, input: all });
  assert.deepEqual(checkInput(given, { limit: '7', price: 2, open: true }, { area: 'a' }), { ok: true, input: { limit: 7, price: 2, open: true, area: 'a' } });
});

test('must: ein Kann-Feld ist für diesen Agenten Pflicht, im Schema und in der Prüfung', () => {
  const binding = { use: 'demo:x', must: ['b'] } as const;
  const def = defineReadTool({ description: 'Tool text', fields: { a: { type: 'string', description: 'A' }, b: { type: 'string', description: 'B' } }, run: () => Promise.resolve([]) });
  assert.deepEqual(toolSchema('tool_x', { ...tool, def }, binding, false).input_schema.required, ['b']);
  assert.deepEqual(checkInput(boundFields({ ...tool, def }, binding), { a: 'x' }, {}), { ok: false, reason: 'missing required field b' });
  assert.deepEqual(checkInput(boundFields({ ...tool, def }, { use: 'demo:x' }), { a: 'x' }, {}), { ok: true, input: { a: 'x' } });
});

test('Schema: Bindung überschreibt Beschreibung und Feld-Hinweise, feste Felder sieht das Modell nicht', () => {
  const s = toolSchema('y', tool, { use: 'demo:x', description: 'Own', fieldHints: { count: 'How many' }, fixed: { title: 'T' } }, false);
  assert.equal(s.description, 'Own');
  assert.equal(s.input_schema.properties.count?.description, 'How many');
  assert.equal('title' in s.input_schema.properties, false);
  assert.deepEqual(s.input_schema.required, []);
  assert.throws(() => toolSchema('y', tool, { use: 'demo:x', fixed: () => ({}) }, false), (e) => e instanceof KernError && e.code === 'fixed_unresolved');
});

test('Eingabe: Umwandlung aus Text, leere Werte gelten als nicht genannt', () => {
  assert.deepEqual(ok({ title: 'T', amount: '12.50', count: '3', urgent: 'false', kind: 'a' }), { title: 'T', amount: 12.5, count: 3, urgent: false, kind: 'a' });
  assert.deepEqual(ok({ title: 'T', amount: null, count: '', kind: '' }), { title: 'T' });
  assert.deepEqual(ok({ title: 'T', amount: 0, urgent: false }), { title: 'T', amount: 0, urgent: false });
});

// Ein Punkt vor genau drei Ziffern sind im Deutschen Tausender: Number() machte aus 200.000 Euro still 200.
test('Eingabe: ein Zahlenfeld rät bei „200.000“ als Text nicht, das Modell schickt die Zahl neu', () => {
  for (const text of ['200.000', '-1.250', '+1.250', ' 12.000 ']) {
    assert.equal(reason({ title: 'T', amount: text }), 'field amount must be number', text);
    assert.equal(reason({ title: 'T', count: text }), 'field count must be integer', text);
  }
  assert.deepEqual(ok({ title: 'T', amount: 200000, count: '200000' }), { title: 'T', amount: 200000, count: 200000 });
  for (const text of ['0.125', '1.2500', '1250.125']) assert.deepEqual(ok({ title: 'T', amount: text }), { title: 'T', amount: Number(text) });
});

test('Eingabe: feste Werte setzen sich durch', () => {
  assert.deepEqual(ok({ count: 1 }, { title: 'Fest' }), { title: 'Fest', count: 1 });
  assert.equal(reason({ title: 'Modell' }, { title: 'Fest' }), 'unknown field title');
});

test('Eingabe: Ablehnungen nennen das Feld, nie den Wert', () => {
  assert.equal(reason({ title: '' }), 'missing required field title');
  assert.equal(reason({}), 'missing required field title');
  assert.equal(reason({ title: 'T', other: 1 }), 'unknown field other');
  assert.equal(reason({ title: 'T', constructor: 1 }), 'unknown field constructor');
  assert.deepEqual(ok({ title: 5 }), { title: '5' });
  for (const bad of [{ a: 1 }, ['a']]) assert.equal(reason({ title: bad }), 'field title must be string');
  assert.equal(reason({ title: 'T', amount: '  ' }), 'field amount must be number');
  assert.equal(reason({ title: 'T', amount: '12,50' }), 'field amount must be number');
  assert.equal(reason({ title: 'T', amount: Infinity }), 'field amount must be number');
  assert.equal(reason({ title: 'T', count: 1.5 }), 'field count must be integer');
  assert.equal(reason({ title: 'T', urgent: 'yes' }), 'field urgent must be boolean');
  assert.equal(reason({ title: 'T', kind: 'c' }), 'field kind must be one of: a, b');
  for (const bad of [null, 'x', [], 3]) assert.equal(reason(bad), 'input must be an object');
});

// Das Modell liest eine Nummer aus einer Abfrage und schickt sie als Zahl; das Feld ist trotzdem Text.
test('Eingabe: ein Textfeld nimmt Zahl und Wahrheitswert als Text, die Auswahl gilt danach', () => {
  const f = { id: { type: 'string', required: true, description: 'Id' }, flag: { type: 'string', enum: ['true', 'false', '1'], description: 'Flag' } } as const satisfies Fields;
  assert.deepEqual(checkInput(f, { id: 0, flag: false }, {}), { ok: true, input: { id: '0', flag: 'false' } });
  assert.deepEqual(checkInput(f, { id: -12.5, flag: 1 }, {}), { ok: true, input: { id: '-12.5', flag: '1' } });
  assert.deepEqual(checkInput(f, {}, { id: 7 }), { ok: true, input: { id: '7' } }, 'auch ein fester Wert');
  assert.deepEqual(checkInput(f, { id: 1, flag: 2 }, {}), { ok: false, reason: 'field flag must be one of: true, false, 1' });
  for (const bad of [Infinity, NaN, {}, []]) assert.deepEqual(checkInput(f, { id: bad }, {}), { ok: false, reason: 'field id must be string' });
});

// JSON.parse hat die letzten Ziffern schon verändert: Als Text wäre es still eine andere Nummer. Mit Anführungszeichen kommt sie heil an.
test('Eingabe: ein Textfeld lehnt eine ganze Zahl ab, die JSON nicht genau hält', () => {
  const f = { id: { type: 'string', required: true, description: 'Id' } } as const satisfies Fields;
  const send = (raw: string) => checkInput(f, JSON.parse(`{"id":${raw}}`), {});
  for (const raw of ['12345678901234567890', '-12345678901234567890', '9007199254740993', '1e21']) assert.deepEqual(send(raw), { ok: false, reason: 'field id must be string' }, raw);
  for (const raw of ['9007199254740991', '-9007199254740991', '12345', '0.5']) assert.deepEqual(send(raw), { ok: true, input: { id: raw } });
  assert.deepEqual(send('"12345678901234567890"'), { ok: true, input: { id: '12345678901234567890' } });
});
