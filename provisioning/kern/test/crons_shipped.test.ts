// Nie zwei Formen, nie keine: KERN_CRONS der compose.yml und der Paketbaum müssen zusammenpassen. Steht ein Zeitplan darin, ist seine
// n8n-Fassung weg und hat einen Grabstein (daran prüft install_kern.sh das Gerät); steht er nicht darin, ist sein Paket nicht umgezogen.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { REPO } from './helpers.ts';

interface Manifest { runtime?: string; retired_workflows?: { list?: { id: string; kern_cron?: string }[]; kern_new?: string[] } }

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
  const inN8n = (pkg: string) => names(join(packages, pkg, 'workflows'), /\.cron_(\w+)\.json$/);
  for (const key of crons) {
    const [pkg = '', name = ''] = key.split('.');
    const { runtime, retired_workflows: retired } = manifest(pkg);
    if (!inKern(pkg).includes(name)) out.push(`${key}: keine Datei`);
    if (runtime !== 'kern') out.push(`${key}: Paket nicht umgezogen`);
    if (!retired?.list?.some((w) => w.id && w.kern_cron === key) && !retired?.kern_new?.includes(key)) out.push(`${key}: kein Grabstein`);
    if (inN8n(pkg).includes(name)) out.push(`${key}: auch in n8n`);
  }
  for (const pkg of readdirSync(packages).filter((p) => manifest(p).runtime === 'kern')) {
    for (const name of new Set([...inKern(pkg), ...inN8n(pkg)])) if (!crons.includes(`${pkg}.${name}`)) out.push(`${pkg}.${name}: nicht in KERN_CRONS`);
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
  const FLOW = 'example/workflows/Ab12Cd34Ef56Gh78-agent.example.cron_daily.json';
  const moved = { runtime: 'kern', retired_workflows: { list: [{ id: 'Ab12Cd34Ef56Gh78', kern_cron: KEY }] } };
  const cases: [string, string, Manifest, string[], string[]][] = [
    ['umgezogen', KEY, moved, [CRON], []],
    ['neu, nie in n8n', KEY, { runtime: 'kern', retired_workflows: { kern_new: [KEY] } }, [CRON], []],
    ['noch in n8n', '', {}, [CRON, FLOW], []],
    ['ohne Datei', KEY, moved, [], [`${KEY}: keine Datei`]],
    ['Paket nicht umgezogen', KEY, { ...moved, runtime: undefined }, [CRON], [`${KEY}: Paket nicht umgezogen`]],
    ['Grabstein ohne kern_cron', KEY, { runtime: 'kern', retired_workflows: { list: [{ id: 'Ab12Cd34Ef56Gh78' }] } }, [CRON], [`${KEY}: kein Grabstein`]],
    ['zwei Formen', KEY, moved, [CRON, FLOW], [`${KEY}: auch in n8n`]],
    ['auf keiner Seite', '', moved, [CRON], [`${KEY}: nicht in KERN_CRONS`]],
    ['Ablauf eines umgezogenen Pakets vergessen', '', moved, [FLOW], [`${KEY}: nicht in KERN_CRONS`]],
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
