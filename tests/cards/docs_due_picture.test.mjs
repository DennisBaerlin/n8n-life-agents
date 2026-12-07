// Monats-Check und Renten-Check als Bild (agent.finance.cron_reconcile_accounts / cron_remind_pension_statement): der
// GEBAUTE Code-Knoten Paint pictures (samt eingebettetem uiRender und listPicture) mit echten Katalog-Texten und dem echten
// Maler (Hoehen, too_tall). Eingabe m hat die Form von finance.fn_docs_due_message (Vertrag: tests/db/finance/
// test_fn_docs_due_message.sql). Senden und Knopf-Ausgang pruefen cron_text und real_ingress. Werte erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'finance', 'workflows');
const code = (suffix) => {
  const wf = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith(suffix))), 'utf8'));
  return wf.nodes.find((n) => n.name === 'Paint pictures').parameters.jsCode;
};
const JS = { statements: code('-agent.finance.cron_reconcile_accounts.json'), pensions: code('-agent.finance.cron_remind_pension_statement.json') };
const T = Object.assign({}, ...['core', 'finance'].map((p) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', 'de.json'), 'utf8'))));
const UI = { lang: 'de', locale: 'de-DE', t: T };
const now = { toFormat: () => '2026-11-04' };
const AsyncFunction = (async () => {}).constructor;
const painter = await createPainter({ templatesDir: path.join(ROOT, 'packages', 'core', 'build', 'cards') });

// Maler-Dienst wie provisioning/card_renderer/server.mjs: 200 + PNG, sonst JSON {reason}
const calls = [];
const helpers = { httpRequest: async (req) => {
  const body = JSON.parse(req.body);
  calls.push(body);
  try {
    const out = await painter.render(body);
    return { statusCode: 200, body: Buffer.from(out.png) };
  } catch (e) {
    return { statusCode: 422, body: Buffer.from(JSON.stringify({ reason: e.reason || 'bad_data' })) };
  }
} };
const CFG = { theme: 'light', max_images: 4, max_rows: 7, budget_ms: 120000 };
const run = async (m, cfg) => {
  calls.length = 0;
  const $ = (name) => ({ first: () => ({ json: name === 'Find due' ? { m: JSON.stringify(m), ui: UI } : Object.assign({}, CFG, cfg || {}) }) });
  const out = await new AsyncFunction('$', '$now', JS[m.kind]).call({ helpers }, $, now);
  return out[0].json;
};

// fn_docs_due_message nachgebaut (gleiche Schluessel, gleiche Fallunterscheidung)
const tpl = (value, params) => ({ kind: 'tpl', value, params: params || {} });
const date = (value) => ({ kind: 'date', value });
const month = (value) => ({ kind: 'month', value, style: 'long' });
const K = 'finance.dialog.monthly_check_';
const account = (i, o) => Object.assign({ id: 100 + i, symbol: '🏦', name: 'Girokonto ' + i, file_export: false, covered: '2026-09-30' }, o || {});
// finance.fn_statement_request fuer den Stichtag 31.10.2026 (Datei: Zeitraum ab dem Tag nach dem Stand; Auszug: Monate),
// ohne eigenen Bank-Takt (own_cycle prueft der DB-Test)
const CUT = '2026-10-31';
const nextDay = (d) => new Date(Date.parse(d + 'T00:00:00Z') + 86400000).toISOString().slice(0, 10);
const request = (a) => {
  if (a.file_export) return a.covered ? tpl(K + 'pic_file_range', { from: date(nextDay(a.covered)), to: date(CUT) }) : tpl(K + 'pic_file_until', { date: date(CUT) });
  const from = a.covered ? nextDay(a.covered).slice(0, 7) : CUT.slice(0, 7);
  const k = (12 * (+CUT.slice(0, 4) - +from.slice(0, 4))) + (+CUT.slice(5, 7) - +from.slice(5, 7)) + 1;
  return k === 1 ? tpl(K + 'pic_stmt_one', { month: month('2026-10') })
    : tpl(K + 'pic_stmt_many', { from: tpl('core.fmt.month_' + (+from.slice(5, 7))), to: month('2026-10'), k });
};
const statements = (accs) => {
  const n = accs.length;
  const pdf = accs.some((a) => !a.file_export), file = accs.some((a) => a.file_export);
  const art = pdf && file ? '_mixed' : (file ? '_file' : '');
  const rows = accs.map((a) => {
    const detail = [request(a)];
    return { id: a.id, symbol: a.symbol, name: a.name, file_export: a.file_export, detail,
      probe_details: [detail, [tpl(K + 'pic_until', { date: date('2026-10-31') })]] };
  });
  const one = n === 1 ? rows[0] : null;
  return { ok: true, kind: 'statements', count: n, rows,
    title: tpl(K + 'pic_title'), head: n === 1 ? tpl(K + 'pic_head_one') : tpl(K + 'pic_head', { n }),
    note: tpl(K + 'pic_note'),
    cap: n === 1 ? tpl(K + (file ? 'cap_one_file' : 'cap_one'), { name: one.name }) : tpl(K + 'cap' + art, { n }),
    head_part_key: K + 'pic_head_part', cap_part_keys: { pdf: K + 'cap_part', file: K + 'cap_part_file', mixed: K + 'cap_part_mixed' },
    text: [[tpl(K + 'intro', { date: date('2026-10-31') })], accs.map((a) => tpl(K + (a.file_export ? 'line_file' : 'line'), { name: a.symbol + ' ' + a.name, date: a.covered ? date(a.covered) : tpl(K + 'never') }))]
      .concat(pdf ? [[tpl(K + 'howto')]] : []),
    off_key: 'reconcile_accounts', text_data: 'docs:text:statements' };
};
const P = 'finance.dialog.pension_statement_';
const pension = (i, o) => Object.assign({ id: 200 + i, name: 'Grundrente Sonnental', owner: 'Mira ' + i, last: '2025-06-15' }, o || {});
const pensions = (ps) => {
  const n = ps.length;
  const rows = ps.map((p) => ({ id: p.id, symbol: '🏛️', name: p.name, file_export: false, label: p.name + ' (' + p.owner + ')',
    detail: [p.owner, p.last ? tpl(P + 'pic_last', { date: date(p.last) }) : tpl(P + 'pic_never')],
    probe_details: [[p.owner, p.last ? tpl(P + 'pic_last', { date: date(p.last) }) : tpl(P + 'pic_never')], [p.owner, tpl(P + 'pic_last', { date: date('2026-11-04') })]] }));
  return { ok: true, kind: 'pensions', count: n, rows,
    title: tpl(P + 'pic_title'), head: n === 1 ? tpl(P + 'pic_head_one') : tpl(P + 'pic_head', { n }),
    note: tpl(n === 1 ? P + 'pic_note_one' : P + 'pic_note'),
    cap: n === 1 ? tpl(P + 'cap_one', { name: rows[0].label }) : tpl(P + 'cap', { n }),
    head_part_key: P + 'pic_head_part', cap_part_keys: { pdf: P + 'cap_part', file: P + 'cap_part', mixed: P + 'cap_part' },
    text: [[tpl(P + 'intro')], rows.map((r) => tpl(P + 'line', { name: r.label, date: tpl(P + 'never') })), [tpl(P + 'howto')]],
    off_key: 'remind_pension_statement', text_data: 'docs:text:pensions' };
};
const many = (n, f, o) => Array.from({ length: n }, (_, i) => f(i + 1, o));
const fill = (key, params) => Object.entries(params || {}).reduce((s, [k, v]) => s.split('{' + k + '}').join(String(v)), T[key]);
const offBtn = (key) => [{ text: T['core.reminders.btn_off'], data: 'cron_off:' + key }];

test('kein Eintrag: Text-Fassung, kein Maler-Aufruf', async () => {
  const o = await run(statements([]));
  assert.deepEqual([o.form, o.why], ['text', 'empty']);
  assert.equal(calls.length, 0);
});

test('Einstellungen fehlen: Text-Fassung', async () => {
  const o = await run(statements(many(2, account)), { max_images: null });
  assert.deepEqual([o.form, o.why], ['text', 'config_missing']);
});

test('ein Konto: Vorlage progress ohne Felder, Satz mit Namen, Knoepfe Als Text zeigen und Abschalten', async () => {
  const o = await run(statements([account(1)]));
  assert.equal(o.form, 'pictures');
  assert.equal(o.announce, null);
  assert.equal(o.photos.length, 1);
  assert.equal(calls[0].template, 'progress');
  assert.equal(calls[0].data.cells, 0);
  assert.equal(calls[0].data.headline, T[K + 'pic_head_one']);
  assert.equal(o.photos[0].text, fill(K + 'cap_one', { name: 'Girokonto 1' }));
  assert.deepEqual(o.photos[0].buttons, [[{ text: T['core.list.show_text'], data: 'docs:text:statements' }], offBtn('reconcile_accounts')]);
  assert.deepEqual(o.photos[0].ids, [101]);
  assert.ok(o.text.startsWith(fill(K + 'intro', { date: '31.10.2026' })), o.text);
});

test('ein Datei-Konto, noch nie bestaetigt: eigener Satz, Zeile Umsatz-Datei bis zum Stichtag', async () => {
  const o = await run(statements([account(1, { file_export: true, covered: null })]));
  assert.equal(o.photos[0].text, fill(K + 'cap_one_file', { name: 'Girokonto 1' }));
  assert.equal(calls[0].data.rows[0].detail, fill(K + 'pic_file_until', { date: '31.10.2026' }));
  assert.ok(!o.text.includes(T[K + 'howto']), 'Anleitung nur bei Konten mit Auszug');
});

test('zwei Konten: ein Bild Vorlage list, Kopf mit Anzahl, Satz fuer alle', async () => {
  const o = await run(statements(many(2, account)));
  assert.equal(o.photos.length, 1);
  assert.equal(calls[0].template, 'list');
  assert.equal(calls[0].data.headline, fill(K + 'pic_head', { n: 2 }));
  assert.equal(o.photos[0].text, fill(K + 'cap', { n: 2 }));
  assert.deepEqual(o.photos[0].ids, [101, 102]);
  assert.deepEqual(o.photos[0].buttons[0], [{ text: T['core.list.show_text'], data: 'docs:text:statements' }]);
});

test('gemischt: jede Zeile sagt, was zu schicken ist (Auszug als Monat, Datei mit Zeitraum), Notiz als Bitte', async () => {
  const o = await run(statements([account(1), account(2, { file_export: true }), account(3, { covered: '2026-06-30' })]));
  assert.equal(o.photos[0].text, fill(K + 'cap_mixed', { n: 3 }));
  assert.equal(calls[0].data.subline, T[K + 'pic_note']);
  const rows = calls[0].data.groups[0].rows;
  assert.equal(rows[0].detail, fill(K + 'pic_stmt_one', { month: 'Oktober 2026' }));
  assert.equal(rows[1].detail, fill(K + 'pic_file_range', { from: '01.10.2026', to: '31.10.2026' }));
  assert.equal(rows[2].detail, fill(K + 'pic_stmt_many', { from: 'Juli', to: 'Oktober 2026', k: 4 }));
});

test('nur Datei-Konten: Satz der Datei-Fassung', async () => {
  const o = await run(statements(many(3, account, { file_export: true })));
  assert.equal(o.photos[0].text, fill(K + 'cap_file', { n: 3 }));
});

test('sieben Konten passen in ein Bild', async () => {
  const o = await run(statements(many(7, account)));
  assert.equal(o.photos.length, 1);
  assert.equal(o.announce, null);
});

test('acht Konten: Ankuendigung, zwei Bilder mit Teil-Kopf, Knoepfe nur am letzten, ids je Bild', async () => {
  const accs = many(8, account).map((a, i) => (i === 7 ? Object.assign(a, { file_export: true }) : a));
  const o = await run(statements(accs));
  assert.equal(o.photos.length, 2);
  const cap = fill(K + 'cap_mixed', { n: 8 });
  assert.equal(o.announce.text, fill('core.list.pictures_follow', { line: cap.replace(/\.$/, ''), n: 2 }));
  assert.ok(!o.announce.text.includes('..'), 'kein doppelter Punkt');
  assert.deepEqual(o.announce.button, { text: T['core.list.all_text'], data: 'docs:text:statements' });
  const sent = calls.filter((c) => !c.data.groups[0].rows.some((r) => r.flag));
  assert.deepEqual(sent.map((c) => c.data.part), [fill('core.list.picture_of', { i: 1, n: 2 }), fill('core.list.picture_of', { i: 2, n: 2 })]);
  assert.deepEqual(sent.map((c) => c.data.headline_note), ['', ''], 'Zaehler nur in der Marke');
  assert.equal(o.photos[0].buttons, null);
  assert.deepEqual(o.photos[1].buttons, [[{ text: T['core.list.all_text'], data: 'docs:text:statements' }], offBtn('reconcile_accounts')]);
  assert.deepEqual(o.photos.flatMap((p) => p.ids), accs.map((a) => a.id));
  // Teil-Saetze nach den Zeilen des Bilds: Bild 1 nur Auszug, Bild 2 enthaelt das Datei-Konto
  const k1 = o.photos[0].ids.length, k2 = o.photos[1].ids.length;
  assert.equal(sent[0].data.headline, fill(K + 'pic_head_part', { k: k1, n: 8 }));
  assert.equal(o.photos[0].text, fill(K + 'cap_part', { i: 1, n: 2 }));
  assert.equal(o.photos[1].text, fill(K + 'cap_part_mixed', { i: 2, n: 2 }));
  assert.equal(k1 + k2, 8);
});

test('28 Konten: vier Bilder; 29: Text-Fassung', async () => {
  const o = await run(statements(many(28, account)));
  assert.equal(o.form, 'pictures');
  assert.equal(o.photos.length, 4);
  const t = await run(statements(many(29, account)));
  assert.equal(t.form, 'text');
});

test('kleineres list_max_rows teilt frueher', async () => {
  const o = await run(statements(many(4, account)), { max_rows: 3 });
  assert.equal(o.photos.length, 2);
});

test('Hoehen-Probe: jede Probe-Zeile traegt die Marke fehlt noch und die laengste Unterzeile', async () => {
  await run(statements(many(3, account)));
  const probe = calls.filter((c) => c.template === 'list' && c.data.groups[0].rows.every((r) => r.flag));
  assert.equal(probe.length, 1);
  assert.deepEqual(probe[0].data.groups[0].rows[0].flag, { text: T['finance.dialog.docs_pic_flag_open'], tone: 'warn' });
  assert.equal(probe[0].data.groups[0].rows[0].detail, fill(K + 'pic_until', { date: '31.10.2026' }));
});

test('Hoehen-Probe gemischt: je Zeile die laengere von offen und erledigt', async () => {
  await run(statements([account(1), account(2, { file_export: true }), account(3, { covered: null })]));
  const probe = calls.filter((c) => c.template === 'list' && c.data.groups[0].rows.every((r) => r.flag));
  const rows = probe[0].data.groups[0].rows;
  const done = fill(K + 'pic_until', { date: '31.10.2026' });
  const longer = (open) => (open.length > done.length ? open : done);
  assert.equal(rows[1].detail, longer(fill(K + 'pic_file_range', { from: '01.10.2026', to: '31.10.2026' })));
  assert.equal(rows[2].detail, longer(fill(K + 'pic_stmt_one', { month: 'Oktober 2026' })));
});

test('Stand-Zeile: einmal Stand und das Datum, im Listen- wie im Einzelbild', async () => {
  const want = fill('core.list.stamp', { date: '04.11.2026' });
  await run(statements(many(2, account)));
  assert.equal(calls[0].data.stamp, want);
  await run(statements([account(1)]));
  assert.equal(calls[0].data.stamp, want);
});

test('langer Kontoname malt, Name ungekuerzt in den Bild-Daten', async () => {
  const long = 'Vereinskasse Sommerfest und Ausflugskasse mit sehr langem Namen';
  const o = await run(statements([account(1, { name: long }), account(2)]));
  assert.equal(o.form, 'pictures');
  assert.equal(calls[0].data.groups[0].rows[0].name, long);
});

test('eine Rente: Person in der grauen Zeile, Satz mit Name und Person, Abschalt-Knopf der Renten-Erinnerung', async () => {
  const o = await run(pensions([pension(1, { last: null })]));
  assert.equal(calls[0].template, 'progress');
  assert.equal(calls[0].data.rows[0].detail, 'Mira 1 · ' + T[P + 'pic_never']);
  assert.equal(o.photos[0].text, fill(P + 'cap_one', { name: 'Grundrente Sonnental (Mira 1)' }));
  assert.deepEqual(o.photos[0].buttons[1], offBtn('remind_pension_statement'));
  assert.deepEqual(o.photos[0].ids, [201]);
});

test('Renten mit langem Namen: die Person bleibt in der grauen Zeile', async () => {
  const name = 'Betriebliche Altersvorsorge Direktversicherung Beispiel-Versicherung Zusatzvertrag';
  const o = await run(pensions(many(3, pension, { name })));
  assert.equal(o.form, 'pictures');
  assert.ok(calls[0].data.groups[0].rows.every((r, i) => r.detail.startsWith('Mira ' + (i + 1) + ' · ')));
});

const MID = 'Vorsorgevertrag Lindenhof Beispiel';
const probes = () => calls.filter((c) => c.template === 'list' && c.data.groups[0].rows.every((r) => r.flag));

test('6 bis 8 Renten mit mittellangem Namen: die Marke macht Zeilen hoeher, die Probe waehlt mehr Bilder; Satz je Teil', async () => {
  for (const n of [6, 7, 8]) {
    const o = await run(pensions(many(n, pension, { name: MID })));
    assert.equal(o.form, 'pictures', 'n=' + n);
    assert.ok(o.photos.length >= 2, 'n=' + n + ': ' + o.photos.length + ' Bild(er)');
    assert.equal(o.photos.flatMap((p) => p.ids).length, n);
    assert.equal(o.photos[0].text, fill(P + 'cap_part', { i: 1, n: o.photos.length }));
  }
});

test('6 Renten mit kurzem Namen: Probe passt, ein Bild', async () => {
  const o = await run(pensions(many(6, pension)));
  assert.equal(o.photos.length, 1);
  assert.equal(probes().length, 1);
});

test('kein weiterer Kandidat (max_images 1): die Sende-Fassung bleibt, obwohl die Probe zu hoch ist', async () => {
  const o = await run(pensions(many(6, pension, { name: MID })), { max_images: 1 });
  assert.equal(o.form, 'pictures');
  assert.equal(o.photos.length, 1);
  assert.equal(probes().length, 1, 'die Probe lief und war zu hoch');
});

test('Budget nach dem ersten Bild verbraucht: das zuletzt passende Bild bleibt, nicht Text', async () => {
  // verstellte Uhr: nach dem ersten Bild springt sie ueber das Budget (keine echte Wartezeit, kein Wackeln unter Last)
  const real = Date.now; let jump = 0;
  const late = { httpRequest: async (req) => { const r = await helpers.httpRequest(req); jump = CFG.budget_ms + 1; return r; } };
  const $ = (name) => ({ first: () => ({ json: name === 'Find due' ? { m: JSON.stringify(pensions(many(6, pension, { name: MID }))), ui: UI } : CFG }) });
  calls.length = 0;
  Date.now = () => real() + jump;
  let o;
  try { o = (await new AsyncFunction('$', '$now', JS.pensions).call({ helpers: late }, $, now))[0].json; } finally { Date.now = real; }
  assert.equal(o.form, 'pictures', JSON.stringify(o.why));
  assert.equal(o.photos.length, 1);
  assert.equal(calls.length, 1, 'nach dem Budget kein weiterer Maler-Aufruf');
});

test('Maler nicht erreichbar: Text-Fassung', async () => {
  const $ = (name) => ({ first: () => ({ json: name === 'Find due' ? { m: JSON.stringify(statements(many(2, account))), ui: UI } : CFG }) });
  const down = { httpRequest: async () => { throw new Error('ECONNREFUSED'); } };
  const o = (await new AsyncFunction('$', '$now', JS.statements).call({ helpers: down }, $, now))[0].json;
  assert.deepEqual([o.form, o.why], ['text', 'unreachable']);
  assert.ok(o.text.length > 0);
});
