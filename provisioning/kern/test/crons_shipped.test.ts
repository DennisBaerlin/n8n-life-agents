// KERN_CRONS der compose.yml und der Paketbaum müssen zusammenpassen: Der Dienst startet nur, was dort steht. Ein Zeitplan ohne Eintrag liefe
// nie, ein Eintrag ohne Datei meldete auf jedem Gerät eine Störung.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { REPO } from './helpers.ts';
import { shippedValues } from './tool_bench.ts';

interface Manifest { runtime?: string }

const names = (folder: string, rx: RegExp): string[] =>
  (existsSync(folder) ? readdirSync(folder) : []).flatMap((file) => rx.exec(file)?.[1] ?? []);

function shipped(compose: string): string[] {
  const service = /^ {2}kern:\r?\n((?: {3,}.*\r?\n|\s*\r?\n)*)/m.exec(compose)?.[1] ?? '';
  const value = /^ {6}KERN_CRONS: "([^"]*)"/m.exec(service)?.[1];
  assert.notEqual(value, undefined, 'KERN_CRONS des Dienstes kern in compose.yml nicht gefunden');
  return value!.split(',').filter(Boolean);
}

function problems(crons: string[], packages: string): string[] {
  const out: string[] = [];
  const manifest = (pkg: string): Manifest => {
    const file = join(packages, pkg, 'manifest.json');
    return existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) as Manifest : {};
  };
  const inKern = (pkg: string) => names(join(packages, pkg, 'kern', 'crons'), /^(.+)\.ts$/);
  for (const key of crons) {
    const [pkg = '', name = ''] = key.split('.');
    if (!inKern(pkg).includes(name)) out.push(`${key}: keine Datei`);
    if (manifest(pkg).runtime !== 'kern') out.push(`${key}: Paket ohne runtime kern`);
  }
  for (const pkg of readdirSync(packages).filter((p) => manifest(p).runtime === 'kern')) {
    for (const name of inKern(pkg)) if (!crons.includes(`${pkg}.${name}`)) out.push(`${pkg}.${name}: nicht in KERN_CRONS`);
  }
  return out;
}

test('KERN_CRONS und der Paketbaum passen zusammen', () => {
  const crons = shipped(readFileSync(join(REPO, 'provisioning', 'compose', 'compose.yml'), 'utf8'));
  assert.deepEqual(problems(crons, join(REPO, 'packages')), []);
});

// Der Paketbaum zeigt nur, dass alles passt; dass die Prüfung etwas findet, beweist der erfundene.
test('Jede Abweichung fällt auf', () => {
  const KEY = 'example.daily';
  const CRON = 'example/kern/crons/daily.ts';
  const kern = { runtime: 'kern' };
  const cases: [string, string, Manifest, string[], string[]][] = [
    ['passt', KEY, kern, [CRON], []],
    ['ohne Datei', KEY, kern, [], [`${KEY}: keine Datei`]],
    ['Paket ohne runtime', KEY, {}, [CRON], [`${KEY}: Paket ohne runtime kern`]],
    ['nicht eingetragen', '', kern, [CRON], [`${KEY}: nicht in KERN_CRONS`]],
  ];
  for (const [what, crons, manifest, files, want] of cases) {
    const root = mkdtempSync(join(tmpdir(), 'kern-crons-'));
    for (const [file, text] of [['example/manifest.json', JSON.stringify(manifest)], ...files.map((f) => [f, '{}'])] as [string, string][]) {
      mkdirSync(dirname(join(root, file)), { recursive: true });
      writeFileSync(join(root, file), text);
    }
    assert.deepEqual(problems(shipped(`services:\n  kern:\n    environment:\n      KERN_CRONS: "${crons}"\n\n  master:\n`), root), want, what);
  }
});

test('Sollwert: Fehlt vor dem Umzug die Datei oder der Eintrag, ist der Vergleich rot', async () => {
  delete process.env.KERN_RECORD;
  const ask = (file: string, what: string, moved: boolean) => shippedValues(file, moved, '1970-01-01').recorded(what, () => 'x');
  for (const moved of [false, true]) {
    await assert.rejects(ask('gibt_es_nicht', 'a', moved), /gibt_es_nicht\.json/);
    await assert.rejects(ask('ingress_update', 'gibt es nicht', moved), /ingress_update\.json/);
  }
  await assert.rejects(ask('gibt_es_nicht', 'a', false), /mit KERN_RECORD aufzeichnen/);
});
