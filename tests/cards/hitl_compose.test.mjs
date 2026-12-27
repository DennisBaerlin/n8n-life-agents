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
  ['finance', 'agent.finance.tool_defer_handoff_task', 'finance.hitl.btn_defer', '✅ Zurückstellen', '✅ Zurückgestellt', 'change'], ['core', 'agent.tool_record_plan_wish', 'core.hitl.btn_send_wish', '✅ Senden', '✅ Gesendet', 'create'],
  ['core', 'agent.tool_record_handoff_correction', 'core.hitl.btn_catch_up', '✅ Nachholen', '✅ Nachgeholt', 'create'], ['estate', 'agent.estate.tool_export_emergency_binder', 'estate.hitl.btn_create_binder', '✅ Erstellen', '✅ Erstellt', 'create']];

test('eigenes Verb je Karte: Knopf, Satz unter dem Bild, Vergangenheitsform; Anpassen und Abbrechen bleiben', () => {
  for (const [pkg, tool, key, verb, done, kind] of EIGENE) {
    const c = compose(sum(kind, { approve_key: key })).owner;
    assert.equal(labels(c)[0], verb, key);
    assert.equal(choices(c), 'ae|dt', key);
    assert.equal(c.outcome.a, done, key);
    assert.match(c.caption, new RegExp('„' + verb.slice(2) + '“'), key);
    assert.notEqual(c.caption, texts('de')['core.hitl.caption_' + kind].replace('{verb}', verb.slice(2)), key + ': eigener Satz fehlt');
    const dir = path.join(ROOT, 'packages', pkg, 'workflows');
    const wf = fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-' + tool + '.json'))), 'utf8');
    assert.ok(wf.includes(key), tool + ' nutzt ' + key + ' nicht');
  }
});

test('Schon eingetragen - abhaken?: Abhaken und Offen lassen, kein Anpassen, eigene Ausgaenge; Nicht mehr eintragen bleibt Beenden', () => {
  const c = compose(sum('end', { approve_key: 'finance.hitl.btn_tick_off', keep_key: 'finance.hitl.btn_leave_open' })).owner;
  assert.deepEqual(labels(c), ['✅ Abhaken', '↩️ Offen lassen', 'Als Text zeigen']);
  assert.equal(choices(c), 'ad|t');
  assert.equal(c.outcome.a, '✅ Abgehakt');
  assert.equal(c.outcome.d, '↩️ Offen gelassen – nichts abgehakt.');
  assert.match(c.caption, /„Abhaken“/);
  const dir = path.join(ROOT, 'packages', 'finance', 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-agent.finance.tool_cancel_handoff_task.json'))), 'utf8'));
  const own = wf.nodes.filter((x) => JSON.stringify(x.parameters || {}).includes('card_kind: ') && x.type.endsWith('.set')).map((x) => [JSON.stringify(x.parameters).includes('btn_tick_off'), JSON.stringify(x.parameters).includes('btn_leave_open')]);
  assert.deepEqual(own.sort(), [[false, false], [true, true]]);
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

// Loeschkarte eines Dauerauftrags: der ausgelieferte Ausdruck 'Build Approval Summary' mit erfundenem Probelauf, dann der Renderer.
const FIN = path.join(ROOT, 'packages', 'finance', 'workflows');
const delRp = JSON.parse(fs.readFileSync(path.join(FIN, fs.readdirSync(FIN).find((f) => f.endsWith('-agent.finance.tool_delete_recurring_payment.json'))), 'utf8'));
const delCard = (r, row) => {
  const nodes = { Start: { recurring_payment_name: 'Streaming' }, 'Read Recurring': Object.assign({ amount: '-55.00', currency: 'EUR', rp_status: 'active', tx_count: 0, owned: false }, row || {}), 'Dry run': { r } };
  const expr = delRp.nodes.find((n) => n.name === 'Build Approval Summary').parameters.assignments.assignments[0].value;
  const summary = new Function('$', 'return ' + expr.replace(/^=\{\{/, '').replace(/\}\}\s*$/, ''))((name) => ({ item: { json: nodes[name] }, first: () => ({ json: nodes[name] }) }));
  return JSON.stringify([summary.title, compose(summary).owner]);
};
const planned = { ok: true, action: 'planned_change_deleted', planned_from: '2027-05-01', remaining_amount: 50, currency: 'EUR', status: 'active', last_valid_day: null, card_lines: [] };

test('Dauerauftrag loeschen: nur die geplante Aenderung, mit Betrag, Pause und Ende', () => {
  const c = delCard(planned);
  assert.match(c, /finance\.hitl\.delete_planned_change/);
  assert.match(c, /Geplant: [^"]*55/);
  assert.ok(!/Neuer Betrag/.test(c), c);
  assert.match(c, /Nur die geplante Änderung ab [^"]*2027[^"]* wird gelöscht\. Betrag ohne diese Änderung: [^"]*50/);
  assert.ok(!/Tag im Monat/.test(c), c);
  assert.ok(!/endgültig gelöscht|weiter pausiert|Die Zahlung läuft bis|gebuchte Zahlungen/.test(c), c);
  const p = delCard(Object.assign({}, planned, { status: 'paused', last_valid_day: '2027-08-31' }), { rp_status: 'paused' });
  assert.match(p, /Die Zahlung ist weiter pausiert\./);
  assert.match(p, /Die Zahlung läuft bis [^"]*2027/);
});

test('Dauerauftrag loeschen: Tag, der ohne die Aenderung wieder gilt, aus dem Probelauf', () => {
  assert.match(delCard(Object.assign({}, planned, { remaining_day: 5 })), /Ohne diese Änderung bleibt der Zahltag der 5\. des Monats\./);
  assert.match(delCard(Object.assign({}, planned, { remaining_day: -1 })), /Ohne diese Änderung bleibt der Zahltag: letzter Tag des Monats\./);
  assert.ok(!/Tag im Monat/.test(delCard(Object.assign({}, planned, { remaining_day: null }))));
});

test('Dauerauftrag loeschen: Statuszeile zeigt die Zahlung, die bleibt, nicht das geplante Glied', () => {
  const c = delCard(Object.assign({}, planned, { status: 'paused' }), { rp_status: 'active' });
  assert.match(c, /Pausiert/);
  assert.match(c, /Die Zahlung ist weiter pausiert\./);
  assert.ok(!/Aktiv/.test(c), c);
});

test('Dauerauftrag loeschen ohne geplante Aenderung: Karte wie bisher', () => {
  const c = delCard({ ok: true, action: 'deleted', recurring_payment_id: 7 });
  assert.match(c, /finance\.hitl\.delete_recurring_payment/);
  assert.match(c, /Der Dauerauftrag wird endgültig gelöscht\./);
  assert.ok(!/geplante Änderung/.test(c));
});

// Aenderungskarte eines Dauerauftrags: Status, naechste Zahlung und Notizen kommen aus dem Probelauf, nicht aus dem aufgeloesten Glied.
const setRp = JSON.parse(fs.readFileSync(path.join(FIN, fs.readdirSync(FIN).find((f) => f.endsWith('-agent.finance.tool_set_recurring_payment.json'))), 'utf8'));
const setCard = (start, r) => {
  const nodes = { Start: Object.assign({ payment_name: 'Streaming' }, start), 'Read Current': { currency: 'EUR', account_label: 'Girokonto' }, 'Dry run': { r: Object.assign({ ok: true, effective: {}, card_lines: [] }, r) } };
  const expr = setRp.nodes.find((n) => n.name === 'Build Approval Summary').parameters.assignments.assignments[0].value;
  const summary = new Function('$', 'return ' + expr.replace(/^=\{\{/, '').replace(/\}\}\s*$/, ''))((name) => ({ item: { json: nodes[name] }, first: () => ({ json: nodes[name] }) }));
  return compose(summary).owner.parts.join('\n');
};
const day = (d) => ({ kind: 'date', value: d });

test('Dauerauftrag fortsetzen: Status der Zahlung, naechste Zahlung, Termine aus der Pause', () => {
  const c = setCard({ status: 'active' }, { status_before: 'paused', status_after: 'active', resumed: true, first_due: '2027-01-05',
    card_lines: [{ kind: 'note', value: 'finance.note.recurring_skipped', params: { n: -2, dates: { kind: 'list', value: [day('2026-11-05'), day('2026-12-05')] } } }] });
  assert.match(c, /Pausiert → Aktiv/);
  assert.match(c, /Nächste Zahlung: [^\n]*2027/);
  assert.match(c, /Diese Zahlungen fallen wegen der Pause aus: [^\n]*2026, [^\n]*2026\./);
  const m = setCard({ status: 'active' }, { status_before: 'ended', status_after: 'active', resumed: true, first_due: '2027-01-05', card_lines: [
    { kind: 'note', value: 'finance.note.recurring_skipped_more', params: { n: 2, dates: { kind: 'list', value: [day('2026-08-05'), day('2026-09-05'), day('2026-10-05')] } } },
    { kind: 'note', value: 'finance.note.recurring_change_dropped', params: { date: day('2027-05-01'), amount: { kind: 'money', value: 50, currency: 'EUR' } } }] });
  assert.match(m, /Beendet → Aktiv/);
  assert.match(m, /2026 und 2 weitere\./);
  assert.match(m, /Die geplante Änderung ab [^\n]*2027 entfällt\. Es gilt 50,00[^\n]*€\./);
  const z = setCard({ status: 'active' }, { status_before: 'ended', status_after: 'active', resumed: true, first_due: '2027-01-05', card_lines: [
    { kind: 'note', value: 'finance.note.recurring_changes_dropped', params: { dates: { kind: 'list', value: [day('2027-05-01'), day('2027-07-01')] }, amount: { kind: 'money', value: 50, currency: 'EUR' } } }] });
  assert.match(z, /Die geplanten Änderungen ab [^\n]*2027, [^\n]*2027 entfallen\. Es gilt 50,00[^\n]*€\./);
});

test('Dauerauftrag mit neuem Betrag: der alte gilt bis dahin, beim Wiederaufnehmen gilt keiner', () => {
  const spaeter = setCard({ amount: 60, valid_from: '2027-02-01' }, { effective: { valid_from: '2027-02-01' }, first_due: '2027-02-05' });
  assert.match(spaeter, /60,00[^\n]*\(ab [^\n]*2027, bis dahin gilt der alte Betrag\)/);
  assert.match(setCard({ amount: 60 }, { first_due: '2027-01-05' }), /60,00[^\n]*\(ab heute, davor gilt der alte Betrag\)/);
  const resumed = { status_before: 'paused', status_after: 'active', resumed: true };
  const ab = setCard({ amount: 60, status: 'active', valid_from: '2027-02-01' }, Object.assign({ effective: { valid_from: '2027-02-01' }, first_due: '2027-02-05' }, resumed));
  assert.match(ab, /60,00[^\n]*\(ab [^\n]*2027\)/);
  const sofort = setCard({ amount: 60, status: 'active' }, Object.assign({ first_due: '2027-01-05' }, resumed));   // ohne Datum: ab der naechsten Zahlung
  assert.match(sofort, /60,00[^\n]*\(ab [^\n]*2027\)/);
  for (const c of [spaeter, ab, sofort]) assert.ok(!/Zeile|Stichtag/.test(c), c);
  for (const c of [ab, sofort]) assert.ok(!/alte Betrag/.test(c), c);
});

test('Dauerauftrag umbenennen mit mitgeschicktem Status: keine Statuszeile, wenn sich nichts aendert', () => {
  const c = setCard({ status: 'active', new_name: 'Musik' }, { status_before: 'paused', status_after: 'paused' });
  assert.match(c, /Musik/);
  assert.ok(!/Aktiv|Pausiert|Nächste Zahlung/.test(c), c);
});

test('Dauerauftrag fortsetzen mit neuem Tag: ein Datum, nicht zwei', () => {
  const c = setCard({ status: 'active', schedule_day_of_month: 12 }, { status_before: 'ended', status_after: 'active', resumed: true, first_due: '2027-02-12' });
  assert.match(c, /Nächste Zahlung/);
  assert.ok(!/Gilt ab/.test(c), c);
});

// Karten der Aenderungs-Werkzeuge: Ausdruck des Knotens 'Build Approval Summary' im gebauten Workflow, Werte wie aus dem Probelauf
// (Beweis der Felder: tests/db/finance/test_fn_change_owned_terms.sql)
const toolCard = (tool, start, dry, current = {}, more = {}, pkg = 'finance') => {
  const dir = path.join(ROOT, 'packages', pkg, 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith(`-agent.${pkg}.${tool}.json`))), 'utf8'));
  const expr = wf.nodes.find((n) => n.name === 'Build Approval Summary').parameters.assignments.assignments[0].value.replace(/^=\{\{/, '').replace(/\}\}$/, '');
  const nodes = Object.assign({ Start: start, 'Dry run': { r: Object.assign({ ok: true, effective: {} }, dry) }, 'Read Current': current, 'Resolve Person': {}, 'Preview Rate': {}, 'Resolve Debit Account': {} }, more);
  return compose(new Function('$', `return (${expr});`)((name) => ({ item: { json: nodes[name] } }))).owner.parts.join('\n');
};
const note = (key, date, value) => ({ kind: 'note', value: 'finance.note.' + key, params: { date: { kind: 'date', value: date }, amount: { kind: 'money', value, currency: 'EUR' } } });

test('Geplante Aenderung zurueckgenommen: die Karte zeigt den geplanten Betrag als bisherigen und den Wegfall', () => {
  const lines = { effective_from: '2027-03-01', previous_planned: true, card_lines: [note('recurring_change_dropped', '2027-03-01', 20)] };
  const cards = {
    tool_set_insurance: toolCard('tool_set_insurance', { insurance_name: 'Probe', premium_amount: '20' },
      Object.assign({ previous_premium_amount: 25, premium_amount: 20, previous_annual_premium: 300, annual_premium: 240 }, lines), { status: 'active' }),
    tool_set_loan: toolCard('tool_set_loan', { loan_name: 'Probe', monthly_annuity: '20' }, Object.assign({ previous_amount: 25 }, lines), { monthly_annuity: 20 }),
    tool_set_pension: toolCard('tool_set_pension', { pension_name: 'Probe', contribution_amount: '20' },
      Object.assign({ previous_contribution_amount: 25, contribution_amount: 20, monthly_contribution: 20, first_due: '2027-03-01' }, lines)),
  };
  for (const [tool, text] of Object.entries(cards)) {
    assert.match(text, /25,00\s€ \(geplant\) → 20,00\s€/, tool);
    assert.match(text, /Gilt ab: 01\.03\.2027/, tool);
    assert.match(text, /Die geplante Änderung ab 01\.03\.2027 entfällt\. Es gilt 20,00\s€\./, tool);
  }
  assert.match(cards.tool_set_insurance, /300,00\s€ \(geplant\) → 240,00\s€/);
  const heute = toolCard('tool_set_loan', { loan_name: 'Probe', monthly_annuity: '25' }, { previous_amount: 20, effective_from: '2027-03-01' }, { monthly_annuity: 20 });
  assert.match(heute, /20,00\s€ → 25,00\s€/);
});

test('Fruehere von zwei geplanten Aenderungen: die Karte nennt, was danach kommt', () => {
  const text = toolCard('tool_set_loan', { loan_name: 'Probe', monthly_annuity: '24' },
    { previous_amount: 28, effective_from: '2027-02-01', card_lines: [note('recurring_planned_next', '2027-05-01', 35)] }, { monthly_annuity: 20 });
  assert.match(text, /28,00\s€ → 24,00\s€/);
  assert.match(text, /Ab 01\.05\.2027 gilt wie geplant 35,00\s€\./);
});

test('Zweite, spaetere Aenderung: die Karte sagt, dass die frueher geplante bleibt', () => {
  const lines = { effective_from: '2027-05-01', previous_planned: true, card_lines: [note('recurring_planned_next', '2027-02-01', 28)] };
  const cards = [
    toolCard('tool_set_loan', { loan_name: 'Probe', monthly_annuity: '35' }, Object.assign({ previous_amount: 28 }, lines), { monthly_annuity: 20 }),
    toolCard('tool_set_insurance', { insurance_name: 'Probe', premium_amount: '35' }, Object.assign({ previous_premium_amount: 28, premium_amount: 35 }, lines), { status: 'active' }),
    toolCard('tool_set_pension', { pension_name: 'Probe', contribution_amount: '35' }, Object.assign({ previous_contribution_amount: 28, contribution_amount: 35, first_due: '2027-05-01' }, lines))];
  for (const text of cards) {
    assert.match(text, /28,00\s€ \(geplant\) → 35,00\s€/);
    assert.match(text, /Gilt ab: 01\.05\.2027/);
    assert.match(text, /Ab 01\.02\.2027 gilt wie geplant 28,00\s€\./);
  }
});

test('Versicherung wieder aktiv mit neuem Beitrag: naechste Zahlung nur, wenn sie einen anderen Tag nennt als Gilt ab', () => {
  const card = (effective_from, first_due_amount = 20) => toolCard('tool_set_insurance', { insurance_name: 'Probe', status: 'active', premium_amount: '22' },
    { previous_premium_amount: 20, premium_amount: 22, effective_from, first_due: '2027-02-01', first_due_amount }, { status: 'cancelled' });
  assert.match(card('2027-05-01'), /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.ok(!/Nächste Zahlung/.test(card('2027-02-01')));
  // gilt ab heute, abgebucht wird erst spaeter
  assert.match(card('2027-01-20', 22), /Nächste Zahlung: 22,00\s€ am 01\.02\.2027/);
});

test('Gekuendigte Versicherung wieder aktiv: naechste Zahlung, entfallenes Ende, was wie geplant kommt', () => {
  const text = toolCard('tool_set_insurance', { insurance_name: 'Probe', status: 'active' }, { first_due: '2027-02-01', first_due_amount: 20, card_lines: [
    { kind: 'note', value: 'finance.note.insurance_end_lifted', params: { date: day('2027-05-31') } }, note('recurring_planned_next', '2027-09-01', 25)] }, { status: 'cancelled' });
  assert.match(text, /Gekündigt → Aktiv/);
  assert.match(text, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.match(text, /Das eingetragene Vertragsende am 31\.05\.2027 entfällt\. Der Beitrag läuft weiter\./);
  assert.match(text, /Ab 01\.09\.2027 gilt wie geplant 25,00\s€\./);
  assert.ok(!/Beitrag je Abbuchung|Jahresbeitrag/.test(text), text);
});

test('Beendete Vorsorge wieder aktiv: naechste Zahlung und die entfallene Aenderung', () => {
  const text = toolCard('tool_set_pension', { pension_name: 'Probe', status: 'active' },
    { first_due: '2027-02-01', next_due: '2027-02-01', next_due_amount: 20, card_lines: [note('recurring_change_dropped', '2027-05-01', 20)] }, { status: 'paused' });
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
  assert.match(text, /Die geplante Änderung ab 01\.05\.2027 entfällt\. Es gilt 20,00\s€\./);
  assert.ok(!/Gilt ab|Beitrag je Abbuchung/.test(text), text);
});

test('Vorsorge wieder aktiv mit neuem Beitrag ab einem spaeteren Tag: naechste Zahlung zum alten und Beginn des neuen Beitrags', () => {
  const text = toolCard('tool_set_pension', { pension_name: 'Probe', status: 'active', contribution_amount: '22' },
    { previous_contribution_amount: 20, contribution_amount: 22, monthly_contribution: 22, first_due: '2027-05-01', next_due: '2027-02-01', next_due_amount: 20 }, { status: 'paused' });
  assert.match(text, /20,00\s€ → 22,00\s€/);
  assert.match(text, /Gilt ab: 01\.05\.2027/);
  assert.match(text, /Nächste Zahlung: 20,00\s€ am 01\.02\.2027/);
});

test('Pausierter Kredit wieder aktiv: ausgefallene Raten und naechste Rate, auch bei neuer Rate ab einem spaeteren Tag', () => {
  const lines = [{ kind: 'note', value: 'finance.note.recurring_skipped', params: { n: -1, dates: { kind: 'list', value: [day('2026-11-01'), day('2026-12-01')] } } }];
  const text = toolCard('tool_set_loan', { loan_name: 'Probe', status: 'active' }, { next_due: '2027-01-01', next_due_amount: 500, card_lines: lines }, { status: 'paused' });
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Zahlung: 500,00\s€ am 01\.01\.2027/);
  assert.match(text, /Diese Zahlungen fallen wegen der Pause aus: 01\.11\.2026/);
  const later = (effective_from, next_due_amount) => toolCard('tool_set_loan', { loan_name: 'Probe', status: 'active', monthly_annuity: '600' },
    { previous_amount: 500, effective_from, next_due: '2027-01-01', next_due_amount, card_lines: lines }, { status: 'paused', monthly_annuity: 500 });
  assert.match(later('2027-04-01', 500), /Nächste Zahlung: 500,00\s€ am 01\.01\.2027/);
  assert.ok(!/Nächste Zahlung/.test(later('2027-01-01', 600)));
});

test('Rhythmus auf der Karte kommt aus dem Probelauf, nicht aus der Eingabe', () => {
  const running = { status: 'active', schedule_interval: 1, schedule_unit: 'month' };
  const cards = (start, dry, current) => [
    toolCard('tool_set_insurance', Object.assign({ insurance_name: 'Probe', premium_amount: '20' }, start), Object.assign({ previous_premium_amount: 60, premium_amount: 20 }, dry), current),
    toolCard('tool_set_pension', Object.assign({ pension_name: 'Probe', contribution_amount: '20' }, start), Object.assign({ previous_contribution_amount: 60, contribution_amount: 20 }, dry), current)];
  // laeuft alle 3 Monate, genannt nur "monatlich"
  for (const text of cards({ schedule_unit: 'month' }, { schedule_interval: 1, schedule_unit: 'month' }, { status: 'active', schedule_interval: 3, schedule_unit: 'month' })) {
    assert.match(text, /monatlich/i); assert.ok(!/vierteljährlich/i.test(text), text); }
  // nichts genannt, die korrigierte geplante Aenderung laeuft alle 3 Monate
  for (const text of cards({}, { schedule_interval: 3, schedule_unit: 'month' }, running)) assert.match(text, /viertelj|quartal/i);
  // nichts genannt, Rhythmus bleibt: keine Zeile
  for (const text of cards({}, { schedule_interval: 1, schedule_unit: 'month' }, running)) assert.ok(!/monatlich/i.test(text), text);
});

// Was gespeichert wird, steht auf der Karte: sonst sieht eine Korrektur nach Anpassen aus wie dieselbe Karte ("Unveraendert").
test('Versicherung: der Abbuchungstag steht auf der Karte, zwei Tage geben zwei Karten', () => {
  const card = (schedule_day_of_month) => toolCard('tool_set_insurance', { insurance_name: 'Probe', schedule_day_of_month }, { effective_from: '2027-03-01' }, { status: 'active' });
  assert.match(card('15'), /Abbuchungstag.*15\./);
  assert.match(card('20'), /Abbuchungstag.*20\./);
  assert.match(card('-1'), /Abbuchungstag.*letzter/i);
  assert.doesNotMatch(card(''), /Abbuchungstag/);
});

test('Kredit: ein neuer Kreditgeber steht auf der Karte', () => {
  const card = (lender) => toolCard('tool_set_loan', { loan_name: 'Probe', lender }, {}, { status: 'active' });
  assert.match(card('Ahornbank'), /Kreditgeber.*Ahornbank/);
  assert.doesNotMatch(card(''), /Kreditgeber/);
});

// Freie Betrags-Eingaben ("350.000") liest nur die fn; die Karte zeigt den Betrag aus dem Probelauf, nie die Schreibweise der Eingabe
// (Beweis der Felder: tests/db/finance/test_fn_set_real_estate.sql, test_fn_create_insurance.sql, test_fn_book_transfer.sql).
test('Betraege als Text: die Karte zeigt, was gespeichert wird', () => {
  assert.match(toolCard('tool_set_real_estate', { real_estate_name: 'Haus', current_value: '350.000' }, { effective: { current_value: 350000 } }, { current_value: 300000 }),
    /300\.000(,00)?\s€ → 350\.000(,00)?\s€/);
  assert.match(toolCard('tool_create_real_estate', { name: 'Haus', current_value: '350.000' }, { effective: { current_value: 350000 } }), /350\.000(,00)?\s€/);
  assert.match(toolCard('tool_create_insurance', { name: 'Probe', coverage_amount: '250.000' }, { effective: { coverage_amount: 250000 } }), /250\.000(,00)?\s€/);
  const legs = { 'Resolve From': { label: 'Giro', currency: 'EUR' }, 'Resolve To': { label: 'Reisekonto', currency: 'USD' } };
  assert.match(toolCard('tool_book_transfer', { amount: 950, to_amount: '1.055' }, { effective: { transaction_date: '2027-01-04', to_amount: 1055 } }, {}, legs), /1\.055,00\s\$/);
  assert.doesNotMatch(toolCard('tool_book_transfer', { amount: 950, to_amount: '950' }, { effective: { transaction_date: '2027-01-04' } }, {}, { ...legs, 'Resolve To': legs['Resolve From'] }), /\$/);
  const goal = toolCard('tool_book_savings_goal_transfer', { savings_goal_name: 'Rad', direction: 'deposit', amount: '1.500', to_amount: '1.655' },
    { amount: 1500, effective: { from_currency: 'EUR', to_currency: 'USD', from_account_label: 'Giro', to_account_label: 'Reisekonto', transaction_date: '2027-01-04', to_amount: 1655 } });
  assert.match(goal, /1\.500,00\s€/); assert.match(goal, /1\.655,00\s\$/);
});

// Jede Karte mit einem frei getippten Betrag: Eingabe "200.000", der Probelauf nennt 200000 (Beweis: test_money_input_contract.sql)
test('Karte je Werkzeug: „200.000“ steht als 200.000,00 da, nie als 200,00', () => {
  const eur = { label: 'Giro', currency: 'EUR', settlement_currency: 'EUR' };
  const other = Object.fromEntries(['Resolve Account', 'Resolve From', 'Resolve To', 'Resolve Depot', 'Resolve Proceeds Account', 'Resolve Reserve', 'Resolve Funding',
    'Resolve Goal', 'Resolve Holding', 'Read Property'].map((n) => [n, eur]));
  const cases = [
    ['tool_book_dividend', 'amount', {}, { 'Get Settlement Account': eur }],
    ['tool_book_interest', 'actual_amount', { amount: 200000 }, { 'Find occurrence': { computed: 5, currency: 'EUR' } }],
    ['tool_book_recurring_occurrence', 'actual_amount', { effective: { amount: 200000 } }, { 'Find occurrence': { plan_amount: -200000, currency: 'EUR' } }],
    ['tool_book_savings_goal_transfer', 'amount', { effective: { amount: 200000, from_currency: 'EUR' } }],
    ['tool_book_savings_plan_execution', 'order_fee', {}, { 'Read Plan': { symbol: 'IUSQ', due_date: '2027-01-04', plan_amount: 5, currency: 'EUR' } }],
    ['tool_book_savings_plan_execution', 'price_per_share', {}, { 'Read Plan': { symbol: 'IUSQ', due_date: '2027-01-04', plan_amount: 5, currency: 'EUR' } }],
    ['tool_book_savings_reservation', 'amount', {}, { 'Resolve Account': eur }],
    ['tool_book_transaction', 'amount', {}, { 'Resolve Account': eur }],
    ['tool_book_transfer', 'amount', {}, { 'Resolve From': eur, 'Resolve To': eur }],
    ['tool_create_recurring_transfer', 'amount', {}, { 'Resolve From': eur, 'Resolve To': eur }],
    ['tool_create_savings_plan', 'amount', {}, { 'Read Settlement': eur }],
    ['tool_create_real_estate', 'current_value'],
    ['tool_sell_real_estate', 'sale_price'],
    ['tool_set_loan', 'monthly_annuity'], ['tool_set_loan', 'original_amount'],
    ['tool_set_pension', 'current_value'], ['tool_set_pension', 'guaranteed_monthly_pension'],
    ['tool_set_real_estate', 'current_value'],
    ['tool_set_recurring_payment', 'amount', {}, { 'Read Current': { amount: -5, currency: 'EUR' } }],
    ['tool_set_savings_goal', 'target_amount'],
    ['tool_set_savings_plan', 'new_amount', {}, { 'Read Current': { amount: 5, currency: 'EUR' } }],
    ['tool_settle_loan', 'settlement_amount', { interest: 500 }, { 'Read Loan': { remaining_debt: 199500 } }],
  ];
  for (const [tool, key, dry = {}, more = {}] of cases) {
    const text = toolCard(tool, { [key]: '200.000' }, Object.assign({ effective: { [key]: 200000 } }, dry), {}, Object.assign({}, other, more));
    assert.match(text, /200\.000,00\s€/, `${tool} ${key}: ${text}`);
    assert.doesNotMatch(text, /(^|[^.\d])200,00\s€/m, `${tool} ${key}: ${text}`);
  }
  assert.match(toolCard('tool_settle_loan', { settlement_amount: '200.000' }, { interest: 500, effective: { settlement_amount: 200000 } }, {}, { 'Read Loan': { remaining_debt: 199500 } }), /500,00\s€/);
});

test('Sparplan-Ausfuehrung: Kosten und Abweichung aus dem Probelauf, auch bei Zahlen als Text', () => {
  const card = (variance) => toolCard('tool_book_savings_plan_execution', { savings_plan_name: 'Probe', shares: '2', price_per_share: '100', order_fee: '1' },
    { total_cost: 201, variance }, {}, { 'Read Plan': { symbol: 'IUSQ', due_date: '2027-01-04', plan_amount: 200, currency: 'EUR' } });
  assert.match(card(0.5), /201,00\s€/);
  assert.doesNotMatch(card(0.5), /2\.001,00/);
  assert.doesNotMatch(card(5), /Mehr als 5 %/);
  assert.match(card(5.01), /Mehr als 5 %/);
});

// Anlegen und Aendern der Vorsorge: die Karte zeigt die gelesene Zahl (Beweis der Lesart: test_money_input_contract.sql)
test('Vorsorge: „350.000“ steht als 350.000,00 auf beiden Karten', () => {
  for (const tool of ['tool_create_pension', 'tool_set_pension']) {
    const text = toolCard(tool, { pension_type: 'private', current_value: '350.000', guaranteed_monthly_pension: '1.200' },
      { effective: { current_value: 350000, guaranteed_monthly_pension: 1200 } }, { current_value: 1000 }, { 'Resolve Owner': {} });
    assert.match(text, /350\.000,00\s€/, `${tool}: ${text}`);
    assert.match(text, /1\.200,00\s€/, `${tool}: ${text}`);
    assert.doesNotMatch(text, /(^|[^.\d])(350|1),(00|20)\s€/m, `${tool}: ${text}`);
  }
});

// Abhaken: Betrag und Status kommen als fertige Zeilen aus dem Probelauf (Beweis: test_fn_with_handoff.sql, Block 18)
test('Plan-Eintrag abhaken: Status einer pausierten Sache steht uebersetzt auf der Karte', () => {
  const text = toolCard('tool_cancel_handoff_task', {}, { card_lines: [{ label: 'core.label.status', kind: 'enum', enum: 'finance.enum.status', value: 'paused' }] });
  assert.match(text, /Pausiert/);
});

test('Sparziel: „Einzahlungen stoppen“ steht nur auf der Karte, wenn die Datenbank es auch tut', () => {
  const card = (stop_funders) => toolCard('tool_set_savings_goal', { goal_name: 'Rad', stop_funders, notes: 'x' }, {}, {}, { 'Resolve Goal': {}, 'Resolve Reserve': {}, 'Resolve Funding': {} });
  const stop = texts('de')['finance.label.stop_funding'];
  for (const v of ['true', true, 'Yes', '1']) assert.ok(card(v).includes(stop), String(v));
  for (const v of ['false', false, 'no', '0', '']) assert.ok(!card(v).includes(stop), String(v));
});

test('Sparziel schliessen: Buchungen aus dem Probelauf, „behalten“ und „löschen“ je nach dem, was die fn tut', () => {
  const card = (r) => toolCard('tool_close_savings_goal', { savings_goal_name: 'Rad' }, r, {}, { 'Read Goal': { tx_count: 0, target_amount: 500, current_amount: 0, goal_status: 'active' } });
  assert.notEqual(card({ action: 'closed', tx_count: 3 }), card({ action: 'deleted', tx_count: 0 }));
  assert.match(card({ action: 'closed', tx_count: 3 }), /: 3/);
});

test('Dokument im Nachlass-Ordner: Aufbewahrungsort und Hinweis zum Fundort stehen beide auf der Karte', () => {
  const card = (start) => toolCard('tool_record_directive', Object.assign({ doc_type: 'will', doc_status: 'present' }, start), {}, {}, {}, 'estate');
  assert.match(card({ storage_place_name: 'Tresor', location_note: 'rote Mappe' }), /Tresor · rote Mappe/);
  assert.match(card({ storage_place_name: 'Tresor' }), /Tresor(?! ·)/);
  assert.match(card({ location_note: 'rote Mappe' }), /(?<!· )rote Mappe/);
});

test('Beendeter Sparplan wieder aktiv: naechste Ausfuehrung und die entfallene Aenderung', () => {
  const start = { savings_plan_name: 'Probe', status: 'active' };
  const current = { symbol: 'IUSQ', currency: 'EUR', current_amount: 200, plan_status: 'paused' };
  const text = toolCard('tool_set_savings_plan', start,
    { first_due: '2027-02-01', first_due_amount: 150, card_lines: [note('recurring_change_dropped', '2027-05-01', 150)] }, current);
  assert.match(text, /Pausiert → Aktiv/);
  assert.match(text, /Nächste Ausführung: 150,00\s€ am 01\.02\.2027/);
  assert.match(text, /Die geplante Änderung ab 01\.05\.2027 entfällt\. Es gilt 150,00\s€\./);
  assert.ok(!/200,00/.test(text), text);
  assert.ok(!/Nächste Ausführung/.test(toolCard('tool_set_savings_plan', { savings_plan_name: 'Probe', notes: 'x' }, {}, current)));
});

test('Sparplan: eine korrigierte geplante Aenderung zeigt ihren Betrag und ihren Tag, nicht „heute“', () => {
  const start = { savings_plan_name: 'Probe', new_amount: '180' };
  const current = { symbol: 'IUSQ', currency: 'EUR', current_amount: 250, plan_status: 'active' };
  const text = toolCard('tool_set_savings_plan', start, { split: false, planned_from: '2027-05-01', previous_amount: 200, effective: { valid_from: '2027-05-01' } }, current);
  assert.match(text, /200,00\s€ \(geplant\) → 180,00\s€/);
  assert.match(text, /01\.05\.2027/);
  assert.ok(!/heute|250,00|alte Zahlung/.test(text), text);
  const usual = toolCard('tool_set_savings_plan', start, { split: true, effective: { valid_from: '2026-12-02' } }, current);
  assert.match(usual, /250,00\s€ → 180,00\s€ \(ab heute/);
  assert.match(usual, /alte Zahlung endet/);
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

// Bank-Zettel: gesendet ist nur, was Telegram mit einer message_id angenommen hat; der Knoten rechnet, das Modell bekommt die Zahlen
test('Bank-Zettel: nicht zugestellte Nachrichten gelten nicht als gesendet', () => {
  const dir = path.join(ROOT, 'packages', 'finance', 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-agent.finance.tool_send_bank_todos.json'))), 'utf8'));
  const js = wf.nodes.find((n) => n.name === 'Return sent').parameters.jsCode;
  const run = (items) => new Function('$input', js)({ all: () => items.map((json) => ({ json })) });
  const ok = { ok: true, result: { message_id: 7 } }, bad = { error: 'Bad Request' };
  const all = run([ok, ok]), some = run([ok, bad, ok]), none = run([bad, bad]);
  assert.deepEqual([all, some, none].map((r) => r.length), [1, 1, 1]);
  assert.deepEqual([all, some, none].map((r) => r[0].json.sent), [true, true, false]);
  assert.match(all[0].json.note, /already sent/);
  assert.match(some[0].json.note, /2 of 3/);
  assert.match(none[0].json.note, /could not be delivered/);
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

test('Kontostand abgleichen: die Karte nennt die Zahlungen, die sie abhakt, beim Namen', () => {
  const wf = JSON.parse(fs.readFileSync(path.join(FIN, fs.readdirSync(FIN).find((f) => f.endsWith('-agent.finance.tool_reconcile_accounts_batch.json'))), 'utf8'));
  const a = wf.nodes.flatMap((n) => n.parameters.assignments?.assignments || []).find((x) => x.name === 'summary');
  const rows = [{ name: 'Girokonto', currency: 'EUR', db_balance: 100, confirmed: 90, diff: -10, confirmed_value: '90', skip_count: 2, skip_until: '2026-11-23', skip_names: ['Streaming', { kind: 'key', value: 'finance.label.interest' }] }];
  const nodes = { 'Preview reconcile': { rows }, 'Dry run': { r: { card_lines: [] } } };
  const summary = new Function('$', 'return ' + a.value.replace(/^=\{\{/, '').replace(/\}\}\s*$/, ''))((name) => ({ item: { json: nodes[name] || {} }, first: () => ({ json: nodes[name] || {} }) }));
  assert.match(JSON.stringify(compose(summary).owner), /Girokonto: Diese geplanten Zahlungen bis [^:]*2026 hake ich als bezahlt ab: Streaming, Zinsen\./);
});

test('Alarm-Meldung: Grenze in Worten', () => {
  const code = coreWf('agent.monitor.cron_check_triggers').nodes.map((n) => n.parameters.jsCode || '').find((x) => x.includes('core.monitor.fired_note'));
  const used = [...JSON.stringify(coreWf('agent.monitor.cron_check_triggers')).matchAll(/core\.enum\.comparator\.\w+/g)].map((m) => m[0]);
  assert.ok(used.includes('core.enum.comparator.lte') && used.includes('core.enum.comparator.gte'), 'Woerter fehlen in der Textliste des Laufs');
  const fired = [{ trigger_type: 'threshold', label: 'Ölpreis', value: 58.7, unit: 'EUR', comparator: 'lte', threshold_value: 60 }];
  const out = JSON.stringify(new Function('$input', '$', code)({ first: () => ({ json: { fired: JSON.stringify(fired), info: '[]', problems: '[]', ui: JSON.stringify(bundle('de', 'de-DE')) } }) }, () => ({ first: () => ({ json: {} }), item: { json: {} } })));
  assert.match(out, /58,7 EUR\. Du wolltest Bescheid bei höchstens 60\./);
});
