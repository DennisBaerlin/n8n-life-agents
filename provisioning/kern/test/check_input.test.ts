import assert from 'node:assert/strict';
import { test } from 'node:test';
import { checkInput, toolSchema } from '../src/check_input.ts';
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

test('Eingabe: feste Werte setzen sich durch', () => {
  assert.deepEqual(ok({ count: 1 }, { title: 'Fest' }), { title: 'Fest', count: 1 });
  assert.equal(reason({ title: 'Modell' }, { title: 'Fest' }), 'unknown field title');
});

test('Eingabe: Ablehnungen nennen das Feld, nie den Wert', () => {
  assert.equal(reason({ title: '' }), 'missing required field title');
  assert.equal(reason({}), 'missing required field title');
  assert.equal(reason({ title: 'T', other: 1 }), 'unknown field other');
  assert.equal(reason({ title: 'T', constructor: 1 }), 'unknown field constructor');
  assert.equal(reason({ title: 5 }), 'field title must be string');
  assert.equal(reason({ title: 'T', amount: '  ' }), 'field amount must be number');
  assert.equal(reason({ title: 'T', amount: '12,50' }), 'field amount must be number');
  assert.equal(reason({ title: 'T', amount: Infinity }), 'field amount must be number');
  assert.equal(reason({ title: 'T', count: 1.5 }), 'field count must be integer');
  assert.equal(reason({ title: 'T', urgent: 'yes' }), 'field urgent must be boolean');
  assert.equal(reason({ title: 'T', kind: 'c' }), 'field kind must be one of: a, b');
  for (const bad of [null, 'x', [], 3]) assert.equal(reason(bad), 'input must be an object');
});
