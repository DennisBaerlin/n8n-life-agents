// Fremd-Pakete des Dienstes: feste Fassungen, Sperrdatei und die Lizenz-Hinweise, die mit dem Abbild weitergegeben werden.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { REPO } from './helpers.ts';

interface Entry { version: string; resolved: string; integrity: string; license: string; dev?: true; hasInstallScript?: true; os?: string[]; cpu?: string[] }
type Wanted = Partial<Record<'dependencies' | 'devDependencies', Record<string, string>>>;

const KERN = join(REPO, 'provisioning', 'kern');
const read = (name: string): string => readFileSync(join(KERN, name), 'utf8');
const lock = JSON.parse(read('package-lock.json')) as { packages: Record<string, Entry> };
const packages = Object.entries(lock.packages).filter(([path]) => path !== '');
const names = (hit: (entry: Entry) => boolean): string[] => packages.filter(([, entry]) => hit(entry)).map(([path]) => path);

const generate = (folder: string, target: string) => spawnSync(process.execPath, [join(KERN, 'licenses.mjs'), folder, target], { encoding: 'utf8' });

test('package.json nennt genaue Fassungen, und die Sperrdatei kennt dieselben', () => {
  const own = JSON.parse(read('package.json')) as Wanted;
  const locked = lock.packages[''] as Wanted;
  for (const kind of ['dependencies', 'devDependencies'] as const) {
    for (const [name, version] of Object.entries(own[kind] ?? {})) assert.match(version, /^\d+\.\d+\.\d+$/, name);
    assert.deepEqual(locked[kind], own[kind]);
  }
});

test('Sperrdatei: nur die npm-Registry, alles mit Prüfsumme, keine Installations-Skripte, zur Laufzeit nichts je Plattform', () => {
  assert.ok(packages.length > 0);
  assert.deepEqual(names((p) => !p.resolved?.startsWith('https://registry.npmjs.org/')), []);
  assert.deepEqual(names((p) => !p.integrity?.startsWith('sha512-')), []);
  assert.deepEqual(names((p) => p.hasInstallScript === true), []);
  assert.deepEqual(names((p) => !p.dev && (p.os !== undefined || p.cpu !== undefined)), []);
});

test('Lizenz-Hinweise: jedes Laufzeit-Paket der Sperrdatei, und die Datei ist der heutige Stand des Skripts', () => {
  const shipped = read('THIRD_PARTY_LICENSES');
  const wanted = packages.filter(([, p]) => !p.dev).map(([path, p]) => `==== ${path.replace(/^.*node_modules\//, '')} ${p.version} (${p.license})`);
  assert.deepEqual(shipped.match(/^==== .*$/gm)?.sort(), wanted.sort());
  // test.ps1 legt Sperrdatei und node_modules in den Wurzelordner.
  const target = join(mkdtempSync(join(tmpdir(), 'kern-licenses-')), 'out');
  const run = generate('/', target);
  assert.equal(run.status, 0, run.stderr);
  assert.equal(readFileSync(target, 'utf8'), shipped);
});

test('Lizenz-Hinweise: Ein Paket ohne Lizenztext bricht das Skript ab, und es entsteht keine Datei', () => {
  const folder = mkdtempSync(join(tmpdir(), 'kern-licenses-'));
  const bare = join(folder, 'node_modules', 'bare');
  mkdirSync(bare, { recursive: true });
  writeFileSync(join(bare, 'README.md'), '# bare\n\n## License\n\nMIT\n');
  writeFileSync(join(folder, 'package-lock.json'), JSON.stringify({ packages: { '': {}, 'node_modules/bare': { version: '1.0.0', license: 'MIT' } } }));
  const target = join(folder, 'out');
  const run = generate(folder, target);
  assert.equal(run.status, 1);
  assert.match(run.stderr, /bare 1\.0\.0/);
  assert.equal(existsSync(target), false);
});
