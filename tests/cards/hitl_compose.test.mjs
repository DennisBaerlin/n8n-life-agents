// Renderer des HITL-Gates ('Compose messages' im gebauten agent.tool_human_approval): je Empfaenger Text-Fassung, Knoepfe, Bildzeile und
// Bilddaten aus Summary und Art der Karte. Geprueft wird der ausgelieferte Code mit dem echten Katalog, nicht die Build-Quelle.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const gate = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-agent.tool_human_approval.json'))), 'utf8'));
const code = gate.nodes.find((n) => n.name === 'Compose messages').parameters.jsCode;
const texts = (lang) => Object.assign({}, ...['core', 'finance', 'estate', 'career'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', lang + '.json'), 'utf8'))),
  { 'zz.hitl.title': 'Konto anlegen', 'zz.hitl.ask': 'Schon da – abhaken?', 'zz.label.a': 'Betrag' });
// Wie core.fn_ui_texts liefert (Beweis: tests/db/core/test_fn_hitl_texts.sql): {owner} ist schon der Vorname, ohne Namen der
// Text <key>.fallback. Der Renderer selbst leert jeden unbekannten Platzhalter, roher Katalog ergaebe eine Luecke.
const delivered = (lang, owner) => {
  const t = texts(lang);
  return Object.fromEntries(Object.entries(t).map(([k, v]) => [k, !String(v).includes('{owner}') ? v : owner ? v.replaceAll('{owner}', owner) : t[k + '.fallback']]));
};
const bundle = (lang, locale, extra, owner = 'Erika') => Object.assign({ lang, locale, t: delivered(lang, owner) }, extra || {});
const compose = (summary, member, unchanged) => {
  const nodes = { Start: { summary }, 'Unchanged check': unchanged, 'Render texts': { r: { owner: bundle('de', 'de-DE'), member: member || null, languages: { de: 'Deutsch' }, today: '2026-12-02' } } };
  return new Function('$', code)((name) => ({ first: () => ({ json: nodes[name] }) })).json;
};
const sum = (kind, extra) => Object.assign({ title: 'zz.hitl.title', card_kind: kind, lines: [{ label: 'core.label.name', kind: 'text', value: 'Girokonto Lindenbank' }, { label: 'zz.label.a', kind: 'text', value: 'x' }] }, extra || {});
const choices = (card) => card.buttons.map((r) => r.map((b) => b.choice).join('')).join('|');
const labels = (card) => card.buttons.flat().map((b) => b.text);
const lena = bundle('en', 'en-GB', { name: 'Lena' });

test('Anlegen, Aendern, Buchen: Verb, Anpassen, Abbrechen, Als Text zeigen', () => {
  for (const [kind, verb] of [['create', '✅ Anlegen'], ['change', '✅ Ändern'], ['book', '✅ Buchen']]) {
    const c = compose(sum(kind)).owner;
    assert.equal(choices(c), 'ae|dt');
    assert.deepEqual(c.choices, ['a', 'e', 'd', 't']);
    assert.deepEqual(labels(c), [verb, '✏️ Anpassen', '❌ Abbrechen', 'Als Text zeigen']);
  }
});

test('Karte mit Einzelheiten: der Knopf sagt es, die Text-Fassung zeigt alles', () => {
  const extra = { label: 'core.label.description', kind: 'text', value: 'nur im Text', detail: true };
  const c = compose(sum('book', { lines: [...sum('book').lines, extra] })).owner;
  assert.deepEqual(labels(c), ['✅ Buchen', '✏️ Anpassen', '❌ Abbrechen', 'Details zeigen']);
  assert.match(c.parts.join('\n'), /nur im Text/);
  assert.doesNotMatch(JSON.stringify(c.picture), /nur im Text/);
});

test('Loeschen und Beenden ohne Anpassen, Behalten statt Abbrechen', () => {
  for (const [kind, verb] of [['delete', '🗑️ Löschen'], ['end', '⏹️ Beenden']]) {
    const c = compose(sum(kind)).owner;
    assert.equal(choices(c), 'ad|t');
    assert.deepEqual(c.choices, ['a', 'd', 't']);
    assert.deepEqual(labels(c), [verb, '↩️ Behalten', 'Als Text zeigen']);
  }
});

test('Antrag an den Owner: Ablehnen, kein Anpassen, Name des Mitglieds, Sprache des Owners', () => {
  const r = compose(sum('create'), lena);
  assert.equal(choices(r.co), 'ad|t');
  assert.deepEqual(labels(r.co), ['✅ Anlegen', '❌ Antrag ablehnen', 'Als Text zeigen']);
  assert.match(r.co.parts[0], /^Antrag von Lena/);
  assert.equal(r.co.picture[0][0].data.requester, 'Antrag von Lena');
  assert.match(r.co.outcome.d, /Lena/);
  assert.equal(r.member.lang, 'en');
  assert.equal(labels(r.member)[0], '✅ Create');
  assert.equal(r.member.picture[0][0].data.requester, '');
});

test('Mitglied vor der Owner-Freigabe: Zeile und Ausgang behaupten nichts Fertiges', () => {
  for (const kind of ['create', 'change', 'book', 'delete', 'end']) {
    const r = compose(sum(kind), bundle('de', 'de-DE', { name: 'Lena' }));
    assert.equal(r.member_co.outcome.a, '📨 Dein Wunsch ging an Erika. Es ändert sich erst etwas, wenn Erika zustimmt.');
    assert.notEqual(r.member.outcome.a, r.member_co.outcome.a);
    assert.match(r.member_co.caption, /^Dafür braucht es ein Ja von Erika\. Tippst du auf „[^“]+“, frage ich Erika\.$/);
    assert.deepEqual(r.member_co.choices, r.member.choices);
    assert.equal(r.member_co.outcome.d, r.member.outcome.d);
  }
});

test('Mitglied ohne bekannten Vornamen des Owners: Ersatztext statt Luecke', () => {
  const r = compose(sum('create'), bundle('de', 'de-DE', { name: 'Lena' }, null));
  assert.equal(r.member_co.outcome.a, '📨 Dein Wunsch ging an die Person, die den Haushalt eingerichtet hat. Es ändert sich erst etwas, wenn sie zustimmt.');
  assert.equal(r.member_co.caption, 'Dafür braucht es ein Ja von der Person, die den Haushalt eingerichtet hat. Tippst du auf „Anlegen“, frage ich diese Person.');
});

test('Info an den Owner: nur Als Text zeigen', () => {
  const r = compose(sum('create'), lena);
  assert.equal(choices(r.info), 't');
  assert.deepEqual(r.info.choices, ['t']);
  assert.match(r.info.caption, /Lena.*: Konto anlegen\. Du musst nichts tun\./);
  assert.match(r.co.caption, /Lena.*: Konto anlegen\. Ich speichere das/);
  assert.match(compose(sum('end', { title: 'zz.hitl.ask' }), lena).info.caption, /abhaken\? Du musst/);
});

test('Text-Fassung: Titel wie im Bild (ohne Zusatz), kein Schluss-Satz; eine Frage als Titel bleibt, wie sie ist', () => {
  const p = compose(sum('create')).owner.parts;
  assert.equal(p.length, 1);
  assert.equal(p[0], 'Konto anlegen\n\n• ' + texts('de')['core.label.name'] + ': Girokonto Lindenbank\n• Betrag: x');
  assert.match(compose(sum('end', { title: 'zz.hitl.ask' })).owner.parts[0], /^Schon da – abhaken\?\n/);
  for (const [lang, loc] of [['en', 'en-GB'], ['ko', 'ko-KR']]) {
    const nodes = { Start: { summary: sum('create') }, 'Render texts': { r: { owner: bundle(lang, loc), member: null, languages: {}, today: '2026-12-02' } } };
    const head = new Function('$', code)((name) => ({ first: () => ({ json: nodes[name] }) })).json.owner.parts[0].split('\n')[0];
    assert.equal(head, 'Konto anlegen', lang);
  }
});

test('Bild: Kopf ohne Zusatz, Name gross, Stand; Zeile nennt den Knopf ohne Zeichen', () => {
  const c = compose(sum('create')).owner;
  assert.equal(c.picture[0][0].data.action, 'Konto anlegen');
  assert.equal(c.picture[0][0].data.name, 'Girokonto Lindenbank');
  assert.equal(c.picture[0][0].data.stamp, 'Stand 02.12.2026');
  assert.equal(c.caption, 'Ich speichere das, sobald du auf „Anlegen“ tippst.');
});

test('eigener Knopf-Text geht vor und steht auch in der Zeile', () => {
  const c = compose(sum('create', { approve_key: 'finance.hitl.accept_depot_risk' })).owner;
  assert.equal(labels(c)[0], '⚠️ Risiko eingehen');
  assert.match(c.caption, /„Risiko eingehen“/);
});

test('Ausgangs-Zeilen je Art', () => {
  const o = (kind) => compose(sum(kind)).owner.outcome;
  assert.deepEqual(o('book'), { a: '✅ Gebucht', e: '✏️ Schreib mir, was anders sein soll – noch nichts gebucht.', d: '❌ Abgebrochen – nichts gebucht.' });
  assert.equal(o('delete').a, '🗑️ Gelöscht');
  assert.equal(o('delete').d, '↩️ Behalten – nichts gelöscht.');
});

const EIGENE = [['core', 'agent.tool_publish_plan', 'core.hitl.btn_publish', '✅ Plan übernehmen', '✅ Plan übernommen', 'change'], ['core', 'agent.tool_sync_plan', 'core.hitl.btn_sync', '✅ Abgleichen', '✅ Abgeglichen', 'change'],
  ['finance', 'defer_handoff_task', 'finance.hitl.btn_defer', '✅ Zurückstellen', '✅ Zurückgestellt', 'change'], ['core', 'agent.tool_record_plan_wish', 'core.hitl.btn_send_wish', '✅ Senden', '✅ Gesendet', 'create'],
  ['core', 'agent.tool_record_handoff_correction', 'core.hitl.btn_catch_up', '✅ Nachholen', '✅ Nachgeholt', 'create'], ['estate', 'export_emergency_binder', 'estate.hitl.btn_create_binder', '✅ Erstellen', '✅ Erstellt', 'create']];

test('eigenes Verb je Karte: Knopf, Satz unter dem Bild, Vergangenheitsform; Anpassen und Abbrechen bleiben', () => {
  for (const [pkg, tool, key, verb, done, kind] of EIGENE) {
    const c = compose(sum(kind, { approve_key: key })).owner;
    assert.equal(labels(c)[0], verb, key);
    assert.equal(choices(c), 'ae|dt', key);
    assert.equal(c.outcome.a, done, key);
    assert.match(c.caption, new RegExp('„' + verb.slice(2) + '“'), key);
    assert.notEqual(c.caption, texts('de')['core.hitl.caption_' + kind].replace('{verb}', verb.slice(2)), key + ': eigener Satz fehlt');
    // Ohne agent. davor: Werkzeug eines Pakets, das im Dienst kern läuft.
    const dir = path.join(ROOT, 'packages', pkg, tool.startsWith('agent.') ? 'workflows' : 'kern/tools');
    const source = fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-' + tool + '.json') || f === tool + '.ts')), 'utf8');
    assert.ok(source.includes(key), tool + ' nutzt ' + key + ' nicht');
  }
});

test('Schon eingetragen - abhaken?: Abhaken und Offen lassen, kein Anpassen, eigene Ausgaenge; Nicht mehr eintragen bleibt Beenden', () => {
  const c = compose(sum('end', { approve_key: 'finance.hitl.btn_tick_off', keep_key: 'finance.hitl.btn_leave_open' })).owner;
  assert.deepEqual(labels(c), ['✅ Abhaken', '↩️ Offen lassen', 'Als Text zeigen']);
  assert.equal(choices(c), 'ad|t');
  assert.equal(c.outcome.a, '✅ Abgehakt');
  assert.equal(c.outcome.d, '↩️ Offen gelassen – nichts abgehakt.');
  assert.match(c.caption, /„Abhaken“/);
});

test('Antrag an den Owner: eigener zweiter Knopf-Text gilt dort nicht (Antrag ablehnen bleibt)', () => {
  const c = compose(sum('end', { approve_key: 'finance.hitl.btn_tick_off', keep_key: 'finance.hitl.btn_leave_open' }), lena);
  assert.deepEqual(labels(c.co), ['✅ Abhaken', '❌ Antrag ablehnen', 'Als Text zeigen']);
});

test('Hinweise bei offener Karte und nach Anpassen: kein Verweis auf alte Knoepfe, drei Sprachen', () => {
  for (const [lang, stale] of [['de', /bestätige|wird angepasst/i], ['en', /confirm it there|being adjusted/i], ['ko', /확인해 주세요|수정 중 –/]])
    for (const k of ['core.orch.card_note_saved', 'core.hitl.out_adjust_create', 'core.hitl.out_adjust_change', 'core.hitl.out_adjust_book']) assert.ok(!stale.test(texts(lang)[k]), lang + ' ' + k);
});

test('Sende-Workflow und Gate verstehen sich: jede Rueckgabe erfuellt Card sent? an jeder Stufe', () => {
  const send = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-core.sub_hitl_send.json'))), 'utf8'));
  const returns = send.nodes.filter((x) => x.name.startsWith('Return ')).map((x) => Object.fromEntries(x.parameters.assignments.assignments.map((f) => [f.name, f.type === 'boolean' ? f.value === 'true' : f.value])));
  assert.equal(returns.length, 2);
  const checks = gate.nodes.filter((x) => x.name.startsWith('Card sent? ('));
  assert.ok(checks.length >= 6, 'Stufen mit Card sent?: ' + checks.length);
  for (const n of checks) for (const r of returns) {
    const js = n.parameters.conditions.conditions[0].leftValue.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '');
    assert.equal(new Function('$json', 'return (' + js + ');')(r), true, n.name + ' mit ' + JSON.stringify(r));
  }
});
test('Eintrags-Liste als Text: die Rueckgabe sagt sent, der Orchestrator sendet dann keine Fehlermeldung hinterher', () => {
  const by = (name) => JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((x) => x.endsWith('-' + name + '.json'))), 'utf8'));
  const fields = (n) => Object.fromEntries(n.parameters.assignments.assignments.map((x) => [x.name, x.type === 'boolean' ? x.value === 'true' : x.value]));
  const send = by('core.sub_send_handoff_picture');
  const miss = by('agent.orchestrator.main_route').nodes.find((n) => n.name === 'Handoff text missing?').parameters.conditions.conditions[0].leftValue;
  const run = new Function('$json', 'return (' + miss.replace(/^=\{\{/, '').replace(/\}\}\s*$/, '') + ');');
  const ret = (name) => fields(send.nodes.find((n) => n.name === name));
  assert.deepEqual(ret('Return text sent'), { ok: true, sent: true, form: 'text' });
  assert.deepEqual(ret('Return text not sent'), { ok: true, sent: false, form: 'text' });
  assert.equal(run(ret('Return text sent')), false);
  assert.equal(run(ret('Return text not sent')), true);
});

test('kein Bild -> picture null, Text und Knoepfe bleiben', () => {
  const c = compose(sum('change', { lines: [{ kind: 'body', value: 'ganzer Text' }] })).owner;
  assert.equal(c.picture, null);
  assert.equal(choices(c), 'ae|dt');
});

test('Text-Summary der Test-Eingaenge geht unveraendert durch', () => {
  const c = compose('nur Text').owner;
  assert.deepEqual(c.parts, ['nur Text']);
  assert.equal(c.picture, null);
});

test('Karte ohne gueltige Art bricht ab (nie geratene Knoepfe)', () => {
  assert.throws(() => compose(sum(undefined)), /card_kind/);
  assert.throws(() => compose(sum('weg')), /card_kind/);
});

test('lange Karte: alle Teile in Reihenfolge, jeder unter dem Telegram-Limit', () => {
  const lines = Array.from({ length: 120 }, (_, i) => ({ label: 'zz.label.a', kind: 'text', value: 'Wert ' + i + ' ' + 'y'.repeat(80) }));
  const p = compose(sum('book', { lines })).owner.parts;
  assert.ok(p.length >= 3);
  assert.ok(p.every((x) => x.length <= 4096));
  assert.match(p[0], /^Teil 1\//);
  for (const i of [0, 60, 119]) assert.equal(p.filter((x) => x.includes('Wert ' + i + ' ')).length, 1);
});

test('Gleiche Karte nach Anpassen: Hinweis unter dem Bild und im Text, nur fuer den Fragenden', () => {
  const hint = 'Unverändert: Es würde dasselbe gespeichert wie vorher. Soll etwas anders sein, tippe auf „Anpassen“ und beschreibe es noch einmal.';
  const r = compose(sum('book'), bundle('de', 'de-DE', { name: 'Lena' }), { r: { unchanged: false, hint: true } });
  for (const c of [r.owner, r.member, r.member_co]) {
    assert.ok(c.caption.startsWith(hint + ' '), c.caption);
    assert.ok(c.parts.at(-1).includes(hint));
  }
  for (const c of [r.co, r.info]) assert.ok(!(c.caption + c.parts.join('')).includes('Unverändert'));
  assert.ok(compose('HITL probe', null, { r: { hint: true } }).owner.parts[0].includes(hint));
  // ohne Treffer, bei gescheiterter Abfrage oder ohne Knoten-Ausgabe bleibt die Karte wie immer
  for (const u of [{ r: { unchanged: false, hint: false } }, { error: 'x' }, undefined]) {
    assert.deepEqual(compose(sum('book'), null, u).owner, compose(sum('book'), null, { r: {} }).owner);
    assert.ok(!compose(sum('book'), null, u).owner.caption.includes('Unverändert'));
  }
});

test('Preis je Stueck unter 1: bis drei zaehlende Stellen, sonst wie jeder Betrag', () => {
  const line = (value, unit) => compose(sum('book', { lines: [Object.assign({ label: 'zz.label.a', kind: 'money', value, currency: 'EUR' }, unit ? { unit: true } : {})] })).owner.parts.join('\n').replace(/\u00a0/g, ' ');
  assert.match(line(0.00412, true), /0,00412 €/);
  assert.match(line(0.0040000, true), /0,004 €/);
  assert.match(line(0.5, true), /0,50 €/);
  assert.match(line(12.4, true), /12,40 €/);
  assert.match(line(0, true), /0,00 €/);
  assert.match(line(0.00412, false), /0,00 €/);
});

// Ueberwachungen: Karten und Alarm-Meldung sagen die Bedingung in Worten. Ein Rechenzeichen (<=) liest ein Laie nicht.
const coreWf = (name) => JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-' + name + '.json'))), 'utf8'));
const monitorCard = (tool, nodes) => {
  const a = coreWf(tool).nodes.flatMap((n) => n.parameters.assignments?.assignments || []).find((x) => x.name === 'summary');
  const summary = new Function('$', 'return ' + a.value.replace(/^=\{\{/, '').replace(/\}\}\s*$/, ''))((name) => ({ item: { json: nodes[name] || {} }, first: () => ({ json: nodes[name] || {} }) }));
  return JSON.stringify(compose(summary).owner);
};
const watch = { label: 'Ölpreis', trigger_type: 'threshold', threshold_value: '60', expected_unit: 'EUR', check_interval: '1 day' };
const watchNodes = (start) => ({ Start: Object.assign({}, watch, start), 'Resolve domain': { domain: 'general' }, 'Dry run': { r: { card_lines: [] } }, 'Resolve trigger': { cur_status: 'armed' } });

test('Ueberwachung anlegen und aendern: Bedingung in Worten', () => {
  for (const [comparator, word] of [['lte', 'höchstens'], ['gte', 'mindestens']]) {
    const c = monitorCard('agent.tool_create_monitor_trigger', watchNodes({ comparator }));
    assert.match(c, new RegExp(word + ' 60'));
    const s = monitorCard('agent.tool_set_monitor_trigger', watchNodes({ comparator }));
    assert.match(s, new RegExp(word));
    for (const t of [c, s]) assert.ok(!/[<>]=/.test(t), t);
  }
});

test('Ueberwachung aendern: eine neue Grenze ist ein ganzer Satz mit Einheit', () => {
  const s = monitorCard('agent.tool_set_monitor_trigger', watchNodes({ comparator: 'lte', threshold_value: '0.9', expected_unit: '' }));
  const own = monitorCard('agent.tool_set_monitor_trigger', Object.assign(watchNodes({ comparator: '', expected_unit: '' }), { 'Resolve trigger': { cur_status: 'armed', cur_unit: 'EUR', cur_comparator: 'lte', cur_threshold: '75' } }));
  const turned = monitorCard('agent.tool_set_monitor_trigger', Object.assign(watchNodes({ comparator: 'gte', threshold_value: '', expected_unit: '' }), { 'Resolve trigger': { cur_status: 'armed', cur_unit: 'EUR', cur_comparator: 'lte', cur_threshold: '75' } }));
  assert.match(s, /höchstens 0\.9/);
  assert.match(own, /Bedingung: Wert höchstens 60 EUR/);
  assert.match(turned, /Bedingung: Wert mindestens 75 EUR/);
});

test('Alarm-Meldung: Grenze in Worten', () => {
  const code = coreWf('agent.monitor.cron_check_triggers').nodes.map((n) => n.parameters.jsCode || '').find((x) => x.includes('core.monitor.fired_note'));
  const used = [...JSON.stringify(coreWf('agent.monitor.cron_check_triggers')).matchAll(/core\.enum\.comparator\.\w+/g)].map((m) => m[0]);
  assert.ok(used.includes('core.enum.comparator.lte') && used.includes('core.enum.comparator.gte'), 'Woerter fehlen in der Textliste des Laufs');
  const fired = [{ trigger_type: 'threshold', label: 'Ölpreis', value: 58.7, unit: 'EUR', comparator: 'lte', threshold_value: 60 }];
  const out = JSON.stringify(new Function('$input', '$', code)({ first: () => ({ json: { fired: JSON.stringify(fired), info: '[]', problems: '[]', ui: JSON.stringify(bundle('de', 'de-DE')) } }) }, () => ({ first: () => ({ json: {} }), item: { json: {} } })));
  assert.match(out, /58,7 EUR\. Du wolltest Bescheid bei höchstens 60\./);
});
