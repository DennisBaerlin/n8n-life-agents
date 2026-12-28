// Lädt die Definitionen der Pakete (packages/<pkg>/kern/{agents,tools,crons,services}) und prüft sie gegen die Manifeste. Ein Problem schaltet nur
// das betroffene Teil ab. Hier wird jede ToolBinding aufgelöst, niemand sonst tut das.
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type {
  AgentBinding, AgentDef, ApprovalTier, CronDef, DefinitionProblem, Field, Fields, LoadedAgent, LoadedBinding, LoadedCron, LoadedService, LoadedTool, Log,
  PackageName, Registry, ServiceDef, ToolBinding, ToolDef, ToolKey,
} from './types.ts';

const FILE_NAME = /^([a-z][a-z0-9_]*)\.ts$/;
const TOOL_NAME = /^[A-Za-z0-9_-]{1,64}$/;
const RO_ROLE = /^[a-z][a-z0-9_]*_ro$/;
const FN_NAME = /^[a-z_]+\.fn_[a-z0-9_]+$/;
const TIERS: readonly string[] = ['owner_info', 'owner_approval', 'owner_only', 'self'] satisfies ApprovalTier[];
// Grenzen des Anbieters für strict.
const STRICT_TOOLS = 20;
const STRICT_OPTIONAL_FIELDS = 24;

interface ServiceEntry { workflow: string; permission: string; description?: string; inputs: Record<string, { type: string; required?: boolean; default?: unknown; description?: string; enum?: string[] }> }
interface Manifest {
  provides?: { agents?: { name: string; router_description?: string; audience?: string }[]; services?: Record<string, string | ServiceEntry> };
  consumes?: { services?: string[] };
  config?: Record<string, Record<string, unknown> | undefined>;
  approval_matrix?: Record<string, { tier?: string } | string>;
  credentials?: Record<string, { env?: Record<string, unknown> } | string>;
}

type Kind = 'agents' | 'tools' | 'crons' | 'services';
interface Found { name: string; where: string; value: unknown }
const isObject = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);
const isText = (v: unknown): v is string => typeof v === 'string' && v.trim() !== '';
const isFn = (v: unknown): boolean => typeof v === 'function';
const optionalFn = (v: unknown): boolean => v === undefined || typeof v === 'function';

// installed: Agenten und Zeitpläne kommen nur aus diesen Paketen, ohne Angabe aus allen (Tests). Manifeste und Werkzeuge lädt er immer von
// allen: Ein Agent, der den Dienst eines fehlenden Pakets nutzt, fiele sonst ganz weg.
// built: im Speicher gebaute Agenten (der Verteiler entsteht aus den Manifesten); geprüft wie eine Datei, nur die Zielgruppe nennt der Aufrufer.
export async function loadRegistry(opts: { packagesDir: string; packages?: readonly string[]; installed?: ReadonlySet<PackageName>; log: Log;
  built?: readonly { package: PackageName; audience: LoadedAgent['audience']; def: AgentDef }[] }): Promise<Registry> {
  const problems: DefinitionProblem[] = [];
  const report = (where: string, problem: string): void => {
    problems.push({ where, problem });
    opts.log('definition_problem', { where, problem });
  };

  const manifests = new Map<PackageName, Manifest>();
  for (const pkg of opts.packages ?? (await folders(opts.packagesDir))) {
    try {
      manifests.set(pkg, JSON.parse(await readFile(join(opts.packagesDir, pkg, 'manifest.json'), 'utf8')) as Manifest);
    } catch (err) {
      if (opts.packages || (err as NodeJS.ErrnoException).code !== 'ENOENT') report(pkg, 'manifest_unreadable');
    }
  }

  const find = async (pkg: PackageName, kind: Kind): Promise<Found[]> => {
    const dir = join(opts.packagesDir, pkg, 'kern', kind);
    const found: Found[] = [];
    let files: string[];
    try { files = (await readdir(dir)).sort(); } catch { return found; }
    for (const file of files) {
      const where = `${pkg}/${kind}/${file}`;
      const name = FILE_NAME.exec(file)?.[1];
      if (!name) { report(where, 'file_name_invalid'); continue; }
      try {
        const module = (await import(pathToFileURL(join(dir, file)).href)) as { default?: unknown };
        if (isObject(module.default)) found.push({ name, where, value: module.default });
        else report(where, 'default_export_missing');
      } catch (err) {
        report(where, `import_failed: ${err instanceof Error ? err.name : 'unknown'}`);
      }
    }
    return found;
  };

  const tools = new Map<ToolKey, LoadedTool>();
  for (const [pkg, manifest] of manifests) {
    for (const { name, where, value } of await find(pkg, 'tools')) {
      const names = workflowNames(pkg, name, manifest);
      if (names.length > 1) { report(where, 'workflow_name_ambiguous'); continue; }
      const entry = manifest.approval_matrix?.[names[0]!];
      const tier = isObject(entry) ? String(entry.tier) : null;
      const problem = toolProblem(value as Record<string, unknown>, pkg, tier);
      if (problem) { report(where, problem); continue; }
      const key: ToolKey = `${pkg}:${name}`;
      tools.set(key, { key, package: pkg, name, workflow: names[0]!, def: value as unknown as ToolDef, tier: tier as ApprovalTier | null });
    }
  }

  const installed = [...manifests].filter(([pkg]) => !opts.installed || opts.installed.has(pkg));
  const agents = new Map<string, LoadedAgent>();
  const agentFiles = new Map<string, string>();
  for (const [pkg, manifest] of installed) {
    const built = (opts.built ?? []).filter((b) => b.package === pkg).map(({ def, audience }) => ({ name: def.name, where: `${pkg}/agents/${def.name}.ts`, value: def, more: { audience, built: true as const } }));
    for (const { name, where, value, more } of [...(await find(pkg, 'agents')).map((f) => ({ ...f, more: {} })), ...built]) {
      if (agents.has(name)) { report(where, 'agent_name_taken'); continue; }
      const loaded = loadAgent(value, name, pkg, manifest, manifests, tools);
      if (typeof loaded === 'string') { report(where, loaded); continue; }
      agents.set(name, { ...loaded, ...more });
      agentFiles.set(name, where);
    }
  }
  // Fällt ein Unter-Agent weg, fehlt seinem Verteiler ein Werkzeug; das kann über mehrere Ebenen gehen.
  for (let again = true; again;) {
    again = false;
    for (const [name, agent] of agents) {
      const bad = subAgentProblem(agent, agents);
      if (!bad) continue;
      dropSubAgent(agents, name, bad.agent);
      report(agentFiles.get(name)!, bad.problem);
      again = true;
    }
  }

  const crons = new Map<string, LoadedCron>();
  for (const [pkg, manifest] of installed) {
    for (const { name, where, value } of await find(pkg, 'crons')) {
      const problem = cronProblem(value as Record<string, unknown>, manifest);
      if (problem) { report(where, problem); continue; }
      crons.set(`${pkg}.${name}`, { key: `${pkg}.${name}`, package: pkg, name, def: value as unknown as CronDef });
    }
  }
  const services = new Map<ToolKey, LoadedService>();
  for (const [pkg, manifest] of installed) {
    for (const { name, where, value } of await find(pkg, 'services')) {
      const entry = manifest.provides?.services?.[name];
      const def = value as Record<string, unknown>;
      const problem = 'kind' in def || !isFn(def.run) ? 'kind_does_not_match_folder' : !(Number.isInteger(def.timeoutS) && Number(def.timeoutS) > 0) ? 'timeout_invalid'
        : !isObject(entry) || entry.workflow !== `agent.${pkg}.sub_${name}` ? 'service_not_in_manifest' : null;
      if (problem) { report(where, problem); continue; }
      services.set(`${pkg}:${name}`, { key: `${pkg}:${name}`, package: pkg, name, def: value as unknown as ServiceDef });
    }
  }
  const secrets = new Map([...manifests].map(([pkg, manifest]) => [pkg, secretNames(manifest)]));
  return { agents, tools, crons, services, secrets, problems };
}

function secretNames(manifest: Manifest): Set<string> {
  const blocks = Object.entries(manifest.credentials ?? {}).filter(([key]) => !key.startsWith('_')).map(([, block]) => block);
  return new Set(blocks.flatMap((block) => (isObject(block) && isObject(block.env) ? Object.keys(block.env) : [])));
}

// Entfernt Werkzeuge, die erst beim Start als unbrauchbar auffallen (Recht oder Anmeldung einer Rolle fehlt), samt jedem Agenten, dem
// dann eines fehlt.
export function withoutTools(registry: Registry, broken: ReadonlyMap<ToolKey, string>, log: Log): Registry {
  if (!broken.size) return registry;
  const problems = [...registry.problems];
  const report = (where: string, problem: string): void => { problems.push({ where, problem }); log('definition_problem', { where, problem }); };
  for (const [key, problem] of broken) report(key, problem);
  const agents = new Map(registry.agents);
  for (let again = true; again;) {
    again = false;
    for (const [name, agent] of agents) {
      const missing = agent.tools.find((t) => ('tool' in t ? broken.has(t.tool.key) : !agents.has(t.agent)));
      if (!missing) continue;
      if ('tool' in missing) agents.delete(name); else dropSubAgent(agents, name, missing.agent);
      report(`${agent.package}/agents/${name}.ts`, `tool_missing: ${'tool' in missing ? missing.tool.key : missing.agent}`);
      again = true;
    }
  }
  return { agents, crons: registry.crons, services: registry.services, secrets: registry.secrets, tools: new Map([...registry.tools].filter(([key]) => !broken.has(key))), problems };
}

// Fach-Agenten aller Pakete, auch der noch nicht übernommenen: Ziele der Zeile „HANDOVER: <agent>“. Gleiche Liste wie Get-AgentRouting.
export async function specialistNames(packagesDir: string): Promise<string[]> {
  const names: string[] = [];
  for (const pkg of await folders(packagesDir)) {
    try {
      const manifest = JSON.parse(await readFile(join(packagesDir, pkg, 'manifest.json'), 'utf8')) as Manifest;
      names.push(...(manifest.provides?.agents ?? []).map((a) => a.name).filter((n) => /^[a-z][a-z0-9_]*$/.test(n) && n !== 'orchestrator'));
    } catch { /* unlesbar: meldet loadRegistry */ }
  }
  return names;
}

async function folders(dir: string): Promise<string[]> {
  return (await readdir(dir, { withFileTypes: true })).filter((e) => e.isDirectory()).map((e) => e.name).sort();
}

// Name des Werkzeugs in approval_matrix und core.services. Core-Werkzeuge heißen agent.tool_<name>, einzelne tragen dort einen anderen
// Namen (agent.guide.tool_invite_household_member); das Manifest entscheidet.
function workflowNames(pkg: PackageName, name: string, manifest: Manifest): string[] {
  if (pkg !== 'core') return [`agent.${pkg}.tool_${name}`];
  const known = [...Object.values(manifest.provides?.services ?? {}), ...Object.keys(manifest.approval_matrix ?? {})];
  const names = new Set(known.filter((n): n is string => typeof n === 'string' && n.endsWith(`.tool_${name}`)));
  return names.size ? [...names] : [`agent.tool_${name}`];
}

function toolProblem(def: Record<string, unknown>, pkg: PackageName, tier: string | null): string | null {
  if (!['read', 'write', 'action', 'send', 'send_now'].includes(String(def.kind))) return 'kind_does_not_match_folder';
  if (!isText(def.description)) return 'description_missing';
  if (!isObject(def.fields)) return 'fields_missing';
  for (const [name, field] of Object.entries(def.fields)) {
    if (!isObject(field) || !isText(field.description) || !['string', 'number', 'integer', 'boolean'].includes(String(field.type))) return `field_invalid: ${name}`;
    if (field.enum !== undefined && (field.type !== 'string' || !Array.isArray(field.enum) || !field.enum.length || !field.enum.every(isText))) return `field_enum_invalid: ${name}`;
    const { default: preset, enum: options } = field as { default?: unknown; enum?: unknown[] };
    if (preset !== undefined && (field.required || typeof preset !== (field.type === 'integer' ? 'number' : field.type) || (options && !options.includes(preset)))) return `field_default_invalid: ${name}`;
  }
  if (tier !== null && !TIERS.includes(tier)) return 'approval_tier_unknown';
  if (def.kind === 'read') {
    if (def.role !== undefined && !(typeof def.role === 'string' && RO_ROLE.test(def.role))) return 'read_role_invalid';
    return isFn(def.run) ? (tier === null ? null : 'read_tool_with_approval_tier') : 'run_missing';
  }
  if (def.kind === 'send_now') {
    if (!isFn(def.run)) return 'run_missing';
    return !isText(def.noCard) ? 'no_card_reason_missing' : tier === null ? null : 'send_now_with_approval_tier';
  }
  const cardProblem = (): string | null => {
    if (!isText(def.action) || !isFn(def.card)) return 'action_or_card_missing';
    const { cancel } = def;
    if (cancel !== undefined && (!isObject(cancel) || ![cancel.handoff, cancel.release, cancel.extra].every(optionalFn) || !(cancel.adjustAskMore === undefined || isText(cancel.adjustAskMore)))) return 'cancel_invalid';
    return tier === null ? `${def.kind}_without_approval_tier` : null;
  };
  if (def.kind === 'send') return isFn(def.params) && isFn(def.send) ? cardProblem() : 'params_or_send_missing';

  const write = def.write;
  if (!isObject(write) || typeof write.fn !== 'string' || !FN_NAME.test(write.fn)) return 'write_fn_invalid';
  if (write.role !== 'host' && write.role !== `${pkg}_rw`) return 'write_role_of_other_package';
  if (!isFn(def.params) || !isFn(def.result) || !optionalFn(def.rejected) || !optionalFn(def.after)) return 'params_or_result_missing';
  if (def.alsoWrites !== undefined && !(Array.isArray(def.alsoWrites) && def.alsoWrites.every((fn) => typeof fn === 'string' && FN_NAME.test(fn)))) return 'also_writes_invalid';
  if (!optionalFn(def.next)) return 'next_invalid';
  if (def.kind === 'action') return !isText(def.noCard) ? 'no_card_reason_missing' : tier === null ? null : 'action_with_approval_tier';
  return cardProblem();
}

function loadAgent(value: unknown, name: string, pkg: PackageName, manifest: Manifest, manifests: ReadonlyMap<string, Manifest>, tools: ReadonlyMap<ToolKey, LoadedTool>): LoadedAgent | string {
  const raw = value as Record<string, unknown>;
  if ('kind' in raw || !Array.isArray(raw.tools) || !isObject(raw.model)) return 'kind_does_not_match_folder';
  const def = value as AgentDef;
  if (def.name !== name) return 'agent_name_is_not_file_name';
  if (!isText(def.usageName)) return 'usage_name_missing';
  if (!isText(def.model.configKey) || !['low', 'medium', 'high'].includes(def.model.effort) || !(Number.isInteger(def.model.maxTokens) && def.model.maxTokens > 0)) return 'model_invalid';
  if (typeof def.maxIterations !== 'function' && !(Number.isInteger(def.maxIterations) && def.maxIterations > 0)) return 'max_iterations_invalid';
  if (def.memory !== null && !(isObject(def.memory) && /^[a-z][a-z0-9_]{1,40}$/.test(def.memory.name) && Number.isInteger(def.memory.turns) && def.memory.turns > 0)) return 'memory_invalid';
  if (!isObject(def.gates) || !isObject(def.context) || !isText(def.context.agentName)) return 'gates_or_context_missing';
  if (!optionalFn(def.refuse) || !optionalFn(def.promptTail)) return 'refuse_or_prompt_tail_invalid';
  if (![def.childTask, def.afterLoop, def.memoryText].every(optionalFn) || ![undefined, 'fail', 'finish'].includes(def.onLoopFailure)) return 'loop_hook_invalid';
  const provided = manifest.provides?.agents?.find((a) => a.name === name);
  if (!provided) return 'agent_not_in_manifest';
  const audience = provided.audience ?? 'adults';
  if (audience !== 'all' && audience !== 'adults') return 'audience_unknown';

  const bound: (LoadedBinding | AgentBinding)[] = [];
  const names = new Set<string>();
  let optional = 0;
  for (const binding of def.tools) {
    let modelName: string;
    if ('agent' in binding) {
      modelName = binding.as ?? `Call_agent_${binding.agent}`;
      bound.push(binding);
    } else {
      const tool = resolve(binding, pkg, manifest, manifests, tools);
      if (typeof tool === 'string') return tool;
      const fixed = isObject(binding.fixed) ? Object.keys(binding.fixed) : [];
      const unknown = [...Object.keys(binding.fieldHints ?? {}), ...fixed, ...(binding.must ?? [])].find((f) => !Object.hasOwn(tool.def.fields, f));
      if (unknown) return `unknown_field: ${binding.use}.${unknown}`;
      optional += Object.entries(tool.def.fields as Fields).filter(([f, d]) => !d.required && !fixed.includes(f) && !binding.must?.includes(f)).length;
      modelName = binding.as ?? `tool_${tool.name}`;
      bound.push({ binding, tool });
    }
    if (!TOOL_NAME.test(modelName)) return `tool_name_invalid: ${modelName.slice(0, 64)}`;
    if (names.has(modelName)) return `tool_name_twice: ${modelName}`;
    names.add(modelName);
  }
  // Ein Tippfehler nähme einem Kind still ein Werkzeug weg. Es zählt der Name beim Modell: Eine Datei kann zweimal gebunden sein.
  const narrow: unknown = def.noHousehold;
  if (narrow !== undefined) {
    if (!isObject(narrow) || !Array.isArray(narrow.tools) || !(Number.isInteger(narrow.maxIterations) && Number(narrow.maxIterations) > 0)) return 'no_household_invalid';
    const unknown = narrow.tools.map(String).find((t) => !names.has(t));
    if (unknown !== undefined) return `no_household_unknown_tool: ${unknown.slice(0, 64)}`;
  }
  if (def.strictTools && (bound.length > STRICT_TOOLS || optional > STRICT_OPTIONAL_FIELDS)) return 'strict_tools_over_limit';
  return { package: pkg, def, routerDescription: provided.router_description ?? '', audience, tools: bound };
}

// Eine Datei zählt nur vollständig; ein gebauter Verteiler verliert nur den einen Unter-Agenten.
function dropSubAgent(agents: Map<string, LoadedAgent>, name: string, missing: string): void {
  const agent = agents.get(name)!;
  if (agent.built) agents.set(name, { ...agent, tools: agent.tools.filter((t) => 'tool' in t || t.agent !== missing) });
  else agents.delete(name);
}

function subAgentProblem(agent: LoadedAgent, agents: ReadonlyMap<string, LoadedAgent>): { agent: string; problem: string } | null {
  for (const t of agent.tools) {
    if ('tool' in t) continue;
    const target = agents.get(t.agent);
    if (!target) return { agent: t.agent, problem: `tool_missing: ${t.agent}` };
    if (!isText(t.description ?? target.routerDescription)) return { agent: t.agent, problem: `router_description_missing: ${t.agent}` };
  }
  return null;
}

function resolve(binding: ToolBinding, pkg: PackageName, manifest: Manifest, manifests: ReadonlyMap<string, Manifest>, tools: ReadonlyMap<ToolKey, LoadedTool>): LoadedTool | string {
  const missing = `tool_missing: ${binding.use}`;
  const [owner, alias] = binding.use.split(':') as [string, string | undefined];
  if (owner === pkg) return tools.get(binding.use) ?? missing;
  if (!manifest.consumes?.services?.includes(binding.use)) return `service_not_in_consumes: ${binding.use}`;
  const service = alias === undefined ? undefined : manifests.get(owner)?.provides?.services?.[alias];
  const workflow = isObject(service) ? service.workflow : service;
  const name = typeof workflow === 'string' ? /\.tool_([a-z0-9_]+)$/.exec(workflow)?.[1] : undefined;
  const tool = name === undefined ? undefined : tools.get(`${owner}:${name}`);
  if (!tool || tool.workflow !== workflow) return missing;
  if (owner === 'core') return tool;

  // Fremder Dienst: Das Modell liest die Texte aus dem Manifest des Anbieters, denn nur sie sind Teil des Paket-Vertrags.
  if (!isObject(service) || !isText(service.permission) || !isObject(service.inputs) || !isText(service.description)) return `service_invalid: ${binding.use}`;
  const own = tool.def.fields as Fields;
  const fields: Record<string, Field> = {};
  for (const [field, input] of Object.entries((service as unknown as ServiceEntry).inputs)) {
    const known = own[field];
    if (!known || !isText(input.description) || input.default !== known.default || !(input.type === known.type || (input.type === 'number' && known.type === 'integer'))) return `service_input_invalid: ${binding.use}.${field}`;
    fields[field] = { ...known, description: input.description, required: input.required ? true : undefined } as Field;
  }
  const lost = Object.entries(own).find(([field, d]) => (d.required && !fields[field]?.required) || (d.default !== undefined && !fields[field]));
  if (lost) return `service_input_missing: ${binding.use}.${lost[0]}`;
  return { ...tool, def: { ...tool.def, description: service.description, fields } };
}

function cronProblem(def: Record<string, unknown>, manifest: Manifest): string | null {
  if ('kind' in def || !isFn(def.run) || !isText(def.scheduleKey)) return 'kind_does_not_match_folder';
  if (!(typeof def.timeoutS === 'number' && Number.isInteger(def.timeoutS) && def.timeoutS > 0)) return 'timeout_invalid';
  if (!Object.hasOwn(manifest.config?.schedule ?? {}, def.scheduleKey)) return 'schedule_not_in_config';
  // Ohne Schalter in der Datenbank liefe der Zeitplan nie, und niemand sähe es.
  if (def.enableKey !== null && !(isText(def.enableKey) && Object.hasOwn(manifest.config?.cron_enable ?? {}, def.enableKey))) return 'enable_key_not_in_config';
  return null;
}
