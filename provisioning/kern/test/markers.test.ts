// Zeilen, die das Modell für das System schreibt: dieselben Muster und dieselbe Zerlegung wie im gebauten n8n-Ablauf. Dazu unten die
// Telegram-Attrappe: Sie gibt Updates heraus wie Telegram beim Abholen.
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { chatText, FIRST_SENTENCE, HANDOVER_LINE, MARKER_LINES, MORE_THAN_ONE_SENTENCE, splitHandover, stripMarkers } from '../src/ingress/markers.ts';
import { specialistNames } from '../src/loader.ts';
import { makeUpdateSource } from '../src/telegram.ts';
import type { JsonObject, KernError } from '../src/types.ts';
import { readLines, REPO, startMock } from './helpers.ts';

const SPECIALISTS = await specialistNames(join(REPO, 'packages'));

test('Abgabe ohne Nachfolger: gesendet wird dasselbe wie auf den direkten Wegen in n8n', () => {
  const dir = join(REPO, 'packages', 'core', 'workflows');
  const file = readdirSync(dir).find((f) => f.endsWith('-agent.orchestrator.main_route.json'))!;
  const { nodes } = JSON.parse(readFileSync(join(dir, file), 'utf8')) as { nodes: { name: string; parameters: { jsCode?: string } }[] };
  const code = nodes.find((n) => n.name === 'Relay onboarding cb split')!.parameters.jsCode!;
  // Ohne Texte setzt der Knoten den Schlüssel ein.
  const shipped = (output: string): string => {
    const items = new Function('$', code)(() => ({ first: () => ({ json: { output, t: {} } }) })) as { json: { text?: string } }[];
    return items.map((i) => i.json.text ?? '').join('\n\n').replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&');
  };
  const sql = readFileSync(join(REPO, 'tests/db/core/test_handover_line_rule.sql'), 'utf8');
  const table = (JSON.parse(/\$c\$(\[[^]*?\])\$c\$/.exec(sql)![1]!) as { in: string }[]).map((c) => c.in);
  const more = ['Ich gebe das weiter.\nHANDOVER: finance', 'Erledigt. Den Rest gebe ich weiter.\nHANDOVER: finance', 'Zeile eins\nZeile zwei\nHANDOVER: finance', 'Welches Konto meinst du?\nHANDOVER: finance',
    'Das ist am 3. März fällig.\nHANDOVER: finance', 'Ich gebe das weiter.\nhandover: finance', 'Hier die Punkte.\nHandover: morgen', 'Weiter.\nHANDOVER: finance\nCHOICES Ja | Nein', 'HANDOVER: finance\nNoch ein Satz.', 'Handover: checklist\nWeiter.\nHANDOVER', 'Gut.'];
  let notices = 0;
  for (const c of [...table, ...more]) {
    const r = chatText(c, SPECIALISTS);
    if (r.notice) notices++;
    const got = [r.notice, r.notice ? r.rest : r.text].filter(Boolean).join('\n');
    // Einzige Abweichung: Wo n8n nach einer zweifelhaften Abgabe gar nichts sendet, kommt hier der feste Text.
    assert.equal(got, shipped(c) || (r.notice ? 'core.orch.handover_open' : ''), JSON.stringify(c));
  }
  assert.ok(notices > 10);
});

test('Marken: dieselben Muster wie in scripts/lib', () => {
  const lib = ['next_step_marker.ps1', 'choices_marker.ps1'].map((f) => readFileSync(join(REPO, 'scripts', 'lib', f), 'utf8')).join('\n');
  const pattern = (name: string): string => new RegExp(`^\\$script:${name} = '(.*)'\\r?$`, 'm').exec(lib)![1]!;
  assert.deepEqual(MARKER_LINES.map((re) => re.source), ['NextStepMarkerPattern', 'ChoicesMarkerPattern', 'NoReplyMarkerPattern'].map(pattern));
  assert.equal(HANDOVER_LINE.source, pattern('HandoverMarkerPattern'));
  assert.equal(FIRST_SENTENCE.source, pattern('FirstSentencePattern'));
  assert.equal(MORE_THAN_ONE_SENTENCE.source, pattern('MoreThanOneSentencePattern'));
  assert.equal(chatText('A\nHANDOVER: finance\nB', SPECIALISTS).text, 'A\nB', 'mit Ziel auch mitten im Text');
});

test('Abgabe-Zeile: dieselben Fälle wie in n8n', () => {
  // Erzeugt aus der Fall-Tabelle in scripts/dev/next_step_marker_test.ps1. Knöpfe und nächster Schritt fallen hier zusätzlich weg.
  const sql = readFileSync(join(REPO, 'tests/db/core/test_handover_line_rule.sql'), 'utf8');
  const cases = JSON.parse(/\$c\$(\[[^]*?\])\$c\$/.exec(sql)![1]!) as { in: string; hand: boolean; out: string }[];
  assert.ok(cases.length > 30);
  for (const c of cases) {
    const out = c.out.split('\n').filter((l) => !MARKER_LINES.some((re) => re.test(l))).join('\n').trim();
    assert.equal(chatText(c.in, SPECIALISTS).text, out, JSON.stringify(c.in));
  }
  assert.equal(chatText('HANDOVER: checklist\n- keys', SPECIALISTS).text, 'HANDOVER: checklist\n- keys');
  assert.deepEqual([...SPECIALISTS].sort(), ['career_advisor', 'estate_advisor', 'finance', 'finance_advisor', 'guide', 'monitor', 'paperless_assistant']);
});

test('Zerlegen: Abgabe, erster Satz und Knöpfe wie im gebauten n8n-Text', () => {
  const dir = join(REPO, 'packages', 'core', 'workflows');
  const file = readdirSync(dir).find((f) => f.endsWith('-agent.orchestrator.main_route.json'))!;
  const { nodes } = JSON.parse(readFileSync(join(dir, file), 'utf8')) as { nodes: { name: string; parameters: { jsCode?: string } }[] };
  const code = nodes.find((n) => n.name === 'Relay compose')!.parameters.jsCode!;
  // Nur die Hilfsfunktionen des Knotens; was er daraus zusammensetzt, prüft die Probe von compose.
  const n8n = new Function(`${code.slice(code.indexOf('const MARK_RE'), code.indexOf('const rawFull'))}\n${/^const NOREPLY_RE = .*$/m.exec(code)![0]}\nreturn { splitHand, stripMarker, stripChoices, NOREPLY_RE };`)() as {
    splitHand(s: string): JsonObject; stripMarker(s: string): { text: string; marked: boolean }; stripChoices(s: string): { text: string; options: string[] }; NOREPLY_RE: RegExp };
  const lines = ['', 'Gern!', 'Ich gebe das weiter.', 'Das kostet z. B. ca. 5 Euro. Ich gebe es an die Finanzen weiter! Danke.', 'Fällig am 3. März 2027 bei der Beispiel GmbH. "Geprüft." Mehr folgt', 'Welches Konto?',
    'HANDOVER', 'HANDOVER: finance', '**HANDOVER:** agent.Finance_Advisor', 'handover: monitor', 'Handover: morgen', 'NEXT_STEP', ' next_step ', 'NO_REPLY',
    'CHOICES Ja | Nein', '**Choices: Ja | Nein | Später**', 'CHOICES nur eine', 'CHOICES a | b | c | d', 'CHOICES Ja | https://example.org', `CHOICES Ja | ${'x'.repeat(24)}`, `CHOICES Ja | ${'x'.repeat(25)}`, 'choices gibt es viele', 'CHOICES', 'CHOICES\r', 'Gut.\r'];
  const cases = lines.flatMap((a) => lines.flatMap((b) => lines.map((c) => [a, b, c].join('\n'))));
  const seen = { cut: 0, shortened: 0, rest: 0, choices: 0, nextStep: 0 };
  for (const c of cases) {
    const h = n8n.splitHand(c);
    const got = splitHandover(c, SPECIALISTS);
    assert.deepEqual(got, { ...h, target: h.target || null }, JSON.stringify(c));
    const all = c.split('\n');
    const marked = n8n.stripMarker(all.filter((l) => !n8n.NOREPLY_RE.test(l)).join('\n'));
    const { text, options } = n8n.stripChoices(marked.text);
    const plain = stripMarkers(c);
    assert.deepEqual(plain, { text, nextStep: marked.marked, noReply: all.some((l) => n8n.NOREPLY_RE.test(l)), choices: options.length ? options : null }, JSON.stringify(c));
    if (got.cut) seen.cut++;
    if (got.cut && got.rest && got.sentence !== got.rest) seen.shortened++;
    if (got.rest) seen.rest++;
    if (plain.choices) seen.choices++;
    if (plain.nextStep) seen.nextStep++;
  }
  assert.ok(Object.values(seen).every((n) => n > 500), JSON.stringify(seen));
});

test('Attrappe: getUpdates gibt heraus, was offen ist, und löscht erst mit dem nächsten offset', async () => {
  const mock = await startMock('tests/mock_telegram/server.js', (port, logFile) => ({ N8NTEST_MOCK_TG_PORT: String(port), N8NTEST_MOCK_TG_LOG: logFile }));
  try {
    const push = async (body: string): Promise<number> => (await fetch(`${mock.url}/__push`, { method: 'POST', body })).status;
    const set = async (path: string): Promise<void> => { assert.equal((await fetch(`${mock.url}/${path}`)).status, 200); };
    const source = makeUpdateSource({ baseUrl: mock.url, token: 'test-fake-bot' });
    const next = async (offset?: number): Promise<number[]> => (await source.next(offset, AbortSignal.timeout(5_000))).map((u) => u.update_id);

    assert.deepEqual(await next(), [], 'leer antwortet er nach kurzer Zeit');
    const waiting = next();
    assert.equal(await push('{"update_id":10}'), 200);
    assert.deepEqual(await waiting, [10], 'ein wartender Abruf bekommt Neues noch mit');
    for (let i = 0; i < 2; i++) await push('{"update_id":11}');
    assert.deepEqual([await next(), await next(11), await next()], [[10, 11, 11], [11, 11], [11, 11]], 'bestätigt ist nur, was unter offset liegt');
    assert.deepEqual([await next(12), await next()], [[], []]);
    await push('{"update_id":3}');
    assert.deepEqual([await next(), await next(12), await next()], [[3], [], []], 'ein alter offset löscht auch eine kleinere neue Kennung');
    assert.deepEqual([await push('{"message":{}}'), await push('kein JSON')], [400, 400]);

    const conflict = (e: KernError): boolean => e.code === 'tg_409';
    await set('__webhook?url=https://example.org/hook');
    await assert.rejects(next(), conflict, 'mit gesetzter Adresse holt niemand ab');
    await set('__webhook?off=1');
    await set('__fail?method=getUpdates&code=409&times=1');
    await assert.rejects(next(), conflict);
    assert.deepEqual(await next(), []);
    const logged = readLines(mock.logFile).filter((l) => l.method === 'getUpdates').length;
    assert.equal(logged, 6, 'fünf Abrufe mit Inhalt und der abgelehnte; leere stehen nicht im Protokoll');
  } finally { mock.child.kill('SIGKILL'); }
});
