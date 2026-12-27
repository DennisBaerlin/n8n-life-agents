// Attrappe der drei Job-Börsen, die die Stellen-Suche der Job-Suche abfragt (Bundesagentur, Adzuna, JSearch): feste, erfundene Stellen je
// Börse und eine Mitschrift jeder Anfrage. Unterschieden werden die Börsen am Pfad; der Test lenkt ihre festen Adressen hierher um
// (startJobBoards in provisioning/kern/test/recorder.ts).
// real-path-test: none (fremde Dienste mit persönlichem Zugang und Abruf-Grenze, ein Test riefe sie bei jedem Lauf; ob sich die Form ihrer Antworten ändert, bemerkt er nicht)
//
// Mitschrift: eine JSON-Zeile je Anfrage mit Methode, Pfad, Angaben, Kopfzeilen und Inhalt. Kopfzeilen und Zugangsdaten in der Adresse
// stehen dort nur als "set": Sie tragen Schlüssel.
// GET /__fail?source=<börse>&status=<n>&times=<n>: die nächsten Anfragen an diese Börse scheitern; status=0 beendet die Verbindung ohne Antwort.
'use strict';
const http = require('http');
const fs = require('fs');

const PORT = parseInt(process.env.N8NTEST_MOCK_JOBS_PORT || '8093', 10);
const LOG_FILE = process.env.N8NTEST_MOCK_JOBS_LOG || '/tmp/mock_jobs.jsonl';

// keys: Zugangsdaten, ohne die es 401 gibt, als Kopfzeile oder als Angabe in der Adresse.
const BOARDS = {
  bundesagentur: { host: 'rest.arbeitsagentur.de', path: '/jobboerse/jobsuche-service/pc/v6/jobs', keys: ['x-api-key'], reply: { ergebnisliste: [
    { referenznummer: 'kern-1', stellenangebotsTitel: 'Töpferin (m/w/d)', hauptberuf: 'Töpfer/in', firma: 'Beispiel GmbH', stellenlokationen: [{ adresse: { ort: 'Musterstadt', plz: '00000' } }, { adresse: { ort: 'Zweitort' } }],
      eintrittszeitraum: { von: '2027-02-01' }, veroeffentlichungszeitraum: { von: '2026-12-01' } },
    { referenznummer: 'kern/2 ü', hauptberuf: 'Glaser/in', stellenlokationen: [{ adresse: { plz: '00000' } }] }, { referenznummer: 'bekannt', stellenangebotsTitel: 'Schon da' },
    { referenznummer: 3, stellenlokationen: [] }, { stellenangebotsTitel: 'Ohne Kennung' }, null] } },
  // Dieselbe Kennung wie bei der ersten Quelle: eine andere Stelle.
  adzuna: { host: 'api.adzuna.com', path: '/v1/api/jobs/de/search/1', keys: ['app_id', 'app_key'], reply: { results: [
    { id: 'kern-1', title: 'Keramik *Studio* [Teilzeit]', company: { display_name: 'Muster & Co' }, location: { display_name: 'Musterstadt, Beispielland' }, redirect_url: 'https://example.org/a?x=1&y=2',
      created: '2026-12-02T08:00:00Z', salary_min: 0, salary_max: 41000.5, category: { label: 'Handwerk' } },
    { id: 'bekannt', title: 'In dieser Quelle neu' }, { id: 5, title: ' ' }, { id: 6 }] } },
  jsearch: { host: 'jsearch.p.rapidapi.com', path: '/search-v2', keys: ['x-rapidapi-key'], reply: { data: { cursor: null, jobs: [
    { job_id: 'kern_j1', job_publisher: 'Beispiel-Börse', job_title: 'Ton_Meisterin', employer_name: 'Muster AG', job_city: 'Musterstadt', job_country: 'DE', job_apply_link: 'https://example.org/j_1',
      job_posted_at: '2026-12-03', job_is_remote: false, job_employment_type: 'FULLTIME' }, { job_id: 'kern_j2' }] } } },
};
const SECRET_PARAMS = BOARDS.adzuna.keys;
const failing = {};

function log(entry) { fs.appendFileSync(LOG_FILE, JSON.stringify(Object.assign({ t: new Date().toISOString() }, entry)) + '\n'); }
function send(res, status, body) { res.writeHead(status, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(body)); }

const server = http.createServer((req, res) => {
  const { pathname, searchParams } = new URL(req.url, 'http://mock');
  if (pathname === '/__fail') {
    const source = searchParams.get('source');
    if (!BOARDS[source]) return send(res, 400, { error: 'unknown source' });
    failing[source] = { status: Number(searchParams.get('status')), times: Number(searchParams.get('times')) };
    return send(res, 200, {});
  }
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    const query = Object.fromEntries(searchParams);
    for (const name of SECRET_PARAMS) if (query[name]) query[name] = 'set';
    const headers = Object.fromEntries(Object.keys(req.headers).map((name) => [name, 'set']));
    log({ method: req.method, path: pathname, query, headers, body });

    const [source, board] = Object.entries(BOARDS).find(([, b]) => b.path === pathname) || [];
    if (!board || req.method !== 'GET') return send(res, 404, { error: 'not found' });
    const fail = failing[source];
    if (fail && fail.times-- > 0) return fail.status ? send(res, fail.status, { error: 'mock: forced' }) : req.socket.destroy();
    if (!board.keys.every((name) => headers[name] || query[name])) return send(res, 401, { error: 'missing key' });
    return send(res, 200, board.reply);
  });
});

if (require.main === module) server.listen(PORT, '127.0.0.1', () => { log({ method: '__start', port: PORT }); });
else module.exports = { BOARDS };
