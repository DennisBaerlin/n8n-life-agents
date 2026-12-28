// Die Gegenstellen aus recorder.ts: Was sie mitschreiben, was sie antworten, und dass kein Schlüssel in der Mitschrift landet.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { fetchPostings } from '../../../packages/career/kern/lib/job_sources.ts';
import type { Search } from '../../../packages/career/kern/lib/job_sources.ts';
import type { HttpClient, HttpRequest, JsonObject } from '../src/types.ts';
import { BOARDS, startJobBoards, startRecorder } from './recorder.ts';
import type { Board, JobBoards } from './recorder.ts';

let boards: JobBoards;
before(async () => { boards = await startJobBoards(); });
after(() => { boards?.stop(); });

test('Mitschreiber: jede Anfrage ganz, Antwort als festes PNG oder unverändert von der Adresse dahinter; ein totes Ziel beendet ihn nicht', async () => {
  const painter = await startRecorder();
  const front = await startRecorder(painter.url);
  const body = { text: 'Größe '.repeat(20_000), list: [1, { a: null }] };
  const ask = async (path: string, init?: RequestInit) => {
    const r = await fetch(`${front.url}${path}`, init);
    return [r.status, r.headers.get('content-type'), Buffer.from(await r.arrayBuffer()).toString('hex')];
  };
  const png = [200, 'image/png', '89504e470d0a1a0a'];
  assert.deepEqual([await ask('/render?a=1&b=ü', { method: 'POST', body: JSON.stringify(body) }), await ask('/leer')], [png, png]);
  const want = [{ method: 'POST', path: '/render?a=1&b=%C3%BC', body }, { method: 'GET', path: '/leer', body: {} }];
  assert.deepEqual([front.calls, painter.calls], [want, want]);

  await painter.stop();
  assert.equal((await ask('/weg'))[0], 502);
  assert.equal(front.calls.length, 3, 'auch eine gescheiterte Anfrage steht in der Mitschrift');
  await front.stop();
});

test('Job-Börsen: Mitschrift mit Angaben und ohne Schlüssel; Fehler, fehlende Antwort und fehlender Schlüssel je Börse', async () => {
  const keys = { adzunaId: 'test-fake-adzuna-id', adzunaKey: 'test-fake-adzuna-key', jsearchKey: 'test-fake-jsearch-key' };
  const sent: HttpRequest[] = [];
  const http: HttpClient = { request: (req) => { sent.push(req); return boards.http.request(req); } };
  const search: Search = { planning: { target_roles: [{ title: 'Töpfer/in' }], target_locations: ['Musterstadt'] }, employment_filter: {}, known: {}, sources_enabled: { bundesagentur: true, adzuna: true, jsearch: true } };
  const found = await fetchPostings({ http, signal: new AbortController().signal }, search, keys);
  assert.deepEqual([...new Set(found.map((p) => p.source))], Object.keys(BOARDS));

  const calls = boards.calls().toSorted((a, b) => String(a.path).localeCompare(String(b.path)));
  assert.deepEqual(calls.map((c) => [c.method, c.path, c.body]), [['GET', BOARDS.bundesagentur.path, ''], ['GET', BOARDS.jsearch.path, ''], ['GET', BOARDS.adzuna.path, '']]);
  const [agency, jsearch, adzuna] = calls.map((c) => ({ ...c.query as JsonObject, ...c.headers as JsonObject }));
  assert.deepEqual([agency!.was, agency!.wo, agency!['x-api-key']], ['Töpfer/in', 'Musterstadt', 'set']);
  assert.deepEqual([jsearch!.query, jsearch!['x-rapidapi-key']], ['Töpfer/in in Musterstadt, Germany', 'set']);
  assert.deepEqual([adzuna!.what, adzuna!.app_id, adzuna!.app_key], ['Töpfer/in', 'set', 'set']);
  const kept = JSON.stringify(calls);
  for (const secret of [...Object.values(keys), sent[0]!.headers!['X-API-Key']!]) assert.ok(!kept.includes(secret), secret);

  for (const [i, source] of (Object.keys(BOARDS) as Board[]).entries()) {
    const req = sent.find((r) => new URL(r.url).host === BOARDS[source].host)!;
    const status = async (r: HttpRequest) => (await boards.http.request(r)).status;
    await boards.fail(source, 500 + i, 2);
    assert.deepEqual([await status(req), await status(req), await status(req)], [500 + i, 500 + i, 200], source);
    await boards.fail(source, 0, 1);
    await assert.rejects(status(req), { code: 'http_unreachable' }, source);
    assert.equal(await status({ url: req.url.replace(/&app_key=.*/, '') }), 401, source);
  }
  await assert.rejects(boards.http.request({ url: 'https://example.org/search' }), /Keine Job-Börse/);
});
