// Wege im gebauten Orchestrator (agent.orchestrator.main_route): welcher Knoten nach einer Weiche laeuft. Geprueft wird der
// ausgelieferte Graph samt seinen Bedingungen; Nachrichten und Ergebnisse sind erfunden. Den Weg durch n8n selbst pruefen die
// Faelle in tests/agent/core/real_ingress_cases*.json.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../../packages/core/workflows/', import.meta.url);
const wf = JSON.parse(readFileSync(new URL(readdirSync(dir).find((f) => f.endsWith('-agent.orchestrator.main_route.json')), dir), 'utf8'));
const node = (name) => wf.nodes.find((n) => n.name === name);
const targets = (name, out) => ((((wf.connections[name] || {}).main || [])[out]) || []).map((t) => t.node);
// n8n wertet ein fehlendes Zwischenfeld (message.audio.file_id ohne audio) als undefined, nicht als Fehler.
const expr = (value, data) => {
  const run = new Function('$', '$json', `return (${String(value).replace(/^=\{\{/, '').replace(/\}\}$/, '')})`);
  try {
    return run((name) => ({ item: { json: data[name] || {} }, first: () => ({ json: data[name] || {} }) }), {});
  } catch (e) { if (e instanceof TypeError) return undefined; throw e; }
};
const ifOut = (name, data) => (expr(node(name).parameters.conditions.conditions[0].leftValue, data) === true ? 0 : 1);
const switchOut = (name, data) => {
  const rules = node(name).parameters.rules.values;
  const i = rules.findIndex((r) => expr(r.conditions.conditions[0].leftValue, data) !== undefined);
  return i < 0 ? rules.length : i;   // Auffang-Ausgang liegt hinter den Regeln
};

const claim = (result) => {
  const data = { 'Run claim pairing': { result } };
  let next = targets('Claim staged?', ifOut('Claim staged?', data));
  while (next.length === 1 && node(next[0]).type === 'n8n-nodes-base.if') next = targets(next[0], ifOut(next[0], data));
  return next;
};

test('Einladung: erster Tipp fragt den Owner und sagt der Person, dass sie wartet', () => {
  assert.ok(claim({ staged: true, id: 1 }).includes('Notify owner invite'));
});
test('Einladung: zweiter Tipp auf denselben Link sagt wieder "wartet", keine Ablehnung', () => {
  assert.deepEqual(claim({ ok: false, staged: false, pending: true, person_id: 'nora', member_chat_id: '7601' }), ['Reply member waiting']);
});
test('Kein Einladungs-Code: weiter zum Verbinden der Hauptperson', () => {
  assert.deepEqual(claim({ ok: false, staged: false }), ['Resolve pairing target']);
});

const typePath = (message) => {
  const data = { 'Trigger normalize': { message } };
  let next = targets('Which type of message', switchOut('Which type of message', data));
  while (next.length === 1 && node(next[0]).type === 'n8n-nodes-base.if') next = targets(next[0], ifOut(next[0], data));
  return next;
};
const file = { file_id: 'x' };
for (const [name, message] of Object.entries({
  Video: { video: file }, 'Video-Notiz': { video_note: file }, Standort: { location: { latitude: 1, longitude: 2 } },
  Ort: { venue: { title: 'Beispiel' }, location: { latitude: 1, longitude: 2 } }, Kontakt: { contact: { phone_number: '1', first_name: 'A' } },
})) test(`${name}: feste Antwort statt Stille`, () => assert.deepEqual(typePath(message), ['Reply unsupported type']));
for (const [name, message] of Object.entries({
  Sticker: { sticker: file }, Umfrage: { poll: { id: '1' } }, Wuerfel: { dice: { value: 3 } }, Story: { story: { id: 1 } }, Leer: {},
})) test(`${name}: bleibt still`, () => assert.deepEqual(typePath(message), []));
test('Text geht weiter zu den Befehlen', () => assert.deepEqual(typePath({ text: 'Hallo' }), ['Command router']));

test('Knopf-Quittung: eine zu alte Quittung (Telegram 400) stoppt keinen Lauf', () => {
  const answers = wf.nodes.filter((n) => n.type === 'n8n-nodes-base.telegram' && n.parameters.resource === 'callback');
  assert.ok(answers.length >= 10);
  assert.deepEqual(answers.filter((n) => n.onError !== 'continueRegularOutput').map((n) => n.name), []);
});

// Laufende: welcher Berater geantwortet hat und ob die Antwort mit einer Rueckfrage endet, entscheidet, ob eine wartende Karte kommt.
const runExpr = (value, data) => new Function('$', `return (${String(value).replace(/^=\{\{/, '').replace(/\}\}$/, '')})`)((name) => {
  const ran = Object.hasOwn(data, name);
  const get = () => { if (!ran) throw new Error(`Node '${name}' hasn't been executed`); return { json: data[name] }; };
  return { isExecuted: ran, first: get, get item() { return get(); } };
});
const input = (name, field) => node(name).parameters.workflowInputs.value[field];

test('Karte am Laufende: nennt den Agenten der Antwort, auch wenn es nicht der Berater ist', () => {
  assert.equal(runExpr(input('Send due prompt', 'agent'), { 'Relay compose': { answer_agent: 'agent.finance', body: 'Fertig.' } }), 'agent.finance');
});
test('Karte am Laufende: nach einem Tipp zaehlt der Berater, der weiterarbeitet', () => {
  const data = { 'Dispatch callback': { result: { then: 'continue', continue: { agent: 'agent.finance_advisor' } } } };
  assert.equal(runExpr(input('Send due prompt', 'agent'), data), 'agent.finance_advisor');
});
const afterTap = (result, sent) => {
  const data = { 'Dispatch callback': { result }, 'Prompt card': { sent } };
  let next = targets('Prompt card', 0);
  while (next.length === 1 && node(next[0]).type === 'n8n-nodes-base.if') next = targets(next[0], ifOut(next[0], data));
  return next;
};
test('Plan-Aenderung uebernommen: die vereinbarten Eintraege folgen im selben Lauf', () => {
  assert.deepEqual(afterTap({ then: 'next', rollout: true }, false), ['Run plan rollout']);
  assert.equal(runExpr(input('Run plan rollout', 'skip'), { 'Dispatch callback': { result: {} }, 'Prompt card': { sent: false } }), 'false');
});
test('Plan-Schritt: der Claim erfaehrt, wer geantwortet hat', () => {
  const agent = (data) => runExpr(input('Run plan rollout', 'agent'), data);
  assert.equal(agent({ 'Relay compose': { answer_agent: 'agent.finance' } }), 'agent.finance');
  assert.equal(agent({ 'Dispatch callback': { result: { route: 'handoff', domain: 'finance' } } }), 'agent.finance_advisor');
  assert.equal(agent({ 'Dispatch callback': { result: { then: 'continue', continue: { agent: 'agent.estate_advisor' } } } }), 'agent.estate_advisor');
  assert.equal(agent({ 'Dispatch callback': { result: { then: 'next' } } }), '');
});
test('Plan-Aenderung uebernommen, aber die naechste Frage steht schon da: nichts darunter', () => {
  assert.deepEqual(afterTap({ then: 'next', rollout: true }, true), []);
});
test('Anderer Tipp ohne Folge: der Lauf endet still', () => assert.deepEqual(afterTap({ then: 'next' }, false), []));

// "weiter" bei einer wartenden Karte: der Berater schweigt, die Karte antwortet. Gerechnet wird mit dem ausgelieferten Code beider Wege.
const code = (name, data) => new Function('$', '$input', node(name).parameters.jsCode)((n) => {
  const get = () => { if (!Object.hasOwn(data, n)) throw new Error(`Node '${n}' hasn't been executed`); return { json: data[n] }; };
  return { isExecuted: Object.hasOwn(data, n), first: get, get item() { return get(); } };
}, { first: () => ({ json: {} }) })[0].json;
const byText = (observation) => {
  const data = {
    'Resolve sender': { t: {}, run_at: 'x' },
    'Orchestrator agent': { output: 'NOFRAME', intermediateSteps: [{ action: { tool: 'Call_agent_finance_advisor' }, observation }] },
    'Trigger normalize': { message: { chat: { id: 111 } } },
  };
  data['Relay compose'] = code('Relay compose', data);
  data['Relay final'] = code('Relay final', data);
  return data;
};
const byTap = (output, chain = 'Relay prompt finance') => {
  const data = {
    'Trigger normalize': { callback_query: { message: { chat: { id: 111 } } } },
    'Resolve callback sender': { t: { 'core.orch.relay_empty': 'Bitte noch einmal.' }, run_at: 'x' },
    'Dispatch callback': { result: { then: 'continue', continue: { agent: 'agent.finance_advisor', text: 'weiter' } } },
  };
  data[/\$\('(Run [^']+)'\)/.exec(node(`${chain} choices`).parameters.jsCode)[1]] = { output };
  data[`${chain} choices`] = code(`${chain} choices`, data);
  return data;
};
const cond = (name, data) => runExpr(node(name).parameters.conditions.conditions[0].leftValue, data) === true;
const silentRuns = { Nachricht: () => byText('[{"output":""}]'), Knopf: () => byTap(''), 'Plan-Knopf': () => byTap('', 'Relay plan finance') };
for (const [way, run] of Object.entries(silentRuns)) {
  test(`Berater schweigt (${way}): seine wartende Karte wird geholt, ohne Karte kommt der feste Hinweis`, () => {
    const data = run();
    assert.equal(runExpr(input('Send due prompt', 'agent'), data), 'agent.finance_advisor');
    assert.equal(runExpr(input('Send due prompt', 'replied'), data), 'false');
    assert.equal(cond('Prompt missing?', { ...data, 'Send due prompt': { sent: true } }), false);
    assert.equal(cond('Prompt missing?', { ...data, 'Send due prompt': { sent: false } }), true);
    assert.equal(runExpr(node('Reply prompt missing').parameters.chatId, data), '111');
    // Der feste Hinweis steht allein: darunter keine Karte der Abfolge.
    assert.equal(runExpr(input('Run plan rollout', 'skip'), { ...data, 'Send due prompt': { sent: false }, 'Reply prompt missing': {} }), 'true');
  });
}
for (const [name, run] of Object.entries({
  'Berater antwortet mit Text (Knopf)': () => byTap('Dein Notgroschen reicht.'), 'Liste ist schon da (Knopf)': () => byTap('NO_REPLY'),
  'Berater antwortet mit Text (Nachricht)': () => byText('[{"output":"Dein Notgroschen reicht."}]'),
})) test(`${name}: nichts wird geholt, kein fester Hinweis`, () => {
  const data = run();
  assert.equal(runExpr(input('Send due prompt', 'replied'), data), 'true');
  assert.equal(cond('Prompt missing?', { ...data, 'Send due prompt': { sent: false } }), false);
  assert.equal(runExpr(input('Run plan rollout', 'skip'), { ...data, 'Send due prompt': { sent: false } }), 'false');
});
test('Fester Hinweis nach einem Tipp: in der Sprache der tippenden Person', () => {
  assert.equal(runExpr(node('Reply prompt missing').parameters.text, byTap('')), 'Bitte noch einmal.');
});

test('Morgen-Nachricht: ein Tipp laesst ihre Knoepfe stehen (edit.mode keep), jeder andere markiert die Nachricht', () => {
  const at = (mode) => expr(node('Mark dispatched?').parameters.conditions.conditions[0].leftValue, { 'Dispatch callback': { result: { ok: true, edit: { mode } } } });
  assert.equal(at('keep'), false);
  assert.equal(at('choice'), true);
});
