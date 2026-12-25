// Zugangsdaten der Pakete: nur Namen aus dem eigenen Manifest. Dass das Paket des Werkzeugs zählt, prüft write_tool.test.ts.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { secretsFor } from '../src/secrets.ts';
import { KernError } from '../src/types.ts';

const secrets = new Map([['docs', new Set(['DOCS_TOKEN', 'DOCS_EMPTY', 'DOCS_BLANK'])], ['jobs', new Set(['JOBS_KEY'])], ['still', new Set<string>()]]);
const values: Record<string, string> = { DOCS_TOKEN: ' test-fake-token\n', DOCS_EMPTY: '', DOCS_BLANK: '  ', JOBS_KEY: 'test-fake-key', KERN_SECRET: 'test-fake-secret' };
const asked: string[] = [];
const forPackage = secretsFor({ secrets }, (name) => { asked.push(name); return values[name]; });

test('eigener Name: der Wert, ohne Rand; leer oder nicht gesetzt: undefined', () => {
  assert.equal(forPackage('docs')('DOCS_TOKEN'), 'test-fake-token');
  assert.equal(forPackage('jobs')('JOBS_KEY'), 'test-fake-key');
  assert.deepEqual([forPackage('docs')('DOCS_EMPTY'), forPackage('docs')('DOCS_BLANK')], [undefined, undefined]);
});

test('fremder, unbekannter oder kern-eigener Name wirft und liest nichts', () => {
  asked.length = 0;
  for (const [pkg, name] of [['docs', 'JOBS_KEY'], ['jobs', 'DOCS_TOKEN'], ['still', 'DOCS_TOKEN'], ['weg', 'DOCS_TOKEN'], ['docs', 'KERN_SECRET'], ['docs', 'constructor']] as const) {
    assert.throws(() => forPackage(pkg)(name), (err) => err instanceof KernError && err.kind === 'definition' && err.code === 'secret_not_declared', `${pkg} ${name}`);
  }
  assert.deepEqual(asked, []);
});
