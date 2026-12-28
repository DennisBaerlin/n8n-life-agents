import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { makeMemory } from '../src/memory.ts';
import type { StepNote } from '../src/types.ts';
import { freshDb } from './helpers.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
before(async () => { t = await freshDb(); });
after(() => t.drop());

test('Runde schreiben und als Nachrichten zurücklesen, je Sitzung getrennt', async () => {
  const memory = makeMemory(t.db);
  assert.deepEqual(await memory.window('demo_agent', '900501', 6), []);
  const note: StepNote = { id: 'toolu_1', tool: 'tool_x', input: { a: 1 }, result: { ok: true }, ok: true };
  await memory.append('demo_agent', '900501', 'Frage', 'Antwort', [note]);
  await memory.append('demo_agent', '900501', 'Zweite', undefined, []);
  assert.deepEqual(await memory.window('demo_agent', '900501', 6), [
    { role: 'user', content: [{ type: 'text', text: 'Frage' }] },
    { role: 'assistant', content: [{ type: 'tool_use', id: 'toolu_1', name: 'tool_x', input: { a: 1 } }] },
    { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_1', content: '{"ok": true}' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'Antwort' }] },
    { role: 'user', content: [{ type: 'text', text: 'Zweite' }] }]);
  assert.deepEqual(await memory.window('demo_agent', '900502', 6), []);
});
