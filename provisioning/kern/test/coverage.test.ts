// Abdeckung und Bau-Regeln: Was ein Paket im Kern hat, steht in seinem Manifest, und die Regeln R1, R4, R6 und R8 halten.
// Jede Prüfung steht hier neben einem Gegenbeispiel, an dem sie rot wird.
import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join, relative, resolve, sep } from 'node:path';
import { test } from 'node:test';
import { loadRegistry } from '../src/loader.ts';
import type { Fields, Registry } from '../src/types.ts';
import { FIXTURE_PACKAGES, REPO } from './helpers.ts';

const PACKAGES = join(REPO, 'packages');
const KERN_SRC = join(REPO, 'provisioning', 'kern', 'src');
const TYPES = join(KERN_SRC, 'types.ts');

interface Source { path: string; text: string }
interface Provides { agents?: (string | { name: string })[]; tools?: string[]; crons?: string[] }
interface KernPackage { name: string; dir: string; provides: Provides; sources: Source[]; locales: Record<string, Record<string, string>> }

function sources(dir: string): Source[] {
  return readdirSync(dir, { recursive: true, encoding: 'utf8' }).filter((f) => f.endsWith('.ts')).sort()
    .map((f) => ({ path: join(dir, f), text: readFileSync(join(dir, f), 'utf8') }));
}

function locales(dir: string): Record<string, Record<string, string>> {
  return Object.fromEntries((existsSync(dir) ? readdirSync(dir) : []).filter((f) => f.endsWith('.json'))
    .map((f) => [f.slice(0, -5), JSON.parse(readFileSync(join(dir, f), 'utf8')) as Record<string, string>]));
}

function kernPackages(root: string): KernPackage[] {
  return readdirSync(root).filter((name) => existsSync(join(root, name, 'kern'))).sort().map((name) => {
    const dir = join(root, name);
    const manifest = JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8')) as { provides?: Provides };
    return { name, dir, provides: manifest.provides ?? {}, sources: sources(join(dir, 'kern')), locales: locales(join(dir, 'locales')) };
  });
}

// Zeilen- und Block-Kommentare; ein // hinter einem Doppelpunkt gehört zu einer Adresse.
const withoutComments = (text: string): string => text.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[\s;,{}()[\]])\/\/.*$/gm, '$1');

// ---- R1: Schreiben nur über fn_* ----------------------------------------------------------------------------------
// Ein einzelnes Wort zählt nicht: Modell-Texte sagen wörtlich „CALL when …“. Ein eingesetzter Name (${…}) zählt als Ziel.
const TARGET = String.raw`(?:(?:IF\s+(?:NOT\s+)?EXISTS|ONLY)\s+)?(?:"?[a-z_]\w*"?\."?[a-z_$]|\$\{)`;
const WRITING_SQL = new RegExp(String.raw`\b(?:(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|MERGE\s+INTO|TRUNCATE(?:\s+TABLE)?|(?:CREATE(?:\s+OR\s+REPLACE)?|ALTER|DROP)\s+(?:TABLE|FUNCTION|VIEW|TRIGGER))\s+${TARGET}|(?:CREATE|ALTER|DROP)\s+SCHEMA\s+(?:IF\s+(?:NOT\s+)?EXISTS\s+)?["a-z_$]|CALL\s+[a-z_]\w*\.\w+\s*\()`, 'gi');
const writingSql = (text: string): string[] => (withoutComments(text).match(WRITING_SQL) ?? []).map((m) => m.replace(/\s+/g, ' '));

// ---- R4: Identität nie vom Modell ---------------------------------------------------------------------------------
const IDENTITY = ['chat_id', 'person_id', 'telegram_user_id', 'user_id'];
const identityFields = (fields: Fields): string[] => Object.keys(fields).filter((f) => IDENTITY.includes(f));

// ---- R6: Titel und Label aus dem Textkatalog ----------------------------------------------------------------------
// Dazu jeder ganze Text der Form <paket>.<bereich>.<name>: So holt ein Werkzeug seine übrigen Nutzer-Texte.
function textProblems(text: string, pkg: string, own: KernPackage['locales'], core: KernPackage['locales']): string[] {
  const code = withoutComments(text);
  const keys = [...code.matchAll(/\b(?:title|label|approve_key|keep_key)\s*:\s*(['"`])((?:(?!\1).)*)\1/g)].map((m) => m[2]!);
  for (const m of code.matchAll(/(['"`])((?:[a-z][a-z0-9_]*)(?:\.[a-z][a-z0-9_]*){2,})\1/g)) if (m[2]!.startsWith(`${pkg}.`) || m[2]!.startsWith('core.')) keys.push(m[2]!);
  const problems = new Set<string>();
  for (const key of keys) {
    const catalog = key.startsWith('core.') ? core : own;
    const langs = Object.keys(catalog);
    if (!langs.length) problems.add(`${key}: kein Textkatalog`);
    for (const lang of langs) if (!catalog[lang]![key]) problems.add(`${key}: fehlt in ${lang}`);
  }
  return [...problems];
}

// ---- R8: Einbindungen ---------------------------------------------------------------------------------------------
function importProblems(file: string, text: string, packageDir: string, types = TYPES): string[] {
  const code = withoutComments(text);
  const targets = [...code.matchAll(/\b(?:from|import|require)\s*\(?\s*(['"`])((?:(?!\1).)+)\1/g)].map((m) => m[2]!);
  return targets.filter((t) => {
    if (t.startsWith('node:')) return false;
    if (!t.startsWith('.')) return true;
    const path = resolve(dirname(file), t);
    return path !== types && !path.startsWith(join(packageDir, 'kern') + sep);
  });
}

// ---- Manifest gegen Dateien ---------------------------------------------------------------------------------------
interface Coverage { missing: string[]; counted: { twinless: string[]; readOnlyExtra: string[] } }
const cronName = (name: string): string => name.replace(/^cron_/, '');

function coverage(pkg: Pick<KernPackage, 'name' | 'provides'>, registry: Pick<Registry, 'agents' | 'tools' | 'crons'>): Coverage {
  const declared = {
    agents: new Set((pkg.provides.agents ?? []).map((a) => (typeof a === 'string' ? a : a.name))),
    tools: new Set(pkg.provides.tools ?? []), crons: new Set((pkg.provides.crons ?? []).map(cronName)),
  };
  const agents = [...registry.agents].filter(([, a]) => a.package === pkg.name).map(([name]) => name);
  const tools = [...registry.tools.values()].filter((t) => t.package === pkg.name);
  const crons = [...registry.crons.values()].filter((c) => c.package === pkg.name).map((c) => c.name);
  return {
    missing: [
      ...agents.filter((n) => !declared.agents.has(n)).map((n) => `agents/${n}`),
      ...tools.filter((t) => t.def.kind !== 'read' && !declared.tools.has(t.name)).map((t) => `tools/${t.name}`),
      ...crons.filter((n) => !declared.crons.has(n)).map((n) => `crons/${n}`),
    ],
    counted: {
      twinless: [...[...declared.agents].filter((n) => !agents.includes(n)).map((n) => `agents/${n}`),
        ...[...declared.tools].filter((n) => !tools.some((t) => t.name === n)).map((n) => `tools/${n}`),
        ...[...declared.crons].filter((n) => !crons.includes(n)).map((n) => `crons/${n}`)],
      readOnlyExtra: tools.filter((t) => t.def.kind === 'read' && !declared.tools.has(t.name)).map((t) => t.name),
    },
  };
}

for (const [label, root] of [['Repo', PACKAGES], ['Muster-Pakete', FIXTURE_PACKAGES]] as const) {
  test(`${label}: Pakete laden ohne Problem, stehen im Manifest und halten die Regeln`, async (t) => {
    const registry = await loadRegistry({ packagesDir: root, log: () => {} });
    const packages = kernPackages(root);
    const core = locales(join(PACKAGES, 'core', 'locales'));
    assert.ok(packages.length > 0);
    // Ein Agent ohne sein Werkzeug steht als Problem in der Registry und wird nicht geladen.
    assert.deepEqual(registry.problems, []);
    for (const pkg of packages) {
      const { missing, counted } = coverage(pkg, registry);
      const all = (pkg.provides.agents?.length ?? 0) + (pkg.provides.tools?.length ?? 0) + (pkg.provides.crons?.length ?? 0);
      t.diagnostic(`${pkg.name}: ${all - counted.twinless.length} von ${all} im Kern, Lese-Werkzeuge ohne Manifest-Eintrag: ${counted.readOnlyExtra.join(', ') || 'keine'}`);
      assert.deepEqual(missing, [], `${pkg.name}: fehlt in provides`);
      assert.deepEqual(JSON.parse(readFileSync(join(pkg.dir, 'kern', 'package.json'), 'utf8')), { private: true, type: 'module' });
      for (const s of pkg.sources) {
        const where = relative(root, s.path);
        assert.deepEqual(writingSql(s.text), [], `R1 ${where}`);
        assert.deepEqual(textProblems(s.text, pkg.name, pkg.locales, core), [], `R6 ${where}`);
        assert.deepEqual(importProblems(s.path, s.text, pkg.dir), [], `R8 ${where}`);
      }
    }
    for (const tool of registry.tools.values()) assert.deepEqual(identityFields(tool.def.fields as Fields), [], `R4 ${tool.key}`);
    // Beschreibung und Felder eines fremden Dienstes kommen aus dem Manifest des Anbieters, nicht aus der Datei.
    for (const agent of registry.agents.values()) {
      for (const b of agent.tools) if ('tool' in b) assert.deepEqual(identityFields(b.tool.def.fields as Fields).filter((f) => !Object.hasOwn(typeof b.binding.fixed === 'object' ? b.binding.fixed : {}, f)), [], `R4 ${agent.def.name}: ${b.tool.key}`);
    }
  });
}

test('R1 im Kern selbst', () => {
  for (const s of sources(KERN_SRC)) assert.deepEqual(writingSql(s.text), [], relative(KERN_SRC, s.path));
});

test('Gegenprobe R1', () => {
  for (const sql of ['insert into agent.runs (a)', 'UPDATE  agent.runs SET x = 1', 'DELETE\n  FROM core.config', 'MERGE INTO a.b USING c', 'TRUNCATE a.b', 'truncate table a.b',
    'CREATE TABLE IF NOT EXISTS a.b (x int)', 'CREATE OR REPLACE FUNCTION a.fn_b()', 'ALTER TABLE ONLY a.b', 'DROP VIEW a.b', 'DROP SCHEMA IF EXISTS a', 'CALL a.do_it(1)', 'UPDATE "a"."b" SET x = 1', 'DELETE FROM ${table}']) {
    assert.equal(writingSql(`db.many(\`${sql}\`)`).length, 1, sql);
  }
  for (const fine of ['CALL when the user shares a job', "'Update the entry'", 'SELECT x FROM a.b FOR UPDATE', '// UPDATE agent.runs hier nie', '/* INSERT INTO a.b */', 'SELECT core.fn_update_x($1)', 'ON CONFLICT DO UPDATE SET x = 1']) {
    assert.deepEqual(writingSql(fine), [], fine);
  }
  assert.equal(writingSql("fetch('https://x.example/a', 'DELETE FROM a.b')").length, 1, 'eine Adresse ist kein Kommentar');
});

test('Gegenprobe R4', () => {
  assert.deepEqual(identityFields({ title: { type: 'string', description: 'x' }, person_id: { type: 'string', description: 'x' } }), ['person_id']);
});

test('Gegenprobe R6', () => {
  const own = { de: { 'demo.a.b': 'x' }, en: {} as Record<string, string> };
  const core = { de: { 'core.x.y': 'x' } };
  assert.deepEqual(textProblems("card: () => ({ title: 'demo.a.b' })", 'demo', own, core), ['demo.a.b: fehlt in en']);
  assert.deepEqual(textProblems("{ label: 'Betrag' }", 'demo', { de: {} }, core), ['Betrag: fehlt in de']);
  assert.deepEqual(textProblems("t(['core.x.y', 'core.x.z'])", 'demo', own, core), ['core.x.z: fehlt in de']);
  assert.deepEqual(textProblems("{ title: { type: 'string', description: 'The title' }, fn: 'career.fn_x', matrix: 'agent.demo.tool_x' }", 'demo', own, core), []);
  assert.deepEqual(textProblems("{ title: 'demo.a.b' }", 'demo', {}, core), ['demo.a.b: kein Textkatalog']);
});

test('Gegenprobe R8', () => {
  const dir = join(PACKAGES, 'demo');
  const file = join(dir, 'kern', 'tools', 'x.ts');
  const check = (text: string) => importProblems(file, text, dir);
  assert.deepEqual(check("import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';\nimport { x } from '../lib/x.ts';\nimport { createHash } from 'node:crypto';"), []);
  for (const bad of ['../../../../provisioning/kern/src/db.ts', '../../../finance/kern/lib/x.ts', '../../build/x.ts', 'pg']) {
    assert.deepEqual(check(`import x from '${bad}';`), [bad]);
    assert.deepEqual(check(`const x = await import('${bad}');`), [bad]);
    assert.deepEqual(check(`import '${bad}';`), [bad]);
  }
});

test('Gegenprobe Manifest: Agent, Schreib-Werkzeug und Zeitplan ohne Eintrag sind rot, ein Lese-Werkzeug wird gezählt', () => {
  const tool = (name: string, kind: string) => ({ package: 'p', name, def: { kind } });
  const registry = {
    agents: new Map([['a1', { package: 'p' }], ['fremd', { package: 'q' }]]),
    tools: new Map([['p:w', tool('w', 'write')], ['p:act', tool('act', 'action')], ['p:r', tool('r', 'read')], ['p:known', tool('known', 'write')]]),
    crons: new Map([['p.c1', { package: 'p', name: 'c1' }], ['p.c2', { package: 'p', name: 'c2' }]]),
  } as unknown as Registry;
  const { missing, counted } = coverage({ name: 'p', provides: { agents: [{ name: 'a2' }], tools: ['known'], crons: ['cron_c1'] } }, registry);
  assert.deepEqual(missing, ['agents/a1', 'tools/w', 'tools/act', 'crons/c2']);
  assert.deepEqual(counted, { twinless: ['agents/a2'], readOnlyExtra: ['r'] });
});
