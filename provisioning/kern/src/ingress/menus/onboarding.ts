// Einrichtungs-Menü: Übersicht oder ein Bereich. Portierung des Knotens „Build menu“ und der Sende-Knoten aus
// packages/core/build/workflows/core.sub_send_onboarding_menu.ps1, dort stehen die Gründe der Regeln; test/ingress_menus.test.ts vergleicht
// beide.
import { readFileSync } from 'node:fs';
import { packageKnowledge } from '../../../../../packages/core/kern/lib/manifests.ts';
import type { InlineButton, PackageName, Renderer } from '../../types.ts';
import { orLog, sendMenu } from './menu.ts';
import type { Menu, MenuDeps } from './menu.ts';

interface Section { package: PackageName; key: string; id: string; gates: boolean }
interface Structure { sections: Section[]; areas: PackageName[]; plans: { domain: string; package: PackageName }[] }

export interface OnboardingState {
  // Leer nach einem Lesefehler: Dann gilt alles als offen und niemand als Mitglied; die Rechte prüft ohnehin der Tipp.
  overview: { ok?: boolean; viewer_role?: string | null; active_packages?: string[]; sections?: { package: string; key: string; status: string; per_user: boolean; for_roles: string[] | null }[] };
  plans: { domain: string; state: string; open: number; part: number | null; parts_total: number | null; handoffs_open: number; ready: boolean; missing: { key: string; section: string }[]; can_write: boolean }[];
  step: { ok?: boolean; kind?: string; domain?: string; button?: string | null; data?: string | null; example?: string | null };
}
// Kopfzeile der Fertig-Karte: Der Bereich wurde gerade geschlossen.
export interface DoneArea { area: PackageName; mode: 'done' | 'skipped' | 'all' }

const POINT = '👉';
const CLIP = '📋';
const OPEN = '\u25FB';
const DONE = '\u2705';
const SKIPPED = '\u23ED';

let known: Structure | undefined;
function structure(): Structure {
  if (known) return known;
  const { areaOrder, stepOrder, planOrder, advisorPackage } = packageKnowledge();
  const areas = areaOrder.filter((a) => a !== 'core');
  // Ein Abschnitt mit gates_advisor false hält den Plan-Schritt seines Pakets nicht auf.
  const free = new Set(areas.flatMap((pkg) => (JSON.parse(readFileSync(new URL(`../../../../../packages/${pkg}/onboarding/sections.json`, import.meta.url), 'utf8')) as { key: string; gates_advisor?: boolean }[])
    .filter((s) => s.gates_advisor === false).map((s) => `${pkg}:${s.key}`)));
  return known = {
    areas, plans: planOrder.map((domain) => ({ domain, package: advisorPackage(domain)! })),
    sections: stepOrder.map((id) => { const [pkg, key] = id.split(':') as [string, string]; return { package: pkg, key, id, gates: !free.has(id) }; }),
  };
}

export function onboardingMenu({ overview, plans, step }: OnboardingState, r: Renderer, wanted?: string, done?: DoneArea): Menu {
  const { sections, areas, plans: domains } = structure();
  const rows = new Map((overview.sections ?? []).map((s) => [`${s.package}:${s.key}`, s]));
  const role = overview.viewer_role;
  const menu = (key: string, params?: Record<string, string | number>): string => r.fill(`core.onboarding.menu.${key}`, params);
  const label = (s: Section): string => r.text(`${s.package}.onboarding.${s.key}`);
  const areaName = (pkg: PackageName): string => r.text(`${pkg}.package.name`);

  const status = (s: Section): string => rows.get(s.id)?.status ?? 'unknown';
  const active = overview.ok ? overview.active_packages : undefined;
  const usable = (pkg: PackageName): boolean => pkg === 'core' || !active || active.includes(pkg);
  const member = overview.ok === true && role !== 'owner';
  const personal = new Set([...rows.values()].filter((s) => s.per_user).map((s) => s.package));
  const mine = (pkg: PackageName): boolean => !member || personal.has(pkg);
  const forRole = (s: Section): boolean => { const roles = rows.get(s.id)?.for_roles; return !member || !roles || roles.includes(role ?? ''); };
  // Solange der Haushalt offen ist, ist für ein Mitglied nichts offen: Sein Bereich antwortete nur „erst der Haushalt“.
  const waitOwner = member && sections.some((s) => s.package === 'core' && status(s) === 'unknown');
  const isOpen = (s: Section): boolean => !waitOwner && usable(s.package) && mine(s.package) && forRole(s) && status(s) === 'unknown';
  const progress = (list: Section[]): { done: number; total: number } => ({ done: list.filter((s) => status(s) !== 'unknown').length, total: list.length });
  const inArea = (pkg: PackageName): Section[] => sections.filter((s) => s.package === pkg);
  const statusLine = (s: Section): string => `${status(s) === 'completed' ? DONE : status(s) === 'skipped' ? SKIPPED : OPEN} ${label(s)}`;

  // ---- Plan-Schritt ------------------------------------------------------------------------------------------------
  const info = domains.flatMap(({ domain, package: pkg }) => {
    const row = plans.find((p) => p.domain === domain);
    if (!row || !usable(pkg)) return [];
    return [{ ...row, package: pkg, ready: row.ready && !row.missing.length, available: !waitOwner && !inArea(pkg).some((s) => s.gates && status(s) === 'unknown') }];
  });
  type Plan = (typeof info)[number];
  const planText = (p: Plan, name: string, params?: Record<string, string | number>): string => r.fill(`${p.package}.plan_step.${name}`, params);
  const stateText = (p: Plan, kind: 'btn' | 'line'): string => {
    const part = p.state === 'draft' && p.part && p.parts_total ? '_part' : p.state === 'enter' && p.handoffs_open === 1 ? '_one' : '';
    return planText(p, `${kind}_${p.state}${part}`, { open: p.state === 'enter' ? p.handoffs_open : p.open, part: p.part ?? 0, total: p.parts_total ?? 0 });
  };
  const planLine = (p: Plan): string => `${CLIP} ${!p.available ? planText(p, 'line_later') : !p.ready ? planText(p, 'line_not_ready') : stateText(p, 'line')}`;
  const planOpen = (p: Plan): boolean => p.available && p.can_write && p.state !== 'complete';
  // Wie core.fn_get_next_step: Offene Einträge eines veröffentlichten Plans führt die geführte Abfolge, nicht „Weiter“.
  const planNext = (p: Plan): boolean => planOpen(p) && p.state !== 'enter';
  // Fehlen Daten, führt der Schritt zuerst zum Abschnitt des ersten fehlenden Punkts, auch wenn der schon erledigt ist.
  // label steht im Satz und ist ausführlich, btn im Knopf und ist kurz. Beide nennen das Fehlende, nicht den Abschnitt, in dem es liegt.
  const target = (p: Plan): { label: string; btn: string; data: string; first: boolean } => {
    if (p.ready) { const text = stateText(p, 'btn'); return { label: text, btn: text, data: `plan:${p.domain}`, first: false }; }
    const s = inArea(p.package).find((x) => x.key === p.missing[0]?.section);
    const place = s ? label(s) : areaName(p.package);
    const key = `${p.package}.plan_ready.${p.missing[0]?.key}`;
    return { label: r.has(key) ? r.text(key).replace(/\s*\([^()]*\)$/, '') : place, btn: r.has(`${key}_short`) ? r.text(`${key}_short`) : place,
      data: s ? `onboarding:${s.id}` : `onboarding:_area:${p.package}`, first: true };
  };
  const planHint = (p: Plan): string => (p.ready ? planText(p, 'intro') : planText(p, 'not_ready', { items: p.missing.map((m) => {
    const key = `${p.package}.plan_ready.${m.key}`;
    const s = inArea(p.package).find((x) => x.key === m.section);
    const instead = s ? label(s) : areaName(p.package);
    return r.has(key) ? r.text(key) : instead;
  }).join(', ') }));

  // ---- Nächster Schritt --------------------------------------------------------------------------------------------
  const nextSection = sections.find(isOpen);
  const stepOk = step.ok === true;
  const nextPlan = info.find((p) => p.package === done?.area && planNext(p))
    ?? (!done && stepOk && step.kind === 'plan' ? info.find((p) => p.domain === step.domain && p.can_write) : undefined)
    ?? (stepOk || nextSection ? undefined : info.find(planNext));
  const next = nextPlan ? undefined : nextSection;

  const area = areas.find((a) => a === wanted);
  const marked = area ? inArea(area).find(isOpen) : next;
  const sectionButton = (s: Section): InlineButton[] => [{ text: `${s === marked ? `${POINT} ` : ''}${label(s)}`, data: `onboarding:${s.id}` }];
  const lines: string[] = [];

  if (area) {
    const own = info.filter((p) => p.package === area);
    const plan = own.find(planOpen);
    lines.push(`${areaName(area)} - ${usable(area) ? menu('progress', progress(inArea(area))) : menu('not_installed')}`, '', ...inArea(area).map(statusLine),
      ...own.filter((p) => p.can_write).map(planLine), ...own.filter((p) => !p.can_write).map((p) => `${CLIP} ${planText(p, 'line_owner')}`), '');
    if (!usable(area)) lines.push(menu('footer_not_installed'));
    else if (!mine(area)) lines.push(menu('owner_area'));
    else if (waitOwner) lines.push(menu('wait_household_area'));
    else if (marked) lines.push(`${POINT} ${menu('next', { label: label(marked) })}`, menu('tap_section'));
    else if (plan) lines.push(`${POINT} ${menu('next', { label: target(plan).label })}`, '', planHint(plan));
    else lines.push(menu('area_done'));

    const planButton = ({ domain }: { domain: string }): InlineButton[] => {
      const p = info.find((x) => x.domain === domain);
      if (p && !p.can_write) return [{ text: `${CLIP} ${planText(p, 'btn_owner')}`, data: `plan:${domain}` }];
      if (!p?.available) return [{ text: `${CLIP} ${r.text(`${area}.plan_step.btn_later`)}`, data: `onboarding:_area:${area}` }];
      const t = target(p);
      return [{ text: t.first ? `${POINT} ${menu('btn_first', { label: t.btn })}` : `${CLIP} ${t.btn}`, data: t.data }];
    };
    return { text: lines.join('\n'), buttons: [...inArea(area).map(sectionButton), ...domains.filter((p) => p.package === area).map(planButton), [{ text: menu('btn_overview'), data: 'onboarding:_area:' }]] };
  }

  const areaButton = (pkg: PackageName): string => {
    const { done: n, total } = progress(inArea(pkg));
    return areaName(pkg) + (usable(pkg) && mine(pkg) ? ` (${n}/${total})` : '');
  };
  const household = inArea('core');
  if (done?.mode === 'all') lines.push(menu('done_everything', { example: step.example || r.text('core.next_step.example_neutral') }), '');
  else if (done) {
    const name = areas.includes(done.area) ? areaName(done.area) : household.map(label)[0]!;
    lines.push(menu(done.mode === 'skipped' ? 'skipped_area' : 'done_area', { area: name }), '');
  }
  const ownerNote = ` ${menu('owner_note')}`;
  lines.push(menu('title', progress(sections.filter((s) => usable(s.package) && mine(s.package)))), '', ...household.map((s) => statusLine(s) + (mine('core') ? '' : ownerNote)));
  for (const pkg of areas) {
    if (!usable(pkg)) { lines.push(`${OPEN} ${areaButton(pkg)} - ${menu('not_installed')}`); continue; }
    const { done: n, total } = progress(inArea(pkg));
    lines.push(`${n >= total ? DONE : OPEN} ${areaButton(pkg)}${mine(pkg) ? '' : ownerNote}`, ...info.filter((p) => p.package === pkg && p.can_write && p.available).map((p) => `   ${planLine(p)}`));
  }
  lines.push('');
  let go: { text: string; data: string };
  if (nextPlan) {
    const t = target(nextPlan);
    lines.push(`${POINT} ${menu(nextSection || done?.mode === 'all' ? 'next' : 'setup_done_next', { label: t.label })}`, '', planHint(nextPlan));
    go = { text: `${POINT} ${menu(t.first ? 'btn_first' : 'btn_next', { label: t.btn })}`, data: t.data };
  } else if (next) {
    lines.push(`${POINT} ${next.package === 'core' ? menu('next', { label: label(next) }) : menu('next_in_area', { label: label(next), area: areaName(next.package) })}`, menu('tap_next'));
    go = { text: `${POINT} ${menu('btn_next', { label: label(next) })}`, data: `onboarding:${next.id}` };
  } else {
    lines.push(menu(waitOwner ? 'wait_household' : 'all_done'));
    go = { text: waitOwner ? menu('btn_wait') : `${DONE} ${menu('btn_all_done')}`, data: 'onboarding:_area:' };
  }
  if (!areas.every(usable)) lines.push('', menu('footer_not_installed'));
  // Eine Regel mit dem Gruß-Knopf: Nennt die Datenbank den Schritt, gilt ihr Knopf.
  if (!done && stepOk && (step.kind === 'section' || step.kind === 'plan') && step.button && step.data) go = { text: step.button, data: step.data };
  return { text: lines.join('\n'), buttons: [[go], ...household.map(sectionButton), ...areas.map((pkg) => [{ text: areaButton(pkg), data: `onboarding:_area:${pkg}` }])] };
}

export async function sendOnboarding(d: MenuDeps, chatId: string, area?: string, done?: DoneArea): Promise<void> {
  const host = d.db.as('host');
  const { stepOrder, planOrder } = packageKnowledge();
  const [overview, plans, step] = await Promise.all([
    orLog(d, 'menu_onboarding_overview', host.one<{ r: OnboardingState['overview'] }>('SELECT core.fn_onboarding_overview($1) AS r', [chatId])),
    orLog(d, 'menu_onboarding_plans', host.one<{ r: OnboardingState['plans'] }>('SELECT core.fn_advisor_plan_status($1) AS r', [chatId])),
    orLog(d, 'menu_onboarding_step', host.fn<OnboardingState['step']>('core.fn_get_next_step', { chat_id: chatId, order: [...stepOrder], plan_order: [...planOrder], with_example: 'true' })),
  ]);
  await sendMenu(d, chatId, (r) => onboardingMenu({ overview: overview?.r ?? {}, plans: plans?.r ?? [], step: step ?? {} }, r, area, done));
}
