import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { buildSystem, LOAD_CONTEXT_SQL, REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import type { AgentDef, ReadContext } from '../src/types.ts';
import { freshDb, REPO } from './helpers.ts';
import { coreValues } from './tool_bench.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
before(async () => {
  t = await freshDb();
  const add = (name: string, agent: string | null, strategy: string, content: string) => t.admin.many(
    'INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content) VALUES ($1, $2, $3, $4, $5)', [name, `über ${name}`, agent, strategy, content]);
  await add('kern_b_own', 'kern_x', 'static', 'EIGEN');
  await add('kern_a_audience', 'kern_shared', 'static', 'GETEILT');
  await add('kern_other', 'kern_y', 'static', 'FREMD');
  await add('kern_lazy', 'kern_x', 'lazy', 'NACHLADEN');
});
after(() => t.drop());

const system = (more: { audience?: string; manifest?: boolean; tail?: AgentDef['promptTail'] } = {}) => buildSystem(
  { context: { agentName: 'kern_x', manifest: more.manifest ?? false, ...(more.audience ? { audience: more.audience } : {}) }, ...(more.tail ? { promptTail: more.tail } : {}) } as AgentDef,
  { db: t.db } as unknown as ReadContext);

test('Abfrage ist wörtlich die der n8n-Fassung', async () => {
  const shipped = coreValues('load_context');
  assert.equal(LOAD_CONTEXT_SQL, await shipped.recorded('Abfrage', () => {
    const source = readFileSync(join(REPO, 'packages/core/build/workflows/agent.tool_load_context.ps1'), 'utf8').replaceAll('\r\n', '\n');
    return [...source.matchAll(/@'\n([^]*?)\n'@/g)].map((x) => x[1]!).filter((x) => /^\s*(?:--|SELECT|WITH)/.test(x))[0];
  }));
  shipped.check();
});

test('Reihenfolge und Sichtbarkeit: Allgemeines, Geteiltes, Eigenes; nie Fremdes', async () => {
  const s = await system({ audience: 'kern_shared' });
  assert.ok(s.indexOf('GETEILT') >= 0 && s.indexOf('GETEILT') < s.indexOf('EIGEN'), s.slice(0, 200));
  assert.equal(s.includes('FREMD') || s.includes('NACHLADEN') || s.includes('kern_lazy'), false);
  assert.equal((await system()).includes('GETEILT'), false);
});

test('Verzeichnis nur auf Wunsch', async () => {
  assert.equal((await system({ manifest: true })).includes('- **kern_lazy**: über kern_lazy'), true);
});

test('am Ende der wechselnde Teil, dahinter genau einmal die Sprachregel; ein leerer Teil hinterlässt nichts', async () => {
  const bare = await system();
  const [base, ...rest] = bare.split(`\n\n${REPLY_LANGUAGE_RULE}`);
  assert.deepEqual(rest, ['']);
  assert.equal(await system({ tail: () => Promise.resolve('ENDE\n') }), `${base}\n\nENDE\n\n${REPLY_LANGUAGE_RULE}`);
  assert.equal(await system({ tail: () => Promise.resolve('  ') }), bare);
});
