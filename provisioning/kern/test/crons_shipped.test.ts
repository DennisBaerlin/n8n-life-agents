// Nie zwei Formen, nie keine: KERN_CRONS der compose.yml und der Paketbaum müssen zusammenpassen. Steht ein Zeitplan darin, ist seine
// n8n-Fassung weg und hat einen Grabstein (daran prüft install_kern.sh das Gerät); steht er nicht darin, ist sein Paket nicht umgezogen.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { REPO } from './helpers.ts';
import { shippedValues } from './tool_bench.ts';

interface Manifest { runtime?: string; retired_workflows?: { list?: { id: string; name?: string; kern_cron?: string }[]; kern_new?: string[] } }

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

// ---- Abläufe des Grundpakets --------------------------------------------------------------------------------------
// Fest, damit beim Umzug keiner still verschwindet: Ohne Grabstein bliebe er auf jedem Gerät liegen und liefe neben dem Dienst weiter.
// Ein neuer Ablauf kommt dazu; gestrichen wird keine Zeile, ein gelöschter Ablauf bekommt einen Grabstein.
const CORE_FLOWS = `
gpzrnZgQmqyw4ms2 agent.advisor.cron_review
XoSQPFWjY70o6llv agent.guide
3lB9yzI0Cd5DcUA1 agent.guide.cron_learn_context
M2RRWspZlTplVbtT agent.guide.test_harness
dhU29n1re4FyY016 agent.guide.tool_invite_household_member
sNmIVML4vJ2Ypv9T agent.guide.tool_set_onboarding_section
QUUjeLfcepLQwpPS agent.monitor
9CgkHotZZ5Pqt3ay agent.monitor.cron_check_triggers
c463tEvHJrOLVxHL agent.monitor.test_harness
A6iPk9ezRzKzLbTj agent.orchestrator.main_route
vouYE8U4Nd3ivmtQ agent.sub_dispatch_agent
EDtNRvx2kml3BzEL agent.sub_dispatch_agent.test_harness
FgBN9S5tlFaeUHEI agent.tool_create_monitor_trigger
r7YO2QF1zmgA09Fk agent.tool_defer_hint
Ufgwv1wYVUeevneO agent.tool_delete_monitor_trigger
FuqR2B0FZyboYHBh agent.tool_delete_monitor_trigger.test_harness
WSEFOFZaghO7yVE8 agent.tool_expert_panel
LQx6v1TcwCtoySUe agent.tool_expert_panel.test_harness
PWPPVNrauWK7EpuB agent.tool_fetch_telegram_file
wT7dKq2XvN9mRb4Y agent.tool_fetch_telegram_file.test_harness
pZnnFEZFtBWYJvrx agent.tool_human_approval
pz0iIMapmBFx5Q24 agent.tool_human_approval.test_harness
Xp2540kl6Vga3VXl agent.tool_list_monitor_triggers
UpUCUpPLqNnosD5B agent.tool_load_context
BwKwQ7mNDBmiXx5S agent.tool_load_context.test_harness
zLq2kDaNroaJ7Ctg agent.tool_propose_plan_topics
oKi2U6NFXkCONRQQ agent.tool_publish_plan
Yf6mT1rWc9Jn4GzA agent.tool_publish_plan.test_harness
TvHmVvWaY40TFLtK agent.tool_record_check_findings
iEo6qwvdpsKvPWlm agent.tool_record_handoff_check
3qfdBuqBC8jYguvr agent.tool_record_handoff_correction
mghwfHOPQVwavIz0 agent.tool_record_handoff_correction.test_harness
cOUGeN9GaXCqCJSP agent.tool_record_plan_wish
0B1E3C3H5DyWhJtt agent.tool_send_handoff_overview
dtJw57UUdS9gHcsp agent.tool_set_context_facts
s6Hyy0AagFiBY816 agent.tool_set_context_facts.test_harness
X2rYlxTEgSOGfkAK agent.tool_set_monitor_trigger
0HEP232cM9F7KELD agent.tool_set_own_context_facts
kQ4mR8vLt2XwN6pE agent.tool_show_list
HFLZtUSiBINj7bhz agent.tool_sync_plan
nf0TWTjAN5PSOrXe agent.tool_sync_plan.test_harness
n0YXjqgHqrcT7F5k agent.tool_transcribe_telegram_voice
AtIcarTWHn2wKIbl agent.tool_transcribe_telegram_voice.test_harness
iArgQhPnv72v3cSw agent.tool_web_search
TC49dDC1Rht42T11 agent.tool_web_search.test_harness
ULcZGLMWclKCwrBT core.cron_heartbeat_watch
Cj4nR8sYb6HdF1uA core.cron_import_llm_usage
D7CfcqVlVSohunL7 core.cron_llm_probe
Mw4nQ8xKe2TzR7vJ core.cron_morning
VsNYdQB0OY70vUxk core.cron_run.test_harness
RJpK8B3wSx4fDguV core.main_app_serve
Nd3UVmUTzTLOBeba core.sub_error_notify
jwQ5OI18SVibbhbv core.sub_handoff_next
OSoVTg6xVE2oogtj core.sub_hitl_send
cAB8wfETWAPhye4a core.sub_hitl_tap
Ci7mQ3vXp9LkT2wZ core.sub_import_llm_usage
CFY1HhfWFFpYz6sk core.sub_llm_probe
vjyM3vnkavi5b0xU core.sub_load_config
GlIBEcgK5Xtpx44l core.sub_load_config.test_harness
F7rcqa3Dh1h6OJ1N core.sub_mark_tapped
Rf7pQ2nWx8LkT3aZ core.sub_onboarding_progress
Hq4vM8tRz2LkP6wN core.sub_onboarding_progress.test_harness
5GYoZ273JMUrz6nj core.sub_plan_rollout_next
uluwhRhp2fiZuUyY core.sub_run_tapped
valhVZaTzkBASO2J core.sub_send_chat_prompt
Kc7rT2wLq9XpM4vB core.sub_send_cost_report
3lIn4seEQajiMgHy core.sub_send_handoff_picture
Lp7kQ2wXr9TvBn4M core.sub_send_language_picker
OXCkBEPjtixssZXK core.sub_send_messages
ro7HT6tcwiRNCBhb core.sub_send_onboarding_menu
6TRVNcIm7PuBUZU1 core.sub_send_persona_picker
Wm3rT8kZq5Lp2VxN core.sub_send_reminders_menu
Xk7nP2vQs9Mf4TbR core.sub_send_reminders_menu.test_harness
vQeAKNuWRHSXnSPR core.sub_share_plan
y2XrhJmzfuEr8Ler core.sub_show_thinking
`.trim().split('\n').map((line) => line.split(' ') as [id: string, name: string]);

// Entweder im Baum oder mit Grabstein, unter derselben id und demselben Namen.
function lost(files: string[], retired: { id: string; name?: string }[]): string[] {
  return CORE_FLOWS.flatMap(([id, name]) => {
    const [built, buried] = [files.includes(`${id}-${name}.json`), retired.some((w) => w.id === id && w.name === name)];
    return built === buried ? [`${name}: ${built ? 'im Baum und mit Grabstein' : 'weder im Baum noch mit Grabstein'}`] : [];
  });
}

test('Jeder der 75 Abläufe des Grundpakets liegt im Baum oder hat einen Grabstein mit seiner id und seinem Namen', () => {
  const core = join(REPO, 'packages', 'core');
  const files = names(join(core, 'workflows'), /^(.+\.json)$/);
  assert.equal(new Set(CORE_FLOWS.map(([id]) => id)).size, 75);
  assert.deepEqual(lost(files, (JSON.parse(readFileSync(join(core, 'manifest.json'), 'utf8')) as Manifest).retired_workflows!.list!), []);
  assert.deepEqual(files.filter((file) => !CORE_FLOWS.some(([id, name]) => file === `${id}-${name}.json`)), [], 'fehlt oben');

  // Gegenprobe: nach dem Umzug, mit einem fehlenden, einem falsch benannten und einem doppelten Eintrag.
  const all = CORE_FLOWS.map(([id, name]) => ({ id, name }));
  const [first, second] = [all[0]!, all[1]!];
  assert.deepEqual(lost([], all), []);
  assert.deepEqual(lost([], all.slice(1)), [`${first.name}: weder im Baum noch mit Grabstein`]);
  assert.deepEqual(lost([], [first, { ...second, name: 'agent.anders' }, ...all.slice(2)]), [`${second.name}: weder im Baum noch mit Grabstein`]);
  assert.deepEqual(lost([`${first.id}-${first.name}.json`], all), [`${first.name}: im Baum und mit Grabstein`]);
});

// Die Tabelle core.services nennt für jeden Dienst von core den Ort kern, auch für error_notify: Wer in n8n dort nachschlüge, fände ihn nicht.
test('Kein Ablauf in n8n schlägt einen Dienst in core.services nach', () => {
  const dir = join(REPO, 'packages', 'core', 'workflows');
  const asks = (text: string): boolean => /core\.services|fn_resolve_service/.test(text);
  assert.deepEqual(names(dir, /^(.+\.json)$/).filter((file) => asks(readFileSync(join(dir, file), 'utf8'))), []);
  assert.equal(asks('SELECT core.fn_resolve_service($1)'), true);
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
