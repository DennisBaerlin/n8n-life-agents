// Dienste fremder Pakete: wer sie rufen darf und was das Modell sonst liest.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { makeServices } from '../src/services.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, Registry, ToolKey } from '../src/types.ts';

const registry = { tools: new Map([['docs:find' as ToolKey, { package: 'docs' }]]) } as unknown as Registry;
function services(answer: JsonObject | KernError | null) {
  const calls: [string, JsonObject][] = [];
  const db = { as: () => ({ fn: async (name: string, p: JsonObject) => { calls.push([name, p]); if (answer instanceof KernError) throw answer; return answer; } }) } as unknown as Db;
  return { calls, services: makeServices({ registry, db, log: () => {} }) };
}

test('Eigenes Paket und core: ohne Datenbank erlaubt', async () => {
  const s = services({ ok: false });
  assert.deepEqual(await s.services.allow('docs:find', 'docs', '1'), { ok: true });
  assert.deepEqual(await s.services.allow('core:web_search', 'docs', '1'), { ok: true });
  assert.equal(s.calls.length, 0);
});

test('Fremder Dienst: die Datenbank entscheidet mit dem Chat des Laufs', async () => {
  const s = services({ ok: true, workflow_id: 'x' });
  assert.deepEqual(await s.services.allow('docs:find', 'demo', '900501'), { ok: true });
  assert.deepEqual(s.calls, [['core.fn_resolve_service', { service: 'docs:find', chat_id: '900501' }]]);
});

test('Ablehnungen: Sätze stehen wörtlich in der n8n-Fassung', async () => {
  const source = readFileSync(`${process.env.KERN_REPO ?? '/repo'}/packages/core/build/workflows/agent.sub_dispatch_tool.ps1`, 'utf8');
  const ask = async (answer: JsonObject | KernError | null, use: ToolKey = 'docs:find') => services(answer).services.allow(use, 'demo', '900503') as Promise<{ ok: false; error: string; reason?: string; hint: string }>;

  const child = await ask({ ok: false, error: 'not_permitted', reason: 'adults_only' });
  assert.deepEqual(child, { ok: false, error: 'not_permitted', reason: 'adults_only', hint: 'This tool is not available to this person (only adult household members may use it). Do not retry and do not try to get the information another way; tell the user politely.' });
  const off = await ask({ ok: false, error: 'package_unavailable', reason: 'inactive', is_owner: true, package: 'docs', package_label: 'Dokumente' });
  assert.equal(off.hint, 'The "Dokumente" feature is switched off. Do not retry. Tell the user it is currently not available. The owner can fix it on the server with: lifeagents package activate docs');
  const gone = await ask({ ok: false, error: 'unknown_service' });
  const absent = await ask({ ok: true }, 'fremd:x');
  assert.deepEqual([gone.error, absent.error], ['unknown_service', 'unknown_service']);
  for (const answer of [new KernError('db', 'db_unreachable'), null]) {
    const down = await ask(answer);
    assert.equal(down.error, 'dispatch_unavailable');
    assert.ok(source.includes(down.hint));
  }
  for (const part of ['only adult household members', 'may use it). Do not retry and do not try to get the information another way; tell the user politely.', 'is switched off', 'feature is currently not available.', ' The owner can fix it on the server with: ']) assert.ok(source.includes(part), part);
});
