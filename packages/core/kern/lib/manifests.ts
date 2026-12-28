// Was der n8n-Bau aus den Manifesten aller Pakete in die Abläufe einsetzt (scripts/build/build.ps1, lib/agent_routing.ps1), hier beim
// ersten Gebrauch gelesen. Core kennt so kein Paket beim Namen. Grundlage sind alle Pakete im Baum, nicht nur die installierten.
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import type { PackageName } from '../../../../provisioning/kern/src/types.ts';

export interface PackageKnowledge {
  languages: readonly string[]; householdContexts: readonly string[]; contextPackage(name: string): PackageName;
  // Nach Namen sortiert, ohne 'general'.
  advisorDomains: readonly string[];
  advisorPackage(domain: string): PackageName | null;
  // paramsDescription = params_description des Manifests, englischer Modell-Text.
  monitorMethods: Readonly<Record<string, { package: PackageName; paramsDescription: string }>>;
  // Listen im Chat aus chat_lists; description = englischer Modell-Text, wann diese Liste.
  chatLists: readonly { key: string; description: string }[];
  // Mit Schema davor.
  readSurface: readonly string[];
  // Reihenfolge der Einrichtung: Bereiche (Pakete), Abschnitte als <paket>:<abschnitt>, Berater-Domänen mit Plan-Schritt.
  areaOrder: readonly string[]; stepOrder: readonly string[]; planOrder: readonly string[];
  // Prompt-Abschnitt für die Zeile HANDOVER, ohne den Agenten selbst.
  handoverTargets(self: string): string;
}

type Block<T> = Record<string, T> | undefined;
interface Manifest {
  name: string;
  languages?: { list?: { code: string; ord: number }[] };
  context_scopes?: Block<{ scope?: string }>;
  context_validators?: Block<string>;
  advisors?: Block<{ plan_step?: boolean }>;
  monitor_acquisition_methods?: Block<{ params_description?: string }>;
  chat_lists?: Block<{ ord: number; description: string }>;
  read_surface?: { preferred_views?: string[] };
  consumes?: { reads?: string[]; services?: string[] };
  provides?: { agents?: { name: string; order?: number }[] };
}
interface Package { name: PackageName; manifest: Manifest; sections: string[] | null }

const PACKAGES = join(import.meta.dirname, '..', '..', '..');
const HOUSEHOLD_AREA = { name: 'core', sections: ['household'] };

const byName = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const entries = <T>(block: Block<T>): [string, T][] => Object.entries(block ?? {}).filter(([key]) => key !== '_comment');
const json = <T>(file: string): T => JSON.parse(readFileSync(file, 'utf8')) as T;

function readPackages(): Package[] {
  return readdirSync(PACKAGES).filter((dir) => existsSync(join(PACKAGES, dir, 'manifest.json'))).sort(byName).map((name) => {
    const sections = join(PACKAGES, name, 'onboarding', 'sections.json');
    return {
      name, manifest: json<Manifest>(join(PACKAGES, name, 'manifest.json')),
      sections: existsSync(sections) ? json<{ key: string; ord: number }[]>(sections).sort((a, b) => a.ord - b.ord).map((s) => s.key) : null,
    };
  });
}

// Name -> Wert; zwei Pakete mit demselben Namen wären im Modell-Text doppelt und beim Zuordnen zufällig.
function unique<T>(pairs: [string, T][], what: string): Map<string, T> {
  const map = new Map<string, T>();
  for (const [key, value] of pairs.sort(([a], [b]) => byName(a, b))) {
    if (map.has(key)) throw new Error(`${what}.${key} declared twice`);
    map.set(key, value);
  }
  return map;
}

// Wer Daten oder Dienste eines anderen Bereichs nutzt, kommt nach ihm; bei Gleichstand Haushalts-Pakete vor persönlichen, dann der Name.
function areas(packages: readonly Package[]): (Package & { sections: string[] })[] {
  const open = packages.filter((p): p is Package & { sections: string[] } => p.sections !== null).map((p) => {
    const { consumes, context_scopes } = p.manifest;
    const used = [...(consumes?.reads ?? []).map((r) => /^([a-z][a-z0-9_]*)\./.exec(r)?.[1]), ...(consumes?.services ?? []).map((s) => /^([a-z][a-z0-9_]*):/.exec(s)?.[1])];
    return { p, used: new Set(used), personal: entries(context_scopes).some(([, c]) => c.scope === 'per_user') };
  });
  const order: (Package & { sections: string[] })[] = [];
  while (open.length) {
    const ready = open.filter((a) => !open.some((b) => b !== a && a.used.has(b.p.name)))
      .sort((a, b) => Number(a.personal) - Number(b.personal) || byName(a.p.name, b.p.name));
    if (!ready[0]) throw new Error(`consumes is cyclic between ${open.map((a) => a.p.name).join(', ')}`);
    order.push(ready[0].p);
    open.splice(open.indexOf(ready[0]), 1);
  }
  return order;
}

function build(packages: readonly Package[]): PackageKnowledge {
  const all = <T>(pick: (m: Manifest) => Block<T>): [string, { package: PackageName; value: T }][] =>
    packages.flatMap((p) => entries(pick(p.manifest)).map(([key, value]): [string, { package: PackageName; value: T }] => [key, { package: p.name, value }]));

  const contexts = unique(all((m) => m.context_validators), 'context_validators');
  const advisors = unique(all((m) => m.advisors), 'advisors');
  const methods = unique(all((m) => m.monitor_acquisition_methods), 'monitor_acquisition_methods');
  const areaList = areas(packages);
  const areaOrder = [HOUSEHOLD_AREA, ...areaList];
  const agents = packages.flatMap((p) => (p.manifest.provides?.agents ?? []).map((a) => ({ ...a, package: p.name })))
    .filter((a) => a.name !== 'orchestrator').sort((a, b) => (a.order ?? 0) - (b.order ?? 0) || byName(a.name, b.name));

  const planOf = (pkg: PackageName): string[] => [...advisors].filter(([, a]) => a.package === pkg && a.value.plan_step === true).map(([domain]) => domain);
  return {
    languages: packages.flatMap((p) => p.manifest.languages?.list ?? []).sort((a, b) => a.ord - b.ord).map((l) => l.code),
    householdContexts: all((m) => m.context_scopes).filter(([, c]) => c.value.scope === 'household').map(([name]) => name).sort(byName),
    contextPackage: (name) => contexts.get(name)?.package ?? 'core',
    advisorDomains: [...advisors.keys()],
    advisorPackage: (domain) => advisors.get(domain)?.package ?? null,
    monitorMethods: Object.fromEntries([...methods].map(([name, m]) => {
      if (!m.value.params_description) throw new Error(`monitor_acquisition_methods.${name}: params_description missing`);
      return [name, { package: m.package, paramsDescription: m.value.params_description }];
    })),
    chatLists: all((m) => m.chat_lists).sort(([a, x], [b, y]) => x.value.ord - y.value.ord || byName(a, b)).map(([key, l]) => ({ key, description: l.value.description })),
    readSurface: packages.filter((p) => p.name !== 'core').flatMap((p) => p.manifest.read_surface?.preferred_views ?? []),
    areaOrder: areaOrder.map((a) => a.name),
    stepOrder: areaOrder.flatMap((a) => a.sections.map((key) => `${a.name}:${key}`)),
    planOrder: areaList.flatMap((a) => planOf(a.name)),
    handoverTargets(self) {
      const names = agents.filter((a) => a.name !== self).map((a) => (a.package === 'core' ? a.name : `${a.name} (package ${a.package})`));
      return `## Hand-over targets\n\nNames for the line HANDOVER: <name>, each only while its package is active per installed_packages: ${names.join(', ')}.${self === 'monitor' ? '' : ' Reminders and watchers: monitor.'}`;
    },
  };
}

let known: PackageKnowledge | undefined;
export function packageKnowledge(): PackageKnowledge { return known ??= build(readPackages()); }
