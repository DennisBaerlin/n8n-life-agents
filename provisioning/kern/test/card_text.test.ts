// Zwillings-Test: composeCards liefert genau das, was der ausgelieferte Knoten 'Compose messages' von agent.tool_human_approval rechnet
// (fixtures/shipped/card_text.json). Der letzte Test prüft den Katalog von heute.
import { after, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { composeCards, makeRenderer, textAccess } from '../src/card_text.ts';
import type { CardName, HitlTexts, TextBundle } from '../src/card_text.ts';
import { drawnEmoji } from '../src/card_picture.ts';
import { FORMAT_KEYS } from '../src/types.ts';
import type { ApprovalTier, CardKind, CardLine, CardSummary, CardValue, Json, JsonObject, Queryable, RenderedCard } from '../src/types.ts';
import { builtNodes, coreValues, nodeOf, once } from './tool_bench.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..', '..');
const shipped = coreValues('card_text');
after(() => { shipped.check(); });
const script = once(() => new vm.Script(`(function ($) {${nodeOf(builtNodes('core', 'agent.tool_human_approval'), 'Compose messages').parameters.jsCode}\n})`));

const LOCALES: Record<string, string> = { de: 'de-DE', en: 'en-GB', ko: 'ko-KR' };
const EXTRA = { 'zz.hitl.title': 'Konto {name} anlegen', 'zz.hitl.ask': 'Schon da – abhaken?', 'zz.label.a': 'Betrag', 'zz.note.warn': '⚠️ Achtung: {amount} am {day}', 'zz.enum.kind.a_b': 'Wert AB', 'zz.tpl.x': '{a} von {b}, {fehlt}', 'zz.label.p': 'Rate {amount} ab {day}', 'zz.note.leer': '{fehlt}' };
// Die Karten sind mit den Texten von damals gerechnet: Ein später geänderter Satz sagt nichts über den Aufbau der Karte.
const USED = /^core\.(?:hitl|fmt)\.|^core\.label\.name$|^finance\.label\.designation$|^finance\.hitl\.(?:accept_depot_risk|btn_tick_off|btn_leave_open)$/;
const catalog = async (lang: string): Promise<Record<string, string>> => ({ ...await shipped.recorded(`Texte ${lang}`, () => Object.fromEntries(['core', 'finance']
  .flatMap((p) => Object.entries(JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', p, 'locales', `${lang}.json`), 'utf8')) as Record<string, string>)).filter(([key]) => USED.test(key)))), ...EXTRA });
const catalogs = Object.fromEntries(await Promise.all(Object.keys(LOCALES).map(async (l) => [l, await catalog(l)] as const)));
const bundle = (lang: string): TextBundle => ({ lang, locale: LOCALES[lang]!, t: catalogs[lang]! });
const texts = (owner: string, member: string | null): HitlTexts => ({ owner: bundle(owner), member: member ? { ...bundle(member), name: 'Lena' } : null,
  languages: { de: 'Deutsch', en: 'English', ko: '한국어' }, today: '2026-12-02' });

const shippedCards = (summary: CardSummary, t: HitlTexts, hint = false): Record<CardName, RenderedCard> => {
  const nodes: Record<string, unknown> = { Start: { summary }, 'Render texts': { r: t }, 'Unchanged check': { r: { hint } } };
  return JSON.parse(JSON.stringify(script().runInThisContext()((name: string) => ({ first: () => ({ json: nodes[name] }) })).json));
};
const emoji = drawnEmoji();
const compose = (summary: CardSummary, t: HitlTexts, tier: ApprovalTier, unchangedHint = false): Record<CardName, RenderedCard | null> =>
  composeCards(summary, t, { tier, maxImages: 4, emoji, unchangedHint });

// Rückgabe: die fünf Karten des Kerns.
async function same(summary: CardSummary, t: HitlTexts, what: string, hint = false): Promise<Record<CardName, RenderedCard>> {
  const want = once(() => shippedCards(summary, t, hint));
  const compared = shipped.group(what);
  const seen = {} as Record<CardName, RenderedCard>;
  for (const tier of ['owner_info', 'owner_approval', 'self', 'owner_only'] as const) {
    for (const [name, card] of Object.entries(compose(summary, t, tier, hint)) as [CardName, RenderedCard | null][]) {
      if (!card) continue;
      seen[name] = JSON.parse(JSON.stringify(card)) as RenderedCard;
      await compared.same(seen[name], () => want()[name], `${what}: ${name} (${tier}) ${JSON.stringify(summary)}`);
    }
  }
  compared.end();
  assert.deepEqual(Object.keys(seen).sort(), ['co', 'info', 'member', 'member_co', 'owner'], 'jede der fünf Karten verglichen');
  return seen;
}

const name: CardLine = { label: 'core.label.name', kind: 'text', value: 'Girokonto Lindenbank' };
const everyKind: CardLine[] = [
  name,
  { label: 'zz.label.a', kind: 'money', value: '-1234.5', currency: 'EUR', headline: true },
  { label: 'zz.label.a', kind: 'money', value: 12, currency: 'EUR', sign: true, digits: 0 },
  { label: 'zz.label.a', kind: 'money', value: 12.345, currency: 'nix' },
  { label: 'zz.label.a', kind: 'money', value: 'viel', currency: 'EUR' },
  { label: 'zz.label.a', kind: 'date', value: '2026-12-24', is_default: true, before: { kind: 'date', value: '2025-01-03' } },
  { label: 'zz.label.a', kind: 'date', value: 'bald' },
  { label: 'zz.label.a', kind: 'month', value: '2027-04' },
  { label: 'zz.label.a', kind: 'month', value: '2027-04', style: 'long' },
  { label: 'zz.label.a', kind: 'number', value: '1234.56700', digits: -1 },
  { label: 'zz.label.a', kind: 'number', value: 3, digits: 2, sign: true },
  { label: 'zz.label.a', kind: 'enum', value: 'A-B', enum: 'zz.enum.kind' },
  { label: 'zz.label.a', kind: 'enum', value: 'unbekannt', enum: 'zz.enum.kind' },
  { label: 'zz.label.a', kind: 'bool', value: 'true' },
  { label: 'zz.label.a', kind: 'bool', value: null },
  { label: 'zz.label.a', kind: 'language', value: 'ko' },
  { label: 'zz.label.a', kind: 'key', value: 'core.label.name' },
  { label: 'zz.label.a', kind: 'key', value: 'zz.nichts', fallback: 'Ersatz' },
  { label: 'zz.label.a', kind: 'tpl', value: 'zz.tpl.x', params: { a: { kind: 'money', value: 5, currency: 'EUR' }, b: '{a}' } },
  { label: 'zz.label.a', kind: 'removed', value: 'weg' },
  { label: 'zz.label.a', kind: 'list', value: ['a', { kind: 'date', value: '2026-02-01' }] },
  { label: 'zz.label.a', kind: 'list', value: [] },
  { label: 'neu', label_fallback: 'Neues Feld', kind: 'text', value: ['x', 'y'] },
  { label: 'zz.label.p', label_params: { amount: { kind: 'money', value: 480, currency: 'EUR' }, day: { kind: 'date', value: '2027-02-01' } }, kind: 'text', value: 'neu', before: 'alt' },
  { label: 'zz.label.p', label_params: { amount: 5, day: '{amount}' }, kind: 'heading', value: null },
  { label: 'zz.label.a', kind: 'heading', value: null },
  { label: 'zz.label.a', kind: 'text', value: '' },
  { label: 'zz.label.a', kind: 'heading', value: 'leer' },
  { kind: 'raw', value: 'fertige Zeile' },
  { kind: 'raw', value: { kind: 'tpl', value: 'zz.tpl.x', params: { a: 1, b: 2 } } },
  { kind: 'note', value: 'zz.note.leer' },
  { kind: 'note', value: 'zz.note.warn', params: { amount: { kind: 'money', value: 9, currency: 'EUR' }, day: { kind: 'date', value: '2026-12-31' } } },
];
const summary = (over: Partial<CardSummary> = {}): CardSummary => ({ title: 'zz.hitl.title', title_params: { name: 'Haus' }, card_kind: 'create', symbol: '🏦', lines: everyKind, ...over });

test('alle Zeilen-Arten, fünf Karten, drei Sprachen, alle Karten-Arten', async () => {
  for (const card_kind of ['create', 'change', 'book', 'delete', 'end'] as CardKind[]) {
    for (const [o, m] of [['de', 'en'], ['en', 'ko'], ['ko', 'de'], ['de', null]] as [string, string | null][]) {
      const want = await same(summary({ card_kind }), texts(o, m), `${card_kind} ${o}/${m}`);
      assert.ok(want.owner.picture!.length >= 3, 'mit Bild-Kandidaten');
    }
  }
});

test('gleiche Karte nach „Anpassen“: der Hinweis steht bei dem, der gefragt hat, vor den Notizen und in der Unterschrift, nie beim Mitentscheider und nie im Bild', async () => {
  const t = texts('de', 'en');
  const [off, on] = [await same(summary(), t, 'ohne Hinweis'), await same(summary(), t, 'mit Hinweis', true)];
  for (const [name, lang] of [['owner', 'de'], ['member', 'en'], ['member_co', 'en'], ['co', null], ['info', null]] as const) {
    const note = lang ? catalogs[lang]!['core.hitl.note_unchanged']! : '';
    assert.equal(on[name].caption, note ? `${note} ${off[name].caption}` : off[name].caption, name);
    assert.equal(on[name].parts.join('\n').includes(`\n\n${note || catalogs.de!['core.hitl.note_unchanged']}\n\n`), note !== '', name);
    assert.deepEqual(on[name].picture, off[name].picture, name);
  }
});

test('Einzelheiten stehen nur in der Text-Fassung, und der Knopf sagt es', async () => {
  const lines: CardLine[] = [name, { label: 'zz.label.a', kind: 'text', value: 'vorn' }, { label: 'zz.label.a', kind: 'heading', value: null, detail: true }, { label: 'zz.label.a', kind: 'text', value: 'nur im Text', detail: true }];
  const { owner } = await same(summary({ lines }), texts('de', 'en'), 'Einzelheiten');
  assert.ok(owner.buttons.flat().some((b) => b.text === catalogs.de!['core.hitl.show_details']));
  assert.match(owner.parts.join('\n'), /nur im Text/);
  assert.doesNotMatch(JSON.stringify(owner.picture), /nur im Text/);
});

test('Preis je Stück: unter 1 drei zählende Stellen, sonst wie jeder Betrag; ohne die Angabe zwei', async () => {
  const lines: [value: CardValue, currency: string, unit: boolean, want: string][] = [
    [0.00412, 'EUR', true, '0,00412 €'], ['0.0040000', 'EUR', true, '0,004 €'], [-0.0299, 'EUR', true, '-0,0299 €'], [1e-10, 'EUR', true, '0,00 €'], [0.5, 'EUR', true, '0,50 €'],
    [0, 'EUR', true, '0,00 €'], [12.4, 'EUR', true, '12,40 €'], [0.00412, 'EUR', false, '0,00 €'], [0.00412, 'Taler', true, '0,00412 Taler'],
  ];
  const card = (await same(summary({ lines: [
    ...lines.map(([value, currency, unit]): CardLine => ({ label: 'zz.label.a', kind: 'money', value, currency, ...(unit ? { unit } : {}) })),
    { kind: 'note', value: 'zz.note.warn', params: { amount: { kind: 'money', value: 0.00412, currency: 'EUR', unit: true } } },
  ] }), texts('de', 'en'), 'Preis je Stück')).owner.parts.join('\n').replaceAll('\u00a0', ' ');
  assert.deepEqual([...card.matchAll(/^• Betrag: (.*)$/gm)].map(([, shown]) => shown), lines.map(([, , , want]) => want));
  assert.match(card, /Achtung: 0,00412 € am/);
});

test('eigene Knopf-Texte, Frage als Titel, Fließtext', async () => {
  const t = texts('de', 'de');
  await same(summary({ approve_key: 'finance.hitl.accept_depot_risk' }), t, 'eigenes Ja');
  const both = await same(summary({ card_kind: 'end', title: 'zz.hitl.ask', approve_key: 'finance.hitl.btn_tick_off', keep_key: 'finance.hitl.btn_leave_open' }), t, 'eigenes Ja und Behalten');
  assert.equal(both.owner.buttons[0]![1]!.text, '↩️ Offen lassen');
  const body = await same(summary({ lines: [name, { kind: 'body', value: 'Erster {name}\r\n\r\nZweiter' }] }), t, 'Fließtext');
  assert.equal(body.owner.picture, null);
});

test('lange Karten: Teile, harte Schnitte, nie ein halbes Emoji', async () => {
  const t = texts('de', 'en');
  const rows = Array.from({ length: 120 }, (_, i): CardLine => ({ label: 'zz.label.a', kind: 'text', value: `Wert ${i} ${'y'.repeat(80)}` }));
  assert.ok((await same(summary({ lines: rows }), t, '120 Zeilen')).owner.parts.length >= 3);
  await same(summary({ lines: [{ label: 'zz.label.a', kind: 'text', value: 'z'.repeat(9000) }, ...everyKind] }), t, 'eine Zeile über dem Limit');
  await same(summary({ lines: [{ kind: 'body', value: `${'🎄'.repeat(4500)}\n\n${'Wort '.repeat(2000)}\nEnde` }, everyKind.at(-1)!] }), t, 'Fließtext über dem Limit');
  await same(summary({ lines: [...rows.slice(0, 43), ...Array.from({ length: 30 }, () => everyKind.at(-1)!)] }), t, 'Hinweise passen nicht mehr in den letzten Teil');
  await same(summary({ lines: rows.map((l, i) => (i % 9 ? l : { label: 'zz.label.a', kind: 'heading', value: `Block ${i}` })) }), t, 'Blöcke');
});

// Fester Startwert: derselbe Lauf bei jedem Aufruf.
test('250 gewürfelte Karten, auch mit kaputten Werten', async () => {
  let seed = 20261202;
  const rnd = (n: number): number => { seed = (Math.imul(seed, 1103515245) + 12345) >>> 0; return (seed >>> 8) % n; };
  const pick = <T,>(xs: readonly T[]): T => xs[rnd(xs.length)]!;
  const values: CardValue[] = ['', null, undefined, 0, -3.5, '12.340', '1e-7', 'abc', '2026-12-24', '2026-13-45', '2026-02', true, false, 'false', 'de', 'xx', 'core.label.name', 'zz.tpl.x', ['a', 'b'], [],
    '☎️ Anruf', '🏦', '✓ fertig', 'Text mit {name}', 'x'.repeat(230), { kind: 'money', value: 3, currency: 'USD' }, { kind: 'account', name: 'Giro', symbol: '🏦' }, { kind: 'account' }];
  const kinds: CardLine['kind'][] = ['text', 'money', 'date', 'month', 'number', 'enum', 'bool', 'language', 'key', 'tpl', 'removed', 'list', 'heading', 'note', 'raw', 'body'];
  const line = (): CardLine => ({
    kind: pick(rnd(12) ? kinds.slice(0, 15) : kinds), value: pick(values), label: pick(['core.label.name', 'finance.label.designation', 'zz.label.a', 'ohne.eintrag']),
    ...(rnd(2) ? { currency: pick(['EUR', 'usd', 'JPY', '', 'nix', 'ZZZ']) } : {}), ...(rnd(3) ? {} : { digits: pick([-1, 0, 2, 9]) }), ...(rnd(4) ? {} : { sign: true }),
    ...(rnd(2) ? { enum: 'zz.enum.kind' } : {}), ...(rnd(4) ? {} : { before: pick(values) }), ...(rnd(5) ? {} : { is_default: true }), ...(rnd(6) ? {} : { object: true }),
    ...(rnd(8) ? {} : { headline: true }), ...(rnd(6) ? {} : { label_fallback: 'Ersatz-Name' }), ...(rnd(3) ? {} : { params: { a: pick(values), b: pick(values), name: 'N' } }), ...(rnd(4) ? {} : { label: 'zz.label.p', label_params: { amount: pick(values), day: pick(values) } }),
    ...(rnd(9) ? {} : { tone: 'alert' as const }), ...(rnd(6) ? {} : { fallback: 'Ersatz' }),
  });
  let pictures = 0;
  for (let i = 0; i < 250; i++) {
    const s = summary({ card_kind: pick(['create', 'change', 'book', 'delete', 'end'] as const), title: pick(['zz.hitl.title', 'zz.hitl.ask', 'fehlt.im_katalog', '']),
      ...(rnd(3) ? {} : { approve_key: 'core.hitl.btn_publish' }), lines: Array.from({ length: rnd(14) }, line) });
    if ((await same(s, texts(pick(['de', 'en', 'ko']), pick(['de', 'en', 'ko', null])), `Karte ${i}`)).owner.picture) pictures++;
  }
  assert.ok(pictures > 60, `zu wenige Bild-Karten für eine Aussage: ${pictures}`);
});

test('nur die Karten der Stufe; ohne gültige Art kein Ergebnis', () => {
  const made = (tier: ApprovalTier): string[] => Object.entries(compose(summary(), texts('de', 'de'), tier)).filter(([, c]) => c).map(([k]) => k).sort();
  assert.deepEqual(made('owner_info'), ['info', 'member', 'owner']);
  assert.deepEqual(made('owner_approval'), ['co', 'member_co', 'owner']);
  assert.deepEqual(made('owner_only'), ['owner']);
  assert.deepEqual(made('self'), ['member', 'owner']);
  assert.throws(() => compose(summary({ card_kind: 'weg' as CardKind }), texts('de', null), 'self'), { code: 'card_kind_invalid' });
});

test('weniger Bilder erlaubt: Kandidaten wie nach dem Filter von core.sub_hitl_send', async () => {
  const s = summary({ lines: Array.from({ length: 24 }, (_, i): CardLine => ({ label: 'zz.label.a', kind: 'text', value: `Wert ${i}` })) });
  const t = texts('de', null);
  const want = (await same(s, t, 'Bild-Kandidaten')).owner.picture!;
  assert.deepEqual(want.map((c) => c.length), [1, 1, 2, 3, 4]);
  for (const maxImages of [1, 2, 3]) {
    assert.deepEqual(JSON.parse(JSON.stringify(composeCards(s, t, { tier: 'self', maxImages, emoji }).owner!.picture)), want.filter((c) => c.length <= maxImages));
  }
});

test('Renderer: ein eingesetzter Wert wird nicht erneut nach Platzhaltern durchsucht', () => {
  const r = makeRenderer({ lang: 'de', locale: 'de-DE', t: { k: '{a}|{b}|{c}' } }, {});
  assert.equal(r.fill('k', { a: '{b}', b: 'B' }), '{b}|B|');
  assert.equal(r.money(5, 'EUR'), '5,00\u00a0€');
});

// Derselbe Renderer, den n8n in seine Zeitpläne baut, aus einem ausgelieferten Ablauf gezogen.
interface ShippedRenderer { msg(x: unknown): string; lines(x: unknown): string; val(x: unknown): string }
const uiRender = once(() => {
  const code = builtNodes('core', 'agent.advisor.cron_review').map((n) => n.parameters.jsCode ?? '').find((c) => c.includes('function uiRender('))!;
  return new vm.Script(`(${/function uiRender\(B, LANGS\) \{[^]*?\n\}/.exec(code)![0]})`).runInThisContext() as (b: unknown, l?: unknown) => ShippedRenderer;
});

test('msg und lines: Ausgabe wie der Renderer der ausgelieferten Zeitpläne, auch mit kaputten Strukturen', async () => {
  const parts: Json[] = [null, '', 0, false, 'Text', ['a', null, 'b'], [], { kind: 'money', value: 12.5, currency: 'EUR' }, { kind: 'date', value: '2026-12-24' }, { kind: 'date', value: 'bald' }, { kind: 'tpl', value: 'zz.tpl.x', params: { a: 1, b: { kind: 'number', value: 3 } } },
    { kind: 'key', value: 'core.label.name' }, { kind: 'enum', enum: 'zz.enum.kind', value: 'A-B' }, { kind: 'language', value: 'ko' }, { kind: 'list', value: [] }, { ohne: 'art' }];
  const rows: Json[] = [parts, ...parts.map((p) => [p]), ...parts.map((p): Json => [null, p, 'Ende']), [[null], ['', ''], 'Zeile', null, ['x', { kind: 'bool', value: true }]], [], null, 'kein Feld', 5, { kind: 'text', value: 'x' }];
  for (const lang of Object.keys(LOCALES)) {
    const [mine, theirs] = [makeRenderer(bundle(lang), {}), once(() => uiRender()(bundle(lang)))];
    const compared = shipped.group(`msg und lines ${lang}`);
    for (const row of rows) {
      await compared.same(mine.msg(row), () => theirs().msg(row), `msg ${lang} ${JSON.stringify(row)}`);
      await compared.same(mine.lines(row), () => theirs().lines(row), `lines ${lang} ${JSON.stringify(row)}`);
    }
    compared.end();
  }
  const de = makeRenderer(bundle('de'), {});
  assert.equal(de.msg(['Heute', null, '', { kind: 'date', value: '2026-12-24' }]), 'Heute 24.12.2026');
  assert.equal(de.lines(['Kopf', null, ['a', null, 'b']]), 'Kopf\n\na b');
});

test('Renderer nennt Sprache und Beschriftung für eine Anweisung ans Modell', () => {
  const named = makeRenderer({ ...bundle('ko'), language_label: 'ko (한국어)' }, {});
  assert.deepEqual([named.lang, named.languageLabel, makeRenderer(bundle('de'), {}).languageLabel], ['ko', 'ko (한국어)', 'de']);
});

test('Texte laden: Format-Wörter kommen immer mit, ohne chatId fragt niemand nach einem Chat; renderer rührt die Datenbank nicht an', async () => {
  const asked: [string, JsonObject][] = [];
  const host = { fn: async (name: string, p: JsonObject) => { asked.push([name, p]); return bundle('de'); } } as unknown as Queryable;
  const { texts: load, renderer } = textAccess(host);
  const doc = [{ kind: 'tpl', value: 'zz.tpl.x' }];
  const r = await load({ chatId: '900501', keys: ['core.label.name'], doc });
  assert.equal(r.val({ kind: 'bool', value: true }), catalogs.de!['core.fmt.yes']);
  await load({ keys: [] });
  assert.deepEqual(JSON.parse(JSON.stringify(asked)), [
    ['core.fn_ui_texts_for', { chat_id: '900501', keys: [...FORMAT_KEYS, 'core.label.name'], doc }], ['core.fn_ui_texts_for', { keys: [...FORMAT_KEYS] }]]);
  assert.equal(renderer(bundle('en')).text('core.fmt.yes'), catalogs.en!['core.fmt.yes']);
  assert.equal(asked.length, 2);
});

test('Katalog: Jeder eigene Knopf hat seine Vergangenheitsform und seinen Satz, und kein Hinweis verweist auf Knöpfe, die es nicht mehr gibt', () => {
  const read = (pkg: string, lang: string) => JSON.parse(fs.readFileSync(path.join(ROOT, 'packages', pkg, 'locales', `${lang}.json`), 'utf8')) as Record<string, string>;
  const buttons = fs.globSync('packages/*/kern/tools/*.ts', { cwd: ROOT }).flatMap((file) => [...fs.readFileSync(path.join(ROOT, file), 'utf8').matchAll(/(approve|keep)_key: '((\w+)\.hitl\.\w+)'/g)]);
  assert.ok(buttons.length >= 9, `${buttons.length} eigene Knöpfe`);
  for (const lang of Object.keys(LOCALES)) {
    for (const [, which, key, pkg] of buttons) {
      const t = read(pkg!, lang);
      assert.ok(t[key!] && t[`${key}_done`], `${lang} ${key}`);
      if (which === 'approve') assert.match(t[key!.replace('.btn_', '.caption_')] ?? '', /\{verb\}/, `${lang} ${key}`);
    }
    const old = { de: /bestätige|wird angepasst/i, en: /confirm it there|being adjusted/i, ko: /확인해 주세요|수정 중 –/ }[lang]!;
    for (const key of ['core.orch.card_note_saved', ...['create', 'change', 'book'].map((kind) => `core.hitl.out_adjust_${kind}`)]) assert.doesNotMatch(read('core', lang)[key]!, old, `${lang} ${key}`);
  }
});
