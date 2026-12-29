import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { packageKnowledge } from '../../../../packages/core/kern/lib/manifests.ts';
import type { PackageName } from '../types.ts';
import type { ManifestView } from './types.ts';

type Block<T> = Record<string, T> | undefined;
interface Manifest {
  provides?: { agents?: { name: string; router_description?: string; order?: number; audience?: 'all' | 'adults'; fallback_for?: string[] }[]; onboarding?: { agent?: string } };
  advisors?: Block<{ advisor_agent: string; handoff_agent?: string; plan_step?: boolean }>;
  commands?: { list?: { cmd: string; dispatch?: { agent: string; task: string } }[] };
  languages?: { list?: { code: string; name: string; ord: number }[] };
}

// Je Art aus fallback_for (scripts/build/lib/agent_routing.ps1) ein Satz; heute gibt es nur attachment.
const ATTACHMENT_FALLBACK = 'Default recipient for an attachment marker whose document type stays unclear from caption and conversation.';

const byName = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const bare = (agent: string): string => agent.replace(/^agent\./, '');

// Nur installierte Pakete: Ein Agent, den es im Dienst nicht gibt, darf kein Ziel sein.
export function manifestView(p: { packagesDir: string; installed: ReadonlySet<PackageName> }): ManifestView {
  const packages = [...p.installed].sort(byName).map((name) => ({ name, file: join(p.packagesDir, name, 'manifest.json') })).filter(({ file }) => existsSync(file))
    .map(({ name, file }) => ({ ...JSON.parse(readFileSync(file, 'utf8')) as Manifest, package: name }));

  const advisors = packages.flatMap((m) => Object.entries(m.advisors ?? {})).filter(([domain]) => domain !== '_comment').sort(([a], [b]) => byName(a, b))
    .map(([domain, a]) => ({ domain, agent: bare(a.advisor_agent), handoffAgent: a.handoff_agent ? bare(a.handoff_agent) : null, planStep: a.plan_step === true }));
  const isAdvisor = new Set(advisors.map((a) => a.agent));
  const agents = packages.flatMap((m) => (m.provides?.agents ?? []).map((a) => ({ ...a, package: m.package, fallback: a.fallback_for?.includes('attachment') === true })))
    .filter((a) => a.name !== 'orchestrator').sort((a, b) => (a.order ?? 0) - (b.order ?? 0) || byName(a.name, b.name));
  const { stepOrder, planOrder } = packageKnowledge();

  return {
    routed: agents.map((a) => ({
      name: a.name, package: a.package, description: `${a.router_description ?? ''}${a.fallback ? ` ${ATTACHMENT_FALLBACK}` : ''}`,
      audience: a.audience ?? 'adults', emptyOk: isAdvisor.has(a.name),
    })),
    attachmentFallback: agents.find((a) => a.fallback)?.name ?? null,
    handoffAgent: new Map(advisors.flatMap((a) => (a.handoffAgent ? [[a.agent, a.handoffAgent]] : []))),
    advisors: new Map(advisors.map((a) => [a.agent, a])),
    onboardingAgent: new Map(packages.flatMap((m) => (m.provides?.onboarding?.agent ? [[m.package, bare(m.provides.onboarding.agent)]] : []))),
    commands: new Map(packages.flatMap((m) => (m.commands?.list ?? []).flatMap((c) => (c.dispatch ? [[c.cmd, { agent: bare(c.dispatch.agent), package: m.package, task: c.dispatch.task }]] : [])))),
    nextStepOrder: [...stepOrder], planOrder: [...planOrder],
    languages: packages.flatMap((m) => m.languages?.list ?? []).sort((a, b) => a.ord - b.ord).map(({ code, name }) => ({ code, name })),
  };
}

// Berater einer Domain als Agenten-Schlüssel; leer, wenn sie keinen hat.
export function advisorOf(m: Pick<ManifestView, 'advisors'>, domain: string): string {
  const a = [...m.advisors.values()].find((x) => x.domain === domain);
  return a ? `agent.${a.agent}` : '';
}

// Wer mit CHOICES Knöpfe anbieten darf: jeder Berater und jeder Fach-Agent, an den einer abgibt.
export const choiceAgents = (m: Pick<ManifestView, 'advisors'>): ReadonlySet<string> =>
  new Set([...m.advisors.values()].flatMap((a) => (a.handoffAgent ? [a.agent, a.handoffAgent] : [a.agent])));
