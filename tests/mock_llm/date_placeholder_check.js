// Prueft die JS-Aufloesung der Datums-Platzhalter in server.js gegen tests/util/date_placeholder_vectors.json und die
// Laufzeit-Szenarien (POST /__scenarios), mit denen Suiten Antworten ergaenzen, ohne scenarios.json anzufassen.
// Aufruf: node tests/mock_llm/date_placeholder_check.js   (aus dem Repo-Root; Exit-Code = Anzahl Fehler; Selbsttest-Treiber:
// scripts/dev/date_placeholder_test.ps1, der dieselben Werte gegen die PowerShell-Seite prueft).
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
// server.js liest beide Pfade beim Laden: vor dem require setzen.
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'mockllm-'));
process.env.MOCK_LLM_SCENARIOS = path.join(tmp, 'scenarios.json');
process.env.MOCK_LLM_LOG = path.join(tmp, 'log.jsonl');
fs.writeFileSync(process.env.MOCK_LLM_SCENARIOS, JSON.stringify([{ match: 'BASEPING', final: 'aus der Datei' }]));
const { datePlaceholderValue, resolveDatePlaceholders, server } = require('./server.js');

const v = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'util', 'date_placeholder_vectors.json'), 'utf8'));
let failed = 0;
function check(ok, name) { console.log((ok ? '  [PASS] ' : '  [FAIL] ') + name); if (!ok) failed++; }
function day(s) { const p = s.split('-').map(Number); return new Date(Date.UTC(p[0], p[1] - 1, p[2])); }

for (const x of v.vectors) check(datePlaceholderValue(x.expr, day(x.today)) === x.expect, 'js ' + x.today + ' {{date:' + x.expr + '}} = ' + x.expect);
for (const x of v.text) check(resolveDatePlaceholders(x.in, day(x.today)) === x.expect, 'js Text: ' + x.in);
for (const bad of v.invalid) {
  let threw = false;
  try { resolveDatePlaceholders(bad, day('2026-11-15')); } catch (e) { threw = true; }
  check(threw, 'js wirft bei ' + bad);
}
const deep = resolveDatePlaceholders({ match: 'am {{date:0d}}', args: { d: ['{{date:+1d}}'], n: 3 } }, day('2026-11-15'));
check(deep.match === 'am 2026-11-15' && deep.args.d[0] === '2026-11-16' && deep.args.n === 3, 'js loest verschachtelte Szenario-Objekte auf');
process.env.MOCK_LLM_TODAY = '2026-03-01';
check(resolveDatePlaceholders('{{date:+1d}}') === '2026-03-02', 'js: MOCK_LLM_TODAY legt den Bezugstag fest (ohne today-Argument)');
process.env.MOCK_LLM_TODAY = 'kaputt';
check(resolveDatePlaceholders('{{date:0d}}') === new Date().toISOString().slice(0, 10), 'js: ungueltiges MOCK_LLM_TODAY faellt auf heute zurueck');
delete process.env.MOCK_LLM_TODAY;

async function runtimeScenarios() {
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = 'http://127.0.0.1:' + server.address().port;
  const post = (url, body) => fetch(base + url, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body });
  const ask = async (text) => {
    const res = await post('/v1/messages', JSON.stringify({ model: 'm', max_tokens: 50, messages: [{ role: 'user', content: text }] }));
    return (await res.json()).content.map((c) => c.text || '').join('');
  };
  const set = async (body) => (await post('/__scenarios', body)).status;
  const today = new Date().toISOString().slice(0, 10);
  check(await set(JSON.stringify([{ match: 'EXTRAPING', final: 'Ergänzung {{date:0d}}' }])) === 200, 'js /__scenarios: Liste angenommen');
  check(await ask('EXTRAPING') === 'Ergänzung ' + today, 'js /__scenarios: Zusatz-Szenario antwortet (Umlaut, Datums-Platzhalter)');
  check(await ask('BASEPING') === 'aus der Datei', 'js /__scenarios: scenarios.json gilt weiter');
  check(await set('{"match":"x"}') === 400 && await set('kaputt') === 400, 'js /__scenarios: kein Array = 400');
  check(await ask('EXTRAPING') === 'Ergänzung ' + today, 'js /__scenarios: abgelehnter Aufruf aendert nichts');
  check(await set(JSON.stringify([{ match: 'ZWEITPING', final: 'zwei' }])) === 200 && await ask('EXTRAPING') !== 'Ergänzung ' + today, 'js /__scenarios: ein neuer Aufruf ersetzt');
  check(await set('[]') === 200 && await ask('ZWEITPING') !== 'zwei', 'js /__scenarios: leere Liste loescht');
}

// Teil-Dateien scenarios_<teil>.json: Haupt-Datei zuerst, Teile nach Namen (bei gleich langem match gewinnt das zuerst geladene
// Szenario), ein match in zwei Dateien macht alle Szenarien unladbar.
async function partFiles() {
  const base = 'http://127.0.0.1:' + server.address().port;
  const ask = async (text) => {
    const res = await fetch(base + '/v1/messages', { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ model: 'm', max_tokens: 50, messages: [{ role: 'user', content: text }] }) });
    return (await res.json()).content.map((c) => c.text || '').join('');
  };
  const put = (name, list) => fs.writeFileSync(path.join(tmp, name), JSON.stringify(list));
  put('scenarios_b.json', [{ match: 'TEIL-B1', final: 'aus b {{date:0d}}' }]);
  put('scenarios_a.json', [{ match: 'TEIL-A1', final: 'aus a' }]);
  put('scenariosfremd.json', [{ match: 'FREMD-1', final: 'fremd' }]);
  check(await ask('TEIL-B1') === 'aus b ' + new Date().toISOString().slice(0, 10), 'js Teil-Datei: wird mitgelesen, Platzhalter aufgeloest');
  check(await ask('TEIL-B1 TEIL-A1') === 'aus a', 'js Teil-Dateien: Reihenfolge nach Namen');
  check(await ask('BASEPING') === 'aus der Datei', 'js Teil-Dateien: Haupt-Datei gilt weiter');
  check(await ask('FREMD-1') !== 'fremd', 'js Teil-Dateien: fremder Dateiname zaehlt nicht');
  put('scenarios_dup.json', [{ match: 'baseping', final: 'doppelt' }]);
  const dup = await ask('BASEPING');
  check(dup !== 'aus der Datei' && dup !== 'doppelt', 'js Teil-Dateien: match in zwei Dateien (gross/klein egal) macht die Szenarien unladbar');
  fs.rmSync(path.join(tmp, 'scenarios_dup.json'));
  check(await ask('BASEPING') === 'aus der Datei', 'js Teil-Dateien: ohne die Dublette wieder ladbar');
}
runtimeScenarios()
  .then(partFiles)
  .catch((e) => check(false, 'js Laufzeit-Szenarien/Teil-Dateien: ' + e.message))
  .finally(() => { fs.rmSync(tmp, { recursive: true, force: true }); process.exit(failed); });
